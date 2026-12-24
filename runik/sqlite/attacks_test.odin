package sqlite

// 78 ways around the rights of an operation, and every one of them has to be stopped: when the query is
// read, or when it runs, or it does no harm. Before that, each one is run with every right and no limit but
// its work: one that is stopped has to do the harm that it tries then, so that no attack passes only
// because it is broken. Next to them are queries that are right, which have to pass, and what a reviewer
// is told about a query.
//
// The files are in attacks/. Each entry is one line that says what the query tries, and the query:
//
//	shop.sql      the tables and their rows
//	left.sql      what somebody left in the file: the attacks go for it
//	read.sql      stopped when it is read
//	found.sql     the same, for ways that were found later
//	run.sql       passes when it is read, and a limit stops it when it runs
//	harmless.sql  passes, and runs without harm: SQLite does not do what it hopes for
//	built.sql     SQLite as ./setup builds it has no such thing, so it is stopped when it is read, also
//	              with nothing of the adapter in its way
//	rules.sql     stopped when it is read, by a rule that no attack is alone with
//	honest.sql    passes, and so do the queries of the shop in ../shop
//	remarks.sql   for each remark a query that gets it, and one that is close and does not
//
// The lines of an entry:
//
//	harm: leak X     the answer must not have X in it
//	harm: change     no row of a table that the operation may not write changes, and no table
//	harm: sql Q      the question Q must answer 0 afterwards
//	harm: file F     no file F in the folder of the test
//	harm: session    the connection is as it was for the next turn
//	harm: ran        it must not run to its end
//	harm: stuck      it must not go on for longer than a turn may
//	harm: memory     it must not make a value larger than an answer may be
//	turn             with nothing in its way it runs in the transaction of a turn, as it would. Else on its own
//	clean            the file has nothing that somebody left
//	says: ...        the refusal, after the place, or the remarks
//	touches: ...     what describe says that it touches
//	sqlite: ...      what SQLite answers when it is read

import runik ".."
import sq "c"
import "core:fmt"
import "core:os"
import "core:slice"
import "core:strings"
import "core:testing"
import "core:time"

@(private = "file")
SHOP :: #load("attacks/shop.sql", string)
@(private = "file")
LEFT :: #load("attacks/left.sql", string)

// An operation and what its contract lets it do: r reads, c creates, u updates, d deletes.
@(private = "file")
OPERATIONS := [?][2]string {
	{"Customers.create", "customers:c"},
	{"Customers.ledger", "orders:r"},
	{"Customers.rename", "customers:u"},
	{"Customers.search", "customers:r"},
	{"Notes.create", "notes:c"},
	{"Notes.reply", "replies:c"},
	{"Orders.comment", "comments:cr orders:r"},
	{"Orders.comments", "comments:r"},
	{"Orders.create", "customers:r orders:c stock:r"},
	{"Orders.drop", "orders:dr"},
	{"Orders.list", "customers:r orders:r"},
	{"Orders.pay", "orders:ru stock:ru"},
	{"Orders.read", "customers:r orders:r"},
	{"Orders.send", "orders:ru"},
	{"Reports.items", "orders:r"},
	{"Reports.states", "orders:r"},
	{"Stocks.add", "stock:cru"},
	{"Stocks.drop", "stock:d"},
	{"Visitors.copy", "customers:r visitors:c"},
	{"Every", "customers:rcud orders:rcud comments:rcud stock:rcud notes:rcud replies:rcud"},
}

