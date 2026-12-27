package sqlite

// Connections, and the turns on them. An answer of SQLite is there when the call comes back, so nothing
// waits for it the way a turn waits for Postgres. What a turn waits for is a connection:
//
//	reading   every thread has connections of its own that only read. A turn takes one, and every question
//	          of it sees one moment of the file. It never waits
//	writing   one connection writes, and the thread of the writer hands it to one turn after the other. Each
//	          runs in a savepoint of one transaction, on its own thread, and once all that waited have had
//	          it, the transaction is saved, and only then do they get their answers
//	slow      a question of a turn that reads may do BUDGET thousand steps on the thread that serves. When it
//	          needs more, the turn starts again on one of SLOW_THREADS threads, and its questions run there
//
// A turn goes on on the thread that began it, whoever hands it a connection: see went_on_there in runik/adapter.odin.

import runik ".."
import sq "c"
import "base:runtime"
import "core:c"
import "core:fmt"
import "core:hash"
import "core:mem"
import "core:slice"
import "core:strings"
import "core:sync"
import "core:time"

// Conn is a connection, which one thread uses at a time.
Conn :: struct {
	db:         ^sq.DB,
	store:      ^Store,
	role:       ^Role, // what the operation of the statement that is read or runs may do. nil for the framework
	denied:     string, // why the authorizer refused the statement that it was asked about
	denial:     [256]byte, // where that is written
	records:    rawptr, // for rights.odin, while it reads a query
	statements: map[Statement_Key]^Prepared,
	changes:    [dynamic]Change, // rows that the statement that runs has changed, in a store to try things in
	// The limit of the statement that runs: a number of thousands of steps, or a moment. Zero is none.
	most:       int,
	steps:      int,
	until:      time.Tick,
	stopped:    bool, // it went past its limit
	begin, commit, rollback, begin_write, savepoint, release, undo: ^sq.Stmt,
}

Statement :: struct {
	key:  u64, // of the text
	text: string,
}

statement_of :: proc(text: string) -> Statement {
	return {hash.fnv64a(transmute([]byte)text), text}
}

Statement_Key :: struct {
	key:  u64,
	role: int, // the number of the route and 1, or 0 for the framework
}

// Prepared is a statement that a connection has read for a role, or why the role may not ask it.
Prepared :: struct {
	st:      ^sq.Stmt,
	problem: string,
	columns: []string,
	wants:   []Want, // of each parameter
	fits:    map[typeid]^runik.Fit, // where the columns go, for each row type
	again:   c.int, // how often SQLite has read it again since the columns were looked at
}

Change :: struct {
	table: int,
	id:    i64,
}

// Held is what the adapter keeps for a turn, in the memory of the turn.
Held :: struct {
	turn:    ^runik.Turn,
	store:   ^Store,
	conn:    ^Conn,
	writes:  bool,
	given:   bool, // the writer or a slow thread has given it a connection, so begin is done
	until:   time.Tick, // when its time with the writer is over
	slow:    bool, // a question took too long on the thread that serves, so it runs on a slow thread
	worker:  ^Slow, // that one
	changes: [dynamic]Change,
}

// Slow is a thread for turns that read for long.
Slow :: struct {
	store:  ^Store,
	conn:   Conn,
	held:   ^Held, // the turn that it has, nil when it waits for one
	asked:  ^runik.Ask, // a question of that turn, which it runs next
	ends:   bool, // the turn is over
	woken:  sync.Cond, // with Store.lock
}

// Waiting is a turn in a queue, first come, first served.
Waiting :: struct {
	turn:  ^runik.Turn,
	since: time.Tick,
}

// What a thread has of its own: connections that read, and are free.
Mine :: struct {
	serial:  int, // of the store
	readers: [dynamic]^Conn,
}
@(thread_local)
my: Mine

// A group of turns that are saved together takes no longer than this, or the first would wait for the last.
TOGETHER_FOR :: 5 * time.Millisecond
TOGETHER_MOST :: 512

// The budget of a question of a reading turn on the thread that serves, in thousands of steps of SQLite: about
// 3 ms of work. The work is counted, and not the time: a thread that waited for a processor did no more work,
// and a quick question is never taken for a slow one.
BUDGET :: 100
SLOW_THREADS :: 2
// A question of a turn that writes holds up every other change, so it may take no longer than this.
WRITE_LIMIT :: 1 * time.Second

// write_limit is how long a turn may have the writer. A store to try things in has one turn at a time: nobody
// waits for it there, and a busy machine is no reason for a story to fail.
@(private = "file")
write_limit :: proc(store: ^Store) -> time.Duration {
	return store.app.patience if store.tries else min(WRITE_LIMIT, store.app.patience)
}

// too_long says so of the last question of a turn that has the writer. With fewer rows it could be fast enough.
@(private = "file")
too_long :: proc(store: ^Store, q: ^runik.Ask) {
	q.problem = fmt.aprintf("it took longer than %v, and every other change waits for it", write_limit(store))
	q.is_too_large = true
}

