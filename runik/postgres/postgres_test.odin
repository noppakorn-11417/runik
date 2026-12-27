package postgres

// The suite of every adapter, on Postgres, and what only this one has: a server behind a network that goes
// away, tables that were there before the app, and several programs on one database. They need a server:
// ./check sets RUNIK_TEST_DATABASE when the one of compose.yaml is up, and without it they do nothing.

import runik ".."
import "../live"
import "../suite"
import "core:fmt"
import "core:hash"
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
	admin: Database
	url := schema_for(t, "migrations", &admin)
	if url == "" {return}
	defer pq.finish(admin.conn)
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
	applied, problem := migrate(nil, url, broken[:])
	testing.expect(t, problem != "", "a failing migration was accepted")
	testing.expect_value(t, applied, 0)
	testing.expect_value(t, tell(t, &admin, "select to_regclass('migration_base')"), "")
	testing.expect_value(t, tell(t, &admin, "select to_regclass('runik_migrations')"), "")

	applied, problem = migrate(nil, url, []runik.Migration{first})
	testing.expect_value(t, problem, "")
	testing.expect_value(t, applied, 1)
	applied, problem = migrate(nil, url, []runik.Migration{first})
	testing.expect_value(t, problem, "")
	testing.expect_value(t, applied, 0)

	changed := first
	changed.text += " "
	changed.checksum = "checksum-changed"
	_, problem = migrate(nil, url, []runik.Migration{changed})
	testing.expect(t, strings.contains(problem, "applied migration"), "an edited migration was accepted")

	second := runik.Migration{
		version = 2,
		name = "0002_partial.sql",
		text = "create table migration_partial (value text);",
	}
	second.checksum = "checksum-two"
	applied, problem = migrate(nil, url, []runik.Migration{first, second})
	testing.expect_value(t, problem, "")
	testing.expect_value(t, applied, 1)
	testing.expect_value(t, tell(t, &admin, "select to_regclass('migration_partial')"), "migration_partial")
}

@(test)
live_notifications_round_trip_in_chunks :: proc(t: ^testing.T) {
	bytes := make([]byte, 20_000, heap())
	defer delete(bytes, heap())
	for &byte in bytes {
		byte = 'x'
	}
	room_bytes := [?]byte{0, 0xff, 'a'}
	message := runik.Live_Message{room = string(room_bytes[:]), text = string(bytes)}
	batch: Live_Batch
	batch.frames = make([dynamic]string, 0, heap())
	defer free_batch(&batch)
	testing.expect_value(t, append_live_message(&batch, message, 7), true)
	testing.expect(t, len(batch.frames) > 1, "the Live payload was not split")
	for frame in batch.frames {
		testing.expect(t, len(frame) < 8000, "a PostgreSQL notification is too large")
	}
	assembly: Live_Assembly
	for frame, i in batch.frames {
		got, complete, ok := accept_live_frame(&assembly, 123, frame)
		testing.expect_value(t, ok, true)
		testing.expect_value(t, complete, i == len(batch.frames)-1)
		if complete {
			testing.expect_value(t, got.room, message.room)
			testing.expect_value(t, got.text, message.text)
			testing.expect_value(t, got.code, message.code)
		}
	}
}

@(test)
live_notifications_are_transactional_and_schema_scoped :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	admin: Database
	url := schema_for(t, "live_channel", &admin)
	if url == "" {return}
	defer pq.finish(admin.conn)
	channel := live_channel_of("test_live_channel")
	listener: Database
	listener.url = url
	if !testing.expect_value(t, dial(&listener, "runik Live test listener"), "") {
		return
	}
	defer pq.finish(listener.conn)
	if _, err := sql(&listener, "listen " + channel); !testing.expect_value(t, err.message, "") {
		return
	}
	other: Database
	other.url = url
	if !testing.expect_value(t, dial(&other, "runik other Live test listener"), "") {
		return
	}
	defer pq.finish(other.conn)
	if _, err := sql(&other, "listen " + live_channel_of("another_schema")); !testing.expect_value(t, err.message, "") {
		return
	}
	sender: Database
	sender.url = url
	if !testing.expect_value(t, dial(&sender, "runik Live test sender"), "") {
		return
	}
	defer pq.finish(sender.conn)
	testing.expect_value(t, sql(&sender, "begin").err.message, "")
	testing.expect_value(t, sql(&sender, "select pg_notify('" + channel + "', 'committed')").err.message, "")
	live_poll(&listener, 50 * time.Millisecond)
	testing.expect_value(t, pq.notifies(listener.conn), (^PGnotify)(nil))
	testing.expect_value(t, sql(&sender, "commit").err.message, "")
	var notification: ^PGnotify
	for _ in 0 ..< 20 {
		if !live_poll(&listener, 100*time.Millisecond) {
			break
		}
		notification = pq.notifies(listener.conn)
		if notification != nil {
			break
		}
	}
	if testing.expect(t, notification != nil, "the committed Live notification was not delivered") {
		testing.expect_value(t, strings.clone_from_cstring(notification.payload, context.temp_allocator), "committed")
		pq.freemem(rawptr(notification))
	}
	live_poll(&other, 50*time.Millisecond)
	testing.expect_value(t, pq.notifies(other.conn), (^PGnotify)(nil))
}

@(test)
postgres_live_opens_without_contract_tables :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	admin: Database
	url := schema_for(t, "live_only", &admin)
	if url == "" {return}
	defer pq.finish(admin.conn)
	Team :: struct {
		team: i64,
	}
	Note_Made :: struct {
		team: i64,
	}
	answer :: proc(_: Team) -> string {return "ready"}
	contract :: proc(app: ^runik.App) {
		runik.route(app, "GET /teams/:team/live", type_of(answer), answer, hears = {Note_Made})
	}
	app: runik.App
	testing.expect_value(t, runik.open(&app, contract, url), "")
	if store := (^Store)(app.held); store != nil {
		testing.expect(t, store.live != nil, "the PostgreSQL Live worker did not start")
		runik.close(&app)
	} else {
		testing.expect(t, false, "the app did not open a PostgreSQL adapter")
	}
}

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
steps_around_a_handler :: proc(t: ^testing.T) {
	if address := test_database(); address != "" {
		suite.steps(t, address)
	}
}

@(test)
a_record :: proc(t: ^testing.T) {
	if address := test_database(); address != "" {
		suite.record(t, address)
	}
}

@(test)
sql_of_postgres :: proc(t: ^testing.T) {
	if address := test_database(); address != "" {
		suite.queries(t, address,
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

@(test)
passwords_can_be_read_in_a_story :: proc(t: ^testing.T) {
	if address := test_database(); address != "" {
		suite.passwords(t, address)
	}
}

@(test)
bytes_in_a_table :: proc(t: ^testing.T) {
	if address := test_database(); address != "" {
		suite.bytes_in_a_table(t, address,
			"select $1::bytea",
			"select data from photos where name = $1 order by id",
			`select "thumbNail" from photos order by id`,
			"update photos set data = $1 where id = $2",
			"select id from photos where name = $1",
		)
	}
}

@(test)
many_rows :: proc(t: ^testing.T) {
	if address := test_database(); address != "" {
		suite.many_rows(t, address)
	}
}

@(test)
many_rows_at_once :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	admin: Database
	url := schema_for(t, "rows", &admin)
	if url == "" {return}
	defer pq.finish(admin.conn)
	suite.many_rows_at_once(t, url)
}

@(test)
streams :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	admin: Database
	url := schema_for(t, "streams", &admin)
	if url == "" {return}
	defer pq.finish(admin.conn)
	suite.streams(t, url)
}

@(test)
many_logins_keep_nobody_waiting :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	admin: Database
	url := schema_for(t, "logins", &admin)
	if url == "" {return}
	defer pq.finish(admin.conn)
	suite.many_logins(t, url, 20)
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
tables_are_found_again :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	admin: Database
	url := schema_for(t, "again", &admin)
	if url == "" {return}
	defer pq.finish(admin.conn)
	suite.tables_are_found_again(t, url)
}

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
	made := suite.ask(&first, "POST /things", suite.Thing{name = "สมชาย O'Neil \\ \"x\"", parts = {{"ไข่\tไก่", 2}}, kind = .fancy, made = 1_798_016_400_123_456, note = "", order = "1"})
	testing.expect_value(t, suite.ids(made), "200 1")
	testing.expect_value(t, suite.ids(suite.ask(&first, "POST /things", suite.Thing{name = "b"})), "200 2")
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

