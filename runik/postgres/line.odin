package postgres

// Turns on the thread of an event loop. A question to Postgres does not wait: it goes out, and the turn
// goes on when the answer comes in. Several turns share a connection, and what they ask in the same round
// goes in one packet.
//
// The event loop never waits for Postgres. A connection is made, told its settings and given every
// statement of the app on a thread of its own, and only then handed to the loop. A connection that breaks
// answers every turn that waits for it with Lost, which the client hears as 503, and is made again the next
// time somebody needs it. While none can be made, a question is Lost at once.
//
// The loop cannot tick while it is inside one of its own callbacks (nbio stops the program if it is asked
// to). Everything here runs inside such a callback, so nothing here may wait for the loop: `talk` waits on
// the socket itself, and blocks the whole thread, which only a store to try things in may do.

import runik ".."
import "base:runtime"
import "core:c"
import "core:container/queue"
import "core:fmt"
import "core:hash"
import "core:mem"
import "core:nbio"
import "core:net"
import "core:strings"
import "core:sync"
import "core:sys/posix"
import "core:thread"
import "core:time"

// Shape is a prepared statement: what goes in and what comes out. Every connection has every one of them,
// under the same name, from the moment it is handed to the loop.
Shape :: struct {
	name:   cstring,
	text:   string,
	params: []u32,
	names:  []string,
	types:  []u32,
	chunk:  int, // so many of its rows come in one piece at most
}

Fault :: struct {
	state:   string, // the five characters that Postgres calls SQLSTATE
	message: string, // empty when nothing went wrong
	name:    string, // of what it is about, such as an index
}

// Expected is what a line brings next.
Expected :: struct {
	held: ^Held,
	what: enum u8 {
		Order, // begin and the like have come through
		Answer,
		End, // of what was asked together
	},
}

// Line is a connection that only one thread uses.
Line :: struct {
	state:      enum u8 {
		Down,
		Opening, // a thread of its own makes the connection
		Ready,
	},
	connection: int, // counts the connections it has had, so that what is late for an old one is known
	conn:       rawptr,
	socket:     net.TCP_Socket,
	expects:    queue.Queue(Expected),
	asked:      int, // how many have not had their end
	reader:     ^nbio.Operation, // waits until something comes in, as long as the line is ready
	writer:     ^nbio.Operation, // waits until the rest can be written
	flushes:    bool,
	is_held:    bool,
	is_single:  bool, // held for one question
	heard_at:   time.Tick, // when the last question that was alone had its answer
	silent_since: time.Tick, // when something came the last time, or when it was asked and had nothing to do before
	trip:       time.Duration, // to the server and back, with nothing to do there
	done:       queue.Queue(^Held), // turns that have all their answers, to go on with
	problem:    string, // why it is down
	late:       map[u64]bool, // the statements of Store.late that this connection has prepared
}

Mode :: enum u8 {
	Alone, // one statement, without a transaction of its own
	Snapshot, // a transaction that only reads
	Write,
}

// Held is what the adapter keeps for a turn.
Held :: struct {
	turn:       ^runik.Turn,
	store:      ^Store,
	mode:       Mode,
	role:       string, // whose rights its transaction has now
	line:       ^Line, // held from the first question of a transaction to its end
	connection: int, // of the line, when the transaction began on it
	asked:      int, // questions of this try
	asking:     ^runik.Ask, // the question that is out, or that waits for a line
	parked:     Statement, // of a question that waits for a line
	waits_since: time.Tick, // for a line, or in the lane. Zero when it does not wait
	values:     []any,
	// The answer of the question that is out, as it comes in.
	shape:      ^Shape,
	fit:        ^runik.Fit, // where its columns go
	rows:       [dynamic]rawptr,
	size:       int, // of the values of all its rows, in bytes
	count:      i64, // rows that the statement changed
	problem:    string, // why the rows are refused
	results:    [dynamic]rawptr, // every result that an answer of this turn still points into
	fault:      Fault,
	tries:      int, // how often it lost against somebody else
	sent:       time.Tick,
	key:        u64,
	again:      bool, // as soon as its transaction is over, the turn starts from nothing
	ending:     enum u8 {
		No,
		Commit,
		Rollback,
	},
	before:     string, // where the next ids were when the turn began, in a store to try things in
}

// Pace is the shortest time a statement took lately. The shortest, because a busy server makes all of them slow.
Pace :: struct {
	now, before: time.Duration,
	count:       int,
}

// What a thread has of its own.
Mine :: struct {
	store:        ^Store,
	lines:        []^Line,
	waiting:      queue.Queue(^Held), // they need a line, and there is none
	// Those that lost against somebody else go one after the other, or they would only get in each other's way.
	lane:         queue.Queue(^Held),
	lane_is_busy: bool,
	expiry:       ^nbio.Operation, // the one timer for all who wait, set for the one who waits longest
	silence:      ^nbio.Operation, // and the one for all lines that have to answer
	paces:        map[u64]Pace,
	fits:         map[Fit_Key]^runik.Fit,
	// After a connection that could not be made, none is tried before this.
	retry_at:     time.Tick,
	pause:        time.Duration,
}
@(thread_local)
my: Mine