// At most so many turns wait for the writer, and so many for the threads for slow questions. One that waits
// longer than the app is patient hears 503: see watch_queues.
MOST_WAITING :: 4096

// SQLITE_DBSTATUS_DEFERRED_FKS: how many foreign keys that are checked at the end the transaction breaks now.
DEFERRED_FKS :: 10

// No answer brings more than this.
LIMIT :: 16 * 1024 * 1024

heap :: proc() -> runtime.Allocator {
	return runtime.heap_allocator()
}

// out_of_time is what SQLite calls every thousand steps of a statement. Something else than 0 stops it.
out_of_time :: proc "c" (user: rawptr) -> c.int {
	conn := (^Conn)(user)
	conn.steps += 1
	switch {
	case conn.most > 0 && conn.steps > conn.most, conn.until != {} && time.tick_diff(conn.until, time.tick_now()) > 0:
		conn.stopped = true
		return 1
	}
	return 0
}

// wait_for_the_file is what SQLite asks while another program writes the file. The writer tries again every
// millisecond: SQLite on its own waits longer and longer, up to 100 ms, and two programs that write all the time
// would take the file from each other's waiting turns. A group waits as long as its first turn may, and
// anything else as long as the app is patient.
wait_for_the_file :: proc "c" (user: rawptr, count: c.int) -> c.int {
	store := (^Store)(user)
	switch {
	case store.busy_until == {} && time.Duration(count) * time.Millisecond >= store.app.patience:
		return 0
	case store.busy_until != {} && time.tick_diff(store.busy_until, time.tick_now()) >= 0:
		return 0
	}
	time.sleep(time.Millisecond)
	return 1
}

// ---- the clock

// SQLite asks the system for the time through this, whichever way a statement asks: 'now', strftime without
// a time, current_timestamp. Then it gives something else each time, so the connection notes that it was
// asked, and the statement is refused.
@(private = "file")
clock: sq.VFS
@(private = "file")
system: ^sq.VFS
@(private = "file", thread_local)
clock_asked: bool
@(private = "file")
clock_once: sync.Once
CLOCK :: "runik"

register_clock :: proc() {
	sync.once_do(&clock_once, proc() {
		system = sq.vfs_find(nil)
		clock = system^
		clock.name = CLOCK
		clock.current_time_int64 = proc "c" (vfs: ^sq.VFS, out: ^i64) -> c.int {
			clock_asked = true
			return system.current_time_int64(system, out)
		}
		clock.current_time = proc "c" (vfs: ^sq.VFS, out: ^f64) -> c.int {
			clock_asked = true
			return system.current_time(system, out)
		}
		sq.vfs_register(&clock, 0)
	})
}

// ---- connections

open_conn :: proc(conn: ^Conn, store: ^Store, writes: bool) -> (problem: string) {
	context.allocator = heap()
	conn.store = store
	flags: sq.Open_Flags = {.READWRITE, .CREATE, .EXRESCODE} if writes else {.READONLY, .EXRESCODE}
	path := strings.clone_to_cstring(store.path, context.temp_allocator)
	if result := sq.open_v2(path, &conn.db, flags, CLOCK); result != .OK {
		problem = fmt.aprintf("%s cannot be opened: %s", store.path, sq.message(conn.db) if conn.db != nil else string(sq.errstr(result)), allocator = context.temp_allocator)
		sq.close_v2(conn.db)
		conn.db = nil
		return
	}
	// Nothing reaches beyond the file, text in double quotes is a name, and a plan does not depend on the
	// values of a question: the plan that was looked at is the one that runs.
	on: c.int
	sq.db_config(conn.db, .DEFENSIVE, c.int(1), &on)
	sq.db_config(conn.db, .DQS_DML, c.int(0), &on)
	sq.db_config(conn.db, .DQS_DDL, c.int(0), &on)
	sq.db_config(conn.db, .TRUSTED_SCHEMA, c.int(0), &on)
	sq.db_config(conn.db, .ENABLE_ATTACH_CREATE, c.int(0), &on)
	sq.db_config(conn.db, .ENABLE_ATTACH_WRITE, c.int(0), &on)
	sq.db_config(conn.db, .ENABLE_QPSG, c.int(1), &on)
	sq.limit(conn.db, .ATTACHED, 0)
	sq.limit(conn.db, .LENGTH, LIMIT)
	sq.limit(conn.db, .SQL_LENGTH, 100_000)
	sq.limit(conn.db, .TRIGGER_DEPTH, 10)
	// Another program that writes the file holds it for a moment, and the writer waits for it.
	if writes {
		sq.busy_handler(conn.db, wait_for_the_file, store)
	} else {
		sq.busy_timeout(conn.db, c.int(store.app.patience / time.Millisecond))
	}
	sq.progress_handler(conn.db, 1000, out_of_time, conn)
	sq.create_collation_v2(conn.db, "th", sq.UTF8, nil, th_compare, nil)
	conn.statements = make(map[Statement_Key]^Prepared)
	if writes {
		// A 200 means saved: with `full` a commit comes back when the log is on the disk, and on macOS only
		// fullfsync makes the disk write it down. A store to try things in is thrown away anyway.
		settings := "pragma journal_mode = wal; pragma synchronous = off" if store.tries else "pragma journal_mode = wal; pragma synchronous = full; pragma fullfsync = 1; pragma checkpoint_fullfsync = 1"
		// Another program that changes the journal at the same moment is not waited for by SQLite itself.
		until := time.tick_add(time.tick_now(), store.app.patience)
		for {
			problem = script(conn, settings)
			if problem == "" || sq.errcode(conn.db) != .BUSY || time.tick_diff(until, time.tick_now()) >= 0 {
				break
			}
			time.sleep(time.Millisecond)
		}
		if problem != "" {
			return fmt.tprintf("%s cannot be opened: %s", store.path, problem)
		}
		if store.tries {
			conn.changes = make([dynamic]Change)
			sq.preupdate_hook(conn.db, note_change, conn)
		}
	}
	sq.set_authorizer(conn.db, authorize, conn)
	own :: proc(conn: ^Conn, text: string) -> ^sq.Stmt {
		st, _, result := sq.prepare(conn.db, text, {.PERSISTENT})
		fmt.assertf(result == .OK, "%s: %s", text, sq.message(conn.db))
		return st
	}
	conn.begin, conn.commit, conn.rollback = own(conn, "begin"), own(conn, "commit"), own(conn, "rollback")
	if writes {
		conn.begin_write = own(conn, "begin immediate")
		conn.savepoint, conn.release, conn.undo = own(conn, "savepoint turn"), own(conn, "release turn"), own(conn, "rollback to turn")
	}
	return ""
}

