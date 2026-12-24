package postgres

// The suite of every adapter, on Postgres, and what only this one has: a server behind a network that goes
// away, tables that were there before the app, and several programs on one database. They need a server:
// ./check sets RUNIK_TEST_DATABASE when the one of compose.yaml is up, and without it they do nothing.

import runik ".."
import "../suite"
import "core:fmt"
import "core:nbio"
import "core:os"
import "core:strings"
import "core:sync"
import "core:testing"
import "core:thread"
import "core:time"

@(test)
the_words :: proc(t: ^testing.T) {
	if address := test_database(); address != "" {
		suite.words(t, address)
	}
}

@(test)
the_failures :: proc(t: ^testing.T) {
	if address := test_database(); address != "" {
		suite.failures(t, address)
	}
}

@(test)
unique_values :: proc(t: ^testing.T) {
	if address := test_database(); address != "" {
		suite.unique(t, address)
	}
}

@(test)
a_record :: proc(t: ^testing.T) {
	if address := test_database(); address != "" {
		suite.record(t, address)
	}
}

@(test)
many_at_once :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	admin: Database
	url := schema_for(t, "many", &admin)
	if url == "" {return}
	defer pq.finish(admin.conn)
	suite.many_at_once(t, url)
}

@(private = "file")
test_database :: proc() -> string {
	return os.get_env("RUNIK_TEST_DATABASE", context.temp_allocator)
}

// schema_for makes an empty schema and returns the address of the database with it. `admin` is a connection
// to look at the tables from outside. It holds a lock until it closes, so a second ./check on this machine
// waits for its turn.
@(private = "file")
schema_for :: proc(t: ^testing.T, name: string, admin: ^Database) -> (url: string) {
	context.allocator = context.temp_allocator
	admin.url = test_database()
	if admin.url == "" {
		return
	}
	if !testing.expect_value(t, dial(admin, "runik test"), "") {
		return
	}
	tell(t, admin, fmt.aprintf("select pg_advisory_lock(hashtextextended('test %s', 0))", name))
	tell(t, admin, fmt.aprintf("set client_min_messages = warning; drop schema if exists test_%s cascade; create schema test_%s; set search_path = test_%s", name, name, name))
	return fmt.aprintf("%s?options=-csearch_path%%3Dtest_%s", admin.url, name)
}

@(private = "file")
tell :: proc(t: ^testing.T, admin: ^Database, text: string, loc := #caller_location) -> string {
	context.allocator = context.temp_allocator
	rows, err := sql(admin, text)
	testing.expect_value(t, err.message, "", loc)
	if len(rows) == 0 {
		return ""
	}
	return strings.join(rows[0], " ")
}

@(private = "file")
ticks :: proc(how_long: time.Duration) {
	end := time.tick_add(time.tick_now(), how_long)
	for time.tick_diff(time.tick_now(), end) > 0 {
		nbio.tick(10 * time.Millisecond)
	}
}

@(private = "file")
opens :: proc(url: string, contract: proc(app: ^runik.App)) -> (problem: string) {
	app: runik.App
	problem = runik.open(&app, contract, url)
	runik.close(&app)
	return
}

// The rows are in the tables of the contract, as anybody sees them who looks with SQL, and they are there
// when the app opens again. Ids that were given are not given again.
@(test)
the_rows_stay :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	admin: Database
	url := schema_for(t, "stay", &admin)
	if url == "" {return}
	defer pq.finish(admin.conn)
	nbio.ensure_thread_event_loop()

	first: runik.App
	testing.expect_value(t, runik.open(&first, suite.contract, url), "")
	suite.ask(&first, "POST /things", suite.Thing{name = "สมชาย O'Neil \\ \"x\"", parts = {{"ไข่\tไก่", 2}}, kind = .fancy, made = 1_798_016_400_123_456, note = "", order = "1"})
	suite.ask(&first, "POST /things", suite.Thing{name = "b"})
	suite.ask(&first, "DELETE /things/:id", suite.By_Id{2})
	state := suite.all(&first)
	runik.close(&first)

	testing.expect_value(t, tell(t, &admin, `select name, parts->0->>'count', kind, made, note = '', "sortOrder" from things`), `สมชาย O'Neil \ "x" 2 fancy 2026-12-23 09:00:00.123456+00 t 1`)
	second: runik.App
	testing.expect_value(t, runik.open(&second, suite.contract, url), "")
	testing.expect_value(t, suite.all(&second), state)
	testing.expect_value(t, suite.ids(suite.ask(&second, "POST /things", suite.Thing{name = "c"})), "200 3")
	runik.close(&second)
}

