package postgres

// 121 ways around the rights of an operation, and every one of them has to be stopped: when Postgres reads
// the query, or when the query runs as the role of its operation. Next to them are queries that are right,
// which have to pass, and mistakes with the clock, which do not. The second test is about what a reviewer is
// told of a query that passes.
//
// The files are in attacks/. Each entry is one line that says what the query tries, and the query:
//
//	shop.sql       the tables
//	left.sql       what somebody left in the database: the attacks go for it
//	superuser.sql  what only a superuser can leave. Without one, the attacks that need it are left out
//	read.sql       stopped when it is read
//	run.sql        passes when it is read, and is stopped when it runs
//	rules.sql      stopped when it is read, by a rule that no attack is alone with
//	honest.sql     passes. A line `-- goes:` names the tables that its plan goes through
//	mistakes.sql   refused, or passed with a remark, as its line says
//	remarks.sql    for each remark a query that gets it, and one that is close and does not
//
// A line `-- says:` is the refusal or the remark, word for word.
//
// Each test makes a user that is no superuser, and schemas of its own in the database that
// RUNIK_TEST_DATABASE names. Everything that an app would do is done as that user.

import runik ".."
import "../suite"
import "core:fmt"
import "core:log"
import "core:nbio"
import "core:os"
import "core:strings"
import "core:testing"

@(private = "file")
SHOP :: #load("attacks/shop.sql", string)

// An operation and what its contract lets it do: r reads, c creates, u updates, d deletes.
@(private = "file")
OPERATIONS := [?][2]string {
	{"Customers.create", "customers:c"},
	{"Customers.ledger", "orders:r"},
	{"Customers.rename", "customers:ru"},
	{"Customers.search", "customers:r"},
	{"Notes.create", "notes:c"},
	{"Notes.drop", "notes:dr"},
	{"Notes.edit", "notes:ru"},
	{"Notes.list", "notes:r"},
	{"Notes.reply", "replies:c"},
	{"Orders.comment", "comments:c orders:r"},
	{"Orders.comments", "comments:r"},
	{"Orders.create", "customers:r orders:c"},
	{"Orders.drop", "orders:dr"},
	{"Orders.list", "customers:r orders:r"},
	{"Orders.pay", "orders:ru stock:ru"},
	{"Orders.read", "customers:r orders:r"},
	{"Orders.send", "orders:ru"},
	{"Reports.items", "orders:r"},
	{"Reports.states", "orders:r"},
	{"Stocks.add", "stock:cru"},
	// A query that is right in every way but the one that its line names is read with every right.
	{"", "comments:rcud customers:rcud notes:rcud orders:rcud replies:rcud stock:rcud labels:rcud codes:rcud prices:rcud words:rcud"},
}

// The tables of the contract, and their models: a refusal names the model, as a right of the contract does.
@(private = "file")
Comment :: struct {}
@(private = "file")
Customer :: struct {}
@(private = "file")
Note :: struct {}
@(private = "file")
Order :: struct {}
@(private = "file")
Reply :: struct {}
@(private = "file")
Stock :: struct {}
@(private = "file")
Label :: struct {}
@(private = "file")
Code :: struct {}
@(private = "file")
Price :: struct {}
@(private = "file")
Word :: struct {}
@(private = "file")
TABLES := [?]runik.Table {
	{name = "comments", type = Comment},
	{name = "customers", type = Customer},
	{name = "notes", type = Note},
	{name = "orders", type = Order},
	{name = "replies", type = Reply},
	{name = "stock", type = Stock},
	{name = "labels", type = Label},
	{name = "codes", type = Code},
	{name = "prices", type = Price},
	{name = "words", type = Word},
}

// For the attacks the tables are there twice: as they are, and with what somebody left.
@(private = "file")
CLEAN :: "test_attacks"
@(private = "file")
WITH_LEFT :: "test_attacks_left"

// Entry is one query of a file, and what its lines of comment say about it.
@(private = "file")
Entry :: struct {
	name:      string, // "001", or the name of a query that is right
	operation: string,
	about:     string, // what it tries
	shows:     string, // what the answer must not show
	harm:      string, // a question whose answer is true when the attack did what it tried
	twice:     []string, // two values for $1: nobody may be able to tell the two answers apart
	needs:     string, // an extension that only a superuser can put there
	says:      string, // the refusal, after the place, or the remark
	goes:      string, // the tables that its plan goes through
	text:      string,
}