close_conn :: proc(conn: ^Conn) {
	if conn.db == nil {
		return
	}
	context.allocator = heap()
	for _, prepared in conn.statements {
		sq.finalize(prepared.st)
		forget_columns(prepared)
		delete(prepared.fits)
		delete(prepared.wants)
		delete(prepared.problem)
		free(prepared)
	}
	delete(conn.statements)
	delete(conn.changes)
	for st in ([]^sq.Stmt{conn.begin, conn.commit, conn.rollback, conn.begin_write, conn.savepoint, conn.release, conn.undo}) {
		sq.finalize(st)
	}
	sq.close_v2(conn.db)
	conn.db = nil
}

// forget_columns frees what a statement knew of its columns. It lives in the heap.
forget_columns :: proc(found: ^Prepared) {
	context.allocator = heap()
	for _, fit in found.fits {
		delete(fit.places)
		delete(fit.problem)
		free(fit)
	}
	clear(&found.fits)
	for column in found.columns {
		delete(column)
	}
	delete(found.columns)
	found.columns = nil
}

// learn_columns notes the columns that a statement gives now.
learn_columns :: proc(found: ^Prepared) {
	context.allocator = heap()
	found.columns = make([]string, sq.column_count(found.st))
	for &name, i in found.columns {
		name = strings.clone(string(sq.column_name(found.st, c.int(i))))
	}
}

// script runs statements of the framework, and says what went wrong.
script :: proc(conn: ^Conn, text: string) -> (problem: string) {
	conn.role = nil
	err: cstring
	if sq.exec(conn.db, strings.clone_to_cstring(text, context.temp_allocator), nil, nil, &err) != .OK {
		problem = strings.clone(string(err) if err != nil else sq.message(conn.db))
		sq.free(rawptr(err))
	}
	return
}

// rows runs one statement of the framework with values, and gives every row as text.
rows :: proc(conn: ^Conn, text: string, values: ..any) -> (found: [][]string, problem: string) {
	conn.role = nil
	st, _, result := sq.prepare(conn.db, text)
	if result != .OK {
		return nil, strings.clone(sq.message(conn.db))
	}
	defer sq.finalize(st)
	for value, i in values {
		if problem = bind(st, i + 1, value.data, type_info_of(value.id)); problem != "" {
			return
		}
	}
	list := make([dynamic][]string)
	for {
		result = sq.step(st)
		if result == .DONE {
			return list[:], ""
		}
		if result != .ROW {
			return nil, strings.clone(sq.message(conn.db))
		}
		row := make([]string, sq.column_count(st))
		for &value, i in row {
			value = strings.clone(sq.column_string(st, i))
		}
		append(&list, row)
	}
}

// go runs a statement that the connection keeps, such as commit.
go :: proc(conn: ^Conn, st: ^sq.Stmt) -> bool {
	conn.role = nil
	result := sq.step(st)
	sq.reset(st)
	return result == .DONE || result == .ROW
}