// A query that comes after the app opened, as ./dev brings one, is read when a turn asks it first. One that the
// database refuses fails that turn, and the next one again. An app that nobody told of such queries refuses them all.
@(test)
a_query_after_open :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	admin: Database
	url := schema_for(t, "late", &admin)
	if url == "" {return}
	defer pq.finish(admin.conn)
	nbio.ensure_thread_event_loop()
	Note_Id :: distinct runik.Id
	Note :: struct {
		id:    Note_Id,
		title: string,
	}
	Caps :: struct {
		now:   runik.Time,
		notes: runik.Cap(Note, Note_Id, {.Read, .Create}, runik.No_Failure),
		sql:   runik.Sql({.Read, .Create}, runik.No_Failure),
	}
	TITLES :: "select title from notes order by id"
	WRONG :: "select title from nothing"
	create_note :: proc(caps: ^Caps, input: Note) -> Note {
		return runik.create(&caps.notes, input)
	}
	titles :: proc(caps: ^Caps) -> []string {
		return runik.query(&caps.sql, TITLES, string)
	}
	wrong :: proc(caps: ^Caps) -> []string {
		return runik.query(&caps.sql, WRONG, string)
	}
	contract :: proc(app: ^runik.App) {
		runik.table(app, "notes", Note)
		runik.route(app, "POST /notes", type_of(create_note), create_note)
		runik.route(app, "GET /titles", type_of(titles), titles)
		runik.route(app, "GET /wrong", type_of(wrong), wrong)
	}
	bring :: proc(app: ^runik.App) {
		for file in ([][2]string{{"titles.sql", TITLES}, {"wrong.sql", WRONG}}) {
			query := new(runik.Query)
			query^ = {key = hash.fnv64a(transmute([]byte)file[1]), name = file[0], text = file[1]}
			app.queries[query.key] = query
		}
	}
	app := runik.App {
		learns = true,
	}
	testing.expect_value(t, runik.open(&app, contract, url), "")
	defer runik.close(&app)
	suite.ask(&app, "POST /notes", Note{title = "tea"})
	bring(&app)
	testing.expect_value(t, suite.show(suite.ask(&app, "GET /titles")), `200 ["tea"]`)
	testing.expect_value(t, suite.show(suite.ask(&app, "GET /titles")), `200 ["tea"]`)
	for _ in 0 ..< 2 {
		answer := suite.ask(&app, "GET /wrong")
		testing.expectf(t, answer.status == 500 && strings.contains(answer.fault, `relation "nothing" does not exist`), "%v", answer)
	}

	live: runik.App
	testing.expect_value(t, runik.open(&live, contract, url), "")
	defer runik.close(&live)
	bring(&live)
	late := suite.ask(&live, "GET /titles")
	testing.expectf(t, late.status == 500 && strings.contains(late.fault, "it was not read when the app opened"), "%v", late)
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

// A quick question has a second connection made for the next ones, and does not wait for it. When its thread ends then,
// that connection must not come back to an event loop that is gone.
@(test)
a_thread_ends_while_it_connects :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	admin: Database
	url := schema_for(t, "leaves", &admin)
	if url == "" {return}
	defer pq.finish(admin.conn)
	nbio.ensure_thread_event_loop()
	app: runik.App
	testing.expect_value(t, runik.open(&app, limits_contract, url), "")
	defer runik.close(&app)
	one := thread.create_and_start_with_poly_data(&app, proc(app: ^runik.App) {
		nbio.ensure_thread_event_loop()
		open_line(lines_of((^Store)(app.held))[0])
		runik.leave_thread(app)
	})
	thread.join(one)
	thread.destroy(one)
	for line in (^Store)(app.held).lines {
		testing.expect(t, line.state != .Opening, "a connection is still made for a thread that is gone")
	}
}

// A new field that may be empty becomes a column. What could lose data is left for a human, who reads why.
@(private = "file")
Thing_Caps :: struct($Thing: typeid) {
	things: runik.Cap(Thing, runik.Id, {.Create}, runik.No_Failure),
}