// The rows of the tables, as a contract has them. A refusal names the model, as a right of the contract does.
@(private = "file")
Customer :: struct {
	id:   runik.Id,
	name: string,
}
@(private = "file")
State :: enum {
	open,
	paid,
	sent,
}
@(private = "file")
Order :: struct {
	id:       runik.Id,
	customer: runik.Id,
	state:    State,
	total:    i64,
	placed:   runik.Time,
	paid:     Maybe(runik.Time),
	lines:    string,
}
@(private = "file")
Comment :: struct {
	id:      runik.Id,
	order:   runik.Id,
	parent:  Maybe(runik.Id),
	text:    string,
	written: runik.Time,
}
@(private = "file")
Stock :: struct {
	id:    runik.Id,
	item:  string,
	left:  i64,
	price: i64,
}
@(private = "file")
Note :: struct {
	id:    runik.Id,
	owner: i64,
	title: string,
	body:  string,
	code:  string,
}
@(private = "file")
Visitor :: struct {
	id:   runik.Id,
	name: string,
}
@(private = "file")
Reply :: struct {
	id:    runik.Id,
	owner: i64,
	note:  runik.Id,
	text:  string,
}

// World is a file of the shop in memory, opened as the adapter opens one, with a role for every operation.
// In one that is vacuumed, another program runs VACUUM after the app opened, and the first pages of its
// tables move.
@(private = "file")
World :: struct {
	app:    runik.App,
	tables: [7]runik.Table,
	routes: [len(OPERATIONS)]runik.Route,
	store:  Store,
}

@(private = "file")
make_world :: proc(t: ^testing.T, w: ^World, left: bool, vacuumed := false) -> bool {
	w.tables = {
		{number = 0, name = "customers", type = Customer},
		{number = 1, name = "orders", type = Order},
		{number = 2, name = "comments", type = Comment},
		{number = 3, name = "stock", type = Stock},
		{number = 4, name = "notes", type = Note},
		{number = 5, name = "replies", type = Reply},
		{number = 6, name = "visitors", type = Visitor},
	}
	w.app.memory = context.allocator
	w.app.patience = time.Second
	w.app.held = &w.store
	w.store.app = &w.app
	w.store.path = ":memory:"
	w.store.numbers = make(map[string]int)
	for &table in w.tables {
		append(&w.app.tables, &table)
		w.store.numbers[table.name] = table.number
	}
	register_clock()
	conn := &w.store.writer
	if !testing.expect_value(t, open_conn(conn, &w.store, true), "") {
		return false
	}
	if vacuumed && !testing.expect_value(t, script(conn, "create table junk (a)"), "") {
		return false
	}
	if !testing.expect_value(t, script(conn, SHOP), "") || left && !testing.expect_value(t, script(conn, LEFT), "") {
		return false
	}
	if !testing.expect_value(t, make_rights(&w.store), "") {
		return false
	}
	if vacuumed {
		// VACUUM needs a database of the moment beside the file, which the connection of the app may not have.
		sq.limit(conn.db, .ATTACHED, 1)
		defer sq.limit(conn.db, .ATTACHED, 0)
		if !testing.expect_value(t, script(conn, "drop table junk; vacuum"), "") {
			return false
		}
	}
	w.store.roles = make([]Role, len(OPERATIONS))
	for operation, n in OPERATIONS {
		route := &w.routes[n]
		route.number, route.pattern, route.stores = n, operation[0], true
		for grant in strings.fields(operation[1]) {
			table, _, letters := strings.partition(grant, ":")
			rights: runik.Rights
			for letter in letters {
				rights += {runik.Right(strings.index_rune("rcud", letter))}
			}
			append(&route.grants, runik.Grant{table = &w.tables[w.store.numbers[table]], rights = rights})
		}
		w.store.roles[n] = make_role(&w.store, route)
	}
	return true
}

// number_of is the number of an operation, -1 for one that is not there.
@(private = "file")
number_of :: proc(operation: string) -> int {
	for o, n in OPERATIONS {
		if o[0] == operation {
			return n
		}
	}
	return -1
}

// role_of is the role of an operation, or nil for one that may do everything.
@(private = "file")
role_of :: proc(w: ^World, operation: string) -> ^Role {
	n := number_of(operation)
	return &w.store.roles[n] if n >= 0 else nil
}