// prepared reads a statement for a role once on a connection. That is when the authorizer is asked, and for
// SQL of the app, when rights.odin looks at it.
// A problem that is not about the statement, such as a file that cannot be read, is not kept: it says `lost`.
prepared :: proc(conn: ^Conn, role: ^Role, number: int, statement: Statement, query: ^runik.Query) -> (found: ^Prepared, lost: string) {
	at := Statement_Key{statement.key, number}
	if known, ok := conn.statements[at]; ok {
		return known, ""
	}
	st: ^sq.Stmt
	problem: string
	if query != nil {
		st, problem = learn(conn, role, query)
	} else {
		conn.role, conn.denied = role, ""
		result: sq.Result
		st, _, result = sq.prepare(conn.db, statement.text, {.PERSISTENT})
		if result != .OK {
			problem = conn.denied if conn.denied != "" else sq.message(conn.db)
		}
	}
	conn.role = role
	// A statement that was stopped because the time of the question was over is not wrong either.
	if problem != "" && (is_lost(sq.errcode(conn.db)) || sq.errcode(conn.db) == .INTERRUPT) {
		return nil, fmt.aprintf("%s: %s", conn.store.path, sq.message(conn.db))
	}
	context.allocator = heap()
	found = new(Prepared)
	found.problem = strings.clone(problem)
	if st != nil {
		found.st = st
		learn_columns(found)
		found.wants = wants_of(st)
		found.fits = make(map[typeid]^runik.Fit)
		found.again = sq.stmt_status(st, .REPREPARE, 0)
	}
	conn.statements[at] = found
	return found, ""
}

// is_lost says whether a result of SQLite is about the file and not about the statement: nobody is at fault.
is_lost :: proc(result: sq.Result) -> bool {
	#partial switch sq.Result(i32(result) & 0xff) {
	case .BUSY, .LOCKED, .IOERR, .FULL, .CANTOPEN, .NOMEM, .CORRUPT, .NOTADB, .READONLY:
		return true
	}
	return false
}

// reader gives this thread a connection that reads. A turn has it to itself until it is over.
reader :: proc(store: ^Store) -> (conn: ^Conn, problem: string) {
	if my.serial != store.serial {
		delete(my.readers)
		my = {
			serial  = store.serial,
			readers = make([dynamic]^Conn, heap()),
		}
	}
	if len(my.readers) > 0 {
		return pop(&my.readers), ""
	}
	conn = new(Conn, heap())
	if problem = open_conn(conn, store, false); problem != "" {
		free(conn, heap())
		return nil, problem
	}
	sync.guard(&store.lock)
	append(&store.readers, conn)
	return conn, ""
}

// give_back ends the moment of a connection that read, and lets the next turn of this thread have it.
give_back :: proc(conn: ^Conn) {
	go(conn, conn.commit)
	append(&my.readers, conn)
}

// ---- turns

begin :: proc(t: ^runik.Turn) -> runik.Step {
	store := (^Store)(t.app.held)
	h := (^Held)(t.held)
	if h == nil {
		h = new(Held, runik.memory_of(t))
		h^ = {
			turn   = t,
			store  = store,
			writes = t.route.writes,
		}
		t.held = h
	}
	if h.given {
		return .Done // a handler in this program begins again when the connection is there
	}
	switch {
	case h.writes:
		return wait_in(store, &store.waiting, &store.arrived, t, store.many_changes)
	case h.slow:
		return wait_in(store, &store.slow, &store.slow_came, t, store.many_slow)
	}
	problem: string
	if h.conn, problem = reader(store); problem != "" {
		runik.say_lost(problem)
		return .Lost
	}
	if !go(h.conn, h.conn.begin) {
		runik.say_lost(fmt.tprintf("%s: %s", store.path, sq.message(h.conn.db)))
		append(&my.readers, h.conn)
		h.conn = nil
		return .Lost
	}
	return .Done
}

// wait_in puts a turn at the end of a queue, unless that is full.
wait_in :: proc(store: ^Store, queue: ^[dynamic]Waiting, came: ^sync.Cond, t: ^runik.Turn, full: string) -> runik.Step {
	sync.lock(&store.lock)
	if len(queue) >= MOST_WAITING {
		sync.unlock(&store.lock)
		runik.say_lost(full)
		return .Lost
	}
	append(queue, Waiting{t, time.tick_now()})
	sync.cond_signal(came)
	if len(queue) == 1 {
		sync.cond_signal(&store.watched)
	}
	sync.unlock(&store.lock)
	return .Waits
}

// watch_queues is a thread that answers every turn with 503 that waited longer than the app is patient, for
// the writer or for a thread for slow questions, whatever those do meanwhile. It sleeps until the first of
// them is due. A turn is handed to the loop of its thread only when no lock is held: that loop may be full,
// and its thread may wait for the lock just then.
watch_queues :: proc(store: ^Store) {
	patience := store.app.patience
	late_changes := make([dynamic]^runik.Turn)
	late_slow := make([dynamic]^runik.Turn)
	defer delete(late_changes)
	defer delete(late_slow)
	for {
		sync.lock(&store.lock)
		if store.is_over {
			sync.unlock(&store.lock)
			return
		}
		take_late :: proc(queue: ^[dynamic]Waiting, patience: time.Duration, late: ^[dynamic]^runik.Turn) {
			n := 0
			for n < len(queue) && time.tick_since(queue[n].since) >= patience {
				append(late, queue[n].turn)
				n += 1
			}
			remove_range(queue, 0, n)
		}
		take_late(&store.waiting, patience, &late_changes)
		take_late(&store.slow, patience, &late_slow)
		if len(late_changes) == 0 && len(late_slow) == 0 {
			first: time.Tick
			for queue in ([][dynamic]Waiting{store.waiting, store.slow}) {
				if len(queue) > 0 && (first == {} || time.tick_diff(queue[0].since, first) > 0) {
					first = queue[0].since
				}
			}
			if first == {} {
				sync.cond_wait(&store.watched, &store.lock)
			} else {
				sync.cond_wait_with_timeout(&store.watched, &store.lock, patience - time.tick_since(first))
			}
		}
		sync.unlock(&store.lock)
		for list in ([]^[dynamic]^runik.Turn{&late_changes, &late_slow}) {
			if len(list) == 0 {
				continue
			}
			runik.say_lost(store.late_change if list == &late_changes else store.late_slow)
			for t in list {
				runik.went_on_there(t, .Lost)
			}
			clear(list)
		}
	}
}

