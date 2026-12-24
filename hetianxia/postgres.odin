#+build !freestanding
package hetianxia

import "base:runtime"
import "core:c"
import "core:dynlib"
import "core:fmt"
import "core:os"
import "core:strconv"
import "core:strings"
import "core:sync"

// Postgres as the store. The tables are the truth and memory is a copy for reading.
//
//	the tables of the contract       a column per field; lists and models are jsonb
//	hetianxia_ids (name, next)       the id the next new row of a table gets
//	hetianxia_journal (n, at, line)  the journal line of every turn that could write, and of every fault
//
// A turn is one transaction, and memory changes only after it is committed. That holds as long as one
// app uses the database, so an advisory lock keeps a second one out.
@(private)
Database :: struct {
	url:  string, // empty when the app does not use a database
	conn: rawptr,
	lock: sync.Mutex, // of the connection, which serves one thread at a time
	lost: bool, // an answer never came, so the tables may hold more than memory does
}

// The part of the C client this file needs. It is loaded only when an app opens a database, so
// building and checking an app does not need Postgres.
@(private = "file")
Libpq :: struct {
	connectdbParams:  proc "c" (keywords, values: [^]cstring, expand_url: c.int) -> rawptr,
	status:           proc "c" (conn: rawptr) -> c.int,
	errorMessage:     proc "c" (conn: rawptr) -> cstring,
	finish:           proc "c" (conn: rawptr),
	exec:             proc "c" (conn: rawptr, query: cstring) -> rawptr,
	resultStatus:     proc "c" (result: rawptr) -> c.int,
	resultErrorField: proc "c" (result: rawptr, field: c.int) -> cstring,
	ntuples:          proc "c" (result: rawptr) -> c.int,
	nfields:          proc "c" (result: rawptr) -> c.int,
	getvalue:         proc "c" (result: rawptr, row, column: c.int) -> cstring,
	clear:            proc "c" (result: rawptr),
	escapeLiteral:    proc "c" (conn: rawptr, text: cstring, length: c.size_t) -> cstring,
	freemem:          proc "c" (memory: rawptr),
	__handle:         dynlib.Library,
}

@(private = "file")
pq: Libpq
@(private = "file")
pq_once: sync.Once

@(private = "file")
CONNECTION_OK :: 0
@(private = "file")
COMMAND_OK :: 1
@(private = "file")
TUPLES_OK :: 2
@(private = "file")
SQLSTATE :: 'C'
@(private = "file")
NOT_NULL_VIOLATION :: "23502"
@(private = "file")
LOCK_NOT_AVAILABLE :: "55P03"

@(private)
is_database :: proc(store: string) -> bool {
	return strings.has_prefix(store, "postgres://") || strings.has_prefix(store, "postgresql://")
}

@(private)
Sql_Error :: struct {
	state:   string, // the five characters Postgres calls SQLSTATE
	message: string, // empty when there is no error
	lost:    bool, // the connection is gone, and with it the answer
}

// sql runs statements and returns the rows of the last one. Several statements in one text are one
// transaction, and one trip to the server.
@(private)
sql :: proc(db: ^Database, text: string) -> (rows: [][]string, err: Sql_Error) {
	sync.guard(&db.lock)
	result := pq.exec(db.conn, strings.clone_to_cstring(text))
	defer pq.clear(result)
	switch pq.resultStatus(result) {
	case COMMAND_OK:
		return
	case TUPLES_OK:
		rows = make([][]string, pq.ntuples(result))
		for &row, i in rows {
			row = make([]string, pq.nfields(result))
			for &value, j in row {
				value = strings.clone_from_cstring(pq.getvalue(result, c.int(i), c.int(j)))
			}
		}
		return
	}
	err.state = strings.clone_from_cstring(pq.resultErrorField(result, SQLSTATE))
	err.message = strings.trim_space(strings.clone_from_cstring(pq.errorMessage(db.conn)))
	err.lost = pq.status(db.conn) != CONNECTION_OK
	return
}