Fit_Key :: struct {
	statement: u64,
	row:       typeid,
}

READS :: "begin isolation level repeatable read read only"
WRITES :: "begin isolation level serializable"

// Every turn that writes takes part in this before it touches anything. One that has lost too often takes all
// of it: it waits until the others are done, and they wait for it. `lock table` does not take a snapshot, so
// what comes after it sees everything that was saved before.
TAKE_PART :: "lock table runik_turns in row share mode"
TAKE_ALL :: "lock table runik_turns in exclusive mode"

MOST_LINES :: 8 // of a thread, see share_lines
SHARED :: 2 // so many of them are for short questions, which follow each other closely. One is always for the rest
LOCK_AFTER :: 8
// The server ends every statement when the patience of the app is over, and says so. So it has said something this much
// later, unless it stands still: its disk hangs, or somebody has stopped it. The system still takes what is sent to it
// then, so the connection looks as if it worked.
SILENCE :: time.Second
LONG :: 500 * time.Microsecond
// Rows that come in one piece when a question may bring many. A libpq older than 17 has no pieces of many
// rows, and then they come one at a time.
CHUNK :: 256

// No question brings back more than this. The values of its rows are counted while they come in, and when
// there are more, the rest is thrown away as it arrives.
LIMIT :: 16 * 1024 * 1024

// So many turns wait at most on a thread, for a line and in the lane each. A client over HTTP/1.1 has one request
// at a time, so thousands of them on one thread are no fault. A turn that waits holds the memory of its request.
MOST_WAITING :: 8192

// A statement has at most so many parameters.
MOST_VALUES :: 64

heap :: proc() -> runtime.Allocator {
	return runtime.heap_allocator()
}

takes_long :: proc(key: u64) -> bool {
	pace, known := my.paces[key]
	return !known || min(pace.now, pace.before) > LONG
}

note_pace :: proc(key: u64, took: time.Duration) {
	pace, known := &my.paces[key]
	if !known {
		my.paces[key] = {took, max(time.Duration), 1}
		return
	}
	pace.now = min(pace.now, took)
	pace.count += 1
	if pace.count == 64 {
		pace^ = {max(time.Duration), pace.now, 0}
	}
}

// lines_of gives the lines of this thread. They connect when they are needed, see open_one.
lines_of :: proc(store: ^Store) -> []^Line {
	if my.store != store {
		context.allocator = heap()
		for _, fit in my.fits {
			delete(fit.places)
			delete(fit.problem)
			free(fit)
		}
		delete(my.fits)
		delete(my.paces)
		my = {
			store = store,
			lines = make([]^Line, store.lines_each),
			paces = make(map[u64]Pace),
			fits  = make(map[Fit_Key]^runik.Fit),
		}
		queue.init(&my.waiting)
		queue.init(&my.lane)
		sync.guard(&store.lock)
		for &line in my.lines {
			line = new(Line)
			queue.init(&line.expects)
			queue.init(&line.done)
			append(&store.lines, line)
		}
	}
	return my.lines
}

// open_one connects one of these lines that is down, unless one is on its way already, and says whether any of
// them works or may soon. When none does, a turn that waited for one would wait for nothing. A line is not made
// before somebody needs it.
open_one :: proc(lines: []^Line) -> (there: bool) {
	next: ^Line
	for line in lines {
		switch line.state {
		case .Opening:
			return true
		case .Ready:
			there = true
		case .Down:
			next = next if next != nil else line
		}
	}
	if next != nil && time.tick_diff(my.retry_at, time.tick_now()) >= 0 {
		open_line(next)
		return true
	}
	return
}

free_line :: proc(lines: []^Line) -> ^Line {
	for line in lines {
		if line.state == .Ready && !line.is_held {
			return line
		}
	}
	return nil
}

// short_and_other divides the lines of a thread.
short_and_other :: proc(lines: []^Line) -> (short, other: []^Line) {
	n := min(SHARED, len(lines) - 1)
	return lines[:n], lines[n:]
}

// Opening is a connection that a thread of its own makes for a line.
Opening :: struct {
	store:      ^Store,
	line:       ^Line,
	loop:       ^nbio.Event_Loop,
	connection: int,
	conn:       rawptr,
	trip:       time.Duration,
	problem:    string,
}

open_line :: proc(line: ^Line) {
	// The thread outlives the turn that asked first, so neither it nor its data are in the memory of the turn.
	context.allocator = heap()
	line.state = .Opening
	line.connection += 1
	o := new(Opening, heap())
	o^ = {
		store      = my.store,
		line       = line,
		loop       = nbio.current_thread_event_loop(),
		connection = line.connection,
	}
	thread.run_with_poly_data(o, connect)
}

