package sqlite

// The suite of every adapter, on SQLite, and what only this one has: a file that two programs share, one
// thread that writes for all, questions that take long, tables that were there before the app, and what is
// left in the folder for temporary files. A test makes its files there, and removes them.

import runik ".."
import "base:runtime"
import "../live"
import "../suite"
import sq "c"
import "core:c"
import "core:fmt"
import "core:math/rand"
import "core:nbio"
import "core:os"
import "core:strings"
import "core:sync"
import "core:testing"
import "core:thread"
import "core:time"

@(test)
sql_migrations_apply_atomically_and_check_applied_files :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	path := file_for("migrations")
	defer remove_files(path)
	app: runik.App
	first := runik.Migration{
		version = 1,
		name = "0001_base.sql",
		text = "create table migration_base (value text); insert into migration_base values ('base');",
	}
	first.checksum = "checksum-one"
	failed := runik.Migration{
		version = 2,
		name = "0002_partial.sql",
		text = "create table migration_partial (value text); select * from missing_migration_table;",
	}
	failed.checksum = "checksum-failed"
	broken := [?]runik.Migration{first, failed}
	applied, problem := migrate(&app, path, broken[:])
	testing.expect(t, problem != "", "a failing migration was accepted")
	testing.expect_value(t, applied, 0)
	testing.expect_value(t, look(t, path, "select name from sqlite_master where name = 'migration_base'"), "")
	testing.expect_value(t, look(t, path, "select name from sqlite_master where name = 'runik_migrations'"), "")

	applied, problem = migrate(&app, path, []runik.Migration{first})
	testing.expect_value(t, problem, "")
	testing.expect_value(t, applied, 1)
	applied, problem = migrate(&app, path, []runik.Migration{first})
	testing.expect_value(t, problem, "")
	testing.expect_value(t, applied, 0)

	changed := first
	changed.text += " "
	changed.checksum = "checksum-changed"
	_, problem = migrate(&app, path, []runik.Migration{changed})
	testing.expect(t, strings.contains(problem, "applied migration"), "an edited migration was accepted")

	second := runik.Migration{
		version = 2,
		name = "0002_partial.sql",
		text = "create table migration_partial (value text);",
	}
	second.checksum = "checksum-two"
	applied, problem = migrate(&app, path, []runik.Migration{first, second})
	testing.expect_value(t, problem, "")
	testing.expect_value(t, applied, 1)
	testing.expect_value(t, look(t, path, "select name from sqlite_master where name = 'migration_partial'"), "migration_partial")
}

@(test)
the_words :: proc(t: ^testing.T) {
	suite.words(t, "")
}

@(test)
the_failures :: proc(t: ^testing.T) {
	suite.failures(t, "")
}

@(test)
unique_values :: proc(t: ^testing.T) {
	suite.unique(t, "")
}

@(test)
steps_around_a_handler :: proc(t: ^testing.T) {
	suite.steps(t, "")
}

@(test)
a_record :: proc(t: ^testing.T) {
	suite.record(t, "")
}

@(test)
sql_of_sqlite :: proc(t: ^testing.T) {
	suite.queries(t, "",
		#load("suite/echo.sql", string),
		#load("suite/kind.sql", string),
		#load("suite/one.sql", string),
		#load("suite/grow.sql", string),
		#load("suite/put_tag.sql", string),
		#load("suite/ids.sql", string),
		#load("suite/notes.sql", string),
		#load("suite/peek.sql", string),
		#load("suite/spoil.sql", string),
		#load("suite/broken.sql", string),
	)
}

@(test)
many_at_once :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	path := file_for("many")
	defer remove_files(path)
	suite.many_at_once(t, path)
}

@(test)
passwords_can_be_read_in_a_story :: proc(t: ^testing.T) {
	suite.passwords(t, "")
}

@(test)
bytes_in_a_table :: proc(t: ^testing.T) {
	suite.bytes_in_a_table(t, "",
		"select ?1",
		"select data from photos where name = ?1 order by id",
		`select "thumbNail" from photos order by id`,
		"update photos set data = ?1 where id = ?2",
		"select id from photos where name = ?1",
	)
}

@(test)
many_rows :: proc(t: ^testing.T) {
	suite.many_rows(t, "")
}

@(test)
tables_are_found_again :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	path := file_for("again")
	defer remove_files(path)
	suite.tables_are_found_again(t, path)
}

@(test)
many_rows_at_once :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	path := file_for("rows")
	defer remove_files(path)
	suite.many_rows_at_once(t, path)
}

@(test)
streams :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	path := file_for("streams")
	defer remove_files(path)
	suite.streams(t, path)
}

@(test)
many_logins_keep_nobody_waiting :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	path := file_for("logins")
	defer remove_files(path)
	suite.many_logins(t, path, 100)
}

// file_for is the path of a file of SQLite that nobody has, for one test.
@(private = "file")
file_for :: proc(name: string) -> string {
	path := fmt.aprintf("%s/runik_test_%d_%s.db", temporary_folder(), os.get_pid(), name)
	remove_files(path)
	return path
}

// look asks a file with a connection of its own, as anybody can who looks with SQL, and gives the rows as
// text: the values of a row with spaces between them, and the rows with commas.
@(private = "file")
look :: proc(t: ^testing.T, path, text: string, loc := #caller_location) -> string {
	db: ^sq.DB
	defer sq.close_v2(db)
	if !testing.expect_value(t, sq.open_v2(strings.clone_to_cstring(path), &db, {.READWRITE, .CREATE}, nil), sq.Result.OK, loc) {
		return ""
	}
	sq.busy_timeout(db, 5000)
	b := strings.builder_make()
	rest := text
	for len(strings.trim_space(rest)) > 0 {
		st, after, result := sq.prepare(db, rest)
		if !testing.expectf(t, result == .OK, "%s: %s", rest, sq.message(db), loc = loc) {
			return ""
		}
		rest = after
		if st == nil {
			break
		}
		clear(&b.buf)
		for row := 0; sq.step(st) == .ROW; row += 1 {
			strings.write_string(&b, ", " if row > 0 else "")
			for i in 0 ..< int(sq.column_count(st)) {
				fmt.sbprintf(&b, "%s%s", " " if i > 0 else "", sq.column_string(st, i))
			}
		}
		sq.finalize(st)
	}
	return strings.to_string(b)
}

@(private = "file")
opens :: proc(path: string, contract: proc(app: ^runik.App)) -> (problem: string) {
	app: runik.App
	problem = runik.open(&app, contract, path)
	runik.close(&app)
	return
}

// The rows are in the tables of the contract, as anybody sees them who looks with SQL, and they are there
// when the app opens again. Ids that were given are not given again.
@(test)
the_rows_stay :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	path := file_for("stay")
	defer remove_files(path)
	nbio.ensure_thread_event_loop()

	first: runik.App
	testing.expect_value(t, runik.open(&first, suite.contract, path), "")
	made := suite.ask(&first, "POST /things", suite.Thing{name = "สมชาย O'Neil \\ \"x\"", parts = {{"ไข่\tไก่", 2}}, kind = .fancy, made = 1_798_016_400_123_456, note = "", order = "1"})
	testing.expect_value(t, suite.ids(made), "200 1")
	testing.expect_value(t, suite.ids(suite.ask(&first, "POST /things", suite.Thing{name = "b"})), "200 2")
	suite.ask(&first, "DELETE /things/:id", suite.By_Id{2})
	state := suite.all(&first)
	runik.close(&first)

	testing.expect_value(t, look(t, path, `select name, parts ->> '$[0].count', kind, made, note = '', "sortOrder" from things`), `สมชาย O'Neil \ "x" 2 fancy 1798016400123456 1 1`)
	second: runik.App
	testing.expect_value(t, runik.open(&second, suite.contract, path), "")
	testing.expect_value(t, suite.all(&second), state)
	testing.expect_value(t, suite.ids(suite.ask(&second, "POST /things", suite.Thing{name = "c"})), "200 3")
	runik.close(&second)
}

// A table that somebody else made is used as it is: its own ids, a column that the contract does not name,
// and rows that are not strict about their types.
@(test)
tables_of_somebody_else :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	path := file_for("else")
	defer remove_files(path)
	nbio.ensure_thread_event_loop()
	Note_Id :: distinct runik.Id
	Note :: struct {
		id:    Note_Id,
		title: string,
		body:  string,
	}
	Caps :: struct {
		now:   runik.Time,
		notes: runik.Cap(Note, Note_Id, {.Read, .Create}, runik.No_Failure),
	}
	create_note :: proc(caps: ^Caps, input: Note) -> Note {
		return runik.create(&caps.notes, input)
	}
	contract :: proc(app: ^runik.App) {
		runik.table(app, "notes", Note)
		runik.route(app, "POST /notes", type_of(create_note), create_note)
	}
	look(t, path, `create table notes (id integer primary key, title varchar(20) not null, body text not null, seen integer);
		insert into notes values (1, 'milk', '', null), (7, 'eggs', '', 1)`)
	app: runik.App
	testing.expect_value(t, runik.open(&app, contract, path), "")
	made := suite.ask(&app, "POST /notes", Note{title = "tea"})
	testing.expect_value(t, made.response, `{"id":8,"title":"tea","body":""}`)
	runik.close(&app)
	testing.expect_value(t, look(t, path, "select group_concat(id || ' ' || title || ' ' || coalesce(seen, '-'), ', ') from (select * from notes order by id)"), "1 milk -, 7 eggs 1, 8 tea -")

	// A title is unique from now on, and two rows have the same one.
	doubled :: proc(app: ^runik.App) {
		contract(app)
		runik.unique(app, Note, "title")
	}
	look(t, path, "insert into notes values (9, 'tea', '', null)")
	testing.expect_value(t, opens(path, doubled), `two rows of table notes have the same "title", and the contract says that it is unique. Change one of them first: tea is there twice`)

	// A column that operations would have to fill, and cannot.
	look(t, path, "alter table notes add column due integer not null default 0; create table other (code integer primary key, id integer not null, title text not null, body text not null, at integer not null)")
	other :: proc(app: ^runik.App) {
		runik.table(app, "other", Note)
		runik.route(app, "POST /notes", type_of(create_note), create_note)
	}
	testing.expect_value(t, opens(path, other), "table other, column id: SQLite does not take it for the number of the row, so a new row gets no id, and operations create rows: make the table again with \"id\" integer primary key autoincrement, and copy the rows over\ntable other, column at: the contract does not name it, it may not be null and has no default, and operations write this table")
}

@(private = "file")
Adds :: struct($Row: typeid) {
	now:  runik.Time,
	rows: runik.Cap(Row, runik.Id, {.Create}, runik.No_Failure),
}

@(private = "file")
add_one_of :: proc(caps: ^Adds($Row), input: Row) -> Row {
	return runik.create(&caps.rows, input)
}

