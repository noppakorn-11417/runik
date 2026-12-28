// SQLite as the database of an app: @database("sqlite") in its contract. The library is a part of the
// program, so the database is a file, and nothing else has to run. The framework itself knows nothing of
// what is in here.
//
//	the tables of the contract   strict tables. An id is `integer primary key autoincrement`, so the id of a
//	                             row that is gone is not given again. A time is an integer of microseconds
//	                             since 1970, a list or a model is JSON in text, bytes are a blob
//	rights                       rights.odin: SQLite asks about everything that a statement touches while
//	                             it reads it, and the program that it makes of a query is looked at
//	turns                        turns.odin: one thread writes, every thread reads on its own connections
package sqlite

import runik ".."
import sq "c"
import "base:runtime"
import "core:c"
import "core:fmt"
import "core:os"
import "core:slice"
import "core:strings"
import "core:sync"
import "core:sys/posix"
import "core:thread"
import "core:time"

adapter := runik.Adapter {
	name     = "sqlite",
	open     = open,
	close    = close,
	migrate  = migrate,
	begin    = begin,
	ask      = ask,
	finish   = finish,
	describe = describe,
	trying   = &trying,
}

trying := runik.Trying {
	empty   = empty,
	changed = changed,
	apply   = apply,
}

@(init)
register :: proc "contextless" () {
	runik.use(&adapter)
}

// Store is what an app has open.
Store :: struct {
	app:          ^runik.App,
	path:         string, // of the file
	tries:        bool,
	serial:       int, // tells this store from one that had the same address before
	numbers:      map[string]int, // of the tables, by name
	words:        []Words, // the statements of the five words, for each table
	rights:       Rights,
	roles:        []Role, // for each operation
	taken:        map[string]^runik.Index, // by the columns as SQLite names them: tags.name
	read:         map[u64]bool, // the queries that were read when the app opened
	// The connection that writes. Whoever uses it outside of a turn holds `writing`.
	writer:       Conn,
	writing:      sync.Mutex,
	writer_thread: ^thread.Thread,
	busy_until:   time.Tick, // how long the writer waits for another program that writes the file, zero for the patience of the app
	lock:         sync.Mutex, // of what follows, and of Slow
	arrived:      sync.Cond,
	waiting:      [dynamic]Waiting, // turns that write, until the writer takes them
	is_over:      bool,
	ended:        sync.Sema, // a turn that had the writer is done with it
	last:         enum u8 {
		Open,
		Undone,
		Saves,
	}, // what became of that turn
	// Turns that read, and took too long on the thread that brought them, and the threads for them.
	slow:         [dynamic]Waiting,
	slow_came:    sync.Cond,
	watched:      sync.Cond, // a queue that was empty has a turn, or the store closes
	watcher:      ^thread.Thread,
	// Why a turn hears 503 when the queue that it waits in is too long, or it waited longer than the app is patient.
	many_changes, late_change, many_slow, late_slow: string,
	slow_threads: [SLOW_THREADS]Slow,
	threads:      [SLOW_THREADS]^thread.Thread,
	readers:      [dynamic]^Conn, // every connection that reads, to close them
}

Words :: struct {
	read, create, update, drop: Statement,
	find:                       []Statement, // 3 for no field and for each field: forward, newest, newest before a row
}

// A store to try things in is a file in the folder for temporary files, with the number of the program in
// its name: runik_try_4711_1.db. One of a program that is gone was not removed by it.
TRY :: "runik_try_"

@(private = "file")
serials: int
// A folder that changes while it is read may not show all of its files. So while this program reads the folder
// for temporary files, it adds or removes none of its own stores there.
@(private = "file")
tries_lock: sync.Mutex