@(test)
the_tables_follow_the_contract :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	admin: Database
	url := schema_for(t, "follow", &admin)
	if url == "" {return}
	defer pq.finish(admin.conn)
	// An operation writes the table: one that no operation writes the app does not change.
	things :: proc($Thing: typeid) -> proc(app: ^runik.App) {
		return proc(app: ^runik.App) {
			add :: proc(caps: ^Thing_Caps(Thing)) {
				runik.create(&caps.things, Thing{})
			}
			runik.table(app, "thing", Thing)
			runik.route(app, "POST /thing", type_of(add), add)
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
		testing.expect_value(t, opens(url, things(Thing)), "table thing, column name: it is text, and Thing.name is a Maybe(int), which cannot hold every value of it\ntable thing, column name: it may not be null, and operations write Thing.name, which may be empty")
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

// Bytes are a bytea. A column that is there already has to be one.
@(test)
bytes_and_the_tables_that_are_there :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	admin: Database
	url := schema_for(t, "bytea", &admin)
	if url == "" {return}
	defer pq.finish(admin.conn)
	files :: proc($File: typeid) -> proc(app: ^runik.App) {
		return proc(app: ^runik.App) {
			add :: proc(caps: ^Thing_Caps(File), input: File) -> File {
				return runik.create(&caps.things, input)
			}
			runik.table(app, "file", File)
			runik.route(app, "POST /file", type_of(add), add)
		}
	}
	{
		File :: struct {
			id:   runik.Id,
			data: runik.Bytes,
		}
		testing.expect_value(t, opens(url, files(File)), "")
		tell(t, &admin, `insert into file values (7, '\x00ff')`)
	}
	{
		File :: struct {
			id:    runik.Id,
			data:  runik.Bytes,
			small: Maybe(runik.Bytes),
		}
		app: runik.App
		nbio.ensure_thread_event_loop()
		testing.expect_value(t, runik.open(&app, files(File), url), "")
		suite.ask(&app, "POST /file", File{data = {0, '\\', 0xff}, small = runik.Bytes{}})
		runik.close(&app)
		testing.expect_value(t, tell(t, &admin, "select string_agg(column_name || ' ' || data_type || ' ' || is_nullable, ', ' order by ordinal_position) from information_schema.columns where table_name = 'file' and table_schema = 'test_bytea'"), "id bigint NO, data bytea NO, small bytea YES")
		testing.expect_value(t, tell(t, &admin, "select string_agg(concat_ws(' ', id, encode(data, 'hex'), length(small)), ', ' order by id) from file"), "1 005cff 0, 7 00ff")
	}
	{
		File :: struct {
			id:    runik.Id,
			data:  string,
			small: Maybe([]u8),
		}
		testing.expect_value(t, opens(url, files(File)), "table file, column data: it is bytea, and File.data is a string, which cannot hold every value of it\ntable file, column small: it is bytea, and File.small is a Maybe([]u8), which cannot hold every value of it")
	}
	tell(t, &admin, "create table json (id bigint generated by default as identity, data jsonb not null, name text not null)")
	{
		Json :: struct {
			id:   runik.Id,
			data: runik.Bytes,
			name: runik.Bytes,
		}
		contract :: proc(app: ^runik.App) {
			add :: proc(caps: ^Thing_Caps(Json), input: Json) -> Json {
				return runik.create(&caps.things, input)
			}
			runik.table(app, "json", Json)
			runik.route(app, "POST /json", type_of(add), add)
		}
		testing.expect_value(t, opens(url, contract), "table json, column data: it is jsonb, and Json.data is a Bytes, which cannot hold every value of it\ntable json, column name: it is text, and Json.name is a Bytes, which cannot hold every value of it")
	}
}

// Many rows with one question fit into a table of somebody else as one does, whatever its columns are. Which id belongs to which
// row is known because they go up. Where they do not, nobody guesses. And a list without rows is no question.
@(test)
many_rows_and_the_tables_that_are_there :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	admin: Database
	url := schema_for(t, "lists", &admin)
	if url == "" {return}
	defer pq.finish(admin.conn)
	Old :: struct {
		id:     runik.Id,
		small:  i16,
		middle: Maybe(i32),
		real:   f32,
		word:   string,
		doc:    []string,
	}
	Old_Caps :: struct {
		old: runik.Cap(Old, runik.Id, {.Read, .Create}, runik.No_Failure),
	}
	Many :: struct {
		count: int,
	}
	add_many :: proc(caps: ^Old_Caps, input: Many) -> []Old {
		rows := make([]Old, input.count)
		for &row, i in rows {
			row = {small = i16(-i), real = 0.1, word = fmt.aprint("word", i), doc = make([]string, i)}
			if i > 0 {
				row.middle, row.doc[0] = i32(i), `"`
			}
		}
		runik.create_many(&caps.old, rows)
		return rows
	}
	list :: proc(caps: ^Old_Caps) -> []Old {
		return runik.find(&caps.old)
	}
	contract :: proc(app: ^runik.App) {
		runik.table(app, "old", Old)
		runik.route(app, "POST /old", type_of(add_many), add_many)
		runik.route(app, "GET /old", type_of(list), list)
	}
	COLUMNS :: "small smallint not null, middle integer, \"real\" real not null, word varchar not null, doc json not null, more text default 'x'"
	nbio.ensure_thread_event_loop()
	tell(t, &admin, "create table old (id bigint generated by default as identity (start with 5) primary key, " + COLUMNS + ")")
	{
		app: runik.App
		testing.expect_value(t, runik.open(&app, contract, url), "")
		defer runik.close(&app)
		// It takes no connection, so it opens no transaction.
		testing.expect_value(t, suite.show(suite.ask(&app, "POST /old", Many{0})), "200 []")
		testing.expect_value(t, len((^Store)(app.held).lines), 0)
		ROWS :: `200 [{"id":5,"small":0,"real":0.1,"word":"word 0","doc":[]},{"id":6,"small":-1,"middle":1,"real":0.1,"word":"word 1","doc":["\""]}]`
		testing.expect_value(t, suite.show(suite.ask(&app, "POST /old", Many{2})), ROWS)
		testing.expect_value(t, suite.show(suite.ask(&app, "GET /old")), ROWS)
	}
	tell(t, &admin, "drop table old; create table old (id bigint generated by default as identity (start with 100 increment by -1 maxvalue 100 minvalue 1) primary key, " + COLUMNS + ")")
	{
		app: runik.App
		testing.expect_value(t, runik.open(&app, contract, url), "")
		defer runik.close(&app)
		testing.expect_value(t, suite.ids(suite.ask(&app, "POST /old", Many{1})), "200 100")
		down := suite.ask(&app, "POST /old", Many{2})
		testing.expect_value(t, down.fault, "add_many: old: the ids of the new rows do not go up, so nobody knows which belongs to which row")
		testing.expect_value(t, suite.ids(suite.ask(&app, "GET /old")), "200 100")
	}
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
asks_by_hand :: proc(app: ^runik.App, turn: ^runik.Turn, route: int, q: runik.Ask, is_old := false) {
	r := &app.routes[route]
	turn^ = {
		app    = app,
		route  = r,
		order  = r.when_old if is_old else r.order,
		is_old = is_old,
		now    = 1,
		memory = context.allocator,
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

// An operation that asks one question sends it with its transaction in one message. When a login has to be looked up
// first, there are two, and they need a snapshot. That is so for this turn, and not for the operation from then on.
@(test)
an_old_token_is_a_matter_of_its_turn :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	Known :: struct {
		caller: Whom,
		rows:   runik.Cap(Row, Row_Id, {.Read}, runik.No_Failure),
	}
	Whom :: struct {
		id: Row_Id,
	}
	whom :: proc(caps: ^Reads, input: Whom) -> Whom {return input}
	mine :: proc(caps: ^Known) -> []Row {return runik.find(&caps.rows)}
	admin: Database
	url := schema_for(t, "old", &admin)
	if url == "" {return}
	defer pq.finish(admin.conn)
	nbio.ensure_thread_event_loop()
	app: runik.App
	testing.expect_value(t, runik.open(&app, proc(app: ^runik.App) {
		runik.token(app, Whom, "30d")
		runik.table(app, "rows", Row)
		runik.step(app, "step whom", type_of(whom), whom, every = "5m")
		runik.route(app, "GET /mine", type_of(mine), mine, takes = {.Bearer})
	}, url), "")
	defer runik.close(&app)
	ALONE, OLD :: false, true
	for is_old in ([]bool{ALONE, OLD, ALONE}) {
		turn: runik.Turn
		one := runik.Ask{verb = .Read, row = type_info_of(Row), table = app.tables[0], id = 1}
		asks_by_hand(&app, &turn, 1, one, is_old)
		testing.expect(t, tick_until(&turn.has_step), "no answer")
		testing.expect_value(t, turn.step, runik.Step.Done)
		testing.expect_value(t, (^Held)(turn.held).mode, Mode.Snapshot if is_old else Mode.Alone)
		if is_old {
			turn.has_step, turn.place = false, 1
			if step := ask(&turn, new_clone(one)); step != .Waits {
				turn.step, turn.has_step = step, true
			}
			testing.expect(t, tick_until(&turn.has_step), "no answer")
			testing.expect_value(t, turn.step, runik.Step.Done)
		}
		ends_by_hand(&turn)
		testing.expect(t, tick_until(&turn.is_over), "it does not end")
		testing.expect(t, !(^Store)(app.held).roles[1].asks_more, "its operation gets a snapshot from now on")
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
		asks_by_hand(&app, &turn, 0, {verb = .Create, limit = 1, table = app.tables[0], value = new_clone(Row{name = fmt.aprint(i)})})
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
	asks_by_hand(&app, &read, 1, {verb = .Read, row = type_info_of(Row), table = table, id = 1})
	until(t, &read)
	ends_by_hand(&read)
	for my.lines[0].state == .Opening {
		nbio.tick(10 * time.Millisecond)
	}
	testing.expect(t, my.lines[0].state == .Ready)

	writer, first, second, last: runik.Turn
	asks_by_hand(&app, &writer, 0, {verb = .Create, limit = 1, table = table, value = new_clone(Row{name = "a"})})
	until(t, &writer)
	// Nobody knows yet how long this question takes, so both wait for the connection that the writer has. When
	// the first has its answer, it turns out to be short.
	page := runik.Ask{verb = .Find, row = type_info_of(Row), table = table, field = runik.EVERY_ROW, limit = 10}
	asks_by_hand(&app, &first, 1, page)
	asks_by_hand(&app, &second, 1, page)
	asks_by_hand(&app, &last, 0, {verb = .Create, limit = 1, table = table, value = new_clone(Row{name = "b"})})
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

// ---- SQL that fails well

@(private = "file")
Pair_Caps :: struct {
	now:  runik.Time,
	rows: runik.Cap(Row, Row_Id, {.Create}, runik.No_Failure),
	sql:  runik.Sql({.Create}, runik.No_Failure),
}
@(private = "file")
Look_Caps :: struct {
	now:  runik.Time,
	rows: runik.Cap(Row, Row_Id, {.Read}, runik.No_Failure),
	sql:  runik.Sql({.Read}, runik.No_Failure),
}

// 200 rows of 100,000 bytes: 20 MB, more than a question may bring back.
@(private = "file")
BIG :: "select g::bigint as id, repeat('x', 100000) as name from generate_series(1, 200) g"
// Counts for much longer than anybody waits.
@(private = "file")
SLOW :: "select count(*) from generate_series(1, 200000000)"
SORT :: "select g::bigint as id, repeat('x', 500) as name from generate_series(1, 200000) g order by g desc"

@(private = "file")
limits_contract :: proc(app: ^runik.App) {
	add_row :: proc(caps: ^Pair_Caps) {
		runik.create(&caps.rows, Row{name = "one"})
	}
	all_rows :: proc(caps: ^Look_Caps) -> []Row {
		return runik.find(&caps.rows)
	}
	big :: proc(caps: ^Look_Caps) -> []Row {
		return runik.query(&caps.sql, BIG, Row)
	}
	slow :: proc(caps: ^Look_Caps) -> []i64 {
		return runik.query(&caps.sql, SLOW, i64)
	}
	sort :: proc(caps: ^Look_Caps) -> []Row {
		return runik.query(&caps.sql, SORT, Row)
	}
	runik.table(app, "rows", Row)
	runik.route(app, "POST /row", type_of(add_row), add_row)
	runik.route(app, "GET /rows", type_of(all_rows), all_rows)
	runik.route(app, "GET /big", type_of(big), big)
	runik.route(app, "GET /slow", type_of(slow), slow)
	runik.route(app, "GET /sort", type_of(sort), sort)
	runik.queries(app, {{name = "big.sql", data = transmute([]byte)string(BIG)}, {name = "slow.sql", data = transmute([]byte)string(SLOW)}, {name = "sort.sql", data = transmute([]byte)string(SORT)}})
}

// SQL that Postgres does not take keeps the app from opening, and says where it is.
@(test)
sql_that_postgres_refuses :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	admin: Database
	url := schema_for(t, "refused", &admin)
	if url == "" {return}
	defer pq.finish(admin.conn)
	app: runik.App
	problem := runik.open(&app, proc(app: ^runik.App) {
		limits_contract(app)
		runik.queries(app, {{name = "wrong.sql", data = transmute([]byte)string("-- A column that is not there.\nselect id,\n  nothing\nfrom rows")}})
	}, url)
	defer runik.close(&app)
	testing.expect_value(t, problem, `queries/wrong.sql:3: column "nothing" does not exist`)
}

// An answer over 16 MB and a query that takes longer than the app waits give a 500. Nothing of the turn stays,
// and the next request is answered.
@(test)
sql_that_goes_too_far :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	admin: Database
	url := schema_for(t, "far", &admin)
	if url == "" {return}
	defer pq.finish(admin.conn)
	nbio.ensure_thread_event_loop()
	// With the usual patience, so that 20 MB have the time to come, however busy the machine is.
	{
		app: runik.App
		testing.expect_value(t, runik.open(&app, limits_contract, url), "")
		defer runik.close(&app)
		large_sort := suite.ask(&app, "GET /sort")
		testing.expect_value(t, large_sort.status, 500)
		testing.expect(t, strings.contains(large_sort.fault, "temporary file size exceeds temp_file_limit"), large_sort.fault)
		big := suite.ask(&app, "GET /big")
		testing.expect_value(t, big.status, 500)
		testing.expect(t, strings.contains(big.fault, "queries/big.sql: the answer has more than 16777216 bytes"), big.fault)
		testing.expect_value(t, suite.ask(&app, "POST /row").status, 204)
	}
	app := runik.App {
		patience = 300 * time.Millisecond,
	}
	testing.expect_value(t, runik.open(&app, limits_contract, url), "")
	defer runik.close(&app)
	connect_first(&app)
	start := time.tick_now()
	slow := suite.ask(&app, "GET /slow")
	testing.expect_value(t, slow.status, 500)
	testing.expect(t, strings.contains(slow.fault, "queries/slow.sql: it took longer than 300ms"), slow.fault)
	testing.expect(t, time.tick_since(start) < 2 * time.Second, "the query was not stopped in time")
	testing.expect_value(t, suite.ask(&app, "POST /row").status, 204)
	testing.expect_value(t, suite.ids(suite.ask(&app, "GET /rows")), "200 1 2")
}

// A transaction that a turn leaves alone for longer than the app waits is ended by the server, and nothing of
// it is saved.
@(test)
a_transaction_left_alone :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	admin: Database
	url := schema_for(t, "alone", &admin)
	if url == "" {return}
	defer pq.finish(admin.conn)
	nbio.ensure_thread_event_loop()
	app := runik.App {
		patience = 300 * time.Millisecond,
	}
	testing.expect_value(t, runik.open(&app, limits_contract, url), "")
	defer runik.close(&app)
	connect_first(&app)
	turn: runik.Turn
	asks_by_hand(&app, &turn, 0, {verb = .Create, limit = 1, row = type_info_of(Row), table = app.tables[0], value = new_clone(Row{name = "left"})})
	testing.expect(t, tick_until(&turn.has_step))
	testing.expect_value(t, turn.step, runik.Step.Done)
	ticks(700 * time.Millisecond)
	turn.has_step, turn.phase = false, .Ends
	if finish(&turn, true) == .Waits {
		tick_until(&turn.is_over)
	}
	testing.expect_value(t, tell(t, &admin, "select count(*) from rows"), "0")
	testing.expect_value(t, suite.ask(&app, "POST /row").status, 204)
}

// A turn that waits too long for a lock starts again, as when another turn changed what it read.
@(test)
a_lock_that_is_held :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	admin: Database
	url := schema_for(t, "lock", &admin)
	if url == "" {return}
	defer pq.finish(admin.conn)
	nbio.ensure_thread_event_loop()
	app: runik.App
	testing.expect_value(t, runik.open(&app, limits_contract, url), "")
	defer runik.close(&app)
	// The connection is there before the lock: preparing its statements would wait for the lock as well.
	testing.expect_value(t, suite.ask(&app, "POST /row").status, 204)
	Holder :: struct {
		url:   string,
		holds: sync.Sema,
	}
	holder := Holder{url = url}
	locker := thread.create_and_start_with_poly_data(&holder, proc(holder: ^Holder) {
		db := Database{url = holder.url}
		if dial(&db, "runik test") != "" {
			sync.post(&holder.holds)
			return
		}
		defer pq.finish(db.conn)
		sql(&db, "begin; lock table rows in access exclusive mode")
		sync.post(&holder.holds)
		sql(&db, "select pg_sleep(1.2); commit")
	})
	defer thread.destroy(locker)
	sync.wait(&holder.holds)
	turn := runik.Turn {
		app    = &app,
		route  = &app.routes[0],
		now    = 1,
		native = true,
		memory = context.allocator,
	}
	runik.play(&turn)
	thread.join(locker)
	testing.expect_value(t, turn.out.status, 204)
	testing.expect(t, turn.tries >= 1, "it did not start again")
	testing.expect_value(t, tell(t, &admin, "select count(*) from rows"), "2")
}