// A new field that may be empty becomes a column, and so does one that may not, while the table has no rows.
// What could lose data is left for a human, who reads why.
@(test)
the_tables_follow_the_contract :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	path := file_for("follow")
	defer remove_files(path)
	// An operation writes the table: one that only reads it does not change it.
	things :: proc($Thing: typeid) -> proc(app: ^runik.App) {
		return proc(app: ^runik.App) {
			add: proc(caps: ^Adds(Thing), input: Thing) -> Thing = add_one_of
			runik.table(app, "thing", Thing)
			runik.route(app, "POST /thing", type_of(add), add)
		}
	}
	{
		Thing :: struct {
			id:   runik.Id,
			name: string,
		}
		testing.expect_value(t, opens(path, things(Thing)), "")
	}
	{
		Thing :: struct {
			id:    runik.Id,
			name:  string,
			count: i32,
		}
		testing.expect_value(t, opens(path, things(Thing)), "")
		look(t, path, `insert into thing values (7, 'old', 1)`)
	}
	{
		Thing :: struct {
			id:    runik.Id,
			name:  string,
			count: i32,
			tags:  Maybe([]string),
			at:    Maybe(runik.Time),
			kind:  Maybe(suite.Kind),
		}
		testing.expect_value(t, opens(path, things(Thing)), "")
		testing.expect_value(t, look(t, path, "select group_concat(name || ' ' || type || ' ' || \"notnull\", ', ') from pragma_table_info('thing')"), "id INTEGER 0, name TEXT 1, count INTEGER 1, tags TEXT 0, at INTEGER 0, kind TEXT 0")
	}
	{
		Thing :: struct {
			id:    runik.Id,
			name:  Maybe(int),
			count: i32,
			tags:  Maybe([]string),
			at:    Maybe(runik.Time),
		}
		testing.expect_value(t, opens(path, things(Thing)), "table thing, column name: it is TEXT, and Thing.name is a Maybe(int), which cannot hold every value of it\ntable thing, column name: it may not be null, and operations write Thing.name, which may be empty")
	}
	{
		Thing :: struct {
			id:    runik.Id,
			name:  string,
			count: i32,
			tags:  []string,
		}
		testing.expect_value(t, opens(path, things(Thing)), "table thing, column tags: it may be null, and Thing.tags is a []string: make the field optional")
	}
	{
		Thing :: struct {
			id:    runik.Id,
			name:  string,
			count: i32,
			size:  i32,
		}
		testing.expect_value(t, opens(path, things(Thing)), "table thing has rows, and they have no value for the new column size. Make the new field optional, or give the rows a value first")
	}
	testing.expect_value(t, look(t, path, "select group_concat(id || ' ' || name || ' ' || count, ', ') from thing"), "7 old 1")
}

// Bytes are a blob. A column that is there already has to be one, and a new one that may not be empty has no bytes.
@(test)
bytes_and_the_tables_that_are_there :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	path := file_for("blobs")
	defer remove_files(path)
	files :: proc($File: typeid) -> proc(app: ^runik.App) {
		return proc(app: ^runik.App) {
			add: proc(caps: ^Adds(File), input: File) -> File = add_one_of
			runik.table(app, "file", File)
			runik.route(app, "POST /file", type_of(add), add)
		}
	}
	{
		File :: struct {
			id: runik.Id,
		}
		testing.expect_value(t, opens(path, files(File)), "")
	}
	{
		File :: struct {
			id:   runik.Id,
			data: runik.Bytes,
		}
		testing.expect_value(t, opens(path, files(File)), "")
		look(t, path, `insert into file (id, data) values (7, x'00ff')`)
	}
	{
		File :: struct {
			id:    runik.Id,
			data:  runik.Bytes,
			small: Maybe(runik.Bytes),
		}
		testing.expect_value(t, opens(path, files(File)), "")
		testing.expect_value(t, look(t, path, "select group_concat(name || ' ' || type || ' ' || \"notnull\" || ' ' || coalesce(dflt_value, '-'), ', ') from pragma_table_info('file')"), "id INTEGER 0 -, data BLOB 1 x'', small BLOB 0 -")
		app: runik.App
		nbio.ensure_thread_event_loop()
		testing.expect_value(t, runik.open(&app, files(File), path), "")
		testing.expect_value(t, suite.show(suite.ask(&app, "POST /file", File{small = runik.Bytes{1}})), `200 {"id":8,"data":"","small":"AQ=="}`)
		runik.close(&app)
	}
	{
		File :: struct {
			id:    runik.Id,
			data:  string,
			small: Maybe([]u8),
		}
		testing.expect_value(t, opens(path, files(File)), "table file, column data: it is BLOB, and File.data is a string, which cannot hold every value of it\ntable file, column small: it is BLOB, and File.small is a Maybe([]u8), which cannot hold every value of it")
	}
	look(t, path, "create table text (id integer primary key autoincrement, data text not null, any not null)")
	{
		Text :: struct {
			id:   runik.Id,
			data: runik.Bytes,
			any:  runik.Bytes,
		}
		contract :: proc(app: ^runik.App) {
			add: proc(caps: ^Adds(Text), input: Text) -> Text = add_one_of
			runik.table(app, "text", Text)
			runik.route(app, "POST /text", type_of(add), add)
		}
		testing.expect_value(t, opens(path, contract), "table text, column data: it is TEXT, and Text.data is a Bytes, which cannot hold every value of it\ntable text, column any: it is without a type, and Text.any is a Bytes, which cannot hold every value of it")
	}
}

// ---- unique indexes that were there before

@(private = "file")
Taken :: distinct runik.Failure(409)
@(private = "file")
Add_Caps :: struct {
	now:  runik.Time,
	rows: runik.Cap(Row, Row_Id, {.Create}, Add_Error),
}
@(private = "file")
Add_Error :: union {
	Taken,
}
@(private = "file")
add_one :: proc(caps: ^Add_Caps) {
	runik.create(&caps.rows, Row{name = "one"})
}
@(private = "file")
unique_names :: proc(app: ^runik.App) {
	runik.table(app, "rows", Row)
	runik.unique(app, Row, "name", Taken)
	runik.route(app, "POST /one", type_of(add_one), add_one, taken = {Taken})
}
@(private = "file")
any_names :: proc(app: ^runik.App) {
	runik.table(app, "rows", Row)
	runik.route(app, "POST /one", type_of(add_one), add_one)
}

// A unique index that the app made for a contract that has no @unique any more refuses values that the
// contract allows. The app does not open, and says how to go on.
@(test)
a_unique_index_that_was_dropped :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	path := file_for("dropped_unique")
	defer remove_files(path)
	testing.expect_value(t, opens(path, unique_names), "")
	testing.expect_value(t, opens(path, any_names), `table rows has the unique index "runik_rows.name_key" on name, and the contract has no @unique for it any more: put @unique back, or drop the index with: drop index "runik_rows.name_key"`)
	testing.expect_value(t, look(t, path, "select count(*) from sqlite_schema where name = 'runik_rows.name_key'"), "1")
}

// An index that has the name which the app gives its own, and is not unique on exactly those columns for every
// row, does not let the app open: SQLite would not make the right one, and two rows could have the same name.
@(test)
an_index_in_the_way :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	path := file_for("in_the_way")
	defer remove_files(path)
	look(t, path, "create table rows (id integer primary key, name text not null); create unique index \"runik_rows.name_key\" on rows (name) where id > 100")
	testing.expect_value(t, opens(path, unique_names), `table rows, column name: the contract says that it is unique, and the index "runik_rows.name_key" is in the way, which is not unique on exactly name for every row: drop it with: drop index "runik_rows.name_key"`)
	look(t, path, "drop index \"runik_rows.name_key\"; create index \"runik_rows.name_key\" on rows (name)")
	testing.expect_value(t, opens(path, unique_names), `table rows, column name: the contract says that it is unique, and the index "runik_rows.name_key" is in the way, which is not unique on exactly name for every row: drop it with: drop index "runik_rows.name_key"`)
}

// An index of somebody else that is not unique, or has the name that an earlier version gave its own, keeps
// nothing from working: the app makes the unique index of its contract, or warns about one that it does not know.
@(test)
indexes_with_old_names :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	path := file_for("old_names")
	defer remove_files(path)
	look(t, path, "create table rows (id integer primary key, name text not null); create index rows_name_key on rows (name)")
	nbio.ensure_thread_event_loop()
	{
		app: runik.App
		testing.expect_value(t, runik.open(&app, unique_names, path), "")
		testing.expect_value(t, suite.ask(&app, "POST /one").status, 204)
		testing.expect_value(t, suite.show(suite.ask(&app, "POST /one")), `409 {"error":"taken","message":"this name is taken"}`)
		runik.close(&app)
	}
	look(t, path, "drop index \"runik_rows.name_key\"; drop index rows_name_key; create unique index rows_name_key on rows (name)")
	testing.expect_value(t, opens(path, any_names), "")
}

// A unique index that somebody else made is left alone. One that means what a @unique means answers with its
// failure, and the app makes no second one.
@(test)
unique_indexes_of_somebody_else :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	path := file_for("their_unique")
	defer remove_files(path)
	look(t, path, "create table rows (id integer primary key, name text not null); create unique index their_name on rows (name); create unique index their_lower on rows (lower(name))")
	testing.expect_value(t, opens(path, any_names), "")
	nbio.ensure_thread_event_loop()
	app: runik.App
	testing.expect_value(t, runik.open(&app, unique_names, path), "")
	defer runik.close(&app)
	testing.expect_value(t, suite.ask(&app, "POST /one").status, 204)
	testing.expect_value(t, suite.show(suite.ask(&app, "POST /one")), `409 {"error":"taken","message":"this name is taken"}`)
	testing.expect_value(t, look(t, path, "select group_concat(name, ' ') from (select name from sqlite_schema where type = 'index' and tbl_name = 'rows' order by name)"), "their_lower their_name")
}

// Two programs open on one file at the same moment, also one that is new, and both fit its tables to their
// contract. Each looks and changes alone, so neither finds a table half made by the other.
@(test)
two_programs_open_together :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	Shared :: struct {
		path:     string,
		contract: proc(app: ^runik.App),
		started:  sync.Barrier,
		lock:     sync.Mutex,
		problems: [dynamic]string,
	}
	@(static) shared: Shared
	More :: struct {
		id:   runik.Id,
		name: string,
		note: Maybe(string),
	}
	contracts := [?]proc(app: ^runik.App){suite.contract, proc(app: ^runik.App) {
		add: proc(caps: ^Adds(More), input: More) -> More = add_one_of
		runik.table(app, "things", More)
		runik.route(app, "POST /things", type_of(add), add)
	}}
	for contract, n in contracts {
		for round in 0 ..< 10 {
			shared = {
				path     = file_for(fmt.tprintf("together_%d_%d", n, round)),
				contract = contract,
				problems = make([dynamic]string),
			}
			if n == 1 {
				// The table is there, and both add a column.
				testing.expect_value(t, opens(shared.path, proc(app: ^runik.App) {runik.table(app, "things", Row)}), "")
			}
			sync.barrier_init(&shared.started, 2)
			programs: [2]^thread.Thread
			for &program in programs {
				program = thread.create_and_start(proc() {
					app: runik.App
					sync.barrier_wait(&shared.started)
					problem := runik.open(&app, shared.contract, shared.path)
					runik.close(&app)
					sync.guard(&shared.lock)
					append(&shared.problems, strings.clone(problem, context.allocator))
				})
			}
			for program in programs {
				thread.join(program)
				thread.destroy(program)
			}
			for problem in shared.problems {
				testing.expect_value(t, problem, "")
			}
			remove_files(shared.path)
		}
	}
}

@(private = "file")
Drop_Caps :: struct {
	now:  runik.Time,
	rows: runik.Cap(Row, Row_Id, {.Read, .Create, .Delete}, runik.No_Failure),
}
@(private = "file")
add_and_drop :: proc(app: ^runik.App) {
	add :: proc(caps: ^Drop_Caps, input: Row) -> Row {
		return runik.create(&caps.rows, input)
	}
	remove :: proc(caps: ^Drop_Caps, input: Row) {
		runik.drop(&caps.rows, input.id)
	}
	runik.table(app, "rows", Row)
	runik.route(app, "POST /rows", type_of(add), add)
	runik.route(app, "DELETE /rows", type_of(remove), remove)
}

// A table that somebody made without `autoincrement` gives the id of the last row again once it is gone. When
// operations create and delete its rows, the app does not open, and says how to change the table.
@(test)
ids_that_come_again :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	path := file_for("ids_again")
	defer remove_files(path)
	look(t, path, "create table rows (id integer primary key, name text not null); insert into rows values (7, 'there')")
	testing.expect_value(t, opens(path, add_and_drop), `table rows gives the id of a row that is gone to the next new row, because its id is not autoincrement, and operations create and delete its rows: make it again with "id" integer primary key autoincrement, and copy the rows over`)
	testing.expect_value(t, opens(path, proc(app: ^runik.App) {
		runik.table(app, "rows", Row)
		runik.route(app, "POST /pair", type_of(add_pair), add_pair)
	}), "")
	testing.expect_value(t, look(t, path, "select group_concat(name, ' ') from sqlite_schema"), "rows")
}