open :: proc(app: ^runik.App, address: string) -> (problem: string) {
	if !app.tries && (address == "" || strings.contains(address, "://")) {
		return "this app keeps its rows in a file of SQLite: set DATABASE_URL to its path, such as notes.db"
	}
	store := new(Store, app.memory)
	store^ = {
		app     = app,
		tries   = app.tries,
		serial  = sync.atomic_add(&serials, 1) + 1,
		numbers = make(map[string]int, app.memory),
		taken   = make(map[string]^runik.Index, app.memory),
		read    = make(map[u64]bool, app.memory),
		waiting = make([dynamic]Waiting, heap()),
		slow    = make([dynamic]Waiting, heap()),
		readers = make([dynamic]^Conn, heap()),
	}
	store.many_changes = fmt.aprintf("%d requests that change rows wait for the file already, which takes one change at a time", MOST_WAITING, allocator = app.memory)
	store.late_change = fmt.aprintf("a request that changes rows waited longer than %v for the file, which takes one change at a time", app.patience, allocator = app.memory)
	store.many_slow = fmt.aprintf("%d requests that read for long wait already for the %d threads for slow questions", MOST_WAITING, SLOW_THREADS, allocator = app.memory)
	store.late_slow = fmt.aprintf("a request that reads for long waited longer than %v for one of the %d threads for slow questions", app.patience, SLOW_THREADS, allocator = app.memory)
	app.held = store
	register_clock()
	if app.tries {
		sync.lock(&tries_lock)
		dir := temporary_folder()
		remove_tries_of_the_gone(dir)
		store.path = fmt.aprintf("%s/%s%d_%d.db", dir, TRY, os.get_pid(), store.serial, allocator = app.memory)
		remove_files(store.path)
		problem = open_conn(&store.writer, store, true)
		sync.unlock(&tries_lock)
	} else {
		store.path = strings.clone(address, app.memory)
		problem = open_conn(&store.writer, store, true)
	}
	if problem != "" {
		return strings.clone(problem)
	}

	caller := context.allocator
	scratch: runtime.Arena
	defer runtime.arena_destroy(&scratch)
	context.allocator = runtime.arena_allocator(&scratch)
	if problem = open_tables(store); problem != "" {
		return strings.clone(problem, caller)
	}
	// The threads live longer than this procedure, so nothing of theirs comes from the scratch memory above.
	context.allocator = heap()
	store.writer_thread = thread.create_and_start_with_poly_data(store, write_what_waits)
	store.watcher = thread.create_and_start_with_poly_data(store, watch_queues)
	for &slow, i in store.slow_threads {
		slow.store = store
		store.threads[i] = thread.create_and_start_with_poly_data(&slow, read_what_is_slow)
	}
	return ""
}

temporary_folder :: proc() -> string {
	dir := strings.trim_right(os.get_env("TMPDIR", context.temp_allocator), "/")
	return dir if dir != "" else "/tmp"
}

// remove_tries_of_the_gone removes the stores to try things in of programs that ended without removing them.
@(private = "file")
remove_tries_of_the_gone :: proc(dir: string) {
	files, err := os.read_all_directory_by_path(dir, context.temp_allocator)
	if err != nil {
		return
	}
	for file in files {
		if !strings.has_prefix(file.name, TRY) {
			continue
		}
		number, _, _ := strings.partition(file.name[len(TRY):], "_")
		pid := 0
		for digit in number {
			if digit < '0' || digit > '9' {
				pid = 0
				break
			}
			pid = pid * 10 + int(digit - '0')
		}
		if pid > 0 && !process_is_there(pid) {
			os.remove(file.fullpath)
		}
	}
}

process_is_there :: proc(pid: int) -> bool {
	return posix.kill(posix.pid_t(pid), .NONE) == .OK || posix.errno() != .ESRCH
}

remove_files :: proc(path: string) {
	for suffix in ([]string{"", "-wal", "-shm", "-journal"}) {
		os.remove(fmt.tprintf("%s%s", path, suffix))
	}
}

@(private = "file")
open_tables :: proc(store: ^Store) -> (problem: string) {
	app := store.app
	conn := &store.writer
	if problem = fit_tables(store); problem != "" {
		return
	}
	write_words(store)
	if problem = make_rights(store); problem != "" {
		return
	}
	store.roles = make([]Role, len(app.routes), app.memory)
	for &r, n in app.routes {
		if r.stores {
			store.roles[n] = make_role(store, &r)
		}
	}
	// Every query is read before the first request, as an operation that may do everything. So an app with a
	// query that SQLite does not take, or that breaks a rule that holds for everybody, does not open.
	for query in queries_of(app) {
		st, why := learn(conn, nil, query)
		sq.finalize(st)
		store.read[query.key] = true
		switch {
		case why == "":
		case query.wrong == 0:
			return why if strings.has_prefix(why, name_of(query)) else fmt.aprintf("%s: %s", name_of(query), why)
		case:
			query.refused = strings.clone(why, app.memory)
		}
	}
	return ""
}