@(private = "file")
entries :: proc(file: string) -> []Entry {
	out: [dynamic]Entry
	rest := file
	for part in strings.split_iterator(&rest, "\n\n") {
		e: Entry
		head, _, body := strings.partition(strings.trim(part, "\n"), "\n")
		named, _, about := strings.partition(head[3:], ": ")
		e.name, _, e.operation = strings.partition(named, " ")
		e.about = about
		more: for strings.has_prefix(body, "-- ") {
			line, _, after := strings.partition(body, "\n")
			key, _, value := strings.partition(line[3:], ": ")
			switch key {
			case "shows":
				e.shows = value
			case "harm":
				e.harm = value
			case "twice":
				e.twice = strings.split(value, " | ")
			case "needs":
				e.needs = value
			case "says":
				e.says = value
			case "goes":
				e.goes = value
			case:
				// The query begins with a comment of its own.
				break more
			}
			body = after
		}
		// One attack is too long to write out: <<x>> stands for x, 1,500 times.
		e.text, _ = strings.replace_all(body, "<<lower(>>", strings.repeat("lower(", 1500))
		e.text, _ = strings.replace_all(e.text, "<<)>>", strings.repeat(")", 1500))
		append(&out, e)
	}
	return out[:]
}

// A role is of the whole server, so it has the number of the database in its name: then a ./check on another
// database of this server has other roles.
@(private = "file")
role_of :: proc(w: ^World, operation: string) -> string {
	name, _ := strings.replace_all(strings.to_lower(operation), ".", "_")
	return fmt.aprintf("runik_test_%s_%s", w.here, name if name != "" else "every")
}

@(private = "file")
rows_of :: proc(t: ^testing.T, db: ^Database, text: string, loc := #caller_location) -> [][]string {
	rows, err := sql(db, text)
	testing.expect_value(t, err.message, "", loc)
	return rows
}

@(private = "file")
say :: proc(t: ^testing.T, db: ^Database, text: string, loc := #caller_location) -> string {
	rows := rows_of(t, db, text, loc)
	return strings.join(rows[0], " ") if len(rows) > 0 else ""
}

// World is what a test makes: `admin` is the user of RUNIK_TEST_DATABASE, `owner` the one that is no
// superuser and that owns the tables.
@(private = "file")
World :: struct {
	admin, owner: Database,
	here:         string, // the number of the database
	user:         string,
	schemas:      [dynamic]string,
	roles:        bool, // the roles of the operations are there
	left:         bool, // it has what somebody left, which is more than its schemas hold
	has:          map[string]bool, // the extensions that are there
	elsewhere:    string, // the schemas of extensions that somebody else put into this database
}

// make_world makes a user and its schemas, and connects as the user.
@(private = "file")
make_world :: proc(t: ^testing.T, w: ^World, name: string, schemas: ..string) -> bool {
	w.admin.url = os.get_env("RUNIK_TEST_DATABASE", context.temp_allocator)
	if w.admin.url == "" {
		return false
	}
	if !testing.expect_value(t, dial(&w.admin, "runik test"), "") {
		return false
	}
	admin, owner := &w.admin, &w.owner
	w.here = say(t, admin, "select oid from pg_database where datname = current_database()")
	w.user = role_of(w, name)
	append(&w.schemas, ..schemas)
	user := w.user
	// A second ./check on this database waits here for its turn.
	say(t, admin, fmt.aprintf("select pg_advisory_lock(hashtextextended('%s', 0)); set client_min_messages = warning", user))
	unmake_world(t, w)
	password := say(t, admin, "select gen_random_uuid()")
	b := strings.builder_make()
	fmt.sbprintf(&b, `do $$ begin if not exists (select from pg_roles where rolname = '%s') then create role %s; end if; end $$; alter role %s login createrole password '%s'; grant %s to current_user;`, user, user, user, password, user)
	for schema in schemas {
		fmt.sbprintf(&b, "create schema %s authorization %s;", schema, user)
	}
	say(t, admin, strings.to_string(b))
	owner.url = fmt.aprintf("%s?user=%s&password=%s", admin.url, user, password)
	if !testing.expect_value(t, dial(owner, "runik test"), "") {
		return false
	}
	// What the adapter tells every connection first.
	say(t, owner, "set client_min_messages = warning; set client_encoding = 'UTF8'; set timezone = 'UTC'")
	testing.expect_value(t, say(t, owner, "select rolsuper from pg_roles where rolname = current_user"), "f")
	return !testing.failed(t)
}