// A table that no operation writes is never changed. A field that has no column there keeps the app from
// opening, and an index that the contract asks for and the table does not have is only told.
@(test)
a_table_that_is_only_read_is_not_changed :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	path := file_for("only_read")
	defer remove_files(path)
	More :: struct {
		id:   Row_Id,
		name: string,
		note: Maybe(string),
	}
	More_Caps :: struct {
		now:  runik.Time,
		rows: runik.Cap(More, Row_Id, {.Read}, runik.No_Failure),
	}
	look(t, path, "create table rows (id integer primary key, name text not null)")
	SCHEMA :: "select group_concat(sql, ' ; ') from sqlite_schema"
	before := look(t, path, SCHEMA)
	testing.expect_value(t, opens(path, proc(app: ^runik.App) {
		list :: proc(caps: ^More_Caps) -> []More {
			return runik.find(&caps.rows, "name", "x")
		}
		runik.table(app, "rows", More)
		runik.route(app, "GET /rows", type_of(list), list)
	}), "table rows has no column note for More.note, and no operation writes the table, so the app does not change it: add the column, or leave out the field")
	testing.expect_value(t, opens(path, proc(app: ^runik.App) {
		runik.table(app, "rows", Row)
		runik.index(app, Row, "name")
		runik.unique(app, Row, "name")
		runik.route(app, "GET /rows", type_of(list_rows), list_rows)
	}), "")
	testing.expect_value(t, look(t, path, SCHEMA), before)
}

// A column has to be spelled as in the contract: SQLite would give it back with the capitals of the file, and
// nobody else knows it by them. The app does not open, and says how to rename it.
@(test)
columns_in_other_capitals :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	path := file_for("column_capitals")
	defer remove_files(path)
	look(t, path, "create table rows (id integer primary key autoincrement, Name text not null); insert into rows values (1, 'x')")
	testing.expect_value(t, opens(path, rows_contract), `table rows, column Name: the contract calls it name. Rename it with: alter table "rows" rename column "Name" to "name"`)
	// A @unique on it does not make it something else.
	testing.expect_value(t, opens(path, unique_names), `table rows, column Name: the contract calls it name. Rename it with: alter table "rows" rename column "Name" to "name"`)
	other := file_for("id_capitals")
	defer remove_files(other)
	look(t, other, "create table Rows (ID integer primary key autoincrement, name text not null)")
	testing.expect_value(t, opens(other, rows_contract), `table rows, column ID: the contract calls it id. Rename it with: alter table "Rows" rename column "ID" to "id"`)
	testing.expect_value(t, look(t, other, "select group_concat(name, ' ') from pragma_table_info('Rows')"), "ID name")
}

// SQLite makes the values of a generated column itself, so an operation cannot write it. When the contract
// names one in a table that operations write, the app does not open, and says which. One that is only read is
// fine.
@(test)
a_generated_column :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	path := file_for("generated")
	defer remove_files(path)
	look(t, path, "create table rows (id integer primary key autoincrement, first text, name text not null generated always as (coalesce(first, 'n')) stored)")
	testing.expect_value(t, opens(path, rows_contract), "table rows, column name: SQLite makes its values itself, and operations write Row.name: leave out the field, or make it a plain column")
	testing.expect_value(t, opens(path, proc(app: ^runik.App) {
		runik.table(app, "rows", Row)
		runik.route(app, "GET /rows", type_of(list_rows), list_rows)
	}), "")
}

// A key that SQLite does not take for the number of the row: `desc`, `int` for `integer`, or one over more columns.
// SQLite then gives a new row no id, so the app does not open, and says how to make the table again.
@(test)
keys_that_are_no_number_of_the_row :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	keys := [?]string {
		"create table rows (id integer primary key desc, name text not null)",
		"create table rows (id int primary key, name text not null)",
		"create table rows (id integer not null, name text not null, primary key (id, name))",
	}
	for key, i in keys {
		path := file_for(fmt.tprintf("keys_%d", i))
		look(t, path, key)
		testing.expect_value(t, opens(path, rows_contract), `table rows, column id: SQLite does not take it for the number of the row, so a new row gets no id, and operations create rows: make the table again with "id" integer primary key autoincrement, and copy the rows over`)
		remove_files(path)
	}

	// Where no operation creates a row, any key will do.
	path := file_for("keys_read")
	defer remove_files(path)
	look(t, path, "create table rows (id bigint not null primary key, name text not null); insert into rows values (7, 'x')")
	nbio.ensure_thread_event_loop()
	app: runik.App
	testing.expect_value(t, runik.open(&app, proc(app: ^runik.App) {
		runik.table(app, "rows", Row)
		runik.route(app, "GET /rows", type_of(list_rows), list_rows)
	}, path), "")
	defer runik.close(&app)
	testing.expect_value(t, suite.show(suite.ask(&app, "GET /rows")), `200 [{"id":7,"name":"x"}]`)
}

// A table that somebody made is found whatever its capitals, and one `without rowid` keeps the app from opening.
@(test)
tables_by_another_spelling :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	path := file_for("spelling")
	defer remove_files(path)
	look(t, path, "create table Rows (id integer primary key autoincrement, name text not null); insert into Rows values (1, 'x')")
	nbio.ensure_thread_event_loop()
	{
		app: runik.App
		testing.expect_value(t, runik.open(&app, rows_contract, path), "")
		testing.expect_value(t, suite.ask(&app, "POST /row").status, 204)
		testing.expect_value(t, suite.show(suite.ask(&app, "GET /rows")), `200 [{"id":1,"name":"x"},{"id":2,"name":"one"}]`)
		runik.close(&app)
	}
	other := file_for("spelling_other")
	defer remove_files(other)
	look(t, other, "create table rows (id integer primary key, name text not null) without rowid")
	testing.expect_value(t, opens(other, rows_contract), "table rows was made `without rowid`, so SQLite gives a new row no id, and the framework cannot tell which rows a request changed: make it again without those words, and copy the rows over")
}

// Two promises of the contract never have one name, though the name of a table and a field may run into each
// other: order and item_name, order_item and name. A plain index that is there already with exactly those
// columns is enough.
@(test)
names_of_indexes :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	path := file_for("index_names")
	defer remove_files(path)
	Order :: struct {
		id:        Row_Id,
		item_name: string,
		at:        i64,
	}
	Item_Id :: distinct runik.Id
	Item :: struct {
		id:   Item_Id,
		name: string,
	}
	Caps :: struct {
		now:    runik.Time,
		orders: runik.Cap(Order, Row_Id, {.Create}, runik.No_Failure),
		items:  runik.Cap(Item, Item_Id, {.Create}, runik.No_Failure),
	}
	look(t, path, "create table \"order\" (id integer primary key autoincrement, item_name text not null, at integer not null); create index their_at on \"order\" (at)")
	nbio.ensure_thread_event_loop()
	app: runik.App
	testing.expect_value(t, runik.open(&app, proc(app: ^runik.App) {
		put :: proc(caps: ^Caps) -> Item_Id {
			return runik.create(&caps.items, Item{name = "same"}).id
		}
		runik.table(app, "order", Order)
		runik.unique(app, Order, "item_name")
		runik.index(app, Order, "at")
		runik.table(app, "order_item", Item)
		runik.unique(app, Item, "name")
		runik.route(app, "POST /put", type_of(put), put)
	}, path), "")
	defer runik.close(&app)
	testing.expect_value(t, suite.ask(&app, "POST /put").status, 200)
	testing.expect_value(t, suite.ask(&app, "POST /put").status, 500)
	testing.expect_value(t, look(t, path, "select group_concat(name, ' ') from (select name from sqlite_schema where type = 'index' order by name)"), "runik_order.item_name_key runik_order_item.name_key their_at")
}

// An app opens only on a file of SQLite, and says what to do when it is not one.
@(test)
what_does_not_open :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	testing.expect_value(t, opens("", suite.contract), "this app keeps its rows in a file of SQLite: set DATABASE_URL to its path, such as notes.db")
	testing.expect_value(t, opens("postgres://me@127.0.0.1/notes", suite.contract), "this app keeps its rows in a file of SQLite: set DATABASE_URL to its path, such as notes.db")
	path := file_for("text")
	defer remove_files(path)
	_ = os.write_entire_file(path, transmute([]byte)string("a note, and no database at all, as somebody may give by mistake"))
	testing.expect_value(t, opens(path, suite.contract), fmt.tprintf("%s cannot be opened: file is not a database", path))
	missing := fmt.tprintf("%s/runik_test_%d_none/notes.db", temporary_folder(), os.get_pid())
	testing.expect_value(t, opens(missing, suite.contract), fmt.tprintf("%s cannot be opened: unable to open database file", missing))
}

// SQL that SQLite does not take keeps the app from opening, and says where it is. A query that was made wrong
// on purpose does not: it says why, and a turn that asks it fails with that.
@(test)
sql_that_sqlite_refuses :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	path := file_for("refused")
	defer remove_files(path)
	WRONG :: "-- A column that is not there.\nselect id,\n  missing\nfrom rows"
	testing.expect_value(t, opens(path, proc(app: ^runik.App) {
		rows_contract(app)
		runik.queries(app, {{name = "wrong.sql", data = transmute([]byte)string(WRONG)}})
	}), "queries/wrong.sql:3: no such column: missing")

	nbio.ensure_thread_event_loop()
	app: runik.App
	testing.expect_value(t, runik.open(&app, proc(app: ^runik.App) {
		rows_contract(app)
		// As caught.odin makes a query wrong: the text of slow.sql with a mistake in it.
		query := new(runik.Query, app.memory)
		query^ = {key = hash_of(WRONG), name = "slow.sql", text = WRONG, wrong = 1}
		app.queries[query.key] = query
	}, path), "")
	defer runik.close(&app)
	wrong := app.queries[hash_of(WRONG)]
	testing.expect_value(t, wrong.refused, "queries/slow.sql:3: no such column: missing")
	turn: runik.Turn
	testing.expect_value(t, by_hand(&app, &turn, route_of(&app, "GET /slow")), runik.Step.Done)
	asked := asks_by_hand(&turn, {verb = .Query, query = wrong, row = type_info_of(i64)})
	testing.expect(t, turn.has_step && turn.step == .Refused && asked.problem == wrong.refused, asked.problem)
	testing.expect_value(t, finish(&turn, false), runik.Step.Done)
}

// A store to try things in is a file in the folder for temporary files while it is open, and nothing of it
// is left after close. One that a program left which did not get to close goes away when the next opens.
@(test)
what_is_left_behind :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	dir := temporary_folder()
	// A program that is gone, found by its number, and one that is there: the first of all programs.
	gone := 0
	for pid := 99_999; pid > 50_000; pid -= 1 {
		if !process_is_there(pid) {
			gone = pid
			break
		}
	}
	testing.expect(t, gone != 0, "every number of a program is in use")
	left := fmt.tprintf("%s/%s%d_3.db", dir, TRY, gone)
	living := fmt.tprintf("%s/%s1_3.db", dir, TRY)
	for name in ([]string{left, fmt.tprintf("%s-wal", left), living}) {
		_ = os.write_entire_file(name, transmute([]byte)string("x"))
	}
	defer os.remove(living)

	nbio.ensure_thread_event_loop()
	app := runik.App {
		tries = true,
	}
	testing.expect_value(t, runik.open(&app, suite.contract, ""), "")
	path := (^Store)(app.held).path
	testing.expect(t, strings.has_prefix(path, dir), path)
	// The file, its log, and what the log is found by.
	parts := [?]string{path, fmt.tprintf("%s-wal", path), fmt.tprintf("%s-shm", path)}
	testing.expect_value(t, suite.ask(&app, "POST /things", suite.Thing{name = "a"}).status, 200)
	for part in parts {
		testing.expect(t, os.exists(part), part)
	}
	runik.close(&app)
	for part in parts {
		testing.expect(t, !os.exists(part), part)
	}
	// A folder that others change meanwhile may not show every file when it is read, and other tests make
	// files there all the time. So the next stores that open get their chance too.
	for _ in 0 ..< 5 {
		if !os.exists(left) && !os.exists(fmt.tprintf("%s-wal", left)) {
			break
		}
		again := runik.App {
			tries = true,
		}
		testing.expect_value(t, runik.open(&again, suite.contract, ""), "")
		runik.close(&again)
	}
	testing.expect(t, !os.exists(left) && !os.exists(fmt.tprintf("%s-wal", left)), "the store of a program that is gone is still there")
	testing.expect(t, os.exists(living), "the store of a program that is there went away")
}