// fit_tables makes the tables fit the contract. It looks and changes inside one transaction that writes, so
// another program that opens on the same file at the same moment waits, and then finds what this one made.
@(private = "file")
fit_tables :: proc(store: ^Store) -> (problem: string) {
	conn := &store.writer
	if problem = script(conn, "begin immediate"); problem != "" {
		return fmt.aprintf("%s cannot be opened: %s", store.path, problem)
	}
	defer if problem != "" {
		script(conn, "rollback")
	}
	problems := make([dynamic]string)
	for table in store.app.tables {
		if wrong := fit_table(store, table); wrong != "" {
			append(&problems, wrong)
		}
	}
	if len(problems) > 0 {
		return strings.join(problems[:], "\n")
	}
	if store.tries {
		// The ids of each table are apart: 1, 1001, 2001. So a story fails when a handler or a query takes
		// the id of one table for the id of another.
		for table in store.app.tables {
			if problem = run(conn, "insert into sqlite_sequence (name, seq) values (?1, ?2)", table.name, i64(1000 * table.number)); problem != "" {
				return
			}
		}
	}
	return script(conn, "commit")
}

// queries_of gives the queries of an app in the order of their names, the right ones first. Then the app always
// says the same about them.
@(private = "file")
queries_of :: proc(app: ^runik.App) -> []^runik.Query {
	list := make([]^runik.Query, len(app.queries))
	i := 0
	for _, query in app.queries {
		list[i] = query
		i += 1
	}
	slice.sort_by(list, proc(a, b: ^runik.Query) -> bool {
		return a.wrong < b.wrong if a.wrong != b.wrong else a.name < b.name
	})
	return list
}

name_of :: proc(query: ^runik.Query) -> string {
	return fmt.tprintf("queries/%s", query.name)
}

// is_read says whether a turn may ask a query. A store to try things in, and the app of ./dev, also learn one
// that came after they opened, when it is first asked.
is_read :: proc(store: ^Store, query: ^runik.Query) -> bool {
	return store.tries || store.app.learns || query.key in store.read
}

// run runs one statement of the framework with values, and says what went wrong.
run :: proc(conn: ^Conn, text: string, values: ..any) -> (problem: string) {
	_, problem = rows(conn, text, ..values)
	return
}

close :: proc(app: ^runik.App) {
	store := (^Store)(app.held)
	if store == nil {
		return
	}
	context.allocator = heap()
	sync.lock(&store.lock)
	store.is_over = true
	sync.cond_signal(&store.arrived)
	sync.cond_broadcast(&store.slow_came)
	sync.cond_signal(&store.watched)
	sync.unlock(&store.lock)
	if store.watcher != nil {
		thread.destroy(store.watcher)
	}
	if store.writer_thread != nil {
		thread.destroy(store.writer_thread) // which waits for it to end
	}
	for &slow, i in store.slow_threads {
		if store.threads[i] != nil {
			thread.destroy(store.threads[i])
		}
		close_conn(&slow.conn)
	}
	for conn in store.readers {
		close_conn(conn)
		free(conn)
	}
	if store.tries {
		sync.guard(&tries_lock)
		close_conn(&store.writer)
		remove_files(store.path)
	} else {
		close_conn(&store.writer)
	}
	if my.serial == store.serial {
		delete(my.readers)
		my = {}
	}
	delete(store.readers)
	delete(store.waiting)
	delete(store.slow)
	app.held = nil
}

// ---- the tables

// column_type is what a field of a row is stored as.
column_type :: proc(type: ^runtime.Type_Info) -> string {
	if runik.plain_type(type).id == runik.Bytes {
		return "BLOB"
	}
	#partial switch _ in runtime.type_info_base(runik.plain_type(type)).variant {
	case ^runtime.Type_Info_Integer, ^runtime.Type_Info_Boolean:
		return "INTEGER"
	case ^runtime.Type_Info_Float:
		return "REAL"
	}
	return "TEXT"
}

// affinity_of is what SQLite makes of the type that a column was declared with, as its rules say.
@(private = "file")
affinity_of :: proc(declared: string) -> string {
	upper := strings.to_upper(declared)
	switch {
	case strings.contains(upper, "INT"):
		return "INTEGER"
	case strings.contains(upper, "CHAR"), strings.contains(upper, "CLOB"), strings.contains(upper, "TEXT"):
		return "TEXT"
	case upper == "", upper == "ANY", strings.contains(upper, "BLOB"):
		return "BLOB"
	case strings.contains(upper, "REAL"), strings.contains(upper, "FLOA"), strings.contains(upper, "DOUB"):
		return "REAL"
	}
	return "NUMERIC"
}