// A name means a table of the app, also for the role of an operation that has a schema of its own name.
@(test)
names_are_of_the_app :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	admin: Database
	schema_for(t, "names", &admin)
	if admin.conn == nil {return}
	defer pq.finish(admin.conn)
	// As Postgres looks names up by default: first in the schema called like the role.
	url := fmt.aprintf(`%s?options=-csearch_path%%3D%%22%%24user%%22%%2Ctest_names`, admin.url)
	nbio.ensure_thread_event_loop()
	app: runik.App
	testing.expect_value(t, runik.open(&app, limits_contract, url), "")
	defer runik.close(&app)
	role := (^Store)(app.held).roles[1].name
	tell(t, &admin, fmt.aprintf(`drop schema if exists "%s" cascade; create schema "%s"; create table "%s".rows (id bigint, name text); insert into "%s".rows values (7, 'not of the app'); grant usage on schema "%s" to "%s"; grant select on "%s".rows to "%s"`, role, role, role, role, role, role, role, role))
	defer tell(t, &admin, fmt.aprintf(`drop schema "%s" cascade`, role))
	testing.expect_value(t, suite.show(suite.ask(&app, "GET /rows")), "200 []")
}

// In a store to try things in, the server ends the connection of a turn between its last question and its end.
// The turn hears that nothing was saved, and the next one is answered.
@(test)
a_try_loses_its_connection :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	admin: Database
	url := schema_for(t, "lost_try", &admin)
	if url == "" {return}
	defer pq.finish(admin.conn)
	nbio.ensure_thread_event_loop()
	app := runik.App {
		tries = true,
	}
	testing.expect_value(t, runik.open(&app, limits_contract, url), "")
	defer runik.close(&app)
	turn: runik.Turn
	asks_by_hand(&app, &turn, 0, {verb = .Create, limit = 1, row = type_info_of(Row), table = app.tables[0], value = new_clone(Row{name = "lost"})})
	testing.expect(t, tick_until(&turn.has_step))
	h := (^Held)(turn.held)
	tell(t, &admin, fmt.aprintf("select pg_terminate_backend(%d)", pq.backendPID(h.line.conn)))
	ticks(200 * time.Millisecond)
	testing.expect_value(t, len(app.adapter.trying.changed(&turn)), 0)
	turn.has_step, turn.phase = false, .Ends
	testing.expect_value(t, finish(&turn, true), runik.Step.Refused)
	testing.expect_value(t, suite.ask(&app, "POST /row").status, 204)
	// The id that the lost turn took is used up.
	testing.expect_value(t, suite.ids(suite.ask(&app, "GET /rows")), "200 2")
}

// An app that only reads a table that is not its own leaves it as it is, and makes no table of its own.
@(test)
an_app_that_only_reads :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	admin: Database
	url := schema_for(t, "reads", &admin)
	if url == "" {return}
	defer pq.finish(admin.conn)
	tell(t, &admin, "create table rows (id integer primary key, name text not null); insert into rows values (3, 'there before')")
	SHAPE :: `select string_agg(column_name || ' ' || data_type || ' ' || coalesce(column_default, '-') || ' ' || is_identity, ', ' order by ordinal_position) from information_schema.columns where table_schema = 'test_reads' and table_name = 'rows'`
	TABLES :: `select string_agg(tablename, ' ' order by tablename) from pg_tables where schemaname = 'test_reads'`
	before := tell(t, &admin, SHAPE)
	nbio.ensure_thread_event_loop()
	app: runik.App
	testing.expect_value(t, runik.open(&app, proc(app: ^runik.App) {
		all_rows :: proc(caps: ^Look_Caps) -> []Row {
			return runik.find(&caps.rows)
		}
		runik.table(app, "rows", Row)
		runik.route(app, "GET /rows", type_of(all_rows), all_rows)
	}, url), "")
	defer runik.close(&app)
	testing.expect_value(t, suite.show(suite.ask(&app, "GET /rows")), `200 [{"id":3,"name":"there before"}]`)
	testing.expect_value(t, tell(t, &admin, SHAPE), before)
	testing.expect_value(t, tell(t, &admin, TABLES), "rows")
}