// next_of takes the turn at the front of a queue, or nothing when it is empty.
next_of :: proc(store: ^Store, queue: ^[dynamic]Waiting) -> (w: Waiting, ok: bool) {
	sync.guard(&store.lock)
	if len(queue) == 0 {
		return
	}
	return pop_front(queue), true
}

ask :: proc(t: ^runik.Turn, q: ^runik.Ask) -> runik.Step {
	h := (^Held)(t.held)
	store := h.store
	if q.verb == .Query {
		switch {
		case q.query.refused != "":
			q.problem = q.query.refused
			return .Refused
		case !is_read(store, q.query):
			q.problem = "it was not read when the app opened"
			return .Refused
		}
	}
	if h.slow {
		sync.guard(&store.lock)
		h.worker.asked = q
		sync.cond_signal(&h.worker.woken)
		return .Waits
	}
	conn := h.conn
	switch {
	case h.writes && time.tick_diff(h.until, time.tick_now()) >= 0:
		too_long(store, q)
		return .Refused
	case h.writes:
		conn.until = h.until
	case:
		conn.most = BUDGET
	}
	step := ask_conn(conn, runik.runs_now(t), q)
	if conn.stopped && !h.writes {
		// Too long for the thread that serves. The turn lets go of what it has and starts again elsewhere.
		conn.stopped = false
		give_back(conn)
		h.conn, h.slow = nil, true
		return .Again
	}
	if conn.stopped {
		conn.stopped = false
		too_long(store, q)
		step = .Refused
	}
	if store.tries && h.writes {
		if step == .Done && len(conn.changes) > 0 {
			// Inside one statement the rows come in the order of their ids, as they do from Postgres.
			slice.sort_by(conn.changes[:], proc(a, b: Change) -> bool {
				return a.table < b.table || (a.table == b.table && a.id < b.id)
			})
			if h.changes.allocator.procedure == nil {
				h.changes.allocator = runik.memory_of(t)
			}
			append(&h.changes, ..conn.changes[:])
		}
		clear(&conn.changes)
	}
	return step
}

finish :: proc(t: ^runik.Turn, keep: bool) -> runik.Step {
	wanted, keep := keep, keep
	h := (^Held)(t.held)
	store := h.store
	conn := h.conn
	h.conn, h.given = nil, false
	switch {
	case h.slow:
		if h.worker != nil {
			sync.guard(&store.lock)
			h.worker.ends = true
			sync.cond_signal(&h.worker.woken)
			h.worker = nil
		}
		h.slow = false
		return .Done
	case conn == nil:
		// It had no connection: it gave up before it had one.
		return .Done
	case !h.writes:
		give_back(conn)
		return .Done
	}
	// The writer waits for this turn, and goes on when it hears what became of it.
	defer sync.sema_post(&store.ended)
	if keep && time.tick_diff(h.until, time.tick_now()) >= 0 {
		// Its handler had the writer for longer than a change may: every other change waited for it.
		runik.say_too_slow(t, fmt.tprintf("%s held the file for longer than %v, so its change is not saved", t.route.pattern, write_limit(store)))
		keep = false
	}
	broken, most: c.int
	if keep && sq.db_status(conn.db, DEFERRED_FKS, &broken, &most, 0) == .OK && broken > 0 {
		// A foreign key that the file checks only at the end of the transaction: without this, the commit of
		// the whole group would fail.
		runik.say_lost(fmt.tprintf("%s left a row that a foreign key of %s does not allow, so its change is not saved", t.route.pattern, store.path))
		keep = false
	}
	if keep && go(conn, conn.release) {
		store.last = .Saves
		return .Waits
	}
	go(conn, conn.undo)
	go(conn, conn.release)
	store.last = .Undone
	return runik.not_saved(t) if wanted else .Done
}