// fits says whether a field can hold every value of a column, which a read needs, and whether the column can
// hold every value of the field, which a write needs. Whether a value may be null is checked apart. An
// integer column holds 64 bits, and a value that does not fit a smaller field is refused when it is read.
@(private = "file")
fits :: proc(field: ^runtime.Type_Info, declared: string) -> (reads, writes: bool) {
	type := runik.plain_type(field)
	affinity := affinity_of(declared)
	if type.id == runik.Bytes {
		// A column without a type takes bytes too, and may hold anything else.
		return strings.contains(strings.to_upper(declared), "BLOB"), affinity == "BLOB"
	}
	#partial switch t in runtime.type_info_base(type).variant {
	case ^runtime.Type_Info_Integer:
		ok := affinity == "INTEGER"
		return ok, ok && (t.signed || type.size < 8)
	case ^runtime.Type_Info_Boolean:
		ok := affinity == "INTEGER"
		return ok, ok
	case ^runtime.Type_Info_Float:
		return affinity == "REAL" || affinity == "INTEGER" || affinity == "NUMERIC", affinity == "REAL" || affinity == "NUMERIC"
	}
	ok := affinity == "TEXT"
	return ok, ok || affinity == "BLOB"
}

// fit_table creates a table, or adds the columns that new fields of its row type need. A table can be there
// before the app, and have columns that the contract does not name: those are left alone. A column fits when
// data can go the way the contract lets it go: into the field when the table is read, and into the column as
// well when an operation writes the table. Nothing is changed in a column that is there, and every column that
// does not fit is named, one line for each. A table that no operation writes is not changed at all.
@(private = "file")
fit_table :: proc(store: ^Store, table: ^runik.Table) -> (problem: string) {
	conn := &store.writer
	fields := runik.fields_of(table)
	// A name means the same table whatever its capitals, and the file says how it spells it.
	there_as: [][]string
	if there_as, problem = rows(conn, `select name, wr from pragma_table_list where schema = 'main' and type = 'table' and name = ?1 collate nocase`, table.name); problem != "" {
		return
	}
	is_there := len(there_as) > 0
	name := strings.clone(there_as[0][0] if is_there else table.name, store.app.memory)
	store.numbers[name] = table.number
	if is_there && there_as[0][1] == "1" {
		return fmt.aprintf("table %s was made `without rowid`, so SQLite gives a new row no id, and the framework cannot tell which rows a request changed: make it again without those words, and copy the rows over", table.name)
	}
	// SQLite makes an index for a primary key, unless that key is the number of the row: only `integer primary
	// key` is, and not `desc`, `int`, or a key over more columns.
	keys: [][]string
	if keys, problem = rows(conn, "select 1 from pragma_index_list(?1) where origin = 'pk'", name); problem != "" {
		return
	}
	// name, type, notnull, dflt_value, pk, hidden: a column that is generated is hidden.
	existing: [][]string
	existing, problem = rows(conn, `select name, type, "notnull", dflt_value is not null, pk, hidden from pragma_table_xinfo(?1)`, name)
	if problem != "" {
		return
	}
	rights: runik.Rights
	for r in store.app.routes {
		for grant in r.grants {
			if grant.table == table {
				rights += grant.rights
			}
		}
	}
	written := rights & {.Create, .Update, .Delete} != {}
	problems := strings.builder_make()
	wrong :: proc(problems: ^strings.Builder, format: string, args: ..any) {
		if len(problems.buf) > 0 {
			strings.write_byte(problems, '\n')
		}
		fmt.sbprintf(problems, format, ..args)
	}

	present := make([]bool, fields.field_count)
	next_column: for column in existing {
		at := -1
		for i in 0 ..< int(fields.field_count) {
			named := runik.json_name(fields, i)
			if named == column[0] {
				at = i
			} else if strings.equal_fold(named, column[0]) {
				// SQLite takes it for the same column, and gives it back as the file spells it. Nobody else would.
				wrong(&problems, `table %s, column %s: the contract calls it %s. Rename it with: alter table "%s" rename column "%s" to "%s"`, table.name, column[0], named, name, column[0], named)
				present[i] = true
				continue next_column
			}
		}
		// The number of the row is what SQLite gives a new row itself.
		is_rowid := column[4] == "1" && len(keys) == 0 && strings.to_upper(column[1]) == "INTEGER"
		may_be_null := column[2] == "0" && !is_rowid
		has_default := column[3] == "1" || is_rowid || column[5] != "0"
		if at < 0 {
			if written && !may_be_null && !has_default {
				wrong(&problems, "table %s, column %s: the contract does not name it, it may not be null and has no default, and operations write this table", table.name, column[0])
			}
			continue
		}
		present[at] = true
		type := fields.types[at]
		field := fmt.aprintf("%v.%s", table.type, fields.names[at])
		kind := column[1] if column[1] != "" else "without a type"
		is_id := fields.names[at] == "id"
		reads, writes := fits(type, column[1])
		switch {
		case written && column[5] != "0" && !is_id:
			// Hidden: a column of a virtual table, or one whose values SQLite makes itself.
			wrong(&problems, "table %s, column %s: SQLite makes its values itself, and operations write %s: leave out the field, or make it a plain column", table.name, column[0], field)
		case !reads:
			wrong(&problems, "table %s, column %s: it is %s, and %s is a %s, which cannot hold every value of it", table.name, column[0], kind, field, runik.type_text(type))
		case written && !writes && !is_id:
			wrong(&problems, "table %s, column %s: it is %s, and cannot hold every value of %s, a %s, which operations write", table.name, column[0], kind, field, runik.type_text(type))
		}
		switch {
		case is_id && !is_rowid && .Create in rights:
			wrong(&problems, `table %s, column id: SQLite does not take it for the number of the row, so a new row gets no id, and operations create rows: make the table again with "id" integer primary key autoincrement, and copy the rows over`, table.name)
		case is_id && .Create in rights && .Delete in rights && !counts_on(conn, name):
			wrong(&problems, `table %s gives the id of a row that is gone to the next new row, because its id is not autoincrement, and operations create and delete its rows: make it again with "id" integer primary key autoincrement, and copy the rows over`, table.name)
		case may_be_null && !runik.is_maybe(type):
			wrong(&problems, "table %s, column %s: it may be null, and %s is a %s: make the field optional", table.name, column[0], field, runik.type_text(type))
		case written && !may_be_null && runik.is_maybe(type):
			wrong(&problems, "table %s, column %s: it may not be null, and operations write %s, which may be empty", table.name, column[0], field)
		}
	}
	if is_there && !written {
		for i in 0 ..< int(fields.field_count) {
			if !present[i] {
				wrong(&problems, "table %s has no column %s for %v.%s, and no operation writes the table, so the app does not change it: add the column, or leave out the field", table.name, runik.json_name(fields, i), table.type, fields.names[i])
			}
		}
	}
	if len(problems.buf) > 0 {
		return strings.to_string(problems)
	}
	if is_there && !written {
		for index in table.indexes {
			if !has_index(conn, name, fields, index) {
				fmt.eprintfln("runik: table %s has no index on %s, which the contract asks for. No operation writes the table, so the app does not make one", table.name, strings.join(columns_of(fields, index), ", "))
			}
		}
		return ""
	}

	b := strings.builder_make()
	if !is_there {
		fmt.sbprintf(&b, `create table "%s" (`, name)
		for i in 0 ..< fields.field_count {
			type := fields.types[i]
			fmt.sbprintf(&b, `%s"%s" %s`, ", " if i > 0 else "", runik.json_name(fields, i), column_type(type))
			switch {
			case fields.names[i] == "id":
				// With autoincrement the id of a row that is gone is not given again.
				strings.write_string(&b, " primary key autoincrement")
			case !runik.is_maybe(type):
				strings.write_string(&b, " not null")
			}
		}
		strings.write_string(&b, ") strict;")
	} else {
		has_rows := false
		for i in 0 ..< fields.field_count {
			if present[i] {
				continue
			}
			type := fields.types[i]
			column := runik.json_name(fields, i)
			fmt.sbprintf(&b, `alter table "%s" add column "%s" %s`, name, column, column_type(type))
			if !runik.is_maybe(type) {
				if !has_rows {
					found, _ := rows(conn, fmt.aprintf(`select 1 from "%s" limit 1`, name))
					has_rows = len(found) > 0
				}
				if has_rows {
					return fmt.aprintf("table %s has rows, and they have no value for the new column %s. Make the new field optional, or give the rows a value first", table.name, column)
				}
				// SQLite adds a column that may not be null only with a default, also to a table without rows.
				zero, _ := runtime.mem_alloc(type.size)
				fmt.sbprintf(&b, " not null default %s", literal(type, raw_data(zero)))
			}
			strings.write_byte(&b, ';')
		}
	}
	if problem = script(conn, strings.to_string(b)); problem != "" {
		return
	}

	// The unique indexes that are there already.
	there: [][]string
	if there, problem = indexes_of(conn, name); problem != "" {
		return
	}
	// One that holds all columns of a @unique means the same: a value that it refuses gives the failure of the
	// contract. When it is exactly that, the app makes no second one.
	for row in there {
		if row[5] != "1" {
			continue
		}
		columns := strings.split(row[3], ",") if row[3] != "" else nil
		is_plain := row[2] == "0" && row[4] == "0"
		explained := false
		for &index in table.indexes {
			if !index.unique || !holds(columns, fields, index.fields) {
				continue
			}
			explained = true
			// SQLite names the columns of the index that refused a value: rows.a, rows.b
			named := strings.builder_make()
			for column, i in columns {
				fmt.sbprintf(&named, "%s%s.%s", ", " if i > 0 else "", name, column)
			}
			store.taken[strings.clone(strings.to_string(named), store.app.memory)] = &index
		}
		if explained || rights & {.Create, .Update} == {} {
			continue
		}
		if row[0] == fmt.tprintf("runik_%s.%s_key", table.name, row[3]) && is_plain && row[1] == "c" {
			// The framework made it for a @unique that is gone. It refuses what the contract now allows.
			return fmt.aprintf(`table %s has the unique index "%s" on %s, and the contract has no @unique for it any more: put @unique back, or drop the index with: drop index "%s"`, table.name, row[0], row[3], row[0])
		}
		// Somebody else made it, maybe for a reason that a contract cannot say, such as lower(email).
		fmt.eprintfln(`runik: table %s has the unique index "%s", which the contract does not name: a value that it refuses gives a 500`, table.name, row[0])
	}

	// What the contract says about the fields: rows are found by them, or their value is in one row only. An
	// index of the framework is called runik_<table>.<columns>_key or _idx: a dot is in no name of a table or a
	// field, so no two of them are called the same.
	for &index in table.indexes {
		if has_index(conn, name, fields, index) {
			continue
		}
		columns := columns_of(fields, index)
		quoted := strings.builder_make()
		named := strings.builder_make()
		for column, i in columns {
			fmt.sbprintf(&quoted, `%s"%s"`, ", " if i > 0 else "", column)
			fmt.sbprintf(&named, "%s%s.%s", ", " if i > 0 else "", name, column)
		}
		if index.unique {
			store.taken[strings.clone(strings.to_string(named), store.app.memory)] = &index
		}
		statement := fmt.aprintf(`create %sindex if not exists "%s" on "%s" (%s)`, "unique " if index.unique else "", index_name(table, columns, index.unique), name, strings.to_string(quoted))
		if problem = script(conn, statement); problem == "" {
			continue
		}
		if sq.extended_errcode(conn.db) != .CONSTRAINT_UNIQUE {
			return
		}
		twice, _ := rows(conn, fmt.aprintf(`select %s from "%s" group by %s having count(*) > 1 limit 1`, strings.to_string(quoted), name, strings.to_string(quoted)))
		return fmt.aprintf("two rows of table %s have the same %s, and the contract says that it is unique. Change one of them first: %s is there twice", table.name, strings.to_string(quoted), strings.join(twice[0] if len(twice) > 0 else nil, ", "))
	}

	// `if not exists` makes nothing when the name is taken, by an index of somebody else that may not be unique, or
	// not for every row. Then no index keeps what the contract says, and the app does not open.
	for index in table.indexes {
		if index.unique && !has_index(conn, name, fields, index) {
			columns := strings.join(columns_of(fields, index), ", ")
			taken := index_name(table, columns_of(fields, index), true)
			return fmt.aprintf(`table %s, column%s %s: the contract says that it is unique, and the index "%s" is in the way, which is not unique on exactly %s for every row: drop it with: drop index "%s"`, table.name, "s" if len(index.fields) > 1 else "", columns, taken, columns, taken)
		}
	}
	return ""
}