// Without a language text has the same order in every database: that of its bytes. A query can ask for Thai.
@(test)
the_order_of_text :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	admin: Database
	url := schema_for(t, "order", &admin)
	if url == "" {return}
	defer pq.finish(admin.conn)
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
	}, url), "")
	defer runik.close(&app)
	tell(t, &admin, "insert into rows (name) values ('แมว'), ('ขา'), ('เก้า'), ('ฮา'), ('กา')")
	testing.expect_value(t, suite.show(suite.ask(&app, "GET /bytes")), `200 ["กา","ขา","ฮา","เก้า","แมว"]`)
	testing.expect_value(t, suite.show(suite.ask(&app, "GET /thai")), `200 ["กา","เก้า","ขา","แมว","ฮา"]`)
}

// ---- the owner

@(private = "file")
COUNT :: "select count(*) from rows"

@(private = "file")
count_contract :: proc(app: ^runik.App) {
	count :: proc(caps: ^Look_Caps) -> []i64 {
		return runik.query(&caps.sql, COUNT, i64)
	}
	runik.table(app, "rows", Row)
	runik.route(app, "GET /count", type_of(count), count)
	runik.queries(app, {{name = "count.sql", data = transmute([]byte)string(COUNT)}})
}

// end_owner ends the connection of the owner from the side of the server, if the app still has one.
@(private = "file")
end_owner :: proc(t: ^testing.T, admin: ^Database, app: ^runik.App) {
	store := (^Store)(app.held)
	if store.owner.conn != nil {
		tell(t, admin, fmt.aprintf("select pg_terminate_backend(%d)", pq.backendPID(store.owner.conn)))
	}
}

// A live app asks nothing of the owner once it is open: when that connection is gone, a query that nobody
// asked yet is answered.
@(test)
a_live_app_needs_no_owner :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	admin: Database
	url := schema_for(t, "no_owner", &admin)
	if url == "" {return}
	defer pq.finish(admin.conn)
	nbio.ensure_thread_event_loop()
	app: runik.App
	testing.expect_value(t, runik.open(&app, count_contract, url), "")
	defer runik.close(&app)
	end_owner(t, &admin, &app)
	first := suite.ask(&app, "GET /count")
	testing.expect(t, first.status == 200 || first.status == 503, suite.show(first))
	testing.expect_value(t, suite.show(suite.ask(&app, "GET /count")), "200 [0]")
}

// A store to try things in asks the owner when a pair first comes. When that connection is gone, nobody is at
// fault: the turn hears 503, and nothing is remembered.
@(test)
a_try_without_its_owner :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	admin: Database
	url := schema_for(t, "try_owner", &admin)
	if url == "" {return}
	defer pq.finish(admin.conn)
	nbio.ensure_thread_event_loop()
	app := runik.App {
		tries = true,
	}
	testing.expect_value(t, runik.open(&app, count_contract, url), "")
	defer runik.close(&app)
	end_owner(t, &admin, &app)
	ticks(100 * time.Millisecond)
	testing.expect_value(t, suite.ask(&app, "GET /count").status, 503)
	testing.expect_value(t, len((^Store)(app.held).read), 0)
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
	admin: Database
	url := schema_for(t, "dropped_unique", &admin)
	if url == "" {return}
	defer pq.finish(admin.conn)
	testing.expect_value(t, opens(url, unique_names), "")
	problem := opens(url, any_names)
	testing.expect(t, strings.contains(problem, `@unique`) && strings.contains(problem, `drop index "test_dropped_unique"."runik_rows.name_key"`), problem)
	testing.expect_value(t, tell(t, &admin, "select count(*) from pg_indexes where schemaname = 'test_dropped_unique' and indexname = 'runik_rows.name_key'"), "1")
}

// A unique index that somebody else made is left alone. One that means what a @unique means answers with its
// failure, and the app makes no second one.
@(test)
unique_indexes_of_somebody_else :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	admin: Database
	url := schema_for(t, "their_unique", &admin)
	if url == "" {return}
	defer pq.finish(admin.conn)
	tell(t, &admin, "create table rows (id bigint generated by default as identity primary key, name text not null); create unique index their_name on rows (name); create unique index their_lower on rows (lower(name))")
	testing.expect_value(t, opens(url, any_names), "")
	nbio.ensure_thread_event_loop()
	app: runik.App
	testing.expect_value(t, runik.open(&app, unique_names, url), "")
	defer runik.close(&app)
	testing.expect_value(t, suite.ask(&app, "POST /one").status, 204)
	testing.expect_value(t, suite.show(suite.ask(&app, "POST /one")), `409 {"error":"taken","message":"this name is taken"}`)
	testing.expect_value(t, tell(t, &admin, "select string_agg(indexname, ' ' order by indexname) from pg_indexes where schemaname = 'test_their_unique' and tablename = 'rows'"), "rows_pkey their_lower their_name")
}

// ---- how many connections

// DATABASE_CONNECTIONS is the most that an app has while it answers requests: with fewer connections than
// two for each processor, fewer threads answer.
@(test)
connections_have_a_ceiling :: proc(t: ^testing.T) {
	// Not through DATABASE_CONNECTIONS: the tests that open apps at the same time would read it too.
	for together in ([]int{2, 3, 6, 7, 20, 100}) {
		each, threads := shares(together, 10)
		testing.expectf(t, threads * each <= together, "%d connections: %d threads of %d", together, threads, each)
	}
	each, threads := shares(6, 10)
	testing.expect_value(t, threads, 3)
	testing.expect_value(t, each, 2)
}

// The way to a database far away is not the time of its statements: a statement that is short there still
// counts as short, and takes a connection that others share.
@(test)
a_database_far_away :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	admin: Database
	url := schema_for(t, "far", &admin)
	if url == "" {return}
	defer pq.finish(admin.conn)
	far, far_url := far_away(url, time.Millisecond)
	defer stop_far(far)
	nbio.ensure_thread_event_loop()
	app: runik.App
	testing.expect_value(t, runik.open(&app, limits_contract, far_url), "")
	defer runik.close(&app)
	// As a turn of the sandbox, which asks one statement alone when it can. The shortest of the last ones counts.
	// A busy machine makes some of them slow, and all of them for a while. If the way counted, none would ever be
	// short.
	since := time.tick_now()
	for takes_long((^Store)(app.held).words[0].find[0].key) {
		if time.tick_since(since) > 20 * time.Second {
			testing.fail_now(t, "a page of no rows counts as long")
		}
		turn := runik.Turn {
			app    = &app,
			route  = &app.routes[1],
			now    = 1,
			memory = context.allocator,
		}
		runik.play(&turn)
		testing.expect_value(t, turn.out.status, 200)
	}
}

// When the database refuses a change at its end, surely nothing of it is saved, and nobody who listens has missed anything.
// When the connection breaks before the answer to the commit is there, nobody knows. Here it was saved.
@(test)
who_listens_comes_back_when_nobody_knows :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	admin: Database
	url := schema_for(t, "nobody_knows", &admin)
	if url == "" {return}
	defer pq.finish(admin.conn)
	tell(t, &admin, "create table parents (id bigint primary key); insert into parents values (1); create table children (id bigint generated by default as identity primary key, parent bigint not null references parents (id) deferrable initially deferred)")
	@(static) far: ^Far
	far_url: string
	far, far_url = far_away(url, 0)
	defer stop_far(far)
	Child :: struct {
		id:     runik.Id,
		parent: i64,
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
	nbio.ensure_thread_event_loop()
	app: runik.App
	testing.expect_value(t, runik.open(&app, proc(app: ^runik.App) {
		add :: proc(caps: ^Adds_And_Tells, input: Child) -> Child {
			runik.tell(&caps.added, Added{input.parent})
			child := runik.create(&caps.rows, input)
			sync.atomic_store(&far.cuts, input.parent == 1)
			return child
		}
		listen :: proc(caps: ^Nothing) -> bool {return true}
		runik.table(app, "children", Child)
		runik.route(app, "GET /children", type_of(listen), listen, hears = {Added})
		runik.route(app, "POST /children", type_of(add), add)
	}, far_url), "")
	defer runik.close(&app)
	hub := live.make_hub()
	defer live.close_hub(&hub)
	defer live.forget_all()
	app.hub = &hub
	listens: live.Seat
	live.sit_down(&hub, &listens, "0")
	defer live.stand_up(&listens)

	testing.expect_value(t, suite.ask(&app, "POST /children", Child{parent = 99}).status, 503)
	nbio.tick(0)
	testing.expect_value(t, listens.late, 0)
	testing.expect_value(t, len(listens.kept), 0)

	testing.expect_value(t, suite.ask(&app, "POST /children", Child{parent = 1}).status, 503)
	nbio.tick(0)
	testing.expect_value(t, listens.late, 4503)
	testing.expect_value(t, tell(t, &admin, "select count(*) from children"), "1")
	sync.atomic_store(&far.cuts, false) // for the rest of what the app has to say
}