// connect opens the database, makes the tables fit the row types and loads the state. It is also how an
// app recovers: after a lost connection memory is thrown away for what the tables really hold.
@(private)
connect :: proc(app: ^App) -> (problem: string) {
	caller := context.allocator
	scratch: Memory
	defer free_memory(&scratch)
	context.allocator = allocator_of(&scratch)
	return strings.clone(open_tables(app), caller)
}

// dial replaces the connection of a database with a new one.
@(private)
dial :: proc(db: ^Database) -> (problem: string) {
	sync.once_do(&pq_once, load_libpq)
	if pq.connectdbParams == nil {
		return "cannot load libpq: install it (macOS: brew install libpq, Debian: apt install libpq5), or set LIBPQ to the path of the library"
	}
	sync.guard(&db.lock)
	pq.finish(db.conn)
	// Without these a network that goes silent holds up a write for as long as the system likes, which can
	// be hours. They come before the URL, so whatever the URL says wins.
	keywords := [?]cstring{"connect_timeout", "tcp_user_timeout", "keepalives_idle", "keepalives_interval", "keepalives_count", "dbname", nil}
	values := [?]cstring{"5", "5000", "5", "2", "3", strings.clone_to_cstring(db.url), nil}
	db.conn = pq.connectdbParams(&keywords[0], &values[0], 1)
	if pq.status(db.conn) != CONNECTION_OK {
		return strings.trim_space(strings.clone_from_cstring(pq.errorMessage(db.conn)))
	}
	return ""
}

@(private = "file")
open_tables :: proc(app: ^App) -> (problem: string) {
	db := &app.database
	if problem = dial(db); problem != "" {
		return
	}
	// The server has to notice a lost connection just as soon, because the lock is only free again then. Also
	// after an app has ended the server needs a moment to free it, so the next app waits for it.
	_, err := sql(db, `
		set client_min_messages = warning; set client_encoding = 'UTF8'; set timezone = 'UTC';
		set tcp_user_timeout = 10000; set tcp_keepalives_idle = 5; set tcp_keepalives_interval = 2; set tcp_keepalives_count = 3;
		set lock_timeout = '1s'; select pg_advisory_lock(hashtextextended('hetianxia ' || current_schema(), 0)); set lock_timeout = 0`)
	if err.state == LOCK_NOT_AVAILABLE {
		return "another app is using this database"
	}
	if err.message == "" {
		_, err = sql(db, `
			create table if not exists hetianxia_ids (name text primary key, next bigint not null);
			create table if not exists hetianxia_journal (n bigint generated always as identity primary key, at timestamptz not null default now(), line text not null)`)
	}
	if err.message != "" {
		return err.message
	}
	for rows in app.tables {
		if problem = fit_table(db, rows); problem != "" {
			return
		}
	}
	if problem = load(app); problem == "" {
		db.lost = false
	}
	return
}

@(private)
disconnect :: proc(db: ^Database) {
	if db.conn != nil {
		pq.finish(db.conn)
	}
}

// save commits what some turns wrote, the ids they used and their journal lines, all or nothing. `latest`
// is the last one that succeeded, nil when none did. It knows what all of them together changed.
@(private)
save :: proc(app: ^App, turns: []Turn, latest: ^Turn) -> enum {
		Saved,
		Refused,
		Lost, // whether it is saved
	} {
	db := &app.database
	b := strings.builder_make()
	if latest != nil {
		for rows in app.tables {
			write_changes(&b, db, rows, latest.changed[rows][:])
			if next, used := latest.next[rows]; used {
				fmt.sbprintf(&b, "insert into hetianxia_ids values (%s, %d) on conflict (name) do update set next = excluded.next;", literal(db, rows.name), i64(next))
			}
		}
	}
	write_journal_insert(&b, db, turns)

	_, err := sql(db, strings.to_string(b))
	switch {
	case err.message == "":
		return .Saved
	case err.lost:
		db.lost = true
		fmt.eprintln("hetianxia: lost the database:", err.message)
		return .Lost
	}
	fmt.eprintln("hetianxia: the database refused a change:", err.message)
	return .Refused
}