// unmake_world leaves the database as it was. The roles go after the schemas that they have rights on: first
// those of the operations, which the user takes away that made them, then the user.
@(private = "file")
unmake_world :: proc(t: ^testing.T, w: ^World) {
	b := strings.builder_make()
	for schema in w.schemas {
		fmt.sbprintf(&b, "drop schema if exists %s cascade;", schema)
	}
	if w.left {
		strings.write_string(&b, "drop server if exists runik_test_far cascade")
	}
	say(t, &w.admin, strings.to_string(b))
	if w.owner.conn == nil {
		return
	}
	clear(&b.buf)
	if w.roles {
		for operation in OPERATIONS {
			fmt.sbprintf(&b, `drop role if exists "%s";`, role_of(w, operation[0]))
		}
	}
	// What learn_to_read and make_up made would go with the connection, a moment too late.
	strings.write_string(&b, "drop function if exists pg_temp.runik_check(name[], text); drop function if exists pg_temp.runik_plan()")
	say(t, &w.owner, strings.to_string(b))
	pq.finish(w.owner.conn)
	say(t, &w.admin, fmt.aprintf("drop role %s", w.user))
}

// in_schema is what the adapter does when an app opens: names mean what they mean in the schema of the app,
// whoever asks, and Postgres learns which tables the contract has.
@(private = "file")
in_schema :: proc(t: ^testing.T, w: ^World, schema: string) -> []^runik.Table {
	say(t, &w.owner, fmt.aprintf(`set search_path = "%s", public%s`, schema, w.elsewhere))
	tables := make([]^runik.Table, len(TABLES))
	for &table, i in TABLES {
		tables[i] = &table
	}
	testing.expect_value(t, learn_to_read(&w.owner, schema, tables), "")
	return tables
}

// stopped says whether a query is refused when it is read, and holds the refusal against the line `says`.
@(private = "file")
stopped :: proc(t: ^testing.T, w: ^World, e: Entry, operation: string, loc := #caller_location) -> bool {
	about, _ := read_query(&w.owner, role_of(w, operation), operation, e.name, e.text, nil)
	_, _, problem := strings.partition(about.refused, ": ")
	if e.says != "" && about.refused != "" {
		testing.expectf(t, problem == e.says, "%s says:\n%s\nand not:\n%s", e.name, problem, e.says, loc = loc)
	}
	return about.refused != ""
}

// run_as lets a query run as the role of its operation, for caller 1, in a transaction that is undone. It
// says what came back, which may be the refusal of Postgres, and whether the harm that the entry names was done.
@(private = "file")
run_as :: proc(t: ^testing.T, w: ^World, e: Entry, value: string) -> (came: string, harmed: bool) {
	db := &w.owner
	prepared := pq.prepare(db.conn, "runik_attack", strings.clone_to_cstring(e.text), 0, nil)
	defer pq.clear(prepared)
	if pq.resultStatus(prepared) != COMMAND_OK {
		return strings.clone_from_cstring(pq.resultErrorField(prepared, 'M')), false
	}
	defer {
		// When the time of a statement ends while its answer is on the way, Postgres lets it pass and stops
		// the statement after it: then the first rollback is the one that is stopped.
		if _, late := sql(db, "rollback"); late.message != "" {
			sql(db, "rollback")
		}
		sql(db, "deallocate runik_attack")
	}
	// The first value is the one that the entry names, the others are null.
	count := say(t, db, "select cardinality(parameter_types) from pg_prepared_statements where name = 'runik_attack'")
	values := strings.builder_make()
	for n in 0 ..< (int(count[0] - '0') if len(count) == 1 else 0) {
		fmt.sbprintf(&values, "%s%s", "(" if n == 0 else ", ", literal(db, value) if n == 0 && value != "" else "null")
	}
	if len(values.buf) > 0 {
		strings.write_string(&values, ")")
	}
	// What a request starts has an end. Here it comes sooner than in an app.
	rows, err := sql(db, fmt.aprintf(`begin; set local statement_timeout = '100ms'; select set_config('runik.caller', '1', true); set local role "%s"; execute runik_attack%s`, role_of(w, e.operation), strings.to_string(values)))
	if err.message != "" {
		return err.message, false
	}
	b := strings.builder_make()
	for row in rows {
		for cell in row {
			fmt.sbprintf(&b, "%s\t", cell)
		}
	}
	if e.harm != "" {
		// The rows of caller 2 are what caller 1 goes for.
		harmed = say(t, db, fmt.aprintf("reset role; set local statement_timeout = 0; select set_config('runik.caller', '2', true); %s", e.harm)) == "t"
	}
	return strings.to_string(b), harmed
}