// write_what_waits is the thread that writes. It takes the turns that wait one after the other, as long as a
// group may take, and saves them together. While it saves, more turns arrive, and those are saved together the
// next time. A turn that comes alone does not wait for others. Nothing of a turn is looked at after it heard
// how it went: it may be gone then.
write_what_waits :: proc(store: ^Store) {
	conn := &store.writer
	patience := store.app.patience
	saving := make([dynamic]^runik.Turn) // those whose answer waits for the save
	defer delete(saving)
	for {
		clear(&saving)
		sync.lock(&store.lock)
		for len(store.waiting) == 0 && !store.is_over {
			sync.cond_wait(&store.arrived, &store.lock)
		}
		if len(store.waiting) == 0 {
			sync.unlock(&store.lock)
			return
		}
		first := store.waiting[0].since
		sync.unlock(&store.lock)

		sync.lock(&store.writing)
		// `immediate` takes the place of the writer at once. Another program on the same file makes this wait,
		// as long as the first turn may still wait.
		store.busy_until = time.tick_add(first, patience)
		is_open := go(conn, conn.begin_write)
		store.busy_until = {}
		if !is_open {
			problem := fmt.tprintf("%s: %s", store.path, sq.message(conn.db))
			sync.unlock(&store.writing)
			// The first one waited as long as it may. The others try again.
			sync.lock(&store.lock)
			w: Waiting
			if len(store.waiting) > 0 && store.waiting[0].since == first {
				w = pop_front(&store.waiting)
			}
			sync.unlock(&store.lock)
			if w.turn != nil {
				runik.say_lost(problem)
				runik.went_on_there(w.turn, .Lost)
			}
			free_all(context.temp_allocator)
			continue
		}
		begun := time.tick_now()
		for done := 0; done < TOGETHER_MOST && (done == 0 || time.tick_since(begun) <= TOGETHER_FOR); done += 1 {
			w, ok := next_of(store, &store.waiting)
			if !ok {
				break
			}
			t := w.turn
			if !is_open || !go(conn, conn.savepoint) {
				runik.say_lost(fmt.tprintf("%s: %s", store.path, sq.message(conn.db)))
				runik.went_on_there(t, .Lost)
				continue
			}
			h := (^Held)(t.held)
			h.conn, h.given = conn, true
			h.until = time.tick_add(time.tick_now(), write_limit(store))
			store.last = .Open
			runik.went_on_there(t, .Done)
			sync.sema_wait(&store.ended)
			if store.last == .Saves {
				append(&saving, t)
			}
			if sq.get_autocommit(conn.db) != 0 {
				// SQLite ends the whole transaction when it stops a change that took too long, or cannot write.
				// What the turns before changed is gone with it, so they start again from nothing.
				for lost in saving {
					runik.went_on_there(lost, .Again)
				}
				clear(&saving)
				is_open = go(conn, conn.begin_write)
			}
		}
		is_saved := is_open && go(conn, conn.commit)
		if is_open && !is_saved {
			runik.say_lost(fmt.tprintf("%s: the change is not saved: %s", store.path, sq.message(conn.db)))
			go(conn, conn.rollback)
		}
		sync.unlock(&store.writing)
		for t in saving {
			runik.went_on_there(t, .Done if is_saved else .Lost)
		}
		free_all(context.temp_allocator)
	}
}

// read_what_is_slow is one of the threads for turns that read and took too long where they came in. Such a
// turn starts again from its first line, and every question of it runs here, with a moment of its own.
read_what_is_slow :: proc(slow: ^Slow) {
	store := slow.store
	conn := &slow.conn
	for {
		t: ^runik.Turn
		{
			sync.guard(&store.lock)
			for len(store.slow) == 0 && !store.is_over {
				sync.cond_wait(&store.slow_came, &store.lock)
			}
			if len(store.slow) == 0 {
				return
			}
			t = pop_front(&store.slow).turn
		}
		h := (^Held)(t.held)
		if conn.db == nil {
			if problem := open_conn(conn, store, false); problem != "" {
				runik.say_lost(problem)
				runik.went_on_there(t, .Lost)
				continue
			}
		}
		if !go(conn, conn.begin) {
			runik.say_lost(fmt.tprintf("%s: %s", store.path, sq.message(conn.db)))
			runik.went_on_there(t, .Lost)
			continue
		}
		slow.ends, slow.asked = false, nil
		h.conn, h.worker, h.given = conn, slow, true
		runik.went_on_there(t, .Done)
		for {
			q: ^runik.Ask
			{
				sync.guard(&store.lock)
				for slow.asked == nil && !slow.ends {
					sync.cond_wait(&slow.woken, &store.lock)
				}
				if slow.ends {
					break
				}
				q, slow.asked = slow.asked, nil
			}
			// The answer goes into the memory of the turn, which waits for it meanwhile.
			context.allocator = runik.memory_of(t)
			conn.until = time.tick_add(time.tick_now(), store.app.patience)
			step := ask_conn(conn, runik.runs_now(t), q)
			if conn.stopped {
				conn.stopped = false
				q.problem = fmt.aprintf("it took longer than %v, and the database stopped it", store.app.patience)
				q.is_too_large = true
				step = .Refused
			}
			context.allocator = heap()
			runik.went_on_there(t, step)
			free_all(context.temp_allocator)
		}
		go(conn, conn.commit)
	}
}