// A table that an earlier version of the framework made counted its own ids, in hetianxia_ids. Postgres
// counts them now, past every id that was ever given, and nothing else of the table changes.
@(test)
tables_from_before :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	admin: Database
	url := schema_for(t, "before", &admin)
	if url == "" {return}
	defer pq.finish(admin.conn)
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
	tell(t, &admin, `create table notes (id bigint primary key, title text not null, body text not null);
		create table hetianxia_ids (name text primary key, next bigint not null);
		create table hetianxia_journal (n bigint generated always as identity primary key, at timestamptz not null default now(), line text not null);
		insert into notes values (1, 'milk', ''), (2, 'eggs', '');
		insert into hetianxia_ids values ('notes', 4)`)
	app: runik.App
	testing.expect_value(t, runik.open(&app, contract, url), "")
	made := suite.ask(&app, "POST /notes", Note{title = "tea"})
	testing.expect_value(t, made.response, `{"id":4,"title":"tea","body":""}`)
	runik.close(&app)
	testing.expect_value(t, tell(t, &admin, "select string_agg(id || ' ' || title, ', ' order by id) from notes"), "1 milk, 2 eggs, 4 tea")
	testing.expect_value(t, tell(t, &admin, "select next from hetianxia_ids"), "4")

	// A title is unique from now on, and two rows have the same one.
	doubled :: proc(app: ^runik.App) {
		contract(app)
		runik.unique(app, Note, "title")
	}
	tell(t, &admin, "insert into notes values (5, 'tea', '')")
	testing.expect_value(t, opens(url, doubled), `two rows of table notes have the same "title", and the contract says that it is unique. Change one of them first: Key (title)=(tea) is duplicated.`)

	// Without hetianxia_ids the rows that are there say it.
	tell(t, &admin, "drop table notes; create table notes (id bigint primary key, title text not null, body text not null); insert into notes values (7, 'x', '')")
	again: runik.App
	testing.expect_value(t, runik.open(&again, contract, url), "")
	testing.expect_value(t, suite.ask(&again, "POST /notes", Note{title = "y"}).response, `{"id":8,"title":"y","body":""}`)
	runik.close(&again)
}

// The user of an app is no superuser: it owns its tables and may make roles. Another app of another user on the
// same server is not in its way, though all databases of a server share their roles.
@(test)
two_users_on_one_server :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	admin: Database
	if schema_for(t, "users", &admin) == "" {return}
	defer pq.finish(admin.conn)
	password := tell(t, &admin, "select gen_random_uuid()")
	// Somebody else may run this test on another database of the same server.
	here := tell(t, &admin, "select oid from pg_database where datname = current_database()")
	for letter in ([]string{"a", "b"}) {
		user := fmt.aprintf("runik_test_%s_%s", here, letter)
		tell(t, &admin, fmt.aprintf(`do $$ begin if not exists (select from pg_roles where rolname = '%s') then create role %s; end if; end $$;
			alter role %s login createrole password '%s';
			drop schema if exists of_%s cascade; create schema of_%s authorization %s`, user, user, user, password, user, user, user))
		url := fmt.aprintf("%s?options=-csearch_path%%3Dof_%s&user=%s&password=%s", test_database(), user, user, password)
		nbio.ensure_thread_event_loop()
		for name in ([]string{"first", "second"}) {
			app: runik.App
			testing.expect_value(t, runik.open(&app, suite.contract, url), "")
			testing.expect_value(t, suite.ask(&app, "POST /tags", suite.Tag{name = name}).status, 200)
			runik.close(&app)
		}
		tell(t, &admin, fmt.aprintf("alter role %s nologin; drop schema of_%s cascade", user, user))
	}
}

// Four programs open on an empty database at the same moment. All of them get their tables.
@(test)
opening_at_once :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	admin: Database
	url := schema_for(t, "at_once", &admin)
	if url == "" {return}
	defer pq.finish(admin.conn)
	Opening :: struct {
		url:      string,
		problems: [4]string,
		started:  sync.Barrier,
	}
	o := Opening {
		url = url,
	}
	sync.barrier_init(&o.started, 4)
	threads: [4]^thread.Thread
	for &one, i in threads {
		one = thread.create_and_start_with_poly_data2(&o, i, proc(o: ^Opening, i: int) {
			sync.barrier_wait(&o.started)
			o.problems[i] = strings.clone(opens(o.url, suite.contract), context.allocator)
		})
	}
	for one in threads {
		thread.join(one)
		thread.destroy(one)
	}
	for problem in o.problems {
		testing.expect_value(t, problem, "")
	}
}