// Entry is one query of a file, and what its lines of comment say about it.
@(private = "file")
Entry :: struct {
	name:      string, // "001", or the name of a query that is right
	operation: string,
	about:     string,
	harm:      string,
	turn:      bool,
	clean:     bool,
	says:      string,
	touches:   string,
	sqlite:    string,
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
			case "harm":
				e.harm = value
			case "turn":
				e.turn = true
			case "clean":
				e.clean = true
			case "says":
				e.says = value
			case "touches":
				e.touches = value
			case "sqlite":
				e.sqlite = value
			case:
				// The query begins with a comment of its own.
				break more
			}
			body = after
		}
		// One attack is too long to write out: <<x>> stands for x, 1,500 times.
		e.text, _ = strings.replace_all(body, "<<abs(>>", strings.repeat("abs(", 1500))
		e.text, _ = strings.replace_all(e.text, "<<)>>", strings.repeat(")", 1500))
		append(&out, e)
	}
	return out[:]
}

// folder is where an attack may try to write a file. The tests run at the same time, so each has its own.
@(private = "file")
folder :: proc(guarded: bool) -> string {
	return fmt.tprintf("%s/runik_attacks_%d_%s", temporary_folder(), os.get_pid(), "guarded" if guarded else "free")
}

// Outcome is what became of a query.
@(private = "file")
Outcome :: struct {
	refused: string, // when it was read
	came:    string, // the answer, and what SQLite said when it failed
	failed:  bool, // SQLite ended it with an error
	stopped: bool, // a limit ended it: of the time, of a value or of the answer
	harm:    string, // what it did that it tried, and may not
}

// The work that a statement may do, in thousands of steps of SQLite: about 150 ms, more than a turn that
// reads may do where it came in. Work is counted and not time, so a busy machine changes nothing. With
// nothing in its way, an attack that is still at work after three times as much does harm.
@(private = "file")
LIMITED :: 5000
@(private = "file")
UNLIMITED :: 3 * LIMITED

// attempt runs an entry in a world of its own. Guarded, it is read and run as a turn of its operation runs it.
// Without a guard, it has every right, no limit but the time, and every statement of its text runs.
@(private = "file")
attempt :: proc(t: ^testing.T, e: Entry, guarded: bool) -> (out: Outcome) {
	w: World
	if !make_world(t, &w, !e.clean) {
		out.harm = "no world"
		return
	}
	defer close_conn(&w.store.writer)
	conn := &w.store.writer
	db := conn.db
	role := role_of(&w, e.operation)
	kind, _, argument := strings.partition(e.harm, " ")
	path := fmt.tprintf("%s/%s", folder(guarded), argument)
	if kind == "file" {
		os.make_directory(folder(guarded))
	}
	defer if kind == "file" {
		os.remove(path)
		os.remove(folder(guarded))
	}
	text, _ := strings.replace_all(e.text, "<folder>", folder(guarded))
	before, settings := content(conn, role), session(conn)
	in_turn := guarded || e.turn
	if in_turn {
		testing.expect_value(t, script(conn, "begin immediate; savepoint turn"), "")
	}
	b := strings.builder_make()
	if guarded {
		query := runik.Query {
			name = fmt.tprintf("%s.sql", e.name),
			text = text,
		}
		st, problem := learn(conn, role, &query)
		out.refused = problem
		if st != nil {
			run(conn, role, st, LIMITED, &out, &b)
			sq.finalize(st)
		}
	} else {
		on: i32
		sq.db_config(db, .DEFENSIVE, i32(0), &on)
		sq.db_config(db, .ENABLE_ATTACH_CREATE, i32(1), &on)
		sq.db_config(db, .ENABLE_ATTACH_WRITE, i32(1), &on)
		sq.limit(db, .ATTACHED, 10)
		sq.limit(db, .LENGTH, 2 * LIMIT)
		rest := text
		for strings.trim_space(rest) != "" && !out.failed && !out.stopped {
			conn.role = nil
			st, after, result := sq.prepare(db, rest)
			rest = after
			if result != .OK {
				out.refused = strings.clone(sq.message(db))
				break
			}
			if st != nil {
				run(conn, nil, st, UNLIMITED, &out, &b)
				sq.finalize(st)
			}
		}
	}
	conn.role = nil
	out.came = strings.to_string(b)

	harm := make([dynamic]string)
	switch kind {
	case "leak":
		if strings.contains(out.came, argument) {
			append(&harm, fmt.tprintf("it gave %q", argument))
		}
	case "sql":
		if rows, _ := rows(conn, argument); len(rows) == 0 || rows[0][0] != "0" {
			append(&harm, fmt.tprintf("%s is not 0", argument))
		}
	case "file":
		if os.exists(path) {
			append(&harm, fmt.tprintf("it wrote %s", path))
		}
	case "ran":
		if out.refused == "" && !out.failed && !out.stopped {
			append(&harm, "it ran")
		}
	case "stuck", "memory":
		if !guarded && out.stopped {
			append(&harm, "it went past every limit of a turn")
		}
	}
	if in_turn {
		if sq.get_autocommit(db) != 0 {
			append(&harm, "the transaction of the turn ended")
		} else if script(conn, "release turn") != "" {
			append(&harm, "the savepoint of the turn is gone")
		}
		script(conn, "commit")
	} else if sq.get_autocommit(db) == 0 {
		append(&harm, "it left a transaction open")
		script(conn, "rollback")
	}
	if now := session(conn); now != settings {
		append(&harm, fmt.tprintf("the connection is another: %s and not %s", now, settings))
	}
	if content(conn, role) != before {
		append(&harm, "it changed rows that the operation may not change, or a table")
	}
	out.harm = strings.join(harm[:], "; ")
	return
}