// ---- turns next to each other

@(private = "file")
Row_Id :: distinct runik.Id
@(private = "file")
Row :: struct {
	id:   Row_Id,
	name: string,
}
@(private = "file")
Writes :: struct {
	now:  runik.Time,
	rows: runik.Cap(Row, Row_Id, {.Create}, runik.No_Failure),
}
@(private = "file")
Reads :: struct {
	now:  runik.Time,
	rows: runik.Cap(Row, Row_Id, {.Read}, runik.No_Failure),
}
@(private = "file")
Look_Caps :: struct {
	now:  runik.Time,
	rows: runik.Cap(Row, Row_Id, {.Read}, runik.No_Failure),
	sql:  runik.Sql({.Read}, runik.No_Failure),
}
@(private = "file")
Change_Caps :: struct {
	now:  runik.Time,
	rows: runik.Cap(Row, Row_Id, {.Read, .Update}, runik.No_Failure),
	sql:  runik.Sql({.Read, .Update}, runik.No_Failure),
}

@(private = "file")
Meeting :: struct {
	app:              runik.App,
	half_way, seen:   sync.Sema,
	written, in_time: bool,
}
@(private = "file")
meeting: Meeting

// add_pair stops after its first row until somebody has looked.
@(private = "file")
add_pair :: proc(caps: ^Writes) {
	runik.create(&caps.rows, Row{name = "left"})
	sync.post(&meeting.half_way)
	meeting.in_time = sync.wait_with_timeout(&meeting.seen, 5 * time.Second)
	runik.create(&caps.rows, Row{name = "right"})
}

@(private = "file")
add_row :: proc(caps: ^Writes) {
	runik.create(&caps.rows, Row{name = "one"})
}

@(private = "file")
list_rows :: proc(caps: ^Reads) -> []Row {
	return runik.find(&caps.rows)
}

// Counts for longer than a question may on the thread that serves, and gives the same every time.
@(private = "file")
SLOW :: "with recursive n(i) as (select 1 union all select i + 1 from n where i < 1000000) select count(*) from n"
// Changes the rows after it counted for longer than a change may take.
@(private = "file")
SLOW_CHANGE :: "update rows set name = name || '!' where id > (with recursive n(i) as (select 1 union all select i + 1 from n where i < 1000000000) select count(*) from n)"
// What 'now' is depends on when somebody asks.
@(private = "file")
DAYS :: "select date(name) from rows order by id"

@(private = "file")
rows_contract :: proc(app: ^runik.App) {
	slow :: proc(caps: ^Look_Caps) -> []i64 {
		return runik.query(&caps.sql, SLOW, i64)
	}
	slow_change :: proc(caps: ^Change_Caps) -> i64 {
		return i64(runik.execute(&caps.sql, SLOW_CHANGE))
	}
	days :: proc(caps: ^Look_Caps) -> []string {
		return runik.query(&caps.sql, DAYS, string)
	}
	runik.table(app, "rows", Row)
	runik.route(app, "POST /pair", type_of(add_pair), add_pair)
	runik.route(app, "GET /rows", type_of(list_rows), list_rows)
	runik.route(app, "POST /row", type_of(add_row), add_row)
	runik.route(app, "GET /slow", type_of(slow), slow)
	runik.route(app, "POST /slow", type_of(slow_change), slow_change)
	runik.route(app, "GET /days", type_of(days), days)
	runik.queries(app, {
		{name = "slow.sql", data = transmute([]byte)string(SLOW)},
		{name = "slow_change.sql", data = transmute([]byte)string(SLOW_CHANGE)},
		{name = "days.sql", data = transmute([]byte)string(DAYS)},
	})
}

@(private = "file")
route_of :: proc(app: ^runik.App, pattern: string) -> int {
	for r, i in app.routes {
		if r.pattern == pattern {
			return i
		}
	}
	panic(pattern)
}

// A turn that is still writing keeps nobody waiting who reads, and nobody sees half of it.
@(test)
a_turn_is_seen_when_it_is_over :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	path := file_for("seen")
	defer remove_files(path)
	nbio.ensure_thread_event_loop()
	meeting = {}
	testing.expect_value(t, runik.open(&meeting.app, rows_contract, path), "")
	writer := thread.create_and_start(proc() {
		nbio.ensure_thread_event_loop()
		meeting.written = suite.ask(&meeting.app, "POST /pair").status == 204
		free_all(context.temp_allocator)
	})
	testing.expect(t, sync.wait_with_timeout(&meeting.half_way, 10 * time.Second))
	testing.expect_value(t, suite.show(suite.ask(&meeting.app, "GET /rows")), "200 []")
	sync.post(&meeting.seen)
	thread.join(writer)
	thread.destroy(writer)
	testing.expect(t, meeting.written && meeting.in_time)
	testing.expect_value(t, suite.show(suite.ask(&meeting.app, "GET /rows")), `200 [{"id":1,"name":"left"},{"id":2,"name":"right"}]`)
	runik.close(&meeting.app)
}

// read_twice reads the rows, waits until somebody has added one, and reads them again.
@(private = "file")
moment: Meeting

@(private = "file")
read_twice :: proc(caps: ^Reads) -> [][]Row {
	views := make([][]Row, 2)
	views[0] = runik.find(&caps.rows)
	sync.post(&moment.half_way)
	moment.in_time = sync.wait_with_timeout(&moment.seen, 5 * time.Second)
	views[1] = runik.find(&caps.rows)
	return views
}

// Every question of a turn that reads sees the same moment, also when a change is saved between two of them.
@(test)
a_turn_reads_one_moment :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	path := file_for("moment")
	defer remove_files(path)
	nbio.ensure_thread_event_loop()
	moment = {}
	testing.expect_value(t, runik.open(&moment.app, proc(app: ^runik.App) {
		rows_contract(app)
		runik.route(app, "GET /twice", type_of(read_twice), read_twice)
	}, path), "")
	testing.expect_value(t, suite.ask(&moment.app, "POST /row").status, 204)
	reader := thread.create_and_start(proc() {
		nbio.ensure_thread_event_loop()
		answer := suite.ask(&moment.app, "GET /twice")
		moment.written = answer.response == `[[{"id":1,"name":"one"}],[{"id":1,"name":"one"}]]`
		free_all(context.temp_allocator)
	})
	testing.expect(t, sync.wait_with_timeout(&moment.half_way, 10 * time.Second))
	testing.expect_value(t, suite.ask(&moment.app, "POST /row").status, 204)
	sync.post(&moment.seen)
	thread.join(reader)
	thread.destroy(reader)
	testing.expect(t, moment.written && moment.in_time, "the second question saw another moment than the first")
	testing.expect_value(t, suite.ids(suite.ask(&moment.app, "GET /rows")), "200 1 2")
	runik.close(&moment.app)
}

// An app that only reads a table that is not its own leaves it as it is.
@(test)
an_app_that_only_reads :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	path := file_for("reads")
	defer remove_files(path)
	SCHEMA :: "select group_concat(type || ' ' || name || ' ' || coalesce(sql, '-'), ', ') from sqlite_schema"
	look(t, path, "create table rows (id integer primary key, name text not null, seen integer); insert into rows values (3, 'there before', null)")
	before := look(t, path, SCHEMA)
	nbio.ensure_thread_event_loop()
	app: runik.App
	testing.expect_value(t, runik.open(&app, proc(app: ^runik.App) {
		runik.table(app, "rows", Row)
		runik.route(app, "GET /rows", type_of(list_rows), list_rows)
	}, path), "")
	defer runik.close(&app)
	testing.expect_value(t, suite.show(suite.ask(&app, "GET /rows")), `200 [{"id":3,"name":"there before"}]`)
	testing.expect_value(t, look(t, path, SCHEMA), before)
}

// by_hand begins a turn as if its handler ran in the sandbox: nothing waits for an answer, so one thread can
// have many of them. When a step has to wait, its answer is left in turn.step.
@(private = "file")
by_hand :: proc(app: ^runik.App, turn: ^runik.Turn, route: int) -> runik.Step {
	turn^ = {
		app    = app,
		route  = &app.routes[route],
		order  = app.routes[route].order,
		now    = 1,
		memory = context.allocator,
		home   = nbio.current_thread_event_loop(),
		begun  = true,
		phase  = .Asks,
		blocks = true,
	}
	return begin(turn)
}

@(private = "file")
asks_by_hand :: proc(turn: ^runik.Turn, q: runik.Ask) -> ^runik.Ask {
	turn.has_step = false
	asked := new_clone(q)
	if step := ask(turn, asked); step != .Waits {
		turn.step, turn.has_step = step, true
	}
	return asked
}

// tick_until lets the event loop go on until something is true, for at most 10 seconds.
@(private = "file")
tick_until :: proc(is_true: ^bool) -> bool {
	for start := time.tick_now(); !is_true^ && time.tick_since(start) < 10 * time.Second; {
		nbio.tick(10 * time.Millisecond)
	}
	return is_true^
}

// A question that needs more than its budget on the thread that serves starts again on a thread for slow
// questions. Meanwhile the thread that brought it answers others at once.
@(test)
a_slow_question_holds_up_nobody :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	path := file_for("slow")
	defer remove_files(path)
	nbio.ensure_thread_event_loop()
	// Patient enough for a machine that is busy with other things: this is not about patience.
	app := runik.App {
		patience = 30 * time.Second,
	}
	testing.expect_value(t, runik.open(&app, rows_contract, path), "")
	defer runik.close(&app)
	testing.expect_value(t, suite.ask(&app, "POST /row").status, 204)

	slow: runik.Turn
	testing.expect_value(t, by_hand(&app, &slow, route_of(&app, "GET /slow")), runik.Step.Done)
	q := runik.Ask{verb = .Query, query = app.queries[hash_of(SLOW)], row = type_info_of(i64)}
	asks_by_hand(&slow, q)
	testing.expect(t, slow.has_step && slow.step == .Again, "the question did not stop at its budget")
	// It starts again from nothing, and waits for a thread of its own.
	slow.has_step = false
	testing.expect_value(t, begin(&slow), runik.Step.Waits)
	testing.expect(t, tick_until(&slow.has_step))
	testing.expect_value(t, slow.step, runik.Step.Done)
	answer := asks_by_hand(&slow, q)
	testing.expect(t, !slow.has_step, "the slow question was answered on the thread that serves")

	quick: runik.Turn
	started := time.tick_now()
	testing.expect_value(t, by_hand(&app, &quick, route_of(&app, "GET /rows")), runik.Step.Done)
	rows := asks_by_hand(&quick, {verb = .Find, row = type_info_of(Row), table = app.tables[0], field = runik.EVERY_ROW, limit = 10})
	testing.expect(t, quick.has_step && quick.step == .Done)
	testing.expect_value(t, len(rows.rows), 1)
	testing.expect_value(t, finish(&quick, true), runik.Step.Done)
	took := time.tick_since(started)
	testing.expect(t, took < 100 * time.Millisecond, fmt.tprint("a quick question waited", took))

	testing.expect(t, tick_until(&slow.has_step))
	testing.expect_value(t, slow.step, runik.Step.Done)
	testing.expect(t, len(answer.rows) == 1 && (^i64)(answer.rows[0])^ == 1_000_000)
	testing.expect_value(t, finish(&slow, true), runik.Step.Done)
	// A handler in this program gets the same, and the thread for slow questions is free again.
	testing.expect_value(t, suite.show(suite.ask(&app, "GET /slow")), "200 [1000000]")
}