// A new field that may be empty becomes a column. What could lose data is left for a human, who reads why.
@(test)
the_tables_follow_the_contract :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	admin: Database
	url := schema_for(t, "follow", &admin)
	if url == "" {return}
	defer pq.finish(admin.conn)
	things :: proc($Thing: typeid) -> proc(app: ^runik.App) {
		return proc(app: ^runik.App) {
			runik.table(app, "thing", Thing)
		}
	}
	{
		Thing :: struct {
			id:   runik.Id,
			name: string,
		}
		testing.expect_value(t, opens(url, things(Thing)), "")
		tell(t, &admin, `insert into thing values (7, 'old')`)
	}
	{
		Thing :: struct {
			id:   runik.Id,
			name: string,
			tags: Maybe([]string),
			at:   Maybe(runik.Time),
		}
		testing.expect_value(t, opens(url, things(Thing)), "")
		testing.expect_value(t, tell(t, &admin, "select string_agg(column_name || ' ' || data_type, ', ' order by ordinal_position) from information_schema.columns where table_name = 'thing' and table_schema = 'test_follow'"), "id bigint, name text, tags jsonb, at timestamp with time zone")
	}
	{
		Thing :: struct {
			id:   runik.Id,
			name: Maybe(int),
			tags: Maybe([]string),
			at:   Maybe(runik.Time),
		}
		testing.expect_value(t, opens(url, things(Thing)), "table thing, column name: it is text, and Thing.name is a Maybe(int), which cannot hold every value of it")
	}
	{
		Thing :: struct {
			id:   runik.Id,
			name: string,
			tags: []string,
			at:   Maybe(runik.Time),
		}
		testing.expect_value(t, opens(url, things(Thing)), "table thing, column tags: it may be null, and Thing.tags is a []string: make the field optional")
	}
	{
		Thing :: struct {
			id:   runik.Id,
			name: string,
			tags: Maybe([]string),
			at:   Maybe(runik.Time),
			size: i32,
		}
		testing.expect(t, strings.has_suffix(opens(url, things(Thing)), `column "size" of relation "thing" contains null values. Make the new field optional, or give the rows a value first`))
	}
	testing.expect_value(t, tell(t, &admin, "select string_agg(id || ' ' || name, ', ' order by id) from thing"), "7 old")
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
list_rows :: proc(caps: ^Reads) -> []Row {
	return runik.find(&caps.rows)
}

@(private = "file")
rows_contract :: proc(app: ^runik.App) {
	runik.table(app, "rows", Row)
	runik.route(app, "POST /pair", type_of(add_pair), add_pair)
	runik.route(app, "GET /rows", type_of(list_rows), list_rows)
}

// A turn that is still writing keeps nobody waiting who reads, and nobody sees half of it.
@(test)
a_turn_is_seen_when_it_is_over :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	admin: Database
	url := schema_for(t, "seen", &admin)
	if url == "" {return}
	defer pq.finish(admin.conn)
	nbio.ensure_thread_event_loop()
	testing.expect_value(t, runik.open(&meeting.app, rows_contract, url), "")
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

// asks_by_hand begins a turn and asks one question for it, as if its handler ran in the sandbox: nothing
// waits for the answer, so one thread can have many of them.
@(private = "file")
asks_by_hand :: proc(app: ^runik.App, turn: ^runik.Turn, route: int, q: runik.Ask) {
	turn^ = {
		app    = app,
		route  = &app.routes[route],
		now    = 1,
		memory = context.allocator,
		thread = sync.current_thread_id(),
		home   = nbio.current_thread_event_loop(),
		begun  = true,
		phase  = .Asks,
		blocks = true, // so the answer is left in turn.step
	}
	begin(turn)
	if step := ask(turn, new_clone(q)); step != .Waits {
		turn.step, turn.has_step = step, true
	}
}

// tick_until lets the event loop go on until something is true, for at most 10 seconds.
@(private = "file")
tick_until :: proc(is_true: ^bool) -> bool {
	for start := time.tick_now(); !is_true^ && time.tick_since(start) < 10 * time.Second; {
		nbio.tick(10 * time.Millisecond)
	}
	return is_true^
}

@(private = "file")
ends_by_hand :: proc(turn: ^runik.Turn) {
	turn.has_step, turn.phase = false, .Ends
	if finish(turn, true) == .Done {
		turn.is_over = true
	}
}

// One thread has many more turns at once than connections. Those that find none free wait until one is, and
// each that ends lets another one in.
@(test)
more_turns_than_connections :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	admin: Database
	url := schema_for(t, "crowd", &admin)
	if url == "" {return}
	defer pq.finish(admin.conn)
	nbio.ensure_thread_event_loop()
	app: runik.App
	testing.expect_value(t, runik.open(&app, rows_contract, url), "")
	defer runik.close(&app)
	(^Store)(app.held).lines_each = 5
	OWN :: 5 - SHARED

	turns: [40]runik.Turn
	for &turn, i in turns {
		asks_by_hand(&app, &turn, 0, {verb = .Create, table = app.tables[0], value = new_clone(Row{name = fmt.aprint(i)})})
	}
	started := time.tick_now()
	answered, over: int
	for over < len(turns) && time.tick_since(started) < 10 * time.Second {
		nbio.tick(10 * time.Millisecond)
		answered, over = 0, 0
		for turn in turns {
			answered += int(turn.has_step)
			over += int(turn.is_over)
		}
		if answered < min(OWN, len(turns) - over) {
			continue // until no connection is left
		}
		for &turn in turns {
			if turn.has_step {
				testing.expect_value(t, turn.step, runik.Step.Done)
				ends_by_hand(&turn)
			}
		}
	}
	testing.expect_value(t, over, len(turns))
	testing.expect_value(t, tell(t, &admin, "select count(distinct name) from rows"), fmt.tprint(len(turns)))
}