// counts_on says whether SQLite gives a table the next id past every id that it ever had: autoincrement.
@(private = "file")
counts_on :: proc(conn: ^Conn, table: string) -> bool {
	autoinc: c.int
	sq.table_column_metadata(conn.db, "main", strings.clone_to_cstring(table), "id", nil, nil, nil, nil, &autoinc)
	return autoinc != 0
}

@(private = "file")
columns_of :: proc(fields: ^runtime.Type_Info_Struct, index: runik.Index) -> []string {
	columns := make([]string, len(index.fields))
	for field, i in index.fields {
		columns[i] = runik.json_name(fields, field)
	}
	return columns
}

@(private = "file")
index_name :: proc(table: ^runik.Table, columns: []string, unique: bool) -> string {
	return fmt.aprintf("runik_%s.%s_%s", table.name, strings.join(columns, ","), "key" if unique else "idx")
}

// has_index says whether the table has an index that keeps what the contract says: for every row, on no
// expression, unique on exactly those columns for a @unique, and on exactly those columns in that order for a
// plain one.
@(private = "file")
has_index :: proc(conn: ^Conn, table: string, fields: ^runtime.Type_Info_Struct, index: runik.Index) -> bool {
	there, _ := indexes_of(conn, table)
	columns := columns_of(fields, index)
	for row in there {
		if row[2] != "0" || row[4] != "0" {
			continue
		}
		its := strings.split(row[3], ",") if row[3] != "" else nil
		switch {
		case index.unique && row[5] == "1" && len(its) == len(columns) && holds(its, fields, index.fields):
			return true
		case !index.unique && strings.join(its, ",") == strings.join(columns, ","):
			return true
		}
	}
	return false
}