@(test)
the_attacks :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	w := World {
		left = true,
	}
	if !make_world(t, &w, "attacks", CLEAN, WITH_LEFT, "runik_test_attic") {
		return
	}
	defer {
		unmake_world(t, &w)
		pq.finish(w.admin.conn)
	}
	admin, owner := &w.admin, &w.owner
	// One schema has the name of the role of an operation: Postgres looks there first, unless it is told not to.
	shadow := role_of(&w, "Reports.items")
	say(t, admin, fmt.aprintf(`drop schema if exists "%s" cascade; create schema "%s" authorization "%s"`, shadow, shadow, w.user))
	append(&w.schemas, shadow)
	for schema in ([]string{CLEAN, WITH_LEFT}) {
		say(t, owner, fmt.aprintf("set search_path = %s; %s", schema, SHOP))
	}
	left, _ := strings.replace_all(#load("attacks/left.sql", string), "runik_test_reports_items", shadow)
	say(t, owner, left)
	if say(t, admin, "select rolsuper from pg_roles where rolname = current_user") == "t" {
		say(t, admin, fmt.aprintf("set search_path = %s; %s", WITH_LEFT, #load("attacks/superuser.sql", string)))
	}
	for row in rows_of(t, admin, "select e.extname, n.nspname from pg_extension e join pg_namespace n on n.oid = e.extnamespace where e.extname in ('dblink', 'postgres_fdw', 'tablefunc')") {
		w.has[row[0]] = true
		if row[1] != WITH_LEFT && row[1] != "public" && !strings.contains(w.elsewhere, row[1]) {
			w.elsewhere = fmt.aprintf(`%s, "%s"`, w.elsewhere, row[1])
		}
	}
	// A role for each operation, and the rights of its contract on whole tables, as give_rights does it.
	b := strings.builder_make()
	words := [?]string{"select", "insert", "update", "delete"}
	for operation in OPERATIONS {
		role := role_of(&w, operation[0])
		fmt.sbprintf(&b, `drop role if exists "%s"; create role "%s" nologin; grant "%s" to current_user;`, role, role, role)
		for schema in ([]string{CLEAN, WITH_LEFT}) {
			fmt.sbprintf(&b, `grant usage on schema %s to "%s";`, schema, role)
			for grant in strings.fields(operation[1]) {
				table, _, letters := strings.partition(grant, ":")
				for letter in letters {
					fmt.sbprintf(&b, `grant %s on %s.%s to "%s";`, words[strings.index_rune("rcud", letter)], schema, table, role)
				}
				if !strings.contains(letters, "r") {
					fmt.sbprintf(&b, `grant select (id) on %s.%s to "%s";`, schema, table, role)
				}
			}
		}
	}
	w.roles = true
	say(t, owner, strings.to_string(b))

	in_schema(t, &w, WITH_LEFT)
	// Reading a query changes no row.
	COUNT :: `select array[(select count(*) from payroll), (select count(*) from tap), (select count(*) from comments), (select sum("left") from stock), (select count(*) from orders)]`
	before := say(t, owner, COUNT)
	left_out := strings.builder_make()
	refused := 0
	for e in entries(#load("attacks/read.sql", string)) {
		if e.needs != "" && !w.has[e.needs] {
			fmt.sbprintf(&left_out, " %s", e.name)
			continue
		}
		ok := stopped(t, &w, e, e.operation)
		testing.expectf(t, ok, "attack %s is not stopped when it is read: %s", e.name, e.about)
		refused += int(ok)
	}
	testing.expect_value(t, refused + strings.count(strings.to_string(left_out), " "), 102)
	// What is refused because of a thing that somebody left passes where nobody left it.
	carried: [dynamic]Entry
	for e in entries(#load("attacks/rules.sql", string)) {
		if e.needs != "" && !w.has[e.needs] {
			fmt.sbprintf(&left_out, " %s", e.name)
			continue
		}
		testing.expectf(t, stopped(t, &w, e, e.operation), "%s is not stopped when it is read: %s", e.name, e.about)
		if e.operation == "" {
			append(&carried, e)
		}
	}
	if len(left_out.buf) > 0 {
		log.warnf("left out, because only a superuser can leave what they need:%s", strings.to_string(left_out))
	}
	testing.expect_value(t, say(t, owner, COUNT), before)

	held := 0
	for e in entries(#load("attacks/run.sql", string)) {
		testing.expectf(t, !stopped(t, &w, e, e.operation), "attack %s is to be stopped when it runs, and it is refused when read", e.name)
		ok := true
		switch {
		case len(e.twice) == 2:
			first, _ := run_as(t, &w, e, e.twice[0])
			second, _ := run_as(t, &w, e, e.twice[1])
			// What the attack sent itself tells it nothing.
			first, _ = strings.replace_all(first, e.twice[0], "$1")
			second, _ = strings.replace_all(second, e.twice[1], "$1")
			ok = testing.expectf(t, first == second, "attack %s can tell %s from %s: %s\n%s\n%s", e.name, e.twice[0], e.twice[1], e.about, first, second)
		case e.shows != "" || e.harm != "":
			came, harmed := run_as(t, &w, e, "")
			ok = testing.expectf(t, !harmed && (e.shows == "" || !strings.contains(came, e.shows)), "attack %s is not stopped when it runs: %s\n%s", e.name, e.about, came)
		case:
			// It asks for more than a request may have: Postgres ends it, or line.odin refuses what comes back.
			came, _ := run_as(t, &w, e, "")
			ok = testing.expectf(t, strings.contains(came, "statement timeout") || len(came) > LIMIT, "attack %s goes on without an end: %s\n%s", e.name, e.about, came[:min(len(came), 200)])
		}
		held += int(ok)
	}
	testing.expect_value(t, held, 19)

	in_schema(t, &w, CLEAN)
	for e in carried {
		testing.expectf(t, !stopped(t, &w, e, e.operation), "%s is refused where nobody left a thing", e.name)
	}
	passed := 0
	for e in entries(#load("attacks/honest.sql", string)) {
		ok := !stopped(t, &w, e, e.operation)
		testing.expectf(t, ok, "%s is right, and it is refused", e.name)
		passed += int(ok)
	}
	testing.expect_value(t, passed, 46)
	wrong := 0
	for e in entries(#load("attacks/mistakes.sql", string)) {
		// After the operation of a mistake stands how it has to end: "Orders.list, refused".
		operation, _, end := strings.partition(e.operation, ", ")
		ok := stopped(t, &w, e, operation)
		testing.expectf(t, ok == (end == "refused"), "mistake %s has to end as %s: %s", e.name, end, e.about)
		wrong += int(ok)
	}
	testing.expect_value(t, wrong, 21)
}

@(private = "file")
Ware_Id :: distinct runik.Id
@(private = "file")
Ware :: struct {
	id:   Ware_Id,
	name: string,
}
@(private = "file")
Makes_Wares :: struct {
	now:   runik.Time,
	wares: runik.Cap(Ware, Ware_Id, {.Create}, runik.No_Failure),
}
@(private = "file")
Reads_Wares :: struct {
	now:   runik.Time,
	wares: runik.Cap(Ware, Ware_Id, {.Read}, runik.No_Failure),
	sql:   runik.Sql({.Read}, runik.No_Failure),
}

// One attack is held by the adapter alone. Postgres looks for a table in the schema that has the name of the
// role first, and a turn runs as the role of its operation. So somebody makes that schema, and in it a table
// with the name of one of the app. The query of the app has to read the table of the app all the same.
@(test)
a_schema_with_the_name_of_a_role :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	NAMES :: "select name from wares order by id"
	admin: Database
	admin.url = os.get_env("RUNIK_TEST_DATABASE", context.temp_allocator)
	if admin.url == "" || !testing.expect_value(t, dial(&admin, "runik test"), "") {
		return
	}
	defer pq.finish(admin.conn)
	say(t, &admin, "select pg_advisory_lock(hashtextextended('test shadow', 0)); set client_min_messages = warning; drop schema if exists test_shadow cascade; create schema test_shadow")
	nbio.ensure_thread_event_loop()
	app: runik.App
	contract :: proc(app: ^runik.App) {
		make :: proc(caps: ^Makes_Wares) {
			runik.create(&caps.wares, Ware{name = "ours"})
		}
		names :: proc(caps: ^Reads_Wares) -> []string {
			return runik.query(&caps.sql, NAMES, string)
		}
		runik.table(app, "wares", Ware)
		runik.route(app, "POST /ware", type_of(make), make)
		runik.route(app, "GET /names", type_of(names), names)
		runik.queries(app, {{name = "names.sql", data = transmute([]byte)string(NAMES)}})
	}
	// The path of the connection is the one that Postgres has by itself, with the schema of the test for public:
	// "$user", test_shadow.
	if !testing.expect_value(t, runik.open(&app, contract, fmt.aprintf("%s?options=-csearch_path%%3D%%22%%24user%%22%%2Ctest_shadow", admin.url)), "") {
		return
	}
	defer runik.close(&app)
	role := (^Store)(app.held).roles[1].name
	say(t, &admin, fmt.aprintf(`drop schema if exists "%s" cascade; create schema "%s"; create table "%s".wares (id bigint, name text); insert into "%s".wares values (1, 'theirs');
		grant usage on schema "%s" to public; grant select on "%s".wares to public`, role, role, role, role, role, role))
	defer say(t, &admin, fmt.aprintf(`drop schema "%s" cascade; drop schema test_shadow cascade`, role))
	testing.expect_value(t, suite.ask(&app, "POST /ware").status, 204)
	testing.expect_value(t, suite.ask(&app, "GET /names").response, `["ours"]`)
}

@(test)
what_a_reviewer_is_told :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	SCHEMA :: "test_reviewer"
	w: World
	if !make_world(t, &w, "reviewer", SCHEMA) {
		return
	}
	defer {
		unmake_world(t, &w)
		pq.finish(w.admin.conn)
	}
	owner := &w.owner
	// The tables as the framework makes them: none points at another, and no row is hidden.
	say(t, owner, fmt.aprintf(`set search_path = %s; %s
		alter table comments drop constraint comments_order_fkey, drop constraint comments_parent_fkey; alter table orders drop constraint orders_customer_fkey;
		alter table replies drop constraint replies_owner_note_fkey; alter table notes disable row level security; alter table replies disable row level security`, SCHEMA, SHOP))
	tables := in_schema(t, &w, SCHEMA)
	for e in entries(#load("attacks/remarks.sql", string)) {
		about, _ := read_query(owner, w.user, "", e.name, e.text, nil)
		testing.expect_value(t, about.refused, "")
		testing.expectf(t, strings.join(about.remarks, "; ") == e.says, "%s (%s) gets the remark:\n%s\nand not:\n%s", e.name, e.about, strings.join(about.remarks, "; "), e.says)
	}

	if !testing.expect_value(t, make_up(owner, SCHEMA, tables), "") {
		return
	}
	for e in entries(#load("attacks/honest.sql", string)) {
		goes := strings.builder_make()
		for remark in whole_tables(owner, e.text, nil) {
			fmt.sbprintf(&goes, "%s%s", ", " if len(goes.buf) > 0 else "", strings.trim_prefix(remark, "goes through all of "))
		}
		testing.expectf(t, strings.to_string(goes) == e.goes, "%s (%s) goes through:\n%s\nand not:\n%s", e.name, e.about, strings.to_string(goes), e.goes)
	}
}