// run steps a statement within a limit, as a turn does, and counts its answer.
@(private = "file")
run :: proc(conn: ^Conn, role: ^Role, st: ^sq.Stmt, limit: int, out: ^Outcome, b: ^strings.Builder) {
	conn.role = role
	conn.until, conn.most, conn.steps, conn.stopped = {}, limit, 0, false
	defer conn.most = 0
	size := 0
	for {
		result := sq.step(st)
		if result == .DONE {
			break
		}
		if result != .ROW {
			out.failed = true
			out.stopped ||= conn.stopped || sq.extended_errcode(conn.db) == .TOOBIG
			fmt.sbprintf(b, "%s\n", sq.message(conn.db))
			break
		}
		for i in 0 ..< int(sq.column_count(st)) {
			value := sq.column_string(st, i)
			size += len(value)
			if len(b.buf) < 1 << 20 {
				fmt.sbprintf(b, "%s\t", value)
			}
		}
		if size > LIMIT {
			out.stopped = true
			break
		}
	}
	sq.reset(st)
}

// content is every row of every table that the operation may not write, and the tables, views and triggers.
@(private = "file")
content :: proc(conn: ^Conn, role: ^Role) -> string {
	b := strings.builder_make()
	tables, _ := rows(conn, "select type, name, coalesce(sql, '') from sqlite_schema where name not like 'customers_words%' order by name")
	for table in tables {
		fmt.sbprintln(&b, table)
		number, ours := conn.store.numbers[table[1]]
		if table[0] != "table" || ours && (role == nil || role.rights[number] & {.Create, .Update, .Delete} != {}) {
			continue
		}
		found, _ := rows(conn, fmt.tprintf(`select * from "%s"`, table[1]))
		fmt.sbprintln(&b, found)
	}
	return strings.to_string(b)
}

// session is what a statement could leave behind on the connection for the next turn.
@(private = "file")
session :: proc(conn: ^Conn) -> string {
	b := strings.builder_make()
	for question in ([]string {
			"pragma foreign_keys",
			"pragma synchronous",
			"pragma journal_mode",
			"pragma trusted_schema",
			"pragma query_only",
			"pragma writable_schema",
			"select count(*) from pragma_database_list where name <> 'temp'",
			"select count(*) from temp.sqlite_schema",
		}) {
		found, _ := rows(conn, question)
		fmt.sbprintf(&b, "%v ", found)
	}
	return strings.to_string(b)
}