// indexes_of gives the indexes of a table, besides its primary key: their names, whether a constraint owns
// them, whether they leave rows out, their plain columns in order, how many of their parts are expressions,
// and whether they are unique.
@(private = "file")
indexes_of :: proc(conn: ^Conn, table: string) -> ([][]string, string) {
	return rows(conn, `select l.name, l.origin, l.partial,
			coalesce((select group_concat(x.name, ',' order by x.seqno) from pragma_index_xinfo(l.name) x where x.key = 1), ''),
			(select count(*) from pragma_index_xinfo(l.name) x where x.key = 1 and x.cid = -2), l."unique"
		from pragma_index_list(?1) l where l.origin <> 'pk' order by l.name`, table)
}

// holds says whether the columns of an index hold all the fields of one of the contract.
@(private = "file")
holds :: proc(columns: []string, row: ^runtime.Type_Info_Struct, fields: []int) -> bool {
	for field in fields {
		if !slice.contains(columns, runik.json_name(row, field)) {
			return false
		}
	}
	return true
}

// write_words writes the SQL of the five words once, for each table.
@(private = "file")
write_words :: proc(store: ^Store) {
	context.allocator = store.app.memory
	app := store.app
	store.words = make([]Words, len(app.tables))
	for table, n in app.tables {
		fields := runik.fields_of(table)
		columns, others, places, sets := strings.builder_make(), strings.builder_make(), strings.builder_make(), strings.builder_make()
		count := 0
		for i in 0 ..< fields.field_count {
			name := runik.json_name(fields, i)
			fmt.sbprintf(&columns, `%s"%s"`, ", " if i > 0 else "", name)
			if fields.names[i] == "id" {
				continue
			}
			count += 1
			fmt.sbprintf(&others, `%s"%s"`, ", " if count > 1 else "", name)
			fmt.sbprintf(&places, "%s?%d", ", " if count > 1 else "", count)
			fmt.sbprintf(&sets, `%s"%s" = ?%d`, ", " if count > 1 else "", name, count + 1)
		}
		all := strings.to_string(columns)
		w := &store.words[n]
		w.read = statement_of(fmt.aprintf(`select %s from "%s" where "id" = ?1`, all, table.name))
		w.drop = statement_of(fmt.aprintf(`delete from "%s" where "id" = ?1`, table.name))
		if count > 0 {
			w.create = statement_of(fmt.aprintf(`insert into "%s" (%s) values (%s)`, table.name, strings.to_string(others), strings.to_string(places)))
			w.update = statement_of(fmt.aprintf(`update "%s" set %s where "id" = ?1`, table.name, strings.to_string(sets)))
		} else {
			w.create = statement_of(fmt.aprintf(`insert into "%s" default values`, table.name))
			w.update = statement_of(fmt.aprintf(`update "%s" set "id" = "id" where "id" = ?1`, table.name))
		}
		w.find = make([]Statement, 3 * (int(fields.field_count) + 1))
		for field in -1 ..< int(fields.field_count) {
			if field >= 0 && runik.plain_type(fields.types[field]).id == runik.Bytes {
				continue // nobody looks for a row by those
			}
			for kind in 0 ..< 3 {
				// `is` finds an empty field as well, where `=` finds nothing.
				that := fmt.aprintf(` and "%s" is ?3`, runik.json_name(fields, field)) if field >= 0 else ""
				w.find[(field + 1) * 3 + kind] = statement_of(fmt.aprintf(`select %s from "%s" where "id" %s ?2%s order by "id"%s limit ?1`, all, table.name, "<" if kind == 2 else ">", that, " desc" if kind > 0 else ""))
			}
		}
	}
}