// ask_conn runs one question on a connection, with the rights of an operation or a step. The framework itself asks with
// nil, and may do everything. The answer goes to context.allocator.
ask_conn :: proc(conn: ^Conn, route: ^runik.Route, q: ^runik.Ask) -> runik.Step {
	defer conn.most, conn.steps, conn.until = 0, 0, {}
	store := conn.store
	role := &store.roles[route.number] if route != nil else nil
	statement: Statement
	values: []any
	query: ^runik.Query
	if q.verb == .Query {
		statement, values, query = {q.query.key, q.query.text}, q.values, q.query
		// Nothing goes into the file that could not be read back, as for a row that a word writes.
		for value, i in values {
			if runik.plain_type(type_info_of(value.id)).id == runik.Bytes {
				continue // any bytes can be read back
			}
			if _, ok := runik.to_json(value); !ok {
				q.problem = fmt.aprintf("$%d holds %s", i + 1, UNWRITABLE)
				return .Refused
			}
		}
	} else {
		w := &store.words[q.table.number]
		fields := runik.fields_of(q.table)
		#partial switch q.verb {
		case .Read, .Drop:
			statement = w.read if q.verb == .Read else w.drop
			values = make([]any, 1)
			values[0] = any{&q.id, typeid_of(runik.Id)}
		case .Find:
			kind := 0 if !q.newest else 1 if q.id == 0 else 2
			statement = w.find[(q.field + 1) * 3 + kind]
			limit := new(i64)
			limit^ = i64(clamp(q.limit, 0, 1 << 40)) // a page of fewer than no rows has none
			values = make([]any, 2 if q.field == runik.EVERY_ROW else 3)
			values[0], values[1] = any{limit, typeid_of(i64)}, any{&q.id, typeid_of(runik.Id)}
			if q.field != runik.EVERY_ROW {
				values[2] = any{q.value, fields.types[q.field].id}
			}
		case .Create:
			statement = w.create // see create_rows
		case .Update:
			statement = w.update
			list := make([dynamic]any, 0, fields.field_count)
			append(&list, any{rawptr(uintptr(q.value) + q.table.id_at), typeid_of(runik.Id)})
			for i in 0 ..< fields.field_count {
				if fields.names[i] != "id" {
					append(&list, any{rawptr(uintptr(q.value) + fields.offsets[i]), fields.types[i].id})
				}
			}
			values = list[:]
		}
	}

	found, lost := prepared(conn, role, route.number + 1 if route != nil else 0, statement, query)
	if found == nil {
		q.problem = lost
		return .Lost
	}
	if found.problem != "" {
		q.problem = found.problem
		return .Refused
	}
	conn.role = role // a statement that SQLite reads again is asked about again
	if q.verb == .Create {
		return create_rows(conn, found, q)
	}
	st := found.st
	if len(found.wants) != len(values) {
		q.problem = fmt.aprintf("it has %d parameters, and the handler gives it %d values", len(found.wants), len(values))
		return .Refused
	}
	defer sq.reset(st)
	defer sq.clear_bindings(st)
	for value, i in values {
		if problem := bind(st, i + 1, value.data, type_info_of(value.id), found.wants[i]); problem != "" {
			q.problem = fmt.aprintf("$%d: %s", i + 1, problem)
			return .Refused
		}
	}

	// Whether the columns fit the row type is looked at after the first step: when somebody changed the tables,
	// SQLite reads the statement again there, and its columns may be others.
	fit: ^runik.Fit
	wants_rows := q.verb == .Read || q.verb == .Find || (q.verb == .Query && !q.counts)
	if wants_rows {
		known: bool
		if fit, known = found.fits[q.row.id]; !known {
			caller := context.allocator
			context.allocator = heap()
			fit = runik.fit_columns(found.columns, q.row)
			found.fits[q.row.id] = fit
			context.allocator = caller
		}
	}
	clock_asked = false
	size := mem.align_forward_int(max(q.row.size, 1), 8) if wants_rows else 0
	got := make([dynamic]rawptr) if wants_rows else nil
	bytes, count := 0, i64(0)
	for {
		result := sq.step(st)
		if count == 0 && wants_rows && sq.stmt_status(st, .REPREPARE, 0) != found.again {
			// SQLite read it again, because somebody changed the tables: its columns may be others now.
			found.again = sq.stmt_status(st, .REPREPARE, 0)
			forget_columns(found)
			learn_columns(found)
			caller := context.allocator
			context.allocator = heap()
			fit = runik.fit_columns(found.columns, q.row)
			found.fits[q.row.id] = fit
			context.allocator = caller
		}
		if wants_rows && count == 0 && fit.problem != "" && (result == .ROW || result == .DONE) {
			q.problem = fit.problem
			return .Refused
		}
		if result == .DONE {
			break
		}
		if result != .ROW {
			return refused(conn, q, result, q.value)
		}
		count += 1
		if !wants_rows {
			continue
		}
		row, _ := mem.alloc(size, 8)
		bytes += size // a row takes room also when its values are null
		for place, i in fit.places {
			took, problem := read_column(st, i, place.type, rawptr(uintptr(row) + place.at))
			bytes += took
			if problem != "" {
				q.problem = fmt.aprintf("%s %s", found.columns[i], problem)
				return .Refused
			}
		}
		if bytes > LIMIT {
			q.problem, q.is_too_large = fmt.aprintf("the answer has more than %d bytes", LIMIT), true
			return .Refused
		}
		append(&got, row)
	}
	if clock_asked && query != nil {
		q.problem = "it asks the clock, so it gives something else each time. Give the query a value of the handler, such as caps.now"
		return .Refused
	}
	#partial switch q.verb {
	case .Update:
		if sq.changes64(conn.db) != 1 {
			q.problem = fmt.aprintf("it updated row %d, which is not there", (^i64)(uintptr(q.value) + q.table.id_at)^)
			return .Refused
		}
	case .Drop:
	case:
		if q.counts {
			// SQL that only reads changes nothing, and counts its rows, as on Postgres.
			q.changed = count if sq.stmt_readonly(st) != 0 else sq.changes64(conn.db)
		} else {
			q.rows = got[:]
		}
	}
	return .Done
}