// save_lines keeps only journal lines, for turns that wrote nothing.
@(private)
save_lines :: proc(app: ^App, turns: []Turn) -> (ok: bool) {
	b := strings.builder_make()
	write_journal_insert(&b, &app.database, turns)
	_, err := sql(&app.database, strings.to_string(b))
	return err.message == ""
}

@(private = "file")
load_libpq :: proc() {
	NAME :: "libpq.5.dylib" when ODIN_OS == .Darwin else "libpq.so.5"
	paths := [?]string{os.get_env("LIBPQ", context.temp_allocator), NAME, "/opt/homebrew/opt/libpq/lib/" + NAME, "/usr/local/opt/libpq/lib/" + NAME}
	for path in paths {
		if path == "" {
			continue
		}
		if _, ok := dynlib.initialize_symbols(&pq, path, "PQ"); ok {
			return
		}
	}
}

// fit_table creates a table, or adds the columns that new fields of its row type need. A column the type
// no longer has could hold data somebody wants, so that is left for a human.
@(private = "file")
fit_table :: proc(db: ^Database, rows: ^Rows) -> (problem: string) {
	fields := fields_of(rows)
	table := table_name(rows)
	existing, err := sql(db, fmt.aprintf("select column_name, data_type, is_nullable from information_schema.columns where table_schema = current_schema() and table_name = %s", literal(db, rows.name)))
	if err.message != "" {
		return err.message
	}
	b := strings.builder_make()

	present := make([]bool, fields.field_count)
	for column in existing {
		known := false
		for i in 0 ..< fields.field_count {
			if json_name(fields, i) != column[0] {
				continue
			}
			known, present[i] = true, true
			if wanted := column_type(fields.types[i]); wanted != column[1] {
				return fmt.aprintf("column %s of table %s is %s, but %s needs %s", column[0], table, column[1], type_text(fields.types[i]), wanted)
			}
			switch is_optional := is_maybe(fields.types[i]); {
			case is_optional && column[2] == "NO":
				fmt.sbprintf(&b, `alter table %s alter column "%s" drop not null;`, table, column[0])
			case !is_optional && column[2] == "YES":
				return fmt.aprintf("column %s of table %s may be empty, but %s needs a value: fill the empty rows and set the column to not null", column[0], table, type_text(fields.types[i]))
			}
		}
		if !known {
			return fmt.aprintf("table %s has a column %s that %v does not: rename or drop the column, or put the field back", table, column[0], rows.type)
		}
	}

	if len(existing) == 0 {
		fmt.sbprintf(&b, "create table %s (", table)
	}
	for i in 0 ..< fields.field_count {
		if present[i] {
			continue
		}
		if len(existing) > 0 {
			fmt.sbprintf(&b, "alter table %s add column ", table)
		} else if i > 0 {
			strings.write_string(&b, ", ")
		}
		fmt.sbprintf(&b, `"%s" %s`, json_name(fields, i), column_type(fields.types[i]))
		if fields.names[i] == "id" {
			strings.write_string(&b, " primary key")
		} else if !is_maybe(fields.types[i]) {
			strings.write_string(&b, " not null")
		}
		if len(existing) > 0 {
			strings.write_byte(&b, ';')
		}
	}
	if len(existing) == 0 {
		strings.write_byte(&b, ')')
	}
	if _, err = sql(db, strings.to_string(b)); err.state == NOT_NULL_VIOLATION {
		return fmt.aprintf("%s. Make the new field a Maybe(T), or give the rows a value first", err.message)
	}
	return err.message
}