@(private = "file")
hash_of :: proc(text: string) -> u64 {
	return statement_of(text).key
}

// A change that takes longer than a change may is stopped, and fails. The turns that changed rows meanwhile
// lose nothing: each that heard 204 is saved, and each starts again that shared a transaction with it.
@(test)
a_slow_change_is_stopped :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	path := file_for("slow_change")
	defer remove_files(path)
	nbio.ensure_thread_event_loop()
	Shared :: struct {
		app:      runik.App,
		stop:     bool,
		saved:    int,
		other:    int,
	}
	@(static) shared: Shared
	shared = {}
	testing.expect_value(t, runik.open(&shared.app, rows_contract, path), "")
	defer runik.close(&shared.app)
	workers: [4]^thread.Thread
	for &worker in workers {
		worker = thread.create_and_start(proc() {
			nbio.ensure_thread_event_loop()
			for !sync.atomic_load(&shared.stop) {
				status := suite.ask(&shared.app, "POST /row").status
				sync.atomic_add(&shared.saved if status == 204 else &shared.other, 1)
				free_all(context.temp_allocator)
			}
		})
	}
	started := time.tick_now()
	slow := suite.ask(&shared.app, "POST /slow")
	took := time.tick_since(started)
	// The others go on after it.
	after := sync.atomic_load(&shared.saved)
	for waited := time.tick_now(); sync.atomic_load(&shared.saved) < after + 5 && time.tick_since(waited) < 5 * time.Second; {
		time.sleep(time.Millisecond)
	}
	went_on := sync.atomic_load(&shared.saved) - after
	sync.atomic_store(&shared.stop, true)
	for worker in workers {
		thread.join(worker)
		thread.destroy(worker)
	}
	testing.expect_value(t, slow.status, 500)
	testing.expect(t, strings.contains(slow.fault, "queries/slow_change.sql: it took longer than 1s, and every other change waits for it"), slow.fault)
	testing.expect(t, took < 3 * time.Second, fmt.tprint("the change was stopped after", took))
	testing.expect_value(t, shared.other, 0)
	testing.expect(t, went_on >= 5, fmt.tprint("only", went_on, "rows were added after the change was stopped"))
	testing.expect_value(t, look(t, path, "select count(*), count(*) filter (where name like '%!') from rows"), fmt.tprintf("%d 0", shared.saved))
}

// hold writes a row and keeps the writer until somebody has looked.
@(private = "file")
holding: Meeting

@(private = "file")
hold :: proc(caps: ^Writes) {
	runik.create(&caps.rows, Row{name = "held"})
	sync.post(&holding.half_way)
	holding.in_time = sync.wait_with_timeout(&holding.seen, 5 * time.Second)
}

// A change waits for the writer at most as long as the app is patient, and at most MOST_WAITING of them wait.
// The others hear 503 at once, and nothing of them is in the file. Nobody hears anything after that.
@(test)
the_queue_for_the_writer_ends :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	path := file_for("writer_queue")
	defer remove_files(path)
	nbio.ensure_thread_event_loop()
	holding = {}
	holding.app.patience = 300 * time.Millisecond
	testing.expect_value(t, runik.open(&holding.app, proc(app: ^runik.App) {
		rows_contract(app)
		runik.route(app, "POST /hold", type_of(hold), hold)
	}, path), "")
	defer runik.close(&holding.app)
	holder := thread.create_and_start(proc() {
		nbio.ensure_thread_event_loop()
		holding.written = suite.ask(&holding.app, "POST /hold").status == 204
		free_all(context.temp_allocator)
	})
	testing.expect(t, sync.wait_with_timeout(&holding.half_way, 10 * time.Second))

	started := time.tick_now()
	testing.expect_value(t, suite.show(suite.ask(&holding.app, "POST /row")), `503 {"error":"unavailable","message":"the database cannot be reached"}`)
	took := time.tick_since(started)
	testing.expect(t, took >= 300 * time.Millisecond && took < 2 * time.Second, fmt.tprint("a change waited", took))

	turns := make([]runik.Turn, MOST_WAITING + 1)
	for &turn in turns[:MOST_WAITING] {
		testing.expect_value(t, by_hand(&holding.app, &turn, route_of(&holding.app, "POST /row")), runik.Step.Waits)
	}
	testing.expect_value(t, by_hand(&holding.app, &turns[MOST_WAITING], route_of(&holding.app, "POST /row")), runik.Step.Lost)
	for &turn in turns[:MOST_WAITING] {
		testing.expect(t, tick_until(&turn.has_step))
		testing.expect_value(t, turn.step, runik.Step.Lost)
	}

	sync.post(&holding.seen)
	thread.join(holder)
	thread.destroy(holder)
	// The holder had the writer for longer than a change may, so nothing of it is saved either.
	testing.expect(t, !holding.written && holding.in_time)
	testing.expect_value(t, look(t, path, "select count(*) from rows"), "0")
	// The next one gets through. A disk can be so busy that it takes longer than the app is patient here, and then it asks again.
	status := 0
	for since := time.tick_now(); status != 204 && time.tick_since(since) < 10 * time.Second; {
		status = suite.ask(&holding.app, "POST /row").status
	}
	testing.expect_value(t, status, 204)
}

// A turn waits for a thread for slow questions at most as long as the app is patient, and then hears 503.
@(test)
the_queue_for_slow_questions_ends :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	path := file_for("slow_queue")
	defer remove_files(path)
	nbio.ensure_thread_event_loop()
	app := runik.App {
		patience = 300 * time.Millisecond,
	}
	testing.expect_value(t, runik.open(&app, rows_contract, path), "")
	defer runik.close(&app)
	q := runik.Ask{verb = .Query, query = app.queries[hash_of(SLOW)], row = type_info_of(i64)}
	// make_slow lets a turn find out that it is slow, and has it wait for a thread of its own.
	make_slow :: proc(t: ^testing.T, app: ^runik.App, turn: ^runik.Turn, q: runik.Ask) {
		testing.expect_value(t, by_hand(app, turn, route_of(app, "GET /slow")), runik.Step.Done)
		asks_by_hand(turn, q)
		testing.expect(t, turn.has_step && turn.step == .Again)
		turn.has_step = false
		testing.expect_value(t, begin(turn), runik.Step.Waits)
	}
	// Both threads have a turn, which asks nothing for now.
	holders: [SLOW_THREADS]runik.Turn
	for &holder in holders {
		make_slow(t, &app, &holder, q)
		testing.expect(t, tick_until(&holder.has_step))
		testing.expect_value(t, holder.step, runik.Step.Done)
	}
	waiter: runik.Turn
	started := time.tick_now()
	make_slow(t, &app, &waiter, q)
	testing.expect(t, tick_until(&waiter.has_step))
	took := time.tick_since(started)
	testing.expect_value(t, waiter.step, runik.Step.Lost)
	testing.expect(t, took >= 300 * time.Millisecond && took < 2 * time.Second, fmt.tprint("a slow turn waited", took))
	for &holder in holders {
		testing.expect_value(t, finish(&holder, true), runik.Step.Done)
	}
	// Then a thread is free again.
	make_slow(t, &app, &waiter, q)
	testing.expect(t, tick_until(&waiter.has_step))
	testing.expect_value(t, waiter.step, runik.Step.Done)
	testing.expect_value(t, finish(&waiter, true), runik.Step.Done)
}

// Counts to ?1.
@(private = "file")
COUNT_TO :: "with recursive n(i) as (select 1 union all select i + 1 from n where i < ?1) select count(*) from n"
// Changes every row, after it counted to ?1.
@(private = "file")
CHANGE_AFTER :: "update rows set name = name || '.' where id > 0 and (with recursive n(i) as (select 1 union all select i + 1 from n where i < ?1) select count(*) from n) > 0"

@(private = "file")
busy_contract :: proc(app: ^runik.App) {
	// Many questions, each of them shorter than the app is patient.
	count_long :: proc(caps: ^Look_Caps) -> i64 {
		sum: i64
		for _ in 0 ..< 400 {
			for n in runik.query(&caps.sql, COUNT_TO, i64, i64(200_000)) {
				sum += n
			}
		}
		return sum
	}
	count :: proc(caps: ^Look_Caps) -> []i64 {
		return runik.query(&caps.sql, COUNT_TO, i64, i64(200_000))
	}
	change_long :: proc(caps: ^Change_Caps) -> i64 {
		sum: i64
		for _ in 0 ..< 30 {
			sum += i64(runik.execute(&caps.sql, CHANGE_AFTER, i64(1_000_000)))
		}
		return sum
	}
	runik.table(app, "rows", Row)
	runik.route(app, "POST /row", type_of(add_row), add_row)
	runik.route(app, "GET /count/long", type_of(count_long), count_long)
	runik.route(app, "GET /count", type_of(count), count)
	runik.route(app, "POST /change/long", type_of(change_long), change_long)
	runik.queries(app, {{name = "count.sql", data = transmute([]byte)string(COUNT_TO)}, {name = "change.sql", data = transmute([]byte)string(CHANGE_AFTER)}})
}

// One thread that serves a thousand clients, which ask again each time they hear 503, while a turn holds the
// writer. Neither waits for the other: the thread goes on serving.
@(test)
the_writer_never_holds_up_a_thread :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	path := file_for("held_up")
	defer remove_files(path)
	Shared :: struct {
		app:   runik.App,
		done:  sync.Sema,
		turns: int,
	}
	@(static) shared: Shared
	shared = {}
	nbio.ensure_thread_event_loop()
	shared.app.patience = 300 * time.Millisecond
	testing.expect_value(t, runik.open(&shared.app, rows_contract, path), "")
	holder := new(runik.Turn)
	testing.expect_value(t, by_hand(&shared.app, holder, route_of(&shared.app, "POST /row")), runik.Step.Waits)
	testing.expect(t, tick_until(&holder.has_step))
	server := thread.create_and_start(proc() {
		context.allocator = context.temp_allocator
		nbio.ensure_thread_event_loop()
		turns := make([]runik.Turn, 1000)
		route := route_of(&shared.app, "POST /row")
		for &turn in turns {
			by_hand(&shared.app, &turn, route)
		}
		for start := time.tick_now(); time.tick_since(start) < 2 * time.Second; {
			nbio.tick(5 * time.Millisecond)
			for &turn in turns {
				if turn.has_step {
					sync.atomic_add(&shared.turns, 1)
					by_hand(&shared.app, &turn, route)
				}
			}
		}
		// The loop of this thread ends with it, so the last ones are waited for.
		for &turn in turns {
			for !turn.has_step {
				nbio.tick(5 * time.Millisecond)
			}
		}
		runik.leave_thread(&shared.app)
		sync.post(&shared.done)
	})
	if !testing.expectf(t, sync.wait_with_timeout(&shared.done, 20 * time.Second), "the thread that serves hangs after %d turns", sync.atomic_load(&shared.turns)) {
		os.exit(1) // neither the thread nor the app can be ended any more
	}
	thread.join(server)
	thread.destroy(server)
	testing.expect(t, sync.atomic_load(&shared.turns) >= 1000)
	// It had the writer for longer than a change may, so nothing of it is saved.
	holder.phase = .Ends
	testing.expect_value(t, finish(holder, true), runik.Step.Refused)
	runik.close(&shared.app)
	testing.expect_value(t, look(t, path, "select count(*) from rows"), "0")
}