// ---- the queue for a connection

// A turn waits for a connection at most as long as the app waits for the database, and then hears 503. The
// queue of a thread is not longer than MOST_WAITING: who comes after that hears 503 at once.
@(test)
the_queue_for_a_connection_ends :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	admin: Database
	url := schema_for(t, "queue", &admin)
	if url == "" {return}
	defer pq.finish(admin.conn)
	nbio.ensure_thread_event_loop()
	app := runik.App {
		patience = 300 * time.Millisecond,
	}
	testing.expect_value(t, runik.open(&app, rows_contract, url), "")
	defer runik.close(&app)
	(^Store)(app.held).lines_each = 2 // one for short questions, and one for all others
	connect_first(&app)
	row := runik.Ask{verb = .Create, limit = 1, row = type_info_of(Row), table = app.tables[0], value = new_clone(Row{name = "first"})}

	// The other connection is busy for longer than anybody waits. A turn that held it would be ended by the
	// server as soon, so it is held by hand.
	_, other := short_and_other(my.lines)
	other[0].is_held = true
	waiting := make([]runik.Turn, MOST_WAITING + 1)
	for &turn in waiting {
		asks_by_hand(&app, &turn, 0, row)
	}
	last := &waiting[MOST_WAITING]
	testing.expect(t, last.has_step && last.step == .Lost, "one more than a queue holds waits too")
	testing.expect(t, !waiting[0].has_step, "the first who waits did not wait")
	testing.expect(t, tick_until(&waiting[MOST_WAITING - 1].has_step), "nobody tells those who wait that they waited too long")
	for turn in waiting {
		testing.expect_value(t, turn.step, runik.Step.Lost)
	}
	other[0].is_held = false
	testing.expect_value(t, suite.ask(&app, "GET /rows").status, 200)
}

// A limit of the database or of the address, such as lock_timeout, may stop Postgres while it reads a query.
// Then it has said nothing about the query, and nothing is remembered as a refusal.
@(test)
a_query_that_could_not_be_read :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	admin: Database
	url := schema_for(t, "not_read", &admin)
	if url == "" {return}
	defer pq.finish(admin.conn)
	tell(t, &admin, "create table rows (id bigint generated by default as identity primary key, name text not null)")
	owner := Database{url = url}
	testing.expect_value(t, dial(&owner, "runik owner"), "")
	defer pq.finish(owner.conn)
	app: runik.App
	app.memory = context.allocator
	app.tables.allocator = context.allocator
	app.routes.allocator = context.allocator
	app.queries = make(map[u64]^runik.Query)
	count_contract(&app)
	testing.expect_value(t, learn_to_read(&owner, "test_not_read", app.tables[:]), "")
	tell(t, &owner, "set lock_timeout = 50")
	tell(t, &admin, "begin; lock table rows in access exclusive mode")
	about, lost := read_query(&owner, tell(t, &owner, "select current_user"), "", "count.sql", COUNT, nil)
	tell(t, &admin, "rollback")
	testing.expect_value(t, about.refused, "")
	testing.expect(t, lost != "", "a lock that it waited for too long is not a refusal")
}

// connect_first makes the connections of this thread, for a test whose patience is too short to wait for them
// on a busy machine.
@(private = "file")
connect_first :: proc(app: ^runik.App) {
	for line in lines_of((^Store)(app.held)) {
		if line.state == .Down {
			open_line(line)
		}
	}
	for line in my.lines {
		for line.state == .Opening {
			nbio.tick(10 * time.Millisecond)
		}
	}
}

// Whatever a table has already, a @unique holds when the app opens, or the app does not open and says what is
// in the way. Its own unique indexes have a name that nobody else gives them.
@(test)
unique_holds_whatever_is_there :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	cases := []struct {
		name, before: string,
		unique:       bool, // the contract has the @unique
		wanted:       string, // the second POST /one, or what the app says when it does not open
	} {
		{"partial", "create unique index rows_name_key on rows (name) where id < 0", true, "409"},
		{"not_unique", "create index rows_name_key on rows (name)", true, "409"},
		{"deferred", "alter table rows add constraint one_name unique (name) deferrable initially deferred", true, "409"},
		{"theirs", "create unique index rows_name_key on rows (name)", true, "409"},
		{"prisma", "create unique index rows_name_key on rows (name)", false, "500"}, // opens, and says so on stderr
		{"in_the_way", `create index "runik_rows.name_key" on rows (name)`, true, `"runik_rows.name_key" is in the way: it is not unique. Drop it: drop index "test_u_in_the_way"."runik_rows.name_key"`},
		{"ours_left", `create unique index "runik_rows.name_key" on rows (name)`, false, `drop index "test_u_ours_left"."runik_rows.name_key"`},
	}
	for c in cases {
		admin: Database
		url := schema_for(t, fmt.tprintf("u_%s", c.name), &admin)
		if url == "" {return}
		tell(t, &admin, fmt.tprintf("create table rows (id bigint generated by default as identity primary key, name text not null); %s", c.before))
		nbio.ensure_thread_event_loop()
		app: runik.App
		if problem := runik.open(&app, unique_names if c.unique else any_names, url); problem != "" {
			testing.expectf(t, strings.contains(problem, c.wanted), "%s: %s", c.name, problem)
		} else {
			first := suite.ask(&app, "POST /one")
			second := suite.ask(&app, "POST /one")
			testing.expectf(t, first.status == 204 && fmt.tprint(second.status) == c.wanted, "%s: %s, then %s", c.name, suite.show(first), suite.show(second))
		}
		runik.close(&app)
		pq.finish(admin.conn)
	}
}

// When the connection of the owner of a store to try things in is gone, a turn that needs it hears 503, and
// the program goes on. A query that it could not read is not refused for it.
@(test)
a_try_whose_owner_is_gone :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	admin: Database
	url := schema_for(t, "try_gone", &admin)
	if url == "" {return}
	defer pq.finish(admin.conn)
	nbio.ensure_thread_event_loop()
	app := runik.App {
		tries = true,
	}
	testing.expect_value(t, runik.open(&app, limits_contract, url), "")
	defer runik.close(&app)
	end_owner(t, &admin, &app)
	ticks(100 * time.Millisecond)
	testing.expect_value(t, suite.ask(&app, "POST /row").status, 503)

	// A wrong query that the stories add while they run is learned late, by the owner.
	query := runik.Query{key = 4711, name = "count.sql", text = "select count(*) + 1 from rows", wrong = 1}
	turn: runik.Turn
	turn.app, turn.route, turn.memory = &app, &app.routes[1], context.allocator
	begin(&turn)
	q := runik.Ask{verb = .Query, query = &query, row = type_info_of(i64)}
	testing.expect_value(t, ask(&turn, &q), runik.Step.Lost)
	testing.expect_value(t, query.refused, "")
}

// ---- tables that no operation writes

@(private = "file")
Noted :: struct {
	id:   Row_Id,
	name: string,
	note: Maybe(string),
}
@(private = "file")
Look_Noted :: struct {
	now:  runik.Time,
	rows: runik.Cap(Noted, Row_Id, {.Read}, runik.No_Failure),
}
@(private = "file")
noted_rows :: proc(app: ^runik.App) {
	all_noted :: proc(caps: ^Look_Noted) -> []Noted {
		return runik.find(&caps.rows)
	}
	runik.table(app, "rows", Noted)
	runik.route(app, "GET /rows", type_of(all_noted), all_noted)
}
@(private = "file")
indexed_rows :: proc(app: ^runik.App) {
	all_rows :: proc(caps: ^Look_Caps) -> []Row {
		return runik.find(&caps.rows)
	}
	runik.table(app, "rows", Row)
	runik.index(app, Row, "name")
	runik.route(app, "GET /rows", type_of(all_rows), all_rows)
}