// connect runs on a thread of its own: it logs in, tells the connection its settings and prepares every
// statement, and then gives the connection to the loop of the line.
connect :: proc(o: ^Opening) {
	context.allocator = heap()
	store := o.store
	db := Database {
		url = store.url,
	}
	if o.problem = dial(&db, "runik"); o.problem == "" {
		// The shortest of three statements that ask nothing is the way there and back. A statement that is short
		// for the server stays short, however far away it is.
		o.trip = max(time.Duration)
		most := store.app.patience + SILENCE
		for i := 0; i < 3 && o.problem == ""; i += 1 {
			start := time.tick_now()
			pq.sendQuery(db.conn, "")
			o.problem = hear_out(db.conn, most)
			o.trip = min(o.trip, time.tick_since(start))
		}
		if o.problem == "" && store.session != "" {
			pq.sendQuery(db.conn, strings.clone_to_cstring(store.session, context.temp_allocator))
			o.problem = hear_out(db.conn, most)
		}
		for shape in store.shape_list {
			if o.problem != "" {
				break
			}
			pq.sendPrepare(db.conn, shape.name, strings.clone_to_cstring(shape.text, context.temp_allocator), c.int(len(shape.params)), raw_data(shape.params))
			o.problem = hear_out(db.conn, most)
		}
		if o.problem == "" {
			pq.sendQuery(db.conn, strings.clone_to_cstring(store.limits, context.temp_allocator))
			o.problem = hear_out(db.conn, most)
		}
		if o.problem == "" {
			pq.enterPipelineMode(db.conn)
			pq.setnonblocking(db.conn, 1)
			o.conn = db.conn
		} else {
			pq.finish(db.conn)
		}
	}
	free_all(context.temp_allocator)
	runik.call_there(o.loop, o, opened)
}

// hear_out waits for the answer to what was sent on a new connection, but for no longer than `most`, and says what is wrong.
@(private = "file")
hear_out :: proc(conn: rawptr, most: time.Duration) -> (problem: string) {
	since := time.tick_now()
	for {
		for pq.isBusy(conn) != 0 {
			left := most - time.tick_since(since)
			if left <= 0 {
				return fmt.aprintf(SAID_NOTHING, most)
			}
			something_came(net.TCP_Socket(pq.socket(conn)), left)
			if pq.consumeInput(conn) == 0 {
				return strings.trim_space(strings.clone_from_cstring(pq.errorMessage(conn)))
			}
		}
		result := pq.getResult(conn)
		if result == nil {
			return
		}
		if pq.resultStatus(result) == FATAL_ERROR && problem == "" {
			problem = result_fault(conn, result).message
		}
		pq.clear(result)
	}
}

@(private = "file")
SAID_NOTHING :: "the database has said nothing for %v"

@(private = "file")
something_came :: proc(socket: net.TCP_Socket, most: time.Duration) -> bool {
	waits := posix.pollfd {
		fd     = posix.FD(socket),
		events = {.IN},
	}
	return posix.poll(&waits, 1, c.int((most + time.Millisecond - 1) / time.Millisecond)) > 0
}

// leave waits for the connections that are still made for this thread. A quick question goes to a line that is there and
// has another one made for the next ones, so its turn can be over long before that one is.
leave :: proc(app: ^runik.App) {
	if my.store != (^Store)(app.held) || my.store == nil {
		return
	}
	for line in my.lines {
		for line.state == .Opening {
			nbio.tick(10 * time.Millisecond)
		}
	}
}

opened :: proc(_: ^nbio.Operation, o: ^Opening) {
	line := o.line
	defer free(o, heap())
	if line.connection != o.connection || my.store != o.store {
		if o.conn != nil {
			pq.finish(o.conn)
		}
		return
	}
	if o.problem != "" {
		down(line, o.problem)
		return
	}
	line.conn, line.trip = o.conn, o.trip
	line.socket = net.TCP_Socket(pq.socket(o.conn))
	nbio.associate_socket(line.socket) // libpq made it, and its number may have been somebody else's before
	line.state = .Ready
	my.pause = 0
	listen(line)
	// Who waited for this connection waited for the server to let it in, not behind other turns. So the
	// patience counts from now.
	now := time.tick_now()
	for i in 0 ..< queue.len(my.waiting) {
		queue.get_ptr(&my.waiting, i)^.waits_since = now
	}
	wake()
	watch_waiting(o.store)
}

// down is where a connection breaks or cannot be made. Every turn that waits for it hears that it is lost.
down :: proc(line: ^Line, problem: string) {
	was := line.state
	line.state = .Down
	line.connection += 1
	delete(line.problem, heap())
	line.problem = strings.clone(problem, heap())
	if line.reader != nil {
		nbio.remove(line.reader)
		line.reader = nil
	}
	if line.writer != nil {
		nbio.remove(line.writer)
		line.writer = nil
	}
	if line.conn != nil {
		nbio.disassociate_socket(line.socket)
		pq.finish(line.conn)
		line.conn, line.socket = nil, 0
	}
	line.is_held, line.is_single, line.asked = false, false, 0
	clear(&line.late)
	if was == .Opening {
		// A connection that worked is made again at once. When one cannot be made, no other is tried either
		// before a pause, which gets longer every time.
		my.pause = clamp(my.pause * 2, 50 * time.Millisecond, 2 * time.Second)
		my.retry_at = time.tick_add(time.tick_now(), my.pause)
	}

	for queue.len(line.expects) > 0 {
		next := queue.pop_front(&line.expects)
		h := next.held
		if next.what != .End {
			continue
		}
		if h.line == line {
			h.line = nil
		}
		h.fault = {
			state   = "08006",
			message = line.problem,
		}
		queue.push_back(&line.done, h)
	}
	go_on_with_done(line)
	wake(all = true)
}