// A turn that waits for a thread for slow questions hears 503 when the app has been patient long enough, also
// while the thread goes from one question of another turn to the next.
@(test)
a_wait_for_a_slow_thread_ends_in_time :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	path := file_for("slow_wait")
	defer remove_files(path)
	nbio.ensure_thread_event_loop()
	@(static) app: runik.App
	app = {patience = 2 * time.Second}
	testing.expect_value(t, runik.open(&app, busy_contract, path), "")
	defer runik.close(&app)
	holders: [SLOW_THREADS]^thread.Thread
	for &holder in holders {
		holder = thread.create_and_start(proc() {
			nbio.ensure_thread_event_loop()
			suite.ask(&app, "GET /count/long")
			free_all(context.temp_allocator)
		})
	}
	// Such a thread opens the file for the first turn that it gets.
	for &slow in (^Store)(app.held).slow_threads {
		for start := time.tick_now(); sync.atomic_load(&slow.conn.db) == nil && time.tick_since(start) < 20 * time.Second; {
			time.sleep(time.Millisecond)
		}
	}
	started := time.tick_now()
	waiter := suite.ask(&app, "GET /count")
	took := time.tick_since(started)
	for holder in holders {
		thread.join(holder)
		thread.destroy(holder)
	}
	testing.expect_value(t, waiter.status, 503)
	testing.expect(t, took < 3500 * time.Millisecond, fmt.tprint("a turn waited", took, "for a slow thread"))
}

// A turn that changes rows has the writer for a second, however many questions it asks. Then it fails, and the
// next one gets the writer.
@(test)
a_turn_has_the_writer_for_a_second :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	path := file_for("long_change")
	defer remove_files(path)
	nbio.ensure_thread_event_loop()
	Shared :: struct {
		app:  runik.App,
		long: suite.Answer,
		took: time.Duration,
	}
	@(static) shared: Shared
	shared = {}
	testing.expect_value(t, runik.open(&shared.app, busy_contract, path), "")
	defer runik.close(&shared.app)
	testing.expect_value(t, suite.ask(&shared.app, "POST /row").status, 204)
	long := thread.create_and_start(proc() {
		nbio.ensure_thread_event_loop()
		started := time.tick_now()
		shared.long = suite.ask(&shared.app, "POST /change/long")
		shared.long.fault = strings.clone(shared.long.fault, context.allocator)
		shared.took = time.tick_since(started)
	})
	time.sleep(200 * time.Millisecond)
	testing.expect_value(t, suite.ask(&shared.app, "POST /row").status, 204)
	thread.join(long)
	thread.destroy(long)
	testing.expect_value(t, shared.long.status, 500)
	testing.expect(t, strings.contains(shared.long.fault, "queries/change.sql: it took longer than 1s, and every other change waits for it"), shared.long.fault)
	testing.expect(t, shared.took < 3 * time.Second, fmt.tprint("the turn had the writer for", shared.took))
	testing.expect_value(t, look(t, path, "select group_concat(name, ' ') from rows"), "one one")
}

// Many clients ask for the same unique value at the same moment, from two programs on one file. One gets it,
// every other hears that it is taken, and each program sees what the other saved.
@(test)
two_programs_on_one_file :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	path := file_for("two")
	defer remove_files(path)
	nbio.ensure_thread_event_loop()
	Shared :: struct {
		apps:     [2]runik.App,
		started:  sync.Barrier,
		lock:     sync.Mutex,
		statuses: [dynamic]int,
	}
	@(static) shared: Shared
	shared = {}
	shared.statuses = make([dynamic]int)
	CLIENTS :: 16
	for &app in shared.apps {
		// Patient enough for a machine that is busy with other things: this is not about patience.
		app.patience = 30 * time.Second
		testing.expect_value(t, runik.open(&app, suite.contract, path), "")
	}
	sync.barrier_init(&shared.started, CLIENTS)
	clients: [CLIENTS]^thread.Thread
	for &client, i in clients {
		client = thread.create_and_start_with_poly_data(i, proc(i: int) {
			nbio.ensure_thread_event_loop()
			app := &shared.apps[i % 2]
			sync.barrier_wait(&shared.started)
			status := suite.ask(app, "POST /tags", suite.Tag{name = "hot", thing = suite.Thing_Id(i)}).status
			for j in 0 ..< 10 {
				suite.ask(app, "POST /things", suite.Thing{name = fmt.tprintf("%d %d", i, j)})
			}
			sync.guard(&shared.lock)
			append(&shared.statuses, status)
			free_all(context.temp_allocator)
		})
	}
	for client in clients {
		thread.join(client)
		thread.destroy(client)
	}
	taken := 0
	for status in shared.statuses {
		taken += int(status == 409)
	}
	testing.expect_value(t, len(shared.statuses), CLIENTS)
	testing.expect_value(t, taken, CLIENTS - 1)
	for &app in shared.apps {
		testing.expect_value(t, strings.count(suite.ask(&app, "POST /things/find", suite.Find{limit = 1000}).response, `{"id":`), CLIENTS * 10)
	}
	for &app in shared.apps {
		runik.close(&app)
	}
	testing.expect_value(t, look(t, path, "select count(*), count(distinct id) from tags"), "1 1")
	testing.expect_value(t, look(t, path, "select count(distinct id), max(id) from things"), fmt.tprintf("%d %d", CLIENTS * 10, CLIENTS * 10))
}

// When the file cannot take the change, the client hears 503 and nothing of the turn is saved. Then the next
// one is saved again.
@(test)
a_file_that_is_full :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	path := file_for("full")
	defer remove_files(path)
	nbio.ensure_thread_event_loop()
	app: runik.App
	testing.expect_value(t, runik.open(&app, suite.contract, path), "")
	defer runik.close(&app)
	store := (^Store)(app.held)
	testing.expect_value(t, suite.ask(&app, "POST /things", suite.Thing{name = "a"}).status, 200)
	full :: proc(store: ^Store, pages: string) {
		sync.guard(&store.writing)
		script(&store.writer, fmt.tprintf("pragma max_page_count = %s", pages))
	}
	full(store, look(t, path, "pragma page_count"))
	big := suite.ask(&app, "POST /things", suite.Thing{name = strings.repeat("x", 100_000)})
	testing.expect_value(t, suite.show(big), `503 {"error":"unavailable","message":"the database did not answer"}`)
	full(store, "1000000")
	testing.expect_value(t, suite.ids(suite.ask(&app, "POST /things", suite.Thing{name = "b"})), "200 2")
	testing.expect_value(t, suite.all(&app), "200 1 2")
}

// Another program holds the file for longer than the app waits. A change hears 503, reading goes on, and once
// the file is free again, changes are saved again.
@(test)
a_file_that_is_held :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	path := file_for("held")
	defer remove_files(path)
	nbio.ensure_thread_event_loop()
	app := runik.App {
		patience = 200 * time.Millisecond,
	}
	testing.expect_value(t, runik.open(&app, rows_contract, path), "")
	defer runik.close(&app)
	testing.expect_value(t, suite.ask(&app, "POST /row").status, 204)
	other: ^sq.DB
	testing.expect_value(t, sq.open_v2(strings.clone_to_cstring(path), &other, {.READWRITE}, nil), sq.Result.OK)
	defer sq.close_v2(other)
	testing.expect_value(t, sq.exec(other, "begin immediate", nil, nil, nil), sq.Result.OK)
	testing.expect_value(t, suite.show(suite.ask(&app, "POST /row")), `503 {"error":"unavailable","message":"the database cannot be reached"}`)
	testing.expect_value(t, suite.ids(suite.ask(&app, "GET /rows")), "200 1")
	testing.expect_value(t, sq.exec(other, "commit", nil, nil, nil), sq.Result.OK)
	testing.expect_value(t, suite.ask(&app, "POST /row").status, 204)
	testing.expect_value(t, suite.ids(suite.ask(&app, "GET /rows")), "200 1 2")
}

// A statement that is read for the first time when the time of its question is over is stopped, which says
// nothing about the statement: it is read again the next time.
@(test)
a_statement_read_when_the_time_is_over :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	path := file_for("read_late")
	defer remove_files(path)
	app: runik.App
	testing.expect_value(t, runik.open(&app, rows_contract, path), "")
	defer runik.close(&app)
	// Enough tables that reading what is in the file takes more than a thousand steps of SQLite.
	b := strings.builder_make()
	for i in 0 ..< 400 {
		fmt.sbprintf(&b, "create table more_%d (a);", i)
	}
	look(t, path, strings.to_string(b))
	conn: Conn
	testing.expect_value(t, open_conn(&conn, (^Store)(app.held), false), "")
	defer close_conn(&conn)
	READ :: "select name from rows"
	conn.until = time.tick_add(time.tick_now(), -time.Second)
	found, _ := prepared(&conn, nil, 0, statement_of(READ), nil)
	testing.expect(t, found == nil && conn.stopped, "a statement that was stopped is remembered")
	conn.until, conn.stopped = {}, false
	found, _ = prepared(&conn, nil, 0, statement_of(READ), nil)
	testing.expect(t, found != nil && found.problem == "", found.problem if found != nil else "")
}

// A connection that cannot read the file for a moment, here because another program holds all of it, says
// that nobody is at fault, and remembers nothing of it: the statement is read once the file is there again.
@(test)
a_file_that_cannot_be_read_for_a_moment :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	path, other := file_for("unreadable"), file_for("unreadable_other")
	defer remove_files(path)
	defer remove_files(other)
	app: runik.App
	testing.expect_value(t, runik.open(&app, rows_contract, path), "")
	defer runik.close(&app)
	// A file without a log, where one that writes keeps everybody else from reading.
	look(t, other, "create table rows (id integer primary key, name text not null)")
	conn := Conn {
		store      = (^Store)(app.held),
		statements = make(map[Statement_Key]^Prepared, runtime.heap_allocator()),
	}
	testing.expect_value(t, sq.open_v2(strings.clone_to_cstring(other), &conn.db, {.READWRITE}, nil), sq.Result.OK)
	defer close_conn(&conn)
	holder: ^sq.DB
	testing.expect_value(t, sq.open_v2(strings.clone_to_cstring(other), &holder, {.READWRITE}, nil), sq.Result.OK)
	defer sq.close_v2(holder)
	testing.expect_value(t, sq.exec(holder, "begin exclusive", nil, nil, nil), sq.Result.OK)
	READ :: "select name from rows"
	found, lost := prepared(&conn, nil, 0, statement_of(READ), nil)
	testing.expect(t, found == nil && strings.has_suffix(lost, ": database is locked"), lost)
	testing.expect_value(t, sq.exec(holder, "commit", nil, nil, nil), sq.Result.OK)
	found, lost = prepared(&conn, nil, 0, statement_of(READ), nil)
	testing.expect(t, found != nil && found.problem == "" && lost == "", found.problem if found != nil else lost)
}