// load reads every table into new lists and swaps them in only when all of it worked.
@(private = "file")
load :: proc(app: ^App) -> (problem: string) {
	db := &app.database
	loaded := make([]Rows, len(app.tables))
	for rows, i in app.tables {
		loaded[i] = rows^
		loaded[i].next = 1
		loaded[i].list = make([dynamic]Entry, app.memory)
	}
	defer for &rows in loaded {
		context.allocator = app.memory
		for entry in rows.list {
			free_row(&rows, entry.row)
		}
		delete(rows.list)
	}

	for &rows in loaded {
		found, err := sql(db, fmt.aprintf(`select json_strip_nulls(row_to_json(t))::text from %s t order by "id"`, table_name(&rows)))
		if err.message != "" {
			return err.message
		}
		for line in found {
			row, row_problem := from_json(line[0], type_info_of(rows.type))
			if row_problem != "" {
				return fmt.aprintf("cannot read a row of table %s: %s: %s", table_name(&rows), row_problem, line[0])
			}
			apply(app, {{rows = &rows, id = (^Id)(uintptr(row) + rows.id_at)^, row = row}})
		}
	}
	ids, err := sql(db, "select name, next from hetianxia_ids")
	if err.message != "" {
		return err.message
	}
	for id in ids {
		next, _ := strconv.parse_i64(id[1])
		for &rows in loaded {
			if rows.name == id[0] {
				rows.next = max(rows.next, Id(next))
			}
		}
	}

	sync.guard(&app.lock)
	for rows, i in app.tables {
		rows^, loaded[i] = loaded[i], rows^
	}
	return ""
}

// write_changes hands Postgres the rows as JSON and lets it fill the columns by name. Every row comes up
// once, however often it changed.
@(private = "file")
write_changes :: proc(b: ^strings.Builder, db: ^Database, rows: ^Rows, changed: []Entry) {
	table := table_name(rows)
	puts, drops := strings.builder_make(), strings.builder_make()
	for entry in changed {
		if entry.row != nil {
			json, _ := to_json({entry.row, rows.type})
			fmt.sbprintf(&puts, "%s%s", "," if len(puts.buf) > 0 else "[", json)
		} else {
			fmt.sbprintf(&drops, "%s%d", "," if len(drops.buf) > 0 else "", i64(entry.id))
		}
	}
	if len(drops.buf) > 0 {
		fmt.sbprintf(b, `delete from %s where "id" in (%s);`, table, strings.to_string(drops))
	}
	if len(puts.buf) > 0 {
		strings.write_byte(&puts, ']')
		fmt.sbprintf(b, `insert into %s select * from jsonb_populate_recordset(null::%s, %s) on conflict ("id") do update set `, table, table, literal(db, strings.to_string(puts)))
		fields := fields_of(rows)
		for i in 0 ..< fields.field_count {
			name := json_name(fields, i)
			fmt.sbprintf(b, `%s"%s" = excluded."%s"`, ", " if i > 0 else "", name, name)
		}
		strings.write_byte(b, ';')
	}
}

@(private = "file")
write_journal_insert :: proc(b: ^strings.Builder, db: ^Database, turns: []Turn) {
	strings.write_string(b, "insert into hetianxia_journal (line) values ")
	for &t, i in turns {
		fmt.sbprintf(b, "%s(%s)", "," if i > 0 else "", literal(db, line_of(&t)))
	}
	strings.write_byte(b, ';')
}

@(private = "file")
literal :: proc(db: ^Database, text: string) -> string {
	sync.guard(&db.lock)
	quoted := pq.escapeLiteral(db.conn, strings.clone_to_cstring(text), len(text))
	defer pq.freemem(rawptr(quoted))
	return strings.clone_from_cstring(quoted)
}

@(private = "file")
fields_of :: proc(rows: ^Rows) -> ^runtime.Type_Info_Struct {
	return runtime.type_info_base(type_info_of(rows.type)).variant.(^runtime.Type_Info_Struct)
}

// The quotes allow names that are keywords of SQL, such as user and order.
@(private = "file")
table_name :: proc(rows: ^Rows) -> string {
	return fmt.aprintf(`"%s"`, rows.name)
}

@(private = "file")
column_type :: proc(type: ^runtime.Type_Info) -> string {
	if plain_type(type).id == Time {
		return "timestamp with time zone"
	}
	#partial switch _ in runtime.type_info_base(plain_type(type)).variant {
	case ^runtime.Type_Info_Integer:
		return "bigint"
	case ^runtime.Type_Info_Float:
		return "double precision"
	case ^runtime.Type_Info_Boolean:
		return "boolean"
	case ^runtime.Type_Info_String, ^runtime.Type_Info_Enum:
		return "text"
	}
	return "jsonb"
}