// The app never changes a table that no operation writes: a field without a column keeps it from opening, and
// an index that is not there is a line on stderr. A table that is not there at all is made.
@(test)
a_table_that_nobody_writes :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	admin: Database
	url := schema_for(t, "nobody_writes", &admin)
	if url == "" {return}
	defer pq.finish(admin.conn)
	tell(t, &admin, "create table rows (id bigint generated by default as identity primary key, name text not null)")
	problem := opens(url, noted_rows)
	testing.expect(t, strings.contains(problem, "note"), problem)
	testing.expect_value(t, opens(url, indexed_rows), "")
	testing.expect_value(t, tell(t, &admin, "select string_agg(column_name, ' ' order by ordinal_position) from information_schema.columns where table_schema = 'test_nobody_writes' and table_name = 'rows'"), "id name")
	testing.expect_value(t, tell(t, &admin, "select string_agg(indexname, ' ') from pg_indexes where schemaname = 'test_nobody_writes'"), "rows_pkey")
	tell(t, &admin, "drop table rows")
	testing.expect_value(t, opens(url, indexed_rows), "")
	testing.expect_value(t, tell(t, &admin, "select count(*) from pg_indexes where schemaname = 'test_nobody_writes' and tablename = 'rows'"), "2")
}

// ---- names of indexes

@(private = "file")
Order :: struct {
	id:        Row_Id,
	item_name: string,
}
@(private = "file")
Order_Item :: struct {
	id:   Row_Id,
	name: string,
}
@(private = "file")
Order_Caps :: struct {
	orders: runik.Cap(Order, Row_Id, {.Create}, runik.No_Failure),
	items:  runik.Cap(Order_Item, Row_Id, {.Create}, runik.No_Failure),
}
@(private = "file")
orders_contract :: proc(unique: bool) -> proc(app: ^runik.App) {
	add_order :: proc(caps: ^Order_Caps) {
		runik.create(&caps.orders, Order{item_name = "a"})
		runik.create(&caps.items, Order_Item{name = "a"})
	}
	plain :: proc(app: ^runik.App) {
		runik.table(app, "order", Order)
		runik.table(app, "order_item", Order_Item)
		runik.index(app, Order, "item_name")
		runik.index(app, Order_Item, "name")
		runik.route(app, "POST /orders", type_of(add_order), add_order)
	}
	once :: proc(app: ^runik.App) {
		runik.table(app, "order", Order)
		runik.table(app, "order_item", Order_Item)
		runik.unique(app, Order, "item_name")
		runik.unique(app, Order_Item, "name")
		runik.route(app, "POST /orders", type_of(add_order), add_order)
	}
	return once if unique else plain
}

// Table order with item_name and table order_item with name have an index each, whatever the names of their
// indexes would be when only an underscore stood between the table and its columns.
@(test)
indexes_of_tables_with_names_alike :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	for unique in ([]bool{false, true}) {
		admin: Database
		url := schema_for(t, fmt.tprintf("alike_%v", unique), &admin)
		if url == "" {return}
		testing.expect_value(t, opens(url, orders_contract(unique)), "")
		testing.expect_value(t, tell(t, &admin, fmt.tprintf("select count(*) from pg_indexes where schemaname = 'test_alike_%v' and indexname not like '%%pkey'", unique)), "2")
		pq.finish(admin.conn)
	}
	// An index that an earlier version made, with exactly these columns in this order, is enough.
	admin: Database
	url := schema_for(t, "alike_before", &admin)
	if url == "" {return}
	defer pq.finish(admin.conn)
	tell(t, &admin, `create table "order" (id bigint generated by default as identity primary key, item_name text not null collate "C"); create index order_item_name_idx on "order" (item_name)`)
	testing.expect_value(t, opens(url, orders_contract(false)), "")
	testing.expect_value(t, tell(t, &admin, "select string_agg(indexname, ' ' order by indexname) from pg_indexes where schemaname = 'test_alike_before' and tablename = 'order'"), "order_item_name_idx order_pkey")
}

// Postgres before 18 counts a way that the reader turns off as very costly, and would compile its statements
// to machine code each time: seconds for each query.
@(test)
reading_a_query_is_quick :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	admin: Database
	url := schema_for(t, "quick", &admin)
	if url == "" {return}
	defer pq.finish(admin.conn)
	tell(t, &admin, "create table rows (id bigint generated by default as identity primary key, name text not null)")
	owner := Database{url = url}
	testing.expect_value(t, dial(&owner, "runik owner"), "")
	defer pq.finish(owner.conn)
	app: runik.App
	app.memory = context.allocator
	app.tables.allocator = context.allocator
	app.routes.allocator = context.allocator
	app.queries = make(map[u64]^runik.Query)
	count_contract(&app)
	testing.expect_value(t, learn_to_read(&owner, "test_quick", app.tables[:]), "")
	who := tell(t, &owner, "select current_user")
	start := time.tick_now()
	for _ in 0 ..< 10 {
		about, lost := read_query(&owner, who, "", "count.sql", COUNT, nil)
		testing.expect_value(t, lost, "")
		testing.expect_value(t, about.refused, "")
	}
	took := time.tick_since(start)
	testing.expectf(t, took < 3 * time.Second, "ten queries took %v to read", took)
}

// The check of queries reads their inner form, which another version of Postgres may write otherwise: on 16
// `where id = id` reads as a filter, and a change of every row would go through without a word. An app with
// queries opens only on the versions on which all attacks and tests pass. One without opens on every version.
@(test)
the_version_of_the_server :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	testing.expect_value(t, fits_version(16, true), "this app has queries, and their check is tried on Postgres 17 and 18 only: this server is Postgres 16")
	testing.expect_value(t, fits_version(19, true), "this app has queries, and their check is tried on Postgres 17 and 18 only: this server is Postgres 19")
	testing.expect_value(t, fits_version(16, false), "")
	testing.expect_value(t, fits_version(17, true), "")
	testing.expect_value(t, fits_version(18, true), "")
}

// A turn that waits while its connection is being made waits for the server to let it in, not behind other
// turns: a server far away does not make it give up.
@(test)
waiting_for_a_connection_being_made :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	admin: Database
	url := schema_for(t, "being_made", &admin)
	if url == "" {return}
	defer pq.finish(admin.conn)
	far, far_url := far_away(url, 40 * time.Millisecond)
	defer stop_far(far)
	nbio.ensure_thread_event_loop()
	app := runik.App {
		patience = 300 * time.Millisecond,
	}
	testing.expect_value(t, runik.open(&app, limits_contract, far_url), "")
	defer runik.close(&app)
	testing.expect_value(t, suite.ask(&app, "GET /rows").status, 200)
}

// A database can stand still, as when its disk hangs: its connections stay open, the system takes what is sent to it, and
// nothing comes back. Whoever waits for it hears 503 soon after the patience of the app, and the app goes on when it does.
@(test)
a_database_that_stands_still :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	admin: Database
	url := schema_for(t, "still", &admin)
	if url == "" {return}
	defer pq.finish(admin.conn)
	far, far_url := far_away(url, 0)
	defer stop_far(far)
	nbio.ensure_thread_event_loop()
	app := runik.App {
		patience = 300 * time.Millisecond,
	}
	testing.expect_value(t, runik.open(&app, limits_contract, far_url), "")
	defer runik.close(&app)
	defer sync.atomic_store(&far.is_still, false) // before that: it waits for a connection that is being made
	connect_first(&app)
	testing.expect_value(t, suite.ask(&app, "GET /rows").status, 200)

	// One that writes, and three that read, which can follow each other on the same connection.
	turns: [4]runik.Turn
	sync.atomic_store(&far.is_still, true)
	since := time.tick_now()
	for &turn, i in turns {
		if i == 0 {
			asks_by_hand(&app, &turn, 0, {verb = .Create, limit = 1, row = type_info_of(Row), table = app.tables[0], value = new_clone(Row{name = "still"})})
		} else {
			asks_by_hand(&app, &turn, 1, {verb = .Find, row = type_info_of(Row), table = app.tables[0], field = runik.EVERY_ROW, limit = 100})
		}
	}
	most := app.patience + SILENCE
	for &turn, i in turns {
		for !turn.has_step && time.tick_since(since) < most + 3 * time.Second {
			nbio.tick(10 * time.Millisecond)
		}
		testing.expectf(t, turn.has_step && turn.step == .Lost, "turn %d heard something: %v, %v", i, turn.has_step, turn.step)
	}
	testing.expectf(t, time.tick_since(since) >= most, "they heard that it is lost after %v", time.tick_since(since))

	sync.atomic_store(&far.is_still, false)
	status := 0
	for since = time.tick_now(); status != 200 && time.tick_since(since) < 10 * time.Second; {
		status = suite.ask(&app, "GET /rows").status
	}
	testing.expect_value(t, status, 200)

	// When it is this thread that stood still, as on a machine that has slept, the answer is there, and it counts.
	late: runik.Turn
	asks_by_hand(&app, &late, 1, {verb = .Find, row = type_info_of(Row), table = app.tables[0], field = runik.EVERY_ROW, limit = 100})
	time.sleep(most + 50 * time.Millisecond)
	testing.expect(t, tick_until(&late.has_step))
	testing.expect_value(t, late.step, runik.Step.Done)
}