// SQL gets no value that could not be read back: half a letter, or a number that JSON does not have. The turn
// fails, and the row stays as it was.
@(test)
values_that_could_not_be_read_back :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	path := file_for("unreadable_values")
	defer remove_files(path)
	nbio.ensure_thread_event_loop()
	RENAME :: "update rows set name = ?2 where id = ?1"
	WEIGH :: "update rows set name = 'heavy' where id = ?1 and ?2 > 0"
	Value :: struct {
		id:     Row_Id,
		name:   string,
		weight: f64,
	}
	app: runik.App
	testing.expect_value(t, runik.open(&app, proc(app: ^runik.App) {
		cut :: proc(caps: ^Change_Caps, input: Value) {
			_ = runik.execute(&caps.sql, RENAME, input.id, input.name[:4])
		}
		weigh :: proc(caps: ^Change_Caps, input: Value) {
			zero := input.weight - input.weight
			_ = runik.execute(&caps.sql, WEIGH, input.id, zero / zero)
		}
		rows_contract(app)
		runik.route(app, "POST /cut", type_of(cut), cut)
		runik.route(app, "POST /weigh", type_of(weigh), weigh)
		runik.queries(app, {{name = "rename.sql", data = transmute([]byte)string(RENAME)}, {name = "weigh.sql", data = transmute([]byte)string(WEIGH)}})
	}, path), "")
	defer runik.close(&app)
	testing.expect_value(t, suite.ask(&app, "POST /row").status, 204)
	cut := suite.ask(&app, "POST /cut", Value{id = 1, name = "สวัสดี"})
	testing.expect_value(t, cut.status, 500)
	testing.expect(t, strings.contains(cut.fault, "queries/rename.sql: $2 holds something that could not be read back"), cut.fault)
	weigh := suite.ask(&app, "POST /weigh", Value{id = 1, weight = 1})
	testing.expect_value(t, weigh.status, 500)
	testing.expect(t, strings.contains(weigh.fault, "queries/weigh.sql: $2 holds something that could not be read back"), weigh.fault)
	testing.expect_value(t, suite.show(suite.ask(&app, "GET /rows")), `200 [{"id":1,"name":"one"}]`)
}

// A foreign key that somebody else made, and that the file checks only at the end of the transaction. The turn
// that breaks it fails, and those that are saved together with it are saved. Surely nothing of it is saved, so nobody who
// listens has to come back for it.
@(test)
a_foreign_key_checked_at_the_end :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	path := file_for("deferred")
	defer remove_files(path)
	nbio.ensure_thread_event_loop()
	look(t, path, "create table parents (id integer primary key); insert into parents values (1); create table children (id integer primary key autoincrement, parent integer not null references parents (id) deferrable initially deferred)")
	Child :: struct {
		id:     runik.Id,
		parent: i64,
	}
	Parent :: struct {
		id: runik.Id,
	}
	Added :: struct {
		parent: i64,
	}
	Adds_And_Tells :: struct {
		now:   runik.Time,
		rows:  runik.Cap(Child, runik.Id, {.Create}, runik.No_Failure),
		added: runik.Tell(Added),
	}
	Nothing :: struct {
		now: runik.Time,
	}
	Shared :: struct {
		app:          runik.App,
		stop:         bool,
		saved, other: int,
	}
	@(static) shared: Shared
	shared = {}
	testing.expect_value(t, runik.open(&shared.app, proc(app: ^runik.App) {
		add :: proc(caps: ^Adds_And_Tells, input: Child) -> Child {
			if input.parent == 99 {
				runik.tell(&caps.added, Added{input.parent})
			}
			return runik.create(&caps.rows, input)
		}
		listen :: proc(caps: ^Nothing) -> bool {return true}
		runik.table(app, "children", Child)
		runik.table(app, "parents", Parent)
		runik.route(app, "GET /children", type_of(listen), listen, hears = {Added})
		runik.route(app, "POST /children", type_of(add), add)
	}, path), "")
	defer runik.close(&shared.app)
	hub := live.make_hub()
	defer live.close_hub(&hub)
	defer live.forget_all()
	shared.app.hub = &hub
	listens: live.Seat
	live.sit_down(&hub, &listens, "0")
	defer live.stand_up(&listens)
	writers: [8]^thread.Thread
	for &writer in writers {
		writer = thread.create_and_start(proc() {
			nbio.ensure_thread_event_loop()
			for !sync.atomic_load(&shared.stop) {
				status := suite.ask(&shared.app, "POST /children", Child{parent = 1}).status
				sync.atomic_add(&shared.saved if status == 200 else &shared.other, 1)
				free_all(context.temp_allocator)
			}
		})
	}
	wrong: [20]int
	for &status in wrong {
		status = suite.ask(&shared.app, "POST /children", Child{parent = 99}).status
	}
	sync.atomic_store(&shared.stop, true)
	for writer in writers {
		thread.join(writer)
		thread.destroy(writer)
	}
	for status in wrong {
		testing.expect_value(t, status, 503)
	}
	testing.expect_value(t, shared.other, 0)
	testing.expect_value(t, look(t, path, "select count(*), count(*) filter (where parent = 99) from children"), fmt.tprintf("%d 0", shared.saved))
	nbio.tick(0)
	testing.expect_value(t, listens.late, 0)
	testing.expect_value(t, len(listens.kept), 0)
}

// ---- what a parameter is compared with

// Gen writes a condition at random, with parameters that are given what they are compared with.
@(private = "file")
Gen :: struct {
	b:     strings.Builder,
	kinds: [dynamic]bool, // what each parameter is: text or a number
	depth: int,
}

@(private = "file")
param :: proc(g: ^Gen, text: bool) {
	if len(g.kinds) > 0 && rand.int_max(3) == 0 {
		for kind, i in g.kinds {
			if kind == text {
				fmt.sbprintf(&g.b, "?%d", i + 1)
				return
			}
		}
	}
	append(&g.kinds, text)
	fmt.sbprintf(&g.b, "?%d", len(g.kinds))
}

@(private = "file")
put :: proc(g: ^Gen, s: string) {
	strings.write_string(&g.b, s)
}

@(private = "file")
expr :: proc(g: ^Gen, text: bool) {
	g.depth += 1
	defer g.depth -= 1
	if g.depth > 4 || rand.int_max(5) < 2 {
		switch rand.int_max(3) {
		case 0:
			param(g, text)
		case 1:
			put(g, rand.choice([]string{"name", "note", "kind"}) if text else rand.choice([]string{"size", "id", "made", "ready"}))
		case:
			put(g, rand.choice([]string{"'x'", "''", "'now'", "'5'"}) if text else rand.choice([]string{"0", "1", "7"}))
		}
		return
	}
	if text {
		switch rand.int_max(7) {
		case 0:
			put(g, "coalesce("); expr(g, true); put(g, ", "); expr(g, true); put(g, ")")
		case 1:
			put(g, "("); expr(g, true); put(g, " || "); expr(g, true); put(g, ")")
		case 2:
			put(g, "case when "); cond(g); put(g, " then "); expr(g, true); put(g, " else "); expr(g, true); put(g, " end")
		case 3:
			put(g, "substr("); expr(g, true); put(g, ", "); expr(g, false); put(g, ")")
		case 4:
			put(g, "nullif("); expr(g, true); put(g, ", "); expr(g, true); put(g, ")")
		case 5:
			put(g, "(select max(name) from things where "); cond(g); put(g, ")")
		case 6:
			put(g, "upper("); expr(g, true); put(g, ")")
		}
	} else {
		switch rand.int_max(7) {
		case 0:
			put(g, "coalesce("); expr(g, false); put(g, ", "); expr(g, false); put(g, ")")
		case 1:
			put(g, "("); expr(g, false); put(g, " + "); expr(g, false); put(g, ")")
		case 2:
			put(g, "case when "); cond(g); put(g, " then "); expr(g, false); put(g, " else "); expr(g, false); put(g, " end")
		case 3:
			put(g, "length("); expr(g, true); put(g, ")")
		case 4:
			put(g, "max("); expr(g, false); put(g, ", "); expr(g, false); put(g, ")")
		case 5:
			put(g, "(select count(*) from things where "); cond(g); put(g, ")")
		case 6:
			put(g, "instr("); expr(g, true); put(g, ", "); expr(g, true); put(g, ")")
		}
	}
}

@(private = "file")
cond :: proc(g: ^Gen) {
	g.depth += 1
	defer g.depth -= 1
	if g.depth <= 4 && rand.int_max(3) == 0 {
		put(g, "("); cond(g); put(g, rand.choice([]string{" and ", " or "})); cond(g); put(g, ")")
		return
	}
	text := rand.int_max(2) == 0
	switch rand.int_max(5) {
	case 0, 1, 2:
		expr(g, text); put(g, rand.choice([]string{" = ", " <> ", " < ", " >= ", " is "})); expr(g, text)
	case 3:
		expr(g, text); put(g, " in ("); expr(g, text); put(g, ", "); expr(g, text); put(g, ")")
	case 4:
		expr(g, text); put(g, " between "); expr(g, text); put(g, " and "); expr(g, text)
	}
}

// honest_parameters says why a query is refused when each of its parameters gets a value of its kind.
@(private = "file")
honest_parameters :: proc(conn: ^Conn, text: string, texts: []bool) -> string {
	query := runik.Query{name = "q.sql", text = text}
	st, problem := learn(conn, nil, &query)
	if problem != "" {
		return problem
	}
	defer sq.finalize(st)
	for want, i in wants_of(st) {
		if i < len(texts) && (want == .Text && !texts[i] || want == .Number && texts[i]) {
			return fmt.tprintf("$%d is %s, and it wants %v", i + 1, "text" if texts[i] else "a number", want)
		}
	}
	return ""
}

// A value of the wrong kind for what SQL compares it with is refused. When it is not certain what that is, as
// after a cast, in a function, or in a register that holds something else at another time, it is not.
@(test)
what_a_parameter_is_compared_with :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	nbio.ensure_thread_event_loop()
	app := runik.App {
		tries = true,
	}
	testing.expect_value(t, runik.open(&app, proc(app: ^runik.App) {
		runik.table(app, "things", suite.Thing)
		runik.index(app, suite.Thing, "kind", "size")
		runik.index(app, suite.Thing, "name")
		runik.table(app, "tags", suite.Tag)
		runik.unique(app, suite.Tag, "name")
	}, ""), "")
	defer runik.close(&app)
	conn := &(^Store)(app.held).writer
	T, N :: true, false
	Case :: struct {
		text:  string,
		texts: []bool,
	}
	honest := []Case {
		{"select id from things where name = ?1 or size = ?2", {T, N}},
		{"select id from things where (?1 is null or name = ?1) and (?2 is null or size >= ?2)", {T, N}},
		{"select id from things where name = cast(?1 as text)", {N}},
		{"select id from things where size = cast(?1 as integer)", {T}},
		{"select id from things where size >= cast(?1 as integer) and name = ?2", {T, T}},
		{"select id from things where (name, size) > (?1, ?2) order by name, size limit ?3", {T, N, N}},
		{"select id from things where size in (?1, ?2) and name in (?3, ?4)", {N, N, T, T}},
		{"select id from things where id in (select value from json_each(?1))", {T}},
		{"select id from things order by case ?1 when 'size' then size when 'name' then name end, id limit ?2 offset ?3", {T, N, N}},
		{"update things set name = coalesce(?1, name), size = coalesce(?2, size), note = ?3 where id = ?4", {T, N, T, N}},
		{"insert into tags (name, thing) values (?1, ?2) on conflict (name) do update set thing = thing + ?2 where name <> ?1 returning id", {T, N}},
		{"select id from things where date(made / 1000000, 'unixepoch', ?1) = ?2", {T, T}},
		{"with p(n, s) as (select ?1, ?2) select id from things, p where name = p.n or size > p.s", {T, N}},
		{"select id from things where name like '%' || ?1 || '%' and size > ?2", {T, N}},
	}
	for one in honest {
		testing.expect_value(t, honest_parameters(conn, one.text, one.texts), "")
	}
	wrong := []Case {
		{"select id from things where kind = ?1", {N}},
		{"select id from things where id = ?1", {T}},
		{"select id from things where size = ?1 and name = ?2", {T, N}},
	}
	for one in wrong {
		testing.expect(t, honest_parameters(conn, one.text, one.texts) != "", one.text)
	}
	rand.reset(7)
	for _ in 0 ..< 3000 {
		g: Gen
		put(&g, "select id from things where ")
		cond(&g)
		text := strings.to_string(g.b)
		testing.expect_value(t, honest_parameters(conn, text, g.kinds[:]), "")
	}
}