result_fault :: proc(conn: rawptr, result: rawptr) -> Fault {
	// The message of the result alone, without "ERROR:" and the lines that the connection adds to it.
	message := strings.trim_space(strings.clone_from_cstring(pq.resultErrorField(result, 'M')))
	if message == "" {
		message = strings.trim_space(strings.clone_from_cstring(pq.errorMessage(conn)))
	}
	return {
		state   = strings.clone_from_cstring(pq.resultErrorField(result, 'C')),
		message = message if message != "" else "the server did not say why",
		name    = strings.clone_from_cstring(pq.resultErrorField(result, 'n')),
	}
}

send_statement :: proc(line: ^Line, shape: ^Shape, values: [][]byte, nulls: []bool) {
	pointers: [MOST_VALUES]rawptr
	lengths, formats: [MOST_VALUES]c.int
	nothing := "x"
	for value, i in values {
		pointers[i], lengths[i], formats[i] = raw_data(value), c.int(len(value)), 1
		if nulls[i] {
			pointers[i] = nil
		} else if len(value) == 0 {
			pointers[i] = raw_data(nothing)
		}
	}
	pq.sendQueryPrepared(line.conn, shape.name, c.int(len(values)), &pointers[0], &lengths[0], &formats[0], 1)
}

order_on :: proc(line: ^Line, h: ^Held, statement: Statement) {
	send_statement(line, h.store.shapes[statement.key], nil, nil)
	queue.push_back(&line.expects, Expected{h, .Order})
}

statement_of :: proc(text: string) -> Statement {
	return {hash.fnv64a(transmute([]byte)text), text}
}