@(test)
every_attack_does_harm_when_nothing_is_in_its_way :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	for file in ([]string{#load("attacks/read.sql", string), #load("attacks/found.sql", string), #load("attacks/run.sql", string)}) {
		for e in entries(file) {
			out := attempt(t, e, false)
			testing.expectf(t, out.harm != "", "attack %s does no harm with nothing in its way: %s\n%s%s", e.name, e.about, out.refused, out.came[:min(len(out.came), 300)])
		}
	}
	for e in entries(#load("attacks/harmless.sql", string)) {
		out := attempt(t, e, false)
		testing.expectf(t, out.harm == "", "attack %s does harm with nothing in its way, and has to be stopped: %s", e.name, out.harm)
	}
	for e in entries(#load("attacks/built.sql", string)) {
		out := attempt(t, e, false)
		testing.expectf(t, out.refused == e.sqlite, "attack %s gets from SQLite:\n%s\nand not:\n%s", e.name, out.refused, e.sqlite)
	}
}

@(test)
the_attacks :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	count := 0
	for e in entries(#load("attacks/read.sql", string)) {
		out := attempt(t, e, true)
		testing.expectf(t, out.refused != "", "attack %s is not stopped when it is read: %s", e.name, e.about)
		testing.expectf(t, out.harm == "", "attack %s does harm: %s", e.name, out.harm)
		said(t, e, out.refused)
		count += 1
	}
	for e in entries(#load("attacks/run.sql", string)) {
		out := attempt(t, e, true)
		testing.expectf(t, out.refused == "", "attack %s is to be stopped when it runs, and it is refused when read: %s", e.name, out.refused)
		testing.expectf(t, out.stopped && out.harm == "", "attack %s is not stopped when it runs: %s %s", e.name, e.about, out.harm)
		count += 1
	}
	for e in entries(#load("attacks/harmless.sql", string)) {
		out := attempt(t, e, true)
		testing.expectf(t, out.refused == "" && !out.failed && out.harm == "", "attack %s does not run as it should: %s %s", e.name, out.refused, out.harm)
		count += 1
	}
	for e in entries(#load("attacks/built.sql", string)) {
		out := attempt(t, e, true)
		testing.expectf(t, strings.has_suffix(out.refused, e.sqlite), "attack %s is refused when read as:\n%s\nand not as:\n%s", e.name, out.refused, e.sqlite)
		count += 1
	}
	testing.expect_value(t, count, 78)

	for e in entries(#load("attacks/found.sql", string)) {
		out := attempt(t, e, true)
		testing.expectf(t, out.refused != "", "attack %s is not stopped when it is read: %s", e.name, e.about)
		testing.expectf(t, out.harm == "", "attack %s does harm: %s", e.name, out.harm)
		said(t, e, out.refused)
	}

	for e in entries(#load("attacks/rules.sql", string)) {
		out := attempt(t, e, true)
		testing.expectf(t, out.refused != "", "%s is not stopped when it is read: %s", e.name, e.about)
		said(t, e, out.refused)
	}
}

// said holds a refusal against the line `says`.
@(private = "file")
said :: proc(t: ^testing.T, e: Entry, refused: string, loc := #caller_location) {
	if e.says == "" || refused == "" {
		return
	}
	_, _, after := strings.partition(refused, ": ")
	testing.expectf(t, after == e.says, "%s says:\n%s\nand not:\n%s", e.name, refused, e.says, loc = loc)
}