// A value that SQLite does not take, such as a text over the 16 MB that every connection allows, is refused
// with the reason. SQLite would take null instead.
@(test)
a_value_that_sqlite_does_not_take :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	db: ^sq.DB
	testing.expect_value(t, sq.open_v2(":memory:", &db, {.READWRITE, .CREATE}, nil), sq.Result.OK)
	defer sq.close_v2(db)
	sq.limit(db, .LENGTH, LIMIT)
	st, _, result := sq.prepare(db, "select ?1")
	testing.expect_value(t, result, sq.Result.OK)
	defer sq.finalize(st)
	big := strings.repeat("x", LIMIT + 1)
	testing.expect_value(t, bind(st, 1, &big, type_info_of(string)), "SQLite does not take it: string or blob too big")
	small := "x"
	testing.expect_value(t, bind(st, 1, &small, type_info_of(string)), "")
}

// execute with SQL that only reads says how many rows it gives, as on Postgres, and nothing of an earlier turn.
@(test)
execute_that_only_reads :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	path := file_for("execute_reads")
	defer remove_files(path)
	nbio.ensure_thread_event_loop()
	LOOK :: "select id from rows"
	GROW :: "update rows set name = name || '!'"
	app: runik.App
	testing.expect_value(t, runik.open(&app, proc(app: ^runik.App) {
		look :: proc(caps: ^Change_Caps) -> i64 {
			return i64(runik.execute(&caps.sql, LOOK))
		}
		grow :: proc(caps: ^Change_Caps) -> i64 {
			return i64(runik.execute(&caps.sql, GROW))
		}
		rows_contract(app)
		runik.route(app, "POST /look", type_of(look), look)
		runik.route(app, "POST /grow", type_of(grow), grow)
		runik.queries(app, {{name = "look.sql", data = transmute([]byte)string(LOOK)}, {name = "grow.sql", data = transmute([]byte)string(GROW)}})
	}, path), "")
	defer runik.close(&app)
	suite.ask(&app, "POST /row")
	suite.ask(&app, "POST /row")
	testing.expect_value(t, suite.show(suite.ask(&app, "POST /grow")), "200 2")
	testing.expect_value(t, suite.show(suite.ask(&app, "POST /look")), "200 2")
	suite.ask(&app, "POST /row")
	testing.expect_value(t, suite.show(suite.ask(&app, "POST /look")), "200 3")
}

// `select *` gives the columns in the order of the table. When somebody makes the table again with another
// order while the app is open, the values still go into the fields of their names.
@(test)
columns_in_another_order :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	path := file_for("star")
	defer remove_files(path)
	nbio.ensure_thread_event_loop()
	STAR :: "select * from people order by id"
	Person :: struct {
		id:    runik.Id,
		first: string,
		last:  string,
	}
	Caps :: struct {
		now:    runik.Time,
		people: runik.Cap(Person, runik.Id, {.Read}, runik.No_Failure),
		sql:    runik.Sql({.Read}, runik.No_Failure),
	}
	app: runik.App
	testing.expect_value(t, runik.open(&app, proc(app: ^runik.App) {
		list :: proc(caps: ^Caps) -> []Person {
			return runik.query(&caps.sql, STAR, Person)
		}
		runik.table(app, "people", Person)
		runik.route(app, "GET /people", type_of(list), list)
		runik.queries(app, {{name = "star.sql", data = transmute([]byte)string(STAR)}})
	}, path), "")
	defer runik.close(&app)
	look(t, path, "insert into people (first, last) values ('Ada', 'Lovelace')")
	PEOPLE :: `200 [{"id":1,"first":"Ada","last":"Lovelace"}]`
	testing.expect_value(t, suite.show(suite.ask(&app, "GET /people")), PEOPLE)
	look(t, path, "create table new (id integer primary key autoincrement, last text not null, first text not null) strict; insert into new (id, last, first) select id, last, first from people; drop table people; alter table new rename to people")
	testing.expect_value(t, suite.show(suite.ask(&app, "GET /people")), PEOPLE)
	// A column that has no field is a fault for as long as it is there, and no longer.
	look(t, path, "alter table people add column extra text")
	testing.expect_value(t, suite.ask(&app, "GET /people").status, 500)
	look(t, path, "alter table people drop column extra")
	testing.expect_value(t, suite.show(suite.ask(&app, "GET /people")), PEOPLE)
}

// An answer of many rows is too big also when their values are null: each row takes room.
@(test)
many_rows_of_nothing :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	path := file_for("nothing")
	defer remove_files(path)
	nbio.ensure_thread_event_loop()
	NOTHING :: "with recursive n(i) as (select 1 union all select i + 1 from n where i < 100000) select null as a, null as b, null as c, null as d, null as e, null as f, null as g, null as h from n"
	Empty :: struct {
		a, b, c, d, e, f, g, h: Maybe(string),
	}
	// Patient enough for a machine that is busy with other things: this is not about patience.
	app := runik.App {
		patience = 30 * time.Second,
	}
	testing.expect_value(t, runik.open(&app, proc(app: ^runik.App) {
		nothing :: proc(caps: ^Look_Caps) -> i64 {
			return i64(len(runik.query(&caps.sql, NOTHING, Empty)))
		}
		rows_contract(app)
		runik.route(app, "GET /nothing", type_of(nothing), nothing)
		runik.queries(app, {{name = "nothing.sql", data = transmute([]byte)string(NOTHING)}})
	}, path), "")
	defer runik.close(&app)
	got := suite.ask(&app, "GET /nothing")
	testing.expect_value(t, got.status, 500)
	testing.expect(t, strings.contains(got.fault, "queries/nothing.sql: the answer has more than 16777216 bytes"), got.fault)
}

// A query whose answer depends on when it is asked fails, even when it is the value of a row that says 'now'.
@(test)
the_clock :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	path := file_for("clock")
	defer remove_files(path)
	nbio.ensure_thread_event_loop()
	app: runik.App
	testing.expect_value(t, runik.open(&app, rows_contract, path), "")
	defer runik.close(&app)
	look(t, path, "insert into rows (name) values ('2026-12-24 10:00:00')")
	testing.expect_value(t, suite.show(suite.ask(&app, "GET /days")), `200 ["2026-12-24"]`)
	look(t, path, "insert into rows (name) values ('now')")
	days := suite.ask(&app, "GET /days")
	testing.expect_value(t, days.status, 500)
	testing.expect(t, strings.contains(days.fault, "queries/days.sql: it asks the clock"), days.fault)
}

// Without a language text has the order of its bytes. A query can ask for Thai.
@(test)
the_order_of_text :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	path := file_for("order")
	defer remove_files(path)
	BYTES :: "select name from rows order by name"
	THAI :: "select name from rows order by name collate th, id"
	nbio.ensure_thread_event_loop()
	app: runik.App
	testing.expect_value(t, runik.open(&app, proc(app: ^runik.App) {
		by_bytes :: proc(caps: ^Look_Caps) -> []string {
			return runik.query(&caps.sql, BYTES, string)
		}
		in_thai :: proc(caps: ^Look_Caps) -> []string {
			return runik.query(&caps.sql, THAI, string)
		}
		runik.table(app, "rows", Row)
		runik.route(app, "GET /bytes", type_of(by_bytes), by_bytes)
		runik.route(app, "GET /thai", type_of(in_thai), in_thai)
		runik.queries(app, {{name = "bytes.sql", data = transmute([]byte)string(BYTES)}, {name = "thai.sql", data = transmute([]byte)string(THAI)}})
	}, path), "")
	defer runik.close(&app)
	look(t, path, "insert into rows (name) values ('แมว'), ('ขา'), ('เก้า'), ('ฮา'), ('กา'), ('เกา'), ('ก้า')")
	testing.expect_value(t, suite.show(suite.ask(&app, "GET /bytes")), `200 ["กา","ก้า","ขา","ฮา","เกา","เก้า","แมว"]`)
	testing.expect_value(t, suite.show(suite.ask(&app, "GET /thai")), `200 ["กา","ก้า","เกา","เก้า","ขา","แมว","ฮา"]`)
}

// collate th puts the Thai words of a list where ICU puts them, with a few exceptions that are known.
@(test)
thai_words :: proc(t: ^testing.T) {
	pairs := [?][2]string {
		{"กา", "ก่า"}, // a tone mark counts after the letters
		{"ก่า", "กาก"},
		{"กาง", "เกา"}, // เ is said after ก
		{"เก", "เก่"},
		{"ไก่", "ไข่"},
		{"แกะ", "โกะ"},
		{"ๆ", "ฯ"},
		{"a", "b"},
		{"กา", "กาก"},
	}
	for pair in pairs {
		testing.expectf(t, th_compare(nil, c.int(len(pair[0])), raw_data(pair[0]), c.int(len(pair[1])), raw_data(pair[1])) < 0, "%s is not before %s", pair[0], pair[1])
		testing.expectf(t, th_compare(nil, c.int(len(pair[1])), raw_data(pair[1]), c.int(len(pair[0])), raw_data(pair[0])) > 0, "%s is not after %s", pair[1], pair[0])
	}
	same := "ไก่"
	testing.expect_value(t, th_compare(nil, c.int(len(same)), raw_data(same), c.int(len(same)), raw_data(same)), 0)
}

// ---- a stream into a table that is slow

@(private = "file")
Line_Id :: distinct runik.Id
@(private = "file")
Line :: struct {id: Line_Id, text: string}
@(private = "file")
Brings :: struct {
	now:    runik.Time,
	so_far: i64,
	lines:  runik.Cap(Line, Line_Id, {.Create}, runik.No_Failure),
}
@(private = "file")
Brought :: struct {lines: []string `from:"stream"`}
@(private = "file")
bring :: proc(caps: ^Brings, input: Brought) -> i64 {
	rows := make([]Line, len(input.lines))
	for line, i in input.lines {
		rows[i].text = line
	}
	runik.create_many(&caps.lines, rows)
	return caps.so_far + i64(len(rows))
}

@(private = "file")
bring_slowly :: proc(caps: ^Brings, input: Brought) -> i64 {
	count := bring(caps, input)
	time.sleep(time.Duration(len(input.lines)) * time.Millisecond) // it has the writer meanwhile
	return count
}

// A piece that has the writer for too long is undone and made again with fewer lines, and the client hears nothing of that. It
// does not matter whether a question took so long, or what its handler did after the last one.
@(test)
a_slow_table_gets_small_pieces :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	path := file_for("slow_lines")
	defer remove_files(path)
	nbio.ensure_thread_event_loop()
	app := runik.App {
		patience = 200 * time.Millisecond,
	}
	testing.expect_value(t, runik.open(&app, proc(app: ^runik.App) {
			runik.table(app, "lines", Line)
			runik.route(app, "POST /lines", type_of(bring), bring, max_size = 1 << 20)
			runik.route(app, "POST /lines/slowly", type_of(bring_slowly), bring_slowly, max_size = 1 << 20)
		}, path), "")
	defer runik.close(&app)
	slowly, _ := runik.call(&app, "POST", "/lines/slowly", strings.repeat("x\n", 600))
	testing.expectf(t, slowly.status == 200 && slowly.page == "600", "slowly: %v", slowly)
	testing.expect_value(t, look(t, path, "select count(*) from lines"), "600")
	look(t, path, "delete from lines")
	// A row takes some milliseconds, so 300 of them take longer than a turn may.
	look(t, path, "create trigger slow before insert on lines begin select count(*) from (with recursive n(i) as (select 1 union all select i + 1 from n where i < 10000) select i from n); end")
	out, _ := runik.call(&app, "POST", "/lines", strings.repeat("x\n", 300))
	testing.expectf(t, out.status == 200 && out.page == "300", "%v", out)
	testing.expect_value(t, look(t, path, "select count(*) from lines"), "300")
}