// create_rows makes the rows of a question one after the other, with one statement, and puts their ids into them. When one of
// them is refused, those before it go with the turn.
create_rows :: proc(conn: ^Conn, found: ^Prepared, q: ^runik.Ask) -> runik.Step {
	st, fields := found.st, runik.fields_of(q.table)
	defer sq.reset(st)
	defer sq.clear_bindings(st)
	for i in 0 ..< q.limit {
		row := runik.row_at(q.value, i, q.table)
		sq.reset(st)
		n := 0
		for field in 0 ..< fields.field_count {
			if fields.names[field] == "id" {
				continue
			}
			n += 1
			if problem := bind(st, n, rawptr(row + fields.offsets[field]), fields.types[field], found.wants[n - 1]); problem != "" {
				q.problem = fmt.aprintf("$%d: %s", n, problem)
				return .Refused
			}
		}
		if result := sq.step(st); result != .DONE {
			return refused(conn, q, result, rawptr(row))
		}
		(^i64)(row + q.table.id_at)^ = sq.last_insert_rowid(conn.db)
	}
	return .Done
}

// refused says what an error of SQLite means for the turn. `row` is the one that a word was to write.
refused :: proc(conn: ^Conn, q: ^runik.Ask, result: sq.Result, row: rawptr) -> runik.Step {
	message := strings.clone(sq.message(conn.db))
	q.problem = message
	#partial switch result {
	case .CONSTRAINT_UNIQUE, .CONSTRAINT_PRIMARYKEY:
		// The message is: UNIQUE constraint failed: tags.name
		if at := strings.index(message, ": "); at >= 0 {
			if index, known := conn.store.taken[message[at + 2:]]; known {
				q.taken = index
			}
		}
		if q.taken == nil {
			q.taken = taken_by_contract(conn, q, row)
		}
		return .Taken
	case .INTERRUPT:
		if conn.stopped {
			return .Refused // the caller says how long it took
		}
	case .AUTH:
		if conn.denied != "" {
			q.problem = strings.clone(conn.denied)
		}
		return .Refused
	}
	if is_lost(result) {
		q.problem = fmt.aprintf("%s: %s", conn.store.path, message)
		return .Lost
	}
	return .Refused
}

// taken_by_contract finds an index of the contract that refuses the row of a word as well. SQLite names one
// index that refused it, the one made last, and that may be one that the contract does not know.
taken_by_contract :: proc(conn: ^Conn, q: ^runik.Ask, row: rawptr) -> ^runik.Index {
	if q.verb != .Create && q.verb != .Update {
		return nil
	}
	fields := runik.fields_of(q.table)
	for &index in q.table.indexes {
		if !index.unique {
			continue
		}
		b := strings.builder_make()
		values := make([dynamic]any)
		fmt.sbprintf(&b, `select 1 from "%s" where `, q.table.name)
		for field, i in index.fields {
			fmt.sbprintf(&b, `%s"%s" = ?%d`, " and " if i > 0 else "", runik.json_name(fields, field), i + 1)
			append(&values, any{rawptr(uintptr(row) + fields.offsets[field]), fields.types[field].id})
		}
		if q.verb == .Update {
			fmt.sbprintf(&b, ` and "id" <> ?%d`, len(values) + 1)
			append(&values, any{rawptr(uintptr(row) + q.table.id_at), typeid_of(runik.Id)})
		}
		if found, problem := rows(conn, strings.to_string(b), ..values[:]); problem == "" && len(found) > 0 {
			return &index
		}
	}
	return nil
}

// note_change is what SQLite calls before it changes a row, in a store to try things in.
note_change :: proc "c" (user: rawptr, db: ^sq.DB, op: sq.Action, db_name, table: cstring, old_rowid, new_rowid: i64) {
	conn := (^Conn)(user)
	context = runtime.default_context()
	if number, is_ours := conn.store.numbers[string(table)]; is_ours {
		append(&conn.changes, Change{number, old_rowid if op == .DELETE else new_rowid})
	}
}