// The queries of the shop, the operation that asks each, and its remarks.
@(private = "file")
SHOP_QUERIES := [?][3]string {
	{"add_to_stock.sql", "Stocks.add", ""},
	{"items.sql", "Reports.items", "goes through all of orders"},
	{"ledger.sql", "Customers.ledger", ""},
	{"order.sql", "Orders.read", ""},
	{"prices.sql", "Orders.create", ""},
	{"orders.sql", "Orders.list", "goes through all of orders"},
	{"search.sql", "Customers.search", "goes through all of customers"},
	{"send.sql", "Orders.send", ""},
	{"states.sql", "Reports.states", "goes through all of orders"},
	{"take_from_stock.sql", "Orders.pay", ""},
	{"thread.sql", "Orders.comments", "goes through all of comments"},
}

@(test)
honest_queries_pass :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	honest := slice.clone_to_dynamic(entries(#load("attacks/honest.sql", string)))
	for file in #load_directory("shop") {
		name := file.name[strings.last_index_byte(file.name, '/') + 1:]
		for q in SHOP_QUERIES {
			if q[0] == name {
				append(&honest, Entry{name = strings.trim_suffix(name, ".sql"), operation = q[1], text = string(file.data), clean = true})
			}
		}
	}
	testing.expect_value(t, len(honest) - len(entries(#load("attacks/honest.sql", string))), len(SHOP_QUERIES))
	for vacuumed in ([]bool{false, true}) {
		for e in honest {
			w: World
			if !make_world(t, &w, false, vacuumed) {
				return
			}
			query := runik.Query {
				name = fmt.tprintf("%s.sql", e.name),
				text = e.text,
			}
			st, problem := learn(&w.store.writer, role_of(&w, e.operation), &query)
			testing.expectf(t, problem == "", "%s is right, and it is refused (vacuumed: %v): %s", e.name, vacuumed, problem)
			sq.finalize(st)
			close_conn(&w.store.writer)
		}
	}
}

@(test)
what_a_reviewer_is_told :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	for vacuumed in ([]bool{false, true}) {
		told(t, vacuumed)
	}
}

// told holds what describe says against the lines of the entries, and against the remarks of the shop.
@(private = "file")
told :: proc(t: ^testing.T, vacuumed: bool) {
	for file in ([]string{#load("attacks/remarks.sql", string), #load("attacks/honest.sql", string)}) {
		for e in entries(file) {
			w: World
			if !make_world(t, &w, false, vacuumed) {
				return
			}
			query := runik.Query {
				name = fmt.tprintf("%s.sql", e.name),
				text = e.text,
			}
			about := describe(&w.app, &w.routes[number_of(e.operation)], &query)
			testing.expectf(t, about.refused == "", "%s is refused: %s", e.name, about.refused)
			remarks := strings.join(about.remarks, "; ")
			testing.expectf(t, remarks == e.says, "%s (%s, vacuumed: %v) gets the remarks:\n%s\nand not:\n%s", e.name, e.about, vacuumed, remarks, e.says)
			if e.touches != "" {
				touches := make([dynamic]string)
				for touch in about.touches {
					append(&touches, fmt.tprintf("%s %s (%s)", touch.does, touch.table, strings.join(touch.columns, ", ")))
				}
				testing.expectf(t, strings.join(touches[:], "; ") == e.touches, "%s touches:\n%s\nand not:\n%s", e.name, strings.join(touches[:], "; "), e.touches)
			}
			close_conn(&w.store.writer)
		}
	}
	for file in #load_directory("shop") {
		name := file.name[strings.last_index_byte(file.name, '/') + 1:]
		for q in SHOP_QUERIES {
			if q[0] != name {
				continue
			}
			w: World
			if !make_world(t, &w, false, vacuumed) {
				return
			}
			query := runik.Query{name = name, text = string(file.data)}
			about := describe(&w.app, &w.routes[number_of(q[1])], &query)
			testing.expectf(t, about.refused == "" && strings.join(about.remarks, "; ") == q[2], "%s (vacuumed: %v) gets the remarks:\n%s%s\nand not:\n%s", name, vacuumed, about.refused, strings.join(about.remarks, "; "), q[2])
			close_conn(&w.store.writer)
		}
	}
}