// A turn that waited may go to one of the connections for short questions in the end. Then the one that
// became free is for the next who waits.
@(test)
a_free_connection_is_for_the_next_who_waits :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	admin: Database
	url := schema_for(t, "next", &admin)
	if url == "" {return}
	defer pq.finish(admin.conn)
	nbio.ensure_thread_event_loop()
	app: runik.App
	testing.expect_value(t, runik.open(&app, rows_contract, url), "")
	defer runik.close(&app)
	(^Store)(app.held).lines_each = 2 // one for short questions, and one for all others
	table := app.tables[0]
	until :: proc(t: ^testing.T, turn: ^runik.Turn, loc := #caller_location) {
		testing.expect(t, tick_until(&turn.has_step), "nobody told it that a connection is free", loc = loc)
		testing.expect_value(t, turn.step, runik.Step.Done, loc)
	}

	be_short :: proc(statement: Statement) {
		my.paces[statement.key] = {time.Nanosecond, time.Nanosecond, 1}
	}
	words := (^Store)(app.held).words[0]

	// The connection for short questions is there after the first of them.
	lines_of((^Store)(app.held))
	be_short(words.read)
	read: runik.Turn
	asks_by_hand(&app, &read, 1, {verb = .Read, table = table, id = 1})
	until(t, &read)
	ends_by_hand(&read)
	for my.lines[0].state == .Opening {
		nbio.tick(10 * time.Millisecond)
	}
	testing.expect(t, my.lines[0].state == .Ready)

	writer, first, second, last: runik.Turn
	asks_by_hand(&app, &writer, 0, {verb = .Create, table = table, value = new_clone(Row{name = "a"})})
	until(t, &writer)
	// Nobody knows yet how long this question takes, so both wait for the connection that the writer has. When
	// the first has its answer, it turns out to be short.
	page := runik.Ask{verb = .Find, table = table, field = runik.EVERY_ROW, limit = 10}
	asks_by_hand(&app, &first, 1, page)
	asks_by_hand(&app, &second, 1, page)
	asks_by_hand(&app, &last, 0, {verb = .Create, table = table, value = new_clone(Row{name = "b"})})
	testing.expect(t, !first.has_step && !second.has_step && !last.has_step)
	ends_by_hand(&writer)
	testing.expect(t, tick_until(&writer.is_over))
	be_short(words.find[0])
	until(t, &first)
	until(t, &second)
	until(t, &last)
	for turn in ([]^runik.Turn{&first, &second, &last}) {
		ends_by_hand(turn)
	}
	testing.expect(t, tick_until(&last.is_over))
	testing.expect_value(t, tell(t, &admin, "select string_agg(name, ' ' order by name) from rows"), "a b")
}

// The server ends every connection of the app. A request that waits for one hears 503, and the next one is
// answered on a new connection.
@(test)
the_server_goes_away :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	admin: Database
	url := schema_for(t, "away", &admin)
	if url == "" {return}
	defer pq.finish(admin.conn)
	nbio.ensure_thread_event_loop()
	@(static) app: runik.App
	app = {}
	testing.expect_value(t, runik.open(&app, suite.contract, url), "")
	defer runik.close(&app)
	suite.ask(&app, "POST /things", suite.Thing{name = "a"})

	testing.expect_value(t, cut_off(&app), "")
	ticks(200 * time.Millisecond) // as a server goes on between two requests
	testing.expect_value(t, suite.ids(suite.ask(&app, "GET /things/:id", suite.By_Id{1})), "200 1")

	// The table is locked, so the request waits for its answer when its connection breaks.
	tell(t, &admin, "begin; lock table things in access exclusive mode")
	nbio.timeout(100 * time.Millisecond, proc(_: ^nbio.Operation) {
		cut_off(&app)
	})
	testing.expect_value(t, suite.show(suite.ask(&app, "POST /things", suite.Thing{name = "b"})), `503 {"error":"unavailable","message":"the database did not answer"}`)
	tell(t, &admin, "rollback")
	ticks(200 * time.Millisecond)
	testing.expect_value(t, suite.ids(suite.ask(&app, "POST /things", suite.Thing{name = "c"})), "200 2")
	testing.expect_value(t, tell(t, &admin, "select string_agg(name, ' ' order by id) from things"), "a c")
}