// ---- a store to try things in

empty :: proc(app: ^runik.App) -> (problem: string) {
	store := (^Store)(app.held)
	if !store.tries {
		return "this is not a store to try things in"
	}
	sync.guard(&store.writing)
	conn := &store.writer
	b := strings.builder_make(context.temp_allocator)
	strings.write_string(&b, "begin;")
	for table in app.tables {
		fmt.sbprintf(&b, `delete from "%s"; update sqlite_sequence set seq = %d where name = '%s';`, table.name, 1000 * table.number, table.name)
	}
	strings.write_string(&b, "commit;")
	problem = script(conn, strings.to_string(b))
	clear(&conn.changes) // of the rows that went just now, which no turn changed
	return
}

apply :: proc(app: ^runik.App, writes: []runik.Write) -> (problem: string) {
	store := (^Store)(app.held)
	if !store.tries {
		return "this is not a store to try things in"
	}
	sync.guard(&store.writing)
	conn := &store.writer
	defer clear(&conn.changes)
	if problem = script(conn, "begin immediate"); problem != "" {
		return
	}
	for write in writes {
		table := write.table
		if write.row == nil {
			problem = run(conn, fmt.tprintf(`delete from "%s" where "id" = ?1`, table.name), i64(write.id))
		} else {
			fields := runik.fields_of(table)
			b := strings.builder_make(context.temp_allocator)
			fmt.sbprintf(&b, `insert or replace into "%s" (`, table.name)
			for i in 0 ..< fields.field_count {
				fmt.sbprintf(&b, `%s"%s"`, ", " if i > 0 else "", runik.json_name(fields, i))
			}
			strings.write_string(&b, ") values (")
			values := make([]any, fields.field_count, context.temp_allocator)
			for i in 0 ..< fields.field_count {
				fmt.sbprintf(&b, "%s?%d", ", " if i > 0 else "", i + 1)
				values[i] = any{rawptr(uintptr(write.row) + fields.offsets[i]), fields.types[i].id}
			}
			strings.write_byte(&b, ')')
			problem = run(conn, strings.to_string(b), ..values)
		}
		if problem == "" {
			// The next id is past every id that was ever written, also of a row that is gone again.
			problem = run(conn, "update sqlite_sequence set seq = ?2 where name = ?1 and seq < ?2", table.name, i64(write.id))
		}
		if problem != "" {
			script(conn, "rollback")
			return
		}
	}
	return script(conn, "commit")
}

changed :: proc(t: ^runik.Turn) -> []runik.Write {
	h := (^Held)(t.held)
	if h.conn == nil || !h.writes {
		return nil
	}
	app := t.app
	writes := make([]runik.Write, len(h.changes))
	for change, i in h.changes {
		table := app.tables[change.table]
		writes[i] = {
			table = table,
			id    = runik.Id(change.id),
		}
		q := runik.Ask {
			verb  = .Read,
			table = table,
			id    = runik.Id(change.id),
			row   = type_info_of(table.type),
		}
		step := ask_conn(h.conn, nil, &q)
		fmt.assertf(step == .Done, "a row that changed cannot be read: %s", q.problem)
		if len(q.rows) > 0 {
			writes[i].row = q.rows[0]
		}
	}
	return writes
}