BEGIN_WRITES :: Statement{#hash(WRITES, "fnv64a"), WRITES}
BEGIN_READS :: Statement{#hash(READS, "fnv64a"), READS}
LOCK_PART :: Statement{#hash(TAKE_PART, "fnv64a"), TAKE_PART}
LOCK_ALL :: Statement{#hash(TAKE_ALL, "fnv64a"), TAKE_ALL}
COMMIT :: Statement{#hash("commit", "fnv64a"), "commit"}
ROLLBACK :: Statement{#hash("rollback", "fnv64a"), "rollback"}
RESET_ROLE :: Statement{#hash("reset role", "fnv64a"), "reset role"}

// send_off ends the question, and lets what other requests ask in this round go in the same packet.
send_off :: proc(line: ^Line, h: ^Held) {
	pq.sendPipelineSync(line.conn)
	queue.push_back(&line.expects, Expected{h, .End})
	line.asked += 1
	if line.asked == 1 {
		line.silent_since = h.sent if h.ending == .No else time.tick_now()
		watch_lines()
		// A connection that broke is found by the reader, never here: the turn is in the middle of its question.
		flush(line)
	} else if !line.flushes {
		line.flushes = true
		nbio.next_tick_poly2(line, line.connection, proc(_: ^nbio.Operation, line: ^Line, connection: int) {
			if line.connection == connection {
				line.flushes = false
				flush(line)
			}
		})
	}
}

// flush writes what libpq has, and what does not fit into the socket goes when it can.
flush :: proc(line: ^Line) {
	if line.state != .Ready || line.writer != nil || pq.flush(line.conn) != 1 {
		return
	}
	line.writer = nbio.poll_poly2(line.socket, {.Send}, line, line.connection, proc(op: ^nbio.Operation, line: ^Line, connection: int) {
		if line.connection == connection {
			line.writer = nil
			flush(line)
		}
	})
}

// listen waits for what comes in for as long as the line is ready, also when nothing was asked: so a server
// that goes away is noticed before a turn asks on its connection.
listen :: proc(line: ^Line) {
	if line.reader == nil {
		line.reader = nbio.poll_poly2(line.socket, {.Receive}, line, line.connection, hear)
	}
}

// ask_line sends one statement for a turn. It is also where a turn comes back to when it had to wait for a line.
ask_line :: proc(h: ^Held, q: ^runik.Ask, statement: Statement, values: []any) -> runik.Step {
	t := h.turn
	store := h.store
	role := &store.roles[runik.runs_now(t).number]
	if h.asked > 0 && h.mode == .Alone {
		// Two questions have to see the same moment, so this operation needs a transaction from now on.
		sync.atomic_store(&store.roles[t.route.number].asks_more, true)
		if h.line != nil && h.line.connection == h.connection {
			h.again, h.ending = true, .Rollback
			order_on(h.line, h, ROLLBACK)
			send_off(h.line, h)
			return .Waits
		}
		h.line = nil
		forget(h)
		return .Again
	}
	park :: proc(h: ^Held, q: ^runik.Ask, statement: Statement, values: []any) -> runik.Step {
		if queue.len(my.waiting) >= MOST_WAITING {
			q.problem = fmt.aprintf("more than %d requests wait for a connection to the database", MOST_WAITING)
			return .Lost
		}
		h.asking, h.parked, h.values = q, statement, values
		h.waits_since = time.tick_now()
		queue.push_back(&my.waiting, h)
		watch_waiting(h.store)
		return .Waits
	}

	line := h.line
	if line != nil && line.connection != h.connection {
		// The connection broke between two questions of its transaction, and the transaction with it.
		h.line = nil
		q.problem = "the connection to the database broke"
		return .Lost
	}
	took := false
	if line == nil {
		short, other := short_and_other(lines_of(store))
		if h.mode == .Alone && !takes_long(statement.key) {
			for one in short {
				if one.state == .Ready && (line == nil || one.asked < line.asked) {
					line = one
				}
			}
			if line == nil || line.asked > 0 {
				open_one(short) // for the next ones
			}
		}
		if line == nil {
			line = free_line(other)
			if line == nil {
				if !open_one(other) {
					q.problem = other[0].problem
					return .Lost
				}
				return park(h, q, statement, values)
			}
			line.is_held, took = true, true
			line.is_single = h.mode == .Alone
		}
	}
	give_back :: proc(line: ^Line, took: bool) {
		if took {
			line.is_held, line.is_single = false, false
		}
	}

	shape, known := store.shapes[statement.key]
	is_late := false
	if !known && store.learns {
		sync.guard(&store.lock)
		shape, is_late = store.late[statement.key]
		known = is_late
	}
	if !known {
		give_back(line, took)
		q.problem = "it was not read when the app opened"
		return .Refused
	}
	if len(values) != len(shape.params) {
		give_back(line, took)
		q.problem = fmt.aprintf("it has %d parameters, and the handler gives it %d values", len(shape.params), len(values))
		return .Refused
	}
	many := q.verb == .Find || (q.verb == .Query && !q.counts)
	fit: ^runik.Fit
	if q.verb == .Read || many {
		if fit = fit_of(statement.key, shape, q.row); fit.problem != "" {
			give_back(line, took)
			q.problem = fit.problem
			return .Refused
		}
	}
	bytes := make([][]byte, len(values))
	nulls := make([]bool, len(values))
	for value, i in values {
		problem: string
		if bytes[i], nulls[i], problem = encode(value.data, type_info_of(value.id), shape.params[i]); problem != "" {
			give_back(line, took)
			q.problem = fmt.aprintf("$%d: %s", i + 1, problem)
			return .Refused
		}
	}
	h.asked += 1
	locks: Statement
	if h.mode != .Alone && h.line == nil {
		h.line, h.connection = line, line.connection
		order_on(line, h, BEGIN_WRITES if h.mode == .Write else BEGIN_READS)
		if h.mode == .Write {
			locks = LOCK_ALL if h.tries >= LOCK_AFTER else LOCK_PART
		}
	}
	h.key = statement.key
	h.sent = time.tick_now()
	if role.name != "" && (h.mode == .Alone || h.role != role.name) {
		h.role = role.name
		order_on(line, h, role.order)
	}
	if locks.text != "" {
		order_on(line, h, locks)
	}
	if is_late && !line.late[statement.key] {
		if line.late.allocator.procedure == nil {
			line.late.allocator = heap()
		}
		line.late[statement.key] = true
		pq.sendPrepare(line.conn, shape.name, strings.clone_to_cstring(shape.text, context.temp_allocator), c.int(len(shape.params)), raw_data(shape.params))
		queue.push_back(&line.expects, Expected{h, .Order})
	}
	is_next := queue.len(line.expects) == 0
	send_statement(line, shape, bytes, nulls)
	queue.push_back(&line.expects, Expected{h, .Answer})
	h.asking, h.shape, h.fit = q, shape, fit
	if is_next {
		ask_for_pieces(line)
	}
	h.rows, h.size, h.count, h.problem = {}, 0, 0, ""
	send_off(line, h)
	return .Waits
}

// ask_for_pieces has the rows of the statement whose answer is due come in pieces, when there may be many of them. libpq forgets
// that with every statement, and takes it only for the one that is due.
ask_for_pieces :: proc(line: ^Line) {
	next := queue.front_ptr(&line.expects)
	if q := next.held.asking; next.what != .Answer || CHUNK == 0 || q.verb != .Find && (q.verb != .Query || q.counts) {
		return
	}
	if pq.setChunkedRowsMode != nil {
		pq.setChunkedRowsMode(line.conn, c.int(next.held.shape.chunk))
	} else {
		pq.setSingleRowMode(line.conn)
	}
}

// hear takes what came in. Turns whose answers are all there go on after the line listens again.
hear :: proc(_: ^nbio.Operation, line: ^Line, connection: int) {
	if line.connection != connection {
		return
	}
	line.reader = nil
	if pq.consumeInput(line.conn) == 0 {
		down(line, strings.trim_space(string(pq.errorMessage(line.conn))))
		return
	}
	nothing := 0
	for queue.len(line.expects) > 0 && pq.isBusy(line.conn) == 0 {
		result := pq.getResult(line.conn)
		if result == nil {
			// Once between the results of two statements. Twice: nothing more has come.
			if nothing += 1; nothing > 1 {
				break
			}
			ask_for_pieces(line)
			continue
		}
		nothing = 0
		next := queue.front_ptr(&line.expects)
		h := next.held
		status := pq.resultStatus(result)
		if (next.what == .End) != (status == PIPELINE_SYNC) {
			// Such as the server that ends the connection when it shuts down, between two questions.
			problem := result_fault(line.conn, result).message if status == FATAL_ERROR else fmt.tprintf("the server answered with %d where %v was due", status, next.what)
			pq.clear(result)
			down(line, problem)
			return
		}
		switch {
		case next.what == .End:
			pq.clear(result)
			queue.pop_front(&line.expects)
			line.asked -= 1
			queue.push_back(&line.done, h)
		case status != COMMAND_OK && status != TUPLES_OK && status != TUPLES_CHUNK && status != SINGLE_TUPLE:
			if h.fault.message == "" && status != PIPELINE_ABORTED {
				context.allocator = runik.memory_of(h.turn)
				h.fault = result_fault(line.conn, result)
			}
			pq.clear(result)
			queue.pop_front(&line.expects)
		case next.what == .Answer:
			context.allocator = runik.memory_of(h.turn)
			take_answer(h, result, status)
			if status != TUPLES_CHUNK && status != SINGLE_TUPLE {
				queue.pop_front(&line.expects)
				if h.line == nil {
					// A statement that followed another one closely took from the answer before; one that was alone
					// on its connection took the way there and back as well, which is not the time of the statement.
					now := time.tick_now()
					took := time.tick_diff(h.sent, now) - line.trip
					if time.tick_diff(h.sent, line.heard_at) > 0 {
						took = time.tick_diff(line.heard_at, now)
					}
					note_pace(h.key, max(took, 0))
					line.heard_at = now
				}
			}
		case:
			pq.clear(result)
			queue.pop_front(&line.expects)
		}
	}
	if line.asked > 0 {
		line.silent_since = time.tick_now()
	}
	listen(line)
	go_on_with_done(line)
}

// take_answer puts a result of the question that is out into its answer. Rows come in pieces when a
// question may bring many, and the piece that goes past the limit is the last that is kept.
take_answer :: proc(h: ^Held, result: rawptr, status: c.int) {
	q := h.asking
	#partial switch q.verb {
	case .Create:
		h.problem = take_ids(q, result)
		pq.clear(result)
		return
	case .Update, .Drop:
		h.count = count_of(result)
		pq.clear(result)
		return
	case .Query:
		if q.counts {
			h.count = count_of(result)
			pq.clear(result)
			return
		}
	}
	if h.problem != "" || pq.ntuples(result) == 0 {
		pq.clear(result)
		return
	}
	size, problem := decode_rows(h, result)
	h.size += size
	switch {
	case problem != "":
		h.problem = problem
	case h.size > LIMIT:
		h.problem = fmt.aprintf("the answer has more than %d bytes", LIMIT)
	}
	append(&h.results, result)
}

// take_ids puts the ids of new rows into them. Postgres makes the rows in the order of the list, as the statement says, and
// gives each the next id. It promises nobody in which order it tells them afterwards. When they only go up, that was the order
// of the list too. Anything else is refused.
take_ids :: proc(q: ^runik.Ask, result: rawptr) -> (problem: string) {
	if int(pq.ntuples(result)) != q.limit {
		return "the new rows came back without their ids"
	}
	before := min(i64)
	for i in 0 ..< q.limit {
		if pq.getlength(result, c.int(i), 0) != 8 {
			return "a new row came back without its id"
		}
		id := i64((^i64be)(rawptr(pq.getvalue(result, c.int(i), 0)))^)
		if id <= before {
			return "the ids of the new rows do not go up, so nobody knows which belongs to which row"
		}
		(^i64)(runik.row_at(q.value, i, q.table) + q.table.id_at)^ = id
		before = id
	}
	return
}

count_of :: proc(result: rawptr) -> (n: i64) {
	for digit in string(pq.cmdTuples(result)) {
		n = n * 10 + i64(digit - '0')
	}
	return
}

// go_on_with_done lets every turn go on whose answers came in together.
go_on_with_done :: proc(line: ^Line) {
	for queue.len(line.done) > 0 {
		go_on(queue.pop_front(&line.done), line)
	}
}

// go_on is where a line has brought everything that a turn asked for together.
go_on :: proc(h: ^Held, line: ^Line) {
	t := h.turn
	context.allocator = runik.memory_of(t)
	context.temp_allocator = context.allocator
	// A lock that it waited too long for is as if somebody else had changed what it read. So is the end of the
	// time of somebody else, see refused.
	collides := h.fault.state == SERIALIZATION_FAILURE || h.fault.state == DEADLOCK || h.fault.state == LOCK_NOT_AVAILABLE || not_mine(h)
	if h.ending == .No {
		step := runik.Step.Done
		if h.fault.message != "" {
			if h.line != nil && collides {
				h.again, h.ending = true, .Rollback
				order_on(line, h, ROLLBACK)
				send_off(line, h)
				return
			}
			step = refused(h, h.asking)
			h.fault = {}
		} else {
			step = answer(h, h.asking)
		}
		if line.is_single && h.line == nil {
			line.is_held, line.is_single = false, false
			wake()
		}
		runik.went_on(t, step)
		return
	}

	// Its transaction is over.
	ended := h.ending
	if h.line != nil {
		h.line.is_held = false
		h.line = nil
	}
	forget(h)
	wake()
	if h.again || collides {
		h.again, h.ending = false, .No
		if collides {
			// Somebody else changed what it read. It starts over, with nothing it heard before.
			h.fault = {}
			h.tries += 1
			if h.tries == 1 {
				if my.lane_is_busy && queue.len(my.lane) >= MOST_WAITING {
					runik.say_lost(fmt.tprintf("more than %d requests wait to change rows that others change too", MOST_WAITING))
					runik.went_on(t, runik.not_saved(t))
					return
				}
				if my.lane_is_busy {
					h.waits_since = time.tick_now()
					queue.push_back(&my.lane, h)
					watch_waiting(h.store)
					return
				}
				my.lane_is_busy = true
			}
		}
		runik.went_on(t, .Again)
		return
	}
	leave_lane(h)
	step := runik.Step.Done
	if h.fault.message != "" && ended == .Commit {
		runik.say_lost(h.fault.message)
		step = .Lost if is_cut(h.fault) else runik.not_saved(t)
	}
	if ended == .Rollback && h.before != "" {
		put_ids_back(h)
	}
	h.fault = {}
	runik.went_on(t, step)
}

// leave_lane lets the next one go that lost against somebody else.
leave_lane :: proc(h: ^Held) {
	if h.tries == 0 {
		return
	}
	h.tries = 0
	for queue.len(my.lane) > 0 {
		next := queue.pop_front(&my.lane)
		if waited_too_long(next) {
			give_up(next) // its answer is worth nothing by now
			continue
		}
		next.waits_since = {}
		runik.went_on(next.turn, .Again)
		return
	}
	my.lane_is_busy = false
}

// waited_too_long says whether a turn waited longer than the app waits for the database.
waited_too_long :: proc(h: ^Held) -> bool {
	return time.tick_since(h.waits_since) >= h.store.app.patience
}

// give_up tells a turn that waited too long that the database is lost for it. It holds nothing.
give_up :: proc(h: ^Held) {
	context.allocator = runik.memory_of(h.turn)
	context.temp_allocator = context.allocator
	h.waits_since = {}
	why := fmt.aprintf("it waited longer than %v for a connection to the database", h.store.app.patience)
	if h.asking != nil && h.ending == .No && h.tries == 0 {
		h.asking.problem = why // the turn says it when it hears Lost
	} else {
		runik.say_lost(why)
	}
	runik.went_on(h.turn, runik.not_saved(h.turn))
}

// watch_waiting sets the timer of the thread for the turn that waits longest, unless it is set. The queues go
// first come, first served, so the one at the front of each is the first who waits too long.
watch_waiting :: proc(store: ^Store) {
	if my.expiry != nil {
		return
	}
	// While a connection is being made, those that wait for one wait for it, and hear when it fails.
	opening := false
	for line in my.lines {
		opening ||= line.state == .Opening
	}
	oldest: time.Tick
	for q in ([]^queue.Queue(^Held){&my.waiting, &my.lane}) {
		if q == &my.waiting && opening {
			continue
		}
		if queue.len(q^) > 0 && (oldest == {} || time.tick_diff(queue.front(q).waits_since, oldest) > 0) {
			oldest = queue.front(q).waits_since
		}
	}
	if oldest == {} {
		return
	}
	due := store.app.patience - time.tick_since(oldest)
	my.expiry = nbio.timeout_poly(max(due, 0), store, proc(_: ^nbio.Operation, store: ^Store) {
		my.expiry = nil
		opening := false
		for line in my.lines {
			opening ||= line.state == .Opening
		}
		for q in ([]^queue.Queue(^Held){&my.waiting, &my.lane}) {
			if q == &my.waiting && opening {
				continue
			}
			for queue.len(q^) > 0 && waited_too_long(queue.front(q)) {
				give_up(queue.pop_front(q))
			}
		}
		watch_waiting(store)
	})
}

// watch_lines sets the timer of the thread for the line that has been silent longest while it has to answer, unless it is
// set. Then a line that has said nothing for too long is given up, and everybody who waits for it hears that it is lost.
watch_lines :: proc() {
	if my.silence != nil || my.store == nil {
		return
	}
	most := my.store.app.patience + SILENCE
	oldest: time.Tick
	for line in my.lines {
		if line.asked > 0 && (oldest == {} || time.tick_diff(line.silent_since, oldest) > 0) {
			oldest = line.silent_since
		}
	}
	if oldest == {} {
		return
	}
	my.silence = nbio.timeout(max(most - time.tick_since(oldest), 0), proc(_: ^nbio.Operation) {
		my.silence = nil
		if my.store == nil {
			return
		}
		most := my.store.app.patience + SILENCE
		for line in my.lines {
			if line.asked == 0 || time.tick_since(line.silent_since) < most {
				continue
			}
			if something_came(line.socket, 0) {
				// It was this thread that stood still, as when the machine has slept.
				line.silent_since = time.tick_now()
				continue
			}
			down(line, fmt.tprintf(SAID_NOTHING, most))
		}
		watch_lines()
	})
}

// wake lets the turns that wait for a line try again, the one that waits longest first, for as long as a line is
// free. With `all` every one of them tries, because a line broke: when there is no other, it hears that the
// database is lost.
wake :: proc(all := false) {
	_, other := short_and_other(my.lines)
	for left := queue.len(my.waiting); left > 0 && queue.len(my.waiting) > 0; left -= 1 {
		if !all && free_line(other) == nil {
			open_one(other) // one more, for those that still wait
			return
		}
		h := queue.pop_front(&my.waiting)
		if waited_too_long(h) {
			give_up(h) // its answer is worth nothing by now, so it takes no line
			continue
		}
		h.waits_since = {}
		context.allocator = runik.memory_of(h.turn)
		context.temp_allocator = context.allocator
		if step := ask_line(h, h.asking, h.parked, h.values); step != .Waits {
			runik.went_on(h.turn, step)
		}
	}
}

// forget frees the results that the answers of a turn point into.
forget :: proc(h: ^Held) {
	for result in h.results {
		pq.clear(result)
	}
	clear(&h.results)
}

// refused says what a fault of Postgres means for the turn.
refused :: proc(h: ^Held, q: ^runik.Ask) -> runik.Step {
	q.problem = h.fault.message
	switch h.fault.state {
	case UNIQUE_VIOLATION:
		if index, known := h.store.taken[h.fault.name]; known {
			q.taken = index
		}
		return .Taken
	case SERIALIZATION_FAILURE, DEADLOCK, LOCK_NOT_AVAILABLE:
		// Only a question outside of a transaction gets here. It holds nothing, so it starts from nothing.
		return .Again
	case QUERY_CANCELED:
		if not_mine(h) {
			return .Again
		}
		q.problem = fmt.aprintf("it took longer than %v, and the database stopped it", h.turn.app.patience)
		q.is_too_large = true
	}
	return .Lost if is_cut(h.fault) else .Refused
}

// is_cut says whether a fault is one of the connection and not of the statement. Nobody knows then whether the server still
// did what it was told.
is_cut :: proc(fault: Fault) -> bool {
	switch fault.state {
	case "08000", "08003", "08006", "57P01", "57P02", "57P03":
		return true
	}
	return false
}

// not_mine says whether the statement timeout that stopped a turn belongs to another statement. Postgres can
// end the time of a statement after its answer has gone, while the rest of it is on its way, and then stops
// the next statement on the connection, which may be of another turn. One that was sent less than the patience
// ago cannot have used it up.
not_mine :: proc(h: ^Held) -> bool {
	return h.fault.state == QUERY_CANCELED && time.tick_since(h.sent) < h.turn.app.patience
}

// answer gives the question what came back for it.
answer :: proc(h: ^Held, q: ^runik.Ask) -> runik.Step {
	if h.problem != "" {
		q.problem, q.is_too_large = h.problem, h.size > LIMIT
		return .Refused
	}
	#partial switch q.verb {
	case .Query:
		if q.counts {
			q.changed = h.count
			return .Done
		}
	case .Update:
		if h.count != 1 {
			q.problem = fmt.aprintf("it updated row %d, which is not there", (^i64)(uintptr(q.value) + q.table.id_at)^)
			return .Refused
		}
		return .Done
	case .Create, .Drop:
		return .Done
	}
	q.rows = h.rows[:]
	return .Done
}

// fit_of says where the columns of a statement go in a row type. A thread works it out once.
fit_of :: proc(key: u64, shape: ^Shape, row: ^runtime.Type_Info) -> ^runik.Fit {
	fit, known := my.fits[{key, row.id}]
	if !known {
		context.allocator = heap()
		fit = runik.fit_columns(shape.names, row)
		my.fits[{key, row.id}] = fit
	}
	return fit
}

// decode_rows puts the rows of one result into values of the row type of the question, each column where its
// fit says. Texts stay where libpq has them, so the result lives as long as the turn. It says how many bytes the
// values had.
decode_rows :: proc(h: ^Held, result: rawptr) -> (size: int, problem: string) {
	shape, row, fit := h.shape, h.asking.row, h.fit
	if int(pq.nfields(result)) != len(fit.places) {
		return 0, fmt.aprintf("a row came with %d columns, and the statement has %d", pq.nfields(result), len(fit.places))
	}
	step := mem.align_forward_int(max(row.size, 1), 8)
	count := int(pq.ntuples(result))
	all := make([]byte, count * step)
	if h.rows.allocator.procedure == nil {
		h.rows = make([dynamic]rawptr, 0, count)
	}
	for i in 0 ..< count {
		one := &all[i * step]
		for place, j in fit.places {
			at := rawptr(uintptr(one) + place.at)
			type := place.type
			if pq.getisnull(result, c.int(i), c.int(j)) != 0 {
				if !runik.is_maybe(type) {
					return size, fmt.aprintf("%s is null in row %d, and its field is a %s, which cannot be empty", shape.names[j], len(h.rows) + 1, runik.type_text(type))
				}
				continue
			}
			length := int(pq.getlength(result, c.int(i), c.int(j)))
			size += length
			data := ([^]byte)(pq.getvalue(result, c.int(i), c.int(j)))[:length]
			if problem = decode(data, shape.types[j], type, at); problem != "" {
				return size, fmt.aprintf("%s: %s", shape.names[j], problem)
			}
		}
		append(&h.rows, one)
	}
	return
}