// It can also stand still while a connection is made, after it has let the app in. That ends as well, and so whoever waits
// for the connection hears 503, and the thread that makes it does not stay.
@(test)
a_database_that_stands_still_at_the_door :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	admin: Database
	url := schema_for(t, "still_door", &admin)
	if url == "" {return}
	defer pq.finish(admin.conn)
	far, far_url := far_away(url, 0)
	defer stop_far(far)
	nbio.ensure_thread_event_loop()
	app := runik.App {
		patience = 300 * time.Millisecond,
	}
	testing.expect_value(t, runik.open(&app, limits_contract, fmt.tprintf("%s&application_name=still_door", far_url)), "")
	defer runik.close(&app)
	defer sync.atomic_store(&far.is_still, false)
	wait_until_there :: proc(t: ^testing.T, admin: ^Database, n: string) {
		how_many :: "select count(*) from pg_stat_activity where application_name = 'still_door' and query <> ''"
		for since := time.tick_now(); tell(t, admin, how_many) != n && time.tick_since(since) < 5 * time.Second; {
			time.sleep(time.Millisecond)
		}
	}
	wait_until_there(t, &admin, "0") // the connection that made the tables
	sync.atomic_store(&far.delay, 40 * time.Millisecond) // so that there is time to stop it on the way
	line := lines_of((^Store)(app.held))[0]
	open_line(line)
	wait_until_there(t, &admin, "1") // it is let in, and prepares its statements
	sync.atomic_store(&far.is_still, true)
	since := time.tick_now()
	for line.state == .Opening && time.tick_since(since) < 10 * time.Second {
		nbio.tick(10 * time.Millisecond)
	}
	testing.expectf(t, line.state == .Down && time.tick_since(since) < 4 * time.Second, "after %v the line is %v", time.tick_since(since), line.state)
	testing.expect(t, strings.contains(line.problem, "the database has said nothing for"), line.problem)
}

// ---- a stream into a table that is slow, or that refuses late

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
contract_with_lines :: proc(app: ^runik.App) {
	runik.table(app, "lines", Line)
	runik.route(app, "POST /lines", type_of(bring), bring, max_size = 1 << 20)
}

// A piece gets shorter when its rows take long, so that nobody waits for it. One that the database stops all the same is made
// again with fewer lines, and the client hears nothing of that.
@(test)
a_slow_table_gets_small_pieces :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	admin: Database
	url := schema_for(t, "slow_lines", &admin)
	if url == "" {return}
	defer pq.finish(admin.conn)
	nbio.ensure_thread_event_loop()
	for patience in ([]time.Duration{0, time.Second}) { // 0 is the usual one
		app := runik.App {
			patience = patience,
		}
		testing.expect_value(t, runik.open(&app, contract_with_lines, url), "")
		defer runik.close(&app)
		connect_first(&app)
		// Each row takes a millisecond, or longer when the machine is busy. With three of them the first piece takes too long.
		each := 1 if patience == 0 else 3
		tell(t, &admin, fmt.tprintf("create or replace function slow() returns trigger language plpgsql as $$ declare till timestamptz := clock_timestamp() + interval '%d ms'; begin while clock_timestamp() < till loop end loop; return new; end $$; create or replace trigger slow before insert on lines for each row execute function slow(); truncate lines", each))
		b := strings.builder_make()
		for i in 0 ..< 900 {
			fmt.sbprintf(&b, "%d\n", i)
		}
		out, _ := runik.call(&app, "POST", "/lines", strings.to_string(b))
		testing.expectf(t, out.status == 200 && out.page == "900", "%v: %v", patience, out)
		testing.expect_value(t, tell(t, &admin, "select count(*) || ' ' || count(distinct text) from lines"), "900 900")
		// The first one has 500 lines. With half a second behind it, no other gets more than half as many.
		sizes := tell(t, &admin, "select max(n) || case when max(n) <= 250 then '' else ', and 250 are the most' end from (select count(*) n from lines where text::int >= 500 group by xmin::text) as pieces")
		testing.expectf(t, sizes != "" && !strings.contains(sizes, "most"), "%v: a piece has %s lines", patience, sizes)
	}
}

// Whoever hears that a piece is not saved has to hear that those before it are, or they send all of it again.
@(test)
a_refused_piece_is_not_all_of_it :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	admin: Database
	url := schema_for(t, "late_lines", &admin)
	if url == "" {return}
	defer pq.finish(admin.conn)
	nbio.ensure_thread_event_loop()
	app: runik.App
	testing.expect_value(t, runik.open(&app, contract_with_lines, url), "")
	defer runik.close(&app)
	// The database looks at a row when its transaction ends.
	tell(t, &admin, "create function late() returns trigger language plpgsql as $$ begin if new.text = 'bad' then raise exception 'no'; end if; return new; end $$; create constraint trigger late after insert on lines deferrable initially deferred for each row execute function late()")
	first, _ := runik.call(&app, "POST", "/lines", "bad\n")
	testing.expect_value(t, first.response, `{"error":"unavailable","message":"the database did not take the change, so nothing is saved"}`)
	later, _ := runik.call(&app, "POST", "/lines", strings.concatenate({strings.repeat("good\n", 600), "bad\n"}))
	testing.expect_value(t, later.response, `{"error":"unavailable","message":"the database did not take this piece, so it is not saved. Those before it are"}`)
	testing.expect_value(t, tell(t, &admin, "select count(*) from lines"), "500")
}

// ---- rows in pieces

@(private = "file")
Result_Sizes :: struct {
	most:       int, // rows in one result, of those that this thread has got
	is_on:      bool,
}
@(private = "file", thread_local)
sizes: Result_Sizes
@(private = "file")
libpq_gives: proc "c" (conn: rawptr) -> rawptr

@(private = "file")
Many :: struct {count: int}
@(private = "file")
Adding :: struct {
	now:   runik.Time,
	lines: runik.Cap(Line, Line_Id, {.Create}, runik.No_Failure),
}
@(private = "file")
add_lines :: proc(caps: ^Adding, input: Many) {
	rows := make([]Line, input.count)
	for &row in rows {
		row.text = "a"
	}
	runik.create_many(&caps.lines, rows)
}
@(private = "file")
Looking :: struct {
	now:   runik.Time,
	lines: runik.Cap(Line, Line_Id, {.Read}, runik.No_Failure),
}

@(private = "file")
count_lines :: proc(caps: ^Looking) -> int {
	return len(runik.find(&caps.lines))
}

// The rows of a question come in pieces, so that nobody takes a whole table into memory before it is clear that a turn may not
// read so much. Also when it is the first question of its turn: then `begin` and the role stand in front of it.
@(test)
rows_come_in_pieces :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	admin: Database
	url := schema_for(t, "pieces", &admin)
	if url == "" {return}
	defer pq.finish(admin.conn)
	nbio.ensure_thread_event_loop()
	app: runik.App
	testing.expect_value(t, runik.open(&app, proc(app: ^runik.App) {
			runik.table(app, "lines", Line)
			runik.table(app, "photos", suite.Photo)
			runik.route(app, "POST /lines", type_of(add_lines), add_lines)
			runik.route(app, "GET /lines", type_of(count_lines), count_lines)
			runik.route(app, "POST /photos", type_of(suite.photos_create), suite.photos_create)
			runik.route(app, "POST /photos/named", type_of(suite.photos_named), suite.photos_named)
		}, url), "")
	defer runik.close(&app)
	connect_first(&app)
	testing.expect_value(t, suite.ask(&app, "POST /lines", Many{600}).status, 204)
	for _ in 0 ..< 4 {
		testing.expect_value(t, suite.ask(&app, "POST /photos", suite.Photo{name = "same", data = suite.made_of(1000)}).status, 200)
	}

	libpq_gives = pq.getResult
	pq.getResult = proc "c" (conn: rawptr) -> rawptr { // the other tests of this program come through here too
		result := libpq_gives(conn)
		if sizes.is_on && result != nil {
			sizes.most = max(sizes.most, int(pq.ntuples(result)))
		}
		return result
	}
	defer pq.getResult = libpq_gives
	for c in ([]struct {pattern: string, input: any, most: int} {
			{"GET /lines", nil, CHUNK},
			{"POST /photos/named", suite.By_Name{name = "same"}, 1}, // a row with bytes may have 10 MB
		}) {
		sizes = {is_on = true}
		answer := suite.ask(&app, c.pattern, c.input)
		sizes.is_on = false
		testing.expectf(t, answer.status == 200 && sizes.most > 0 && sizes.most <= c.most, "%s: %d, and %d rows came at once, where %d are the most", c.pattern, answer.status, sizes.most, c.most)
	}
}
