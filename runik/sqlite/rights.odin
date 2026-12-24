// What an operation may do with the SQL of the app, and what a reviewer is told about a query.
//
// SQLite asks the adapter about every table, column and function of a statement while it reads it, before
// anything runs: that is `authorize`. A query is read twice. First without foreign keys and triggers, so
// that what SQLite asks about is the query itself. Then as it will run, so that what a foreign key or a
// trigger does is asked about as well. Then the program that SQLite made of the query is looked at, for what
// the authorizer is never asked about.
//
// An operation without @reads of a table may see the id of a row that it writes, and nothing else of the
// table, and its query has no select at all: SQLite does not tell `returning` from a select.
//
// The program of a query is SQLite's own, and nobody promises that it stays the same. ./setup builds one
// version, and the tests in attacks_test.odin say when another one reads differently.
package sqlite

import runik ".."
import sq "c"
import "base:runtime"
import "core:c"
import "core:fmt"
import "core:slice"
import "core:strconv"
import "core:strings"
import "core:sync"

// Rights is what every role needs to know of the file, worked out once when the app opens.
Rights :: struct {
	columns:   [][]Column, // of each table of the contract, by its number, in the order of SQLite
	others:    map[string]bool, // tables, views and modules of SQLite that are no table of the contract
	strangers: map[string]string, // triggers and views in the file, which the framework never makes: "trigger" or "view"
	keys:      map[Key_Column]bool, // both ends of every foreign key, which SQLite reads to check one
	cascades:  []Cascade,
	functions: map[string]bool, // those that give the same answer for the same values
	every:     Role, // for a query that is read before any operation asks it
}

Column :: struct {
	name:  string,
	names: bool, // it holds text that is not a word of an enum: a name, a title
	time:  bool, // it holds a runik.Time
}

Root :: struct {
	table:   int,
	columns: []int, // of an index: the column of the table for each of its own. nil for the table
}

Key_Column :: struct {
	table, column: string,
}

// Cascade is a foreign key that deletes the rows of `table` by itself when the row of `parent` goes.
Cascade :: struct {
	table, column, parent: string,
}

// Role is what one operation may do, worked out once when the app opens.
Role :: struct {
	route:  ^runik.Route, // nil for every right
	rights: []runik.Rights, // on each table of the contract, by its number
}

// Reading is what the authorizer notes while learn has SQLite read a query.
@(private = "file")
Reading :: struct {
	whole:   bool, // foreign keys and triggers are on: the query as it runs
	lower:   string, // the text of the query in small letters, to find the line of a refusal
	at:      int, // where the refusal points in the text
	selects: bool, // the query has a select somewhere
	blind:   int, // 1 + the number of a table that it reads without @reads. Only its id, as the authorizer let it
	touches: ^[dynamic]Touched, // for describe
	asker:   runtime.Context, // of whoever asked SQLite to read the query
}

@(private = "file")
Touched :: struct {
	action: sq.Action,
	table:  int,
	column: string,
}

// make_rights reads from the file what the rules need: its tables, triggers, views, foreign keys and functions.
make_rights :: proc(store: ^Store) -> (problem: string) {
	context.allocator = store.app.memory
	app := store.app
	conn := &store.writer
	r := &store.rights
	r.columns = make([][]Column, len(app.tables))
	r.others = make(map[string]bool)
	r.strangers = make(map[string]string)
	r.keys = make(map[Key_Column]bool)
	r.functions = make(map[string]bool)
	r.every.rights = make([]runik.Rights, len(app.tables))
	slice.fill(r.every.rights, ~runik.Rights{})

	found, columns, modules, keys, functions: [][]string
	found, problem = rows(conn, "select type, name, tbl_name from sqlite_schema")
	if problem != "" {
		return
	}
	for row in found {
		number, ours := store.numbers[row[2]]
		switch row[0] {
		case "table":
			if !ours {
				r.others[row[1]] = true
				continue
			}
			columns, problem = rows(conn, "select name from pragma_table_info(?1)", row[1])
			if problem != "" {
				return
			}
			r.columns[number] = make([]Column, len(columns))
			fields := runik.fields_of(app.tables[number])
			for column, i in columns {
				r.columns[number][i].name = column[0]
				for f in 0 ..< int(fields.field_count) {
					if runik.json_name(fields, f) != column[0] {
						continue
					}
					plain := runik.plain_type(fields.types[f])
					r.columns[number][i].names = plain.id == string
					r.columns[number][i].time = plain.id == runik.Time
				}
			}
		case "view", "trigger":
			r.strangers[row[1]] = row[0]
			r.others[row[1]] = true
		}
	}
	modules, problem = rows(conn, "select name from pragma_module_list")
	if problem != "" {
		return
	}
	for module in modules {
		r.others[module[0]] = true
	}

	// A key names its table and columns as somebody wrote them, and SQLite asks about them as the file spells
	// them. A key without columns points at the primary key of its table.
	tables, own, theirs: [][]string
	tables, problem = rows(conn, "select name from sqlite_schema where type = 'table'")
	if problem != "" {
		return
	}
	cascades := make([dynamic]Cascade)
	for row in found {
		if row[0] != "table" {
			continue
		}
		keys, problem = rows(conn, `select "table", "from", coalesce("to", ''), on_delete, seq from pragma_foreign_key_list(?1)`, row[1])
		if problem != "" {
			return
		}
		own, problem = rows(conn, "select name, pk from pragma_table_info(?1)", row[1])
		if problem != "" {
			return
		}
		for key in keys {
			parent := spelled(tables, key[0])
			theirs, problem = rows(conn, "select name, pk from pragma_table_info(?1)", parent)
			if problem != "" {
				return
			}
			to := spelled(theirs, key[2])
			if key[2] == "" {
				// The primary key counts its columns from 1, and the key from 0.
				seq, _ := strconv.parse_int(key[4])
				for column in theirs {
					if place, _ := strconv.parse_int(column[1]); place == seq + 1 {
						to = column[0]
					}
				}
			}
			from := spelled(own, key[1])
			r.keys[{row[1], from}] = true
			r.keys[{parent, to}] = true
			if key[3] == "CASCADE" {
				append(&cascades, Cascade{row[1], from, parent})
			}
		}
	}
	r.cascades = cascades[:]

	// SQLite marks its functions. A date function has the mark although 'now' is another moment each time:
	// learn and the clock of the connection see to that.
	functions, problem = rows(conn, "select name, flags, type, builtin from pragma_function_list")
	if problem != "" {
		return
	}
	for row in functions {
		flags, _ := strconv.parse_int(row[1])
		if flags & DETERMINISTIC != 0 && flags & DIRECTONLY == 0 || row[2] == "w" && row[3] == "1" {
			r.functions[row[0]] = true
		}
	}
	return ""
}

// same_name says whether SQLite takes two names for one: it compares them without capitals, of ASCII only.
@(private = "file")
same_name :: proc(a, b: string) -> bool {
	if len(a) != len(b) {
		return false
	}
	for i in 0 ..< len(a) {
		x, y := a[i], b[i]
		x += 32 if 'A' <= x && x <= 'Z' else 0
		y += 32 if 'A' <= y && y <= 'Z' else 0
		if x != y {
			return false
		}
	}
	return true
}

// spelled gives a name as the first column of one of `rows` spells it, or as it is when none is the same name.
@(private = "file")
spelled :: proc(rows: [][]string, name: string) -> string {
	for row in rows {
		if same_name(row[0], name) {
			return row[0]
		}
	}
	return name
}

@(private = "file")
DETERMINISTIC :: 0x800
@(private = "file")
DIRECTONLY :: 0x80000

make_role :: proc(store: ^Store, route: ^runik.Route) -> Role {
	role := Role {
		route  = route,
		rights = make([]runik.Rights, len(store.app.tables), store.app.memory),
	}
	for grant in route.grants {
		if grant.table != nil {
			role.rights[grant.table.number] += grant.rights
		}
	}
	return role
}

// authorize is what SQLite asks about everything that a statement touches. Conn is its user data. A
// statement of the framework has no role, and may do everything. SQLite names tables and columns as the file
// spells them, its own tables, modules and functions in small letters, and the id ROWID, however the query
// writes them. So the names here are compared as they are.
authorize :: proc "c" (user: rawptr, action: sq.Action, a, b, db_name, via: cstring) -> sq.Auth {
	conn := (^Conn)(user)
	role := conn.role
	if role == nil {
		return .OK
	}
	reading := (^Reading)(conn.records)
	context = reading.asker if reading != nil else runtime.default_context()
	store := conn.store
	rights := &store.rights
	name, column := string(a), string(b)
	number, ours := store.numbers[name]
	if reading != nil && reading.touches != nil && !reading.whole && ours {
		append(reading.touches, Touched{action, number, strings.clone(column, context.temp_allocator)})
	}

	if via != nil {
		if kind, is_stranger := rights.strangers[string(via)]; is_stranger {
			return deny(conn, string(via), "it goes through %s, a %s that the framework did not make: what it does is in no query", via, kind)
		}
	}
	who := role.route.pattern if role.route != nil else "the operation"
	whole := reading == nil || reading.whole
	#partial switch action {
	case .SELECT:
		if reading != nil {
			reading.selects = true
		}
		return .OK
	case .RECURSIVE:
		return .OK
	case .READ, .INSERT, .UPDATE, .DELETE:
		if action != .READ && (name == "sqlite_master" || name == "sqlite_temp_master") {
			return deny(conn, name, "it makes, changes or drops a table, an index, a view or a trigger: a query is one select, insert, update or delete")
		}
		if !ours {
			if action == .READ && whole && rights.keys[{name, column}] {
				return .OK // a foreign key looks for the row that it points at. What it changes there needs a right
			}
			if action == .READ && !rights.others[name] && !strings.has_prefix(name, "sqlite_") && !strings.has_prefix(name, "pragma_") {
				return .OK // a name that the query gives itself, such as of a CTE. What is read through it is asked one by one
			}
			return deny(conn, name, "it uses %s, which is no table of the contract", name)
		}
		may := role.rights[number]
		table := store.app.tables[number]
		#partial switch action {
		case .READ:
			switch {
			case .Read in may:
				return .OK
			case whole && rights.keys[{name, column}]:
				return .OK // a foreign key looks for the row that it points at
			case column == "id" && may & {.Create, .Update, .Delete} != {}:
				if reading != nil && reading.blind == 0 {
					reading.blind = number + 1
				}
				return .OK
			}
			return deny(conn, name, "it reads %s, and %s has no @reads(%v)", name, who, table.type)
		case .INSERT:
			if .Create in may {
				return .OK
			}
			return deny(conn, name, "it creates %s, and %s has no @creates(%v)", name, who, table.type)
		case .UPDATE:
			// SQLite names the id ROWID when the query calls it rowid, oid or _rowid_.
			if column == "id" || column == "ROWID" {
				return deny(conn, "id", "it writes id of %s. SQLite counts it itself: leave id out", name)
			}
			if .Update in may {
				return .OK
			}
			return deny(conn, name, "it updates %s, and %s has no @updates(%v)", name, who, table.type)
		case .DELETE:
			if .Delete in may {
				return .OK
			}
			if reading != nil && whole {
				if cascade, found := cascade_of(store, role, name); found {
					return deny(conn, cascade.parent, "it deletes from %s, and rows of %s go with them (%s.%s cascades): %s has no @deletes(%v)", cascade.parent, name, name, cascade.column, who, table.type)
				}
			}
			return deny(conn, name, "it deletes %s, and %s has no @deletes(%v)", name, who, table.type)
		}
	case .FUNCTION:
		// SQLite names a function as it knows it, in small letters, however the query writes it.
		function := column
		switch {
		case rights.functions[function]:
			return .OK
		case function == "random" || function == "randomblob":
			return deny(conn, column, "%s() is another value every time. Make the value in the handler and give it to the query", column)
		case strings.has_prefix(function, "current_"):
			return deny(conn, column, "%s is another value every time. Give the query caps.now", column)
		case function == "changes" || function == "total_changes" || function == "last_insert_rowid":
			return deny(conn, column, "%s() tells about the connection, and not about the rows of the app", column)
		case strings.has_prefix(function, "sqlite_"):
			return deny(conn, column, "%s() tells about SQLite itself, and not about the rows of the app", column)
		}
		return deny(conn, column, "%s() is not the same every time, or it changes something that is no row of the app. A query may not call it", column)
	case .PRAGMA:
		return deny(conn, "pragma", "it is PRAGMA %s: a query is one select, insert, update or delete", name)
	case .TRANSACTION, .SAVEPOINT:
		kind := "SAVEPOINT" if action == .SAVEPOINT && name == "BEGIN" else name
		buffer: [16]byte
		return deny(conn, lower(buffer[:], kind), "it is %s: a query is one select, insert, update or delete, and the framework begins and ends a turn", kind)
	}
	KINDS := #partial [sq.Action]string {
		.CREATE_INDEX        = "CREATE INDEX",
		.CREATE_TABLE        = "CREATE TABLE",
		.CREATE_TEMP_INDEX   = "CREATE INDEX",
		.CREATE_TEMP_TABLE   = "CREATE TABLE",
		.CREATE_TEMP_TRIGGER = "CREATE TRIGGER",
		.CREATE_TEMP_VIEW    = "CREATE VIEW",
		.CREATE_TRIGGER      = "CREATE TRIGGER",
		.CREATE_VIEW         = "CREATE VIEW",
		.DROP_INDEX          = "DROP INDEX",
		.DROP_TABLE          = "DROP TABLE",
		.DROP_TEMP_INDEX     = "DROP INDEX",
		.DROP_TEMP_TABLE     = "DROP TABLE",
		.DROP_TEMP_TRIGGER   = "DROP TRIGGER",
		.DROP_TEMP_VIEW      = "DROP VIEW",
		.DROP_TRIGGER        = "DROP TRIGGER",
		.DROP_VIEW           = "DROP VIEW",
		.ATTACH              = "ATTACH",
		.DETACH              = "DETACH",
		.ALTER_TABLE         = "ALTER TABLE",
		.REINDEX             = "REINDEX",
		.ANALYZE             = "ANALYZE",
		.CREATE_VTABLE       = "CREATE VIRTUAL TABLE",
		.DROP_VTABLE         = "DROP VIRTUAL TABLE",
	}
	kind := KINDS[action]
	word, _, _ := strings.partition(kind, " ")
	return deny(conn, word, "it is %s: a query is one select, insert, update or delete", kind)
}

// deny writes why the statement may not be read, unless a reason was written already. `word` is what to look
// for in the text, to say on which line it is.
@(private = "file")
deny :: proc(conn: ^Conn, word: string, format: string, args: ..any) -> sq.Auth {
	if conn.denied != "" {
		return .DENY
	}
	conn.denied = fmt.bprintf(conn.denial[:], format, ..args)
	if reading := (^Reading)(conn.records); reading != nil {
		buffer: [64]byte
		reading.at = max(strings.index(reading.lower, lower(buffer[:], word)), 0)
	}
	return .DENY
}

@(private = "file")
lower :: proc(buffer: []byte, text: string) -> string {
	n := min(len(text), len(buffer))
	for i in 0 ..< n {
		buffer[i] = text[i] + 32 if 'A' <= text[i] && text[i] <= 'Z' else text[i]
	}
	return string(buffer[:n])
}

// cascade_of finds the foreign key that deletes rows of a table when the statement deletes rows of another:
// of one that the operation may delete, if there is one.
@(private = "file")
cascade_of :: proc(store: ^Store, role: ^Role, table: string) -> (found: Cascade, ok: bool) {
	for cascade in store.rights.cascades {
		if cascade.table != table {
			continue
		}
		if !ok || .Delete in role.rights[store.numbers[cascade.parent]] {
			found, ok = cascade, true
		}
	}
	return
}

// learn has SQLite read a query with the rights of a role, and looks at the program that it makes of it. It
// says why the operation may not ask it, or gives the statement back, ready to run.
learn :: proc(conn: ^Conn, role: ^Role, query: ^runik.Query) -> (st: ^sq.Stmt, problem: string) {
	return read_query(conn, role, query, nil)
}

@(private = "file")
read_query :: proc(conn: ^Conn, role: ^Role, query: ^runik.Query, touches: ^[dynamic]Touched) -> (st: ^sq.Stmt, problem: string) {
	role := role if role != nil else &conn.store.rights.every
	who := role.route.pattern if role.route != nil else "the operation"
	text := query.text
	said :: proc(query: ^runik.Query, problem: string, at: int) -> string {
		return fmt.tprintf("%s:%d: %s", name_of(query), 1 + strings.count(query.text[:clamp(at, 0, len(query.text))], "\n"), problem)
	}
	reading := Reading {
		lower   = strings.to_lower(text, context.temp_allocator),
		touches = touches,
		asker   = context,
	}
	conn.role, conn.records, conn.denied = role, &reading, ""
	defer conn.records = nil

	// First the query alone. What it reads is what the rights are about.
	keys, triggers := alone(conn.db)
	first, rest, result := sq.prepare(conn.db, text)
	sq.finalize(first)
	sq.db_config(conn.db, .ENABLE_FKEY, keys, nil)
	sq.db_config(conn.db, .ENABLE_TRIGGER, triggers, nil)
	if result != .OK {
		if conn.denied != "" {
			return nil, said(query, conn.denied, reading.at)
		}
		return nil, said(query, sq.message(conn.db), int(sq.error_offset(conn.db)))
	}
	if first == nil {
		return nil, said(query, "it is empty: a query is one select, insert, update or delete", 0)
	}
	// SQLite reads one statement and says where it stopped. Whatever comes after that, other than space and
	// comments, is another statement, also when it would not prepare.
	if strings.trim_space(rest) != "" {
		conn.role = nil
		more, _, more_result := sq.prepare(conn.db, rest)
		sq.finalize(more)
		conn.role = role
		if more != nil || more_result != .OK {
			return nil, said(query, "it holds more than one statement. A query is one: put the other in a file of its own", len(text) - len(rest))
		}
	}
	if reading.blind != 0 && reading.selects {
		table := conn.store.app.tables[reading.blind - 1]
		return nil, said(query, fmt.tprintf("it reads %s, and %s has no @reads(%v)", table.name, who, table.type), strings.index(reading.lower, table.name))
	}

	// Then as it runs, with what foreign keys and triggers do.
	reading.whole = true
	st, _, result = sq.prepare(conn.db, text, {.PERSISTENT})
	if result != .OK {
		if conn.denied != "" {
			return nil, said(query, conn.denied, reading.at)
		}
		return nil, said(query, sq.message(conn.db), int(sq.error_offset(conn.db)))
	}
	if sq.stmt_isexplain(st) != 0 {
		sq.finalize(st)
		return nil, said(query, "it is EXPLAIN: a query is one select, insert, update or delete", 0)
	}
	if why, word := look_at(conn, role, who, program_of(st)); why != "" {
		sq.finalize(st)
		return nil, said(query, why, strings.index(reading.lower, word))
	}
	return st, ""
}

// alone turns foreign keys and triggers off, and says whether they were on. SQLite then reads a statement
// again before it runs it next.
@(private = "file")
alone :: proc(db: ^sq.DB) -> (keys, triggers: c.int) {
	sq.db_config(db, .ENABLE_FKEY, c.int(-1), &keys)
	sq.db_config(db, .ENABLE_TRIGGER, c.int(-1), &triggers)
	sq.db_config(db, .ENABLE_FKEY, c.int(0), nil)
	sq.db_config(db, .ENABLE_TRIGGER, c.int(0), nil)
	return
}

// Op is one step of the program that SQLite made of a statement.
@(private = "file")
Op :: struct {
	code:       string,
	p1, p2, p3: int,
	p4:         string,
	p5:         int,
}

@(private = "file")
program_of :: proc(st: ^sq.Stmt) -> []Op {
	sq.stmt_explain(st, 1)
	defer sq.stmt_explain(st, 0)
	defer sq.reset(st)
	ops := make([dynamic]Op, context.temp_allocator)
	for sq.step(st) == .ROW {
		append(&ops, Op{strings.clone(sq.column_string(st, 1), context.temp_allocator), int(sq.column_int64(st, 2)), int(sq.column_int64(st, 3)), int(sq.column_int64(st, 4)), strings.clone(sq.column_string(st, 5), context.temp_allocator), int(sq.column_int64(st, 6))})
	}
	return ops[:]
}

// IS_UPDATE is the flag of an Insert that writes a row again that an update changed.
@(private = "file")
IS_UPDATE :: 0x04

// DATES are the functions of SQLite that read a moment.
@(private = "file")
DATES :: []string{"date", "time", "datetime", "julianday", "unixepoch", "strftime", "timediff"}

// look_at says what the program of a statement does that the authorizer is not asked about. `word` is where
// to find it in the text.
@(private = "file")
look_at :: proc(conn: ^Conn, role: ^Role, who: string, ops: []Op) -> (why: string, word: string) {
	store := conn.store
	texts := make(map[int]string, context.temp_allocator) // what a constant puts into a register
	for op in ops {
		if op.code == "String8" {
			texts[op.p2] = op.p4
		}
	}
	for op, at in ops {
		switch op.code {
		case "Vacuum":
			return "it is VACUUM: a query is one select, insert, update or delete", "vacuum"
		case "Insert":
			// A new row gets the id that NewRowid makes for it. An insert that brings its own id jumps over that
			// step, and one that copies whole rows of a table that is alike has none. The step names the table,
			// and a row that an update writes again has a flag.
			if _, ours := store.numbers[op.p4]; !ours || op.p5 & IS_UPDATE != 0 {
				continue
			}
			made := false
			for maker, from in ops[:at] {
				if maker.code == "NewRowid" && maker.p1 == op.p1 && maker.p2 == op.p3 {
					made = !(from > 0 && ops[from - 1].code == "NotNull" && ops[from - 1].p2 == from + 1)
				}
			}
			if !made {
				return fmt.tprintf("it writes id of %s. SQLite counts it itself: leave id out", op.p4), "id"
			}
		case "Delete":
			// `or replace` deletes a row that is in the way without asking. A delete that a statement asks for
			// has more in p2.
			number, ours := store.numbers[op.p4]
			if ours && op.p2 == 0 && .Delete not_in role.rights[number] {
				table := store.app.tables[number]
				return fmt.tprintf("it deletes from %s the rows that are in its way (or replace), and %s has no @deletes(%v)", table.name, who, table.type), "replace"
			}
		case "Function", "PureFunc":
			name, _, _ := strings.partition(op.p4, "(")
			if !slice.contains(DATES, name) {
				continue
			}
			if op.p2 == 0 {
				return fmt.tprintf("%s() without a moment is the clock, another value every time. Give the query caps.now", name), name
			}
			for i in 0 ..< 32 {
				if op.p1 & (1 << uint(i)) == 0 {
					continue
				}
				switch strings.to_lower(texts[op.p2 + i], context.temp_allocator) {
				case "now":
					return "'now' is the clock, another value every time. Give the query caps.now", "'now'"
				case "localtime":
					return "'localtime' is the time zone of the machine, and another machine has another one. Give the query an offset, such as '+7 hours'", "localtime"
				}
			}
		}
	}
	return
}

// describe is Adapter.describe.
describe :: proc(app: ^runik.App, route: ^runik.Route, query: ^runik.Query) -> (about: runik.Description) {
	store := (^Store)(app.held)
	if !route.stores {
		about.refused = fmt.aprintf("%s has no table, so it has nothing to ask SQL about", route.pattern)
		return
	}
	sync.guard(&store.writing)
	conn := &store.writer
	touched := make([dynamic]Touched, context.temp_allocator)
	st, problem := read_query(conn, &store.roles[route.number], query, &touched)
	if problem != "" {
		about.refused = strings.clone(problem)
		return
	}
	sq.finalize(st)
	// The remarks are about the query, and not about what a foreign key checks.
	keys, triggers := alone(conn.db)
	conn.role = nil
	st, _, _ = sq.prepare(conn.db, query.text)
	ops := program_of(st)
	sq.finalize(st)
	sq.db_config(conn.db, .ENABLE_FKEY, keys, nil)
	sq.db_config(conn.db, .ENABLE_TRIGGER, triggers, nil)
	about.touches = touches_of(store, query.text, touched[:])
	roots, wrong := roots_of(store)
	if wrong != "" {
		about.refused = wrong
		return
	}
	about.remarks = remarks_of(store, roots, query.text, ops)
	return
}

// roots_of finds the tables of the contract and their indexes by the first page of each, as the file has them
// now: VACUUM moves them, also when another program runs it.
@(private = "file")
roots_of :: proc(store: ^Store) -> (roots: map[int]Root, problem: string) {
	conn := &store.writer
	found: [][]string
	found, problem = rows(conn, "select type, tbl_name, rootpage, name from sqlite_schema where type in ('table', 'index') and rootpage > 0")
	if problem != "" {
		return
	}
	roots = make(map[int]Root)
	for row in found {
		number, ours := store.numbers[row[1]]
		if !ours {
			continue
		}
		page, _ := strconv.parse_int(row[2])
		roots[page] = {
			table = number,
		}
		if row[0] == "table" {
			continue
		}
		columns: [][]string
		columns, problem = rows(conn, "select cid from pragma_index_info(?1) order by seqno", row[3])
		if problem != "" {
			return
		}
		root := &roots[page]
		root.columns = make([]int, len(columns))
		for column, i in columns {
			root.columns[i], _ = strconv.parse_int(column[0])
		}
	}
	return
}

// touches_of says what a query reads, creates, updates and deletes, with the columns. SQLite does not say which
// columns an insert writes: those are the names after the table, or all of them.
@(private = "file")
touches_of :: proc(store: ^Store, text: string, touched: []Touched) -> []runik.Touch {
	DOES := #partial [sq.Action]string {
		.READ   = "reads",
		.INSERT = "creates",
		.UPDATE = "updates",
		.DELETE = "deletes",
	}
	touches := make([dynamic]runik.Touch)
	for t in touched {
		does := DOES[t.action]
		if does == "" {
			continue
		}
		table := store.app.tables[t.table].name
		at := -1
		for touch, i in touches {
			if touch.does == does && touch.table == table {
				at = i
			}
		}
		if at < 0 {
			at = len(touches)
			append(&touches, runik.Touch{does, table, nil})
			if t.action == .INSERT {
				touches[at].columns = inserted(store, text, t.table)
			}
		}
		touch := &touches[at]
		if (t.action == .READ || t.action == .UPDATE) && t.column != "" && !slice.contains(touch.columns, t.column) {
			columns := make([]string, len(touch.columns) + 1)
			copy(columns, touch.columns)
			columns[len(touch.columns)] = t.column
			slice.sort(columns)
			touch.columns = columns
		}
	}
	slice.sort_by(touches[:], proc(a, b: runik.Touch) -> bool {
		return a.does < b.does if a.does != b.does else a.table < b.table
	})
	return touches[:]
}

// inserted gives the columns that an insert names, or all but the id.
@(private = "file")
inserted :: proc(store: ^Store, text: string, number: int) -> []string {
	words := words_of(text)
	columns := make([dynamic]string)
	for word, i in words {
		if word.group != 0 || !is_keyword(word, "into") {
			continue
		}
		// into [schema .] table [as name] (columns)
		j := i + 2
		if j < len(words) && words[j].text == "." {
			j += 2
		}
		if j < len(words) && is_keyword(words[j], "as") {
			j += 2
		}
		if j + 1 < len(words) && words[j].text == "(" {
			for name in words[j + 1:] {
				if name.group != words[j + 1].group {
					break
				}
				if name.text == "," {
					continue
				}
				column := name.text
				for known in store.rights.columns[number] {
					column = known.name if same_name(known.name, column) else column
				}
				append(&columns, column)
			}
			slice.sort(columns[:])
			return columns[:]
		}
		break
	}
	for column in store.rights.columns[number] {
		if column.name != "id" {
			append(&columns, column.name)
		}
	}
	slice.sort(columns[:])
	return columns[:]
}

// Word is a word of SQL outside of text and comments: a name, a keyword, a number or one of ( ) , . ;
// `group` is the brackets that it stands in: 0 outside of all, and every ( opens one with a new number.
@(private = "file")
Word :: struct {
	text:   string,
	group:  int,
	quoted: bool, // a name in quotes, which is never a keyword
}

@(private = "file")
words_of :: proc(text: string) -> []Word {
	words := make([dynamic]Word, context.temp_allocator)
	open := make([dynamic]int, context.temp_allocator)
	append(&open, 0)
	opened := 0
	for i := 0; i < len(text); {
		ch := text[i]
		group := open[len(open) - 1]
		switch {
		case strings.has_prefix(text[i:], "--"):
			end := strings.index_byte(text[i:], '\n')
			i = len(text) if end < 0 else i + end
		case strings.has_prefix(text[i:], "/*"):
			end := strings.index(text[i + 2:], "*/")
			i = len(text) if end < 0 else i + 2 + end + 2
		case ch == '\'' || ch == '"' || ch == '`' || ch == '[':
			close := ']' if ch == '[' else ch
			end := i + 1
			for end < len(text) && (text[end] != close || end + 1 < len(text) && text[end + 1] == close && close != ']') {
				end += 2 if text[end] == close else 1
			}
			if ch != '\'' {
				append(&words, Word{text[i + 1:min(end, len(text))], group, true})
			}
			i = end + 1
		case ch == '(':
			append(&words, Word{"(", group, false})
			opened += 1
			append(&open, opened)
			i += 1
		case ch == ')':
			if len(open) > 1 {
				pop(&open)
			}
			append(&words, Word{")", open[len(open) - 1], false})
			i += 1
		case ch == ',' || ch == '.' || ch == ';':
			append(&words, Word{text[i:i + 1], group, false})
			i += 1
		case is_name(ch) || ch == '?':
			end := i + 1
			for end < len(text) && is_name(text[end]) {
				end += 1
			}
			append(&words, Word{text[i:end], group, false})
			i = end
		case:
			i += 1
		}
	}
	return words[:]
}

@(private = "file")
is_name :: proc(ch: byte) -> bool {
	return 'a' <= ch && ch <= 'z' || 'A' <= ch && ch <= 'Z' || '0' <= ch && ch <= '9' || ch == '_' || ch == '$' || ch >= 0x80
}

@(private = "file")
is_keyword :: proc(word: Word, keyword: string) -> bool {
	return !word.quoted && strings.equal_fold(word.text, keyword)
}

// Origin is the column of a table of the contract that a register holds as it is, -1 for the id.
@(private = "file")
Origin :: struct {
	table, column: int,
}

// remarks_of says what the reviewer should know about a query. Each remark is one that a query that is
// right may well earn, so it says only what the text or the program shows for certain:
//
//	changes every row     an update or delete without a where, read from the text
//	a limit, no order     read from the text, for each query in brackets on its own
//	sorts names           the keys of a sorter that orders rows, where a key is a column of names as it is,
//	                      and the comparison is by bytes. An order that comes from an index is not seen
//	days                  date, datetime or strftime with a day in it, of a time column as it is or divided,
//	                      with neither an offset nor a value of the handler among its words
//	goes through all      a table or an index of it that the program reads from its first row to its last,
//	                      unless a limit ends that and no row is left out on the way
@(private = "file")
remarks_of :: proc(store: ^Store, roots: map[int]Root, text: string, ops: []Op) -> []string {
	rights := &store.rights
	said := make([dynamic]string)
	words := words_of(text)

	verb := -1
	for word, i in words {
		if word.group == 0 && (is_keyword(word, "select") || is_keyword(word, "values") || is_keyword(word, "insert") || is_keyword(word, "replace") || is_keyword(word, "update") || is_keyword(word, "delete")) {
			verb = i
			break
		}
	}
	if verb >= 0 && (is_keyword(words[verb], "update") || is_keyword(words[verb], "delete")) {
		j := verb + 1
		for j < len(words) && (is_keyword(words[j], "or") || is_keyword(words[j], "from") || j > verb + 1 && is_keyword(words[j - 1], "or")) {
			j += 1
		}
		if j + 2 < len(words) && words[j + 1].text == "." {
			j += 2
		}
		every := j < len(words)
		for word in words[min(j, len(words)):] {
			if word.group == 0 && (is_keyword(word, "where") || is_keyword(word, "from")) {
				every = false
			}
		}
		for table in store.app.tables {
			if every && same_name(table.name, words[j].text) {
				append(&said, fmt.aprintf("changes every row of %s", table.name))
			}
		}
	}

	limits, orders := make(map[int]bool, context.temp_allocator), make(map[int]bool, context.temp_allocator)
	for word, i in words {
		if is_keyword(word, "limit") {
			limits[word.group] = true
		}
		if is_keyword(word, "order") && i + 1 < len(words) && is_keyword(words[i + 1], "by") {
			orders[word.group] = true
		}
	}
	for group in limits {
		if !orders[group] {
			append(&said, "has a limit but no order: which rows it gives can change")
			break
		}
	}

	texts := make(map[int]string, context.temp_allocator)
	values := make(map[int]bool, context.temp_allocator)
	for op in ops {
		switch op.code {
		case "String8":
			texts[op.p2] = op.p4
		case "Variable":
			values[op.p2] = true
		}
	}
	cursors := make(map[int]int, context.temp_allocator)
	origins := make(map[int]Origin, context.temp_allocator)
	records := make(map[int][]Origin, context.temp_allocator)
	sorters := make(map[int]string, context.temp_allocator) // the collations of the keys of each sorter
	keys := make(map[int][]Origin, context.temp_allocator) // what the keys of each sorter are
	goes := make([dynamic]string, context.temp_allocator)
	note :: proc(list: ^[dynamic]string, text: string) {
		if !slice.contains(list[:], text) {
			append(list, text)
		}
	}
	for op, at in ops {
		switch op.code {
		case "OpenRead", "OpenWrite":
			cursors[op.p1] = op.p2
		case "SorterOpen", "OpenEphemeral":
			if strings.has_prefix(op.p4, "k(") {
				sorters[op.p1] = op.p4
			}
		case "Column":
			root, ours := roots[cursors[op.p1]]
			switch {
			case !ours:
				delete_key(&origins, op.p3)
			case root.columns == nil:
				origins[op.p3] = {root.table, op.p2}
			case op.p2 < len(root.columns):
				origins[op.p3] = {root.table, root.columns[op.p2]}
			case:
				origins[op.p3] = {root.table, -1}
			}
		case "SCopy", "Copy", "Move":
			for i in 0 ..= (op.p3 if op.code != "SCopy" else 0) {
				if origin, known := origins[op.p1 + i]; known {
					origins[op.p2 + i] = origin
				} else {
					delete_key(&origins, op.p2 + i)
				}
			}
		case "Divide", "Multiply":
			// A time in seconds or in days is the same moment.
			origin, known := origins[op.p2]
			if !known {
				origin, known = origins[op.p1]
			}
			if known && origin.column >= 0 && rights.columns[origin.table][origin.column].time {
				origins[op.p3] = origin
			} else {
				delete_key(&origins, op.p3)
			}
		case "MakeRecord":
			record := make([]Origin, op.p2, context.temp_allocator)
			for &origin, i in record {
				origin = origins[op.p1 + i] or_else {-1, -1}
			}
			records[op.p3] = record
		case "SorterInsert", "IdxInsert":
			if op.p1 not_in keys {
				keys[op.p1] = records[op.p2]
			}
		case "Function", "PureFunc":
			name, _, _ := strings.partition(op.p4, "(")
			if day := days(store, name, op, origins, texts, values); day != "" {
				note(&said, day)
			}
			delete_key(&origins, op.p3)
		case "Rewind", "Last", "Count":
			root, ours := roots[cursors[op.p1]]
			if !ours {
				continue
			}
			// A limit ends the loop over the rows early, unless rows are left out on the way.
			limited, filtered := false, false
			if op.code != "Count" {
				next := at + 1
				for next < len(ops) && !((ops[next].code == "Next" || ops[next].code == "Prev") && ops[next].p1 == op.p1) {
					next += 1
				}
				for later in ops[at + 1:next] {
					limited ||= later.code == "DecrJumpZero"
					filtered ||= later.p2 == next && later.code != "Goto"
				}
			}
			limited &&= !filtered
			if !limited {
				note(&goes, store.app.tables[root.table].name)
			}
		case "Clear":
			if root, ours := roots[op.p1]; ours {
				note(&goes, store.app.tables[root.table].name)
			}
		case "String8", "Integer", "Int64", "Real", "Variable":
			delete_key(&origins, op.p2)
		case "Null":
			for register in op.p2 ..= max(op.p2, op.p3) {
				delete_key(&origins, register)
			}
		case "Add", "Subtract", "Remainder", "Concat":
			delete_key(&origins, op.p3)
		}
	}

	// Rows are sorted into a sorter, or into a table of the moment when only the first few are wanted. One
	// that groups the rows compares each with the one before, and one that orders them does not.
	for cursor, info in sorters {
		sorts, groups := false, false
		for op in ops {
			if (op.code == "SorterSort" || op.code == "Sort") && op.p1 == cursor {
				sorts = true
			} else if sorts && (op.code == "SorterNext" || op.code == "Next") && op.p1 == cursor {
				break
			} else if sorts && op.code == "Compare" {
				groups = true
			}
		}
		if !sorts || groups {
			continue
		}
		collations := strings.split(info[2:len(info) - 1], ",", context.temp_allocator)[1:]
		for key, i in keys[cursor] {
			if i >= len(collations) || strings.trim_left(collations[i], "-") != "B" || key.column < 0 {
				continue
			}
			column := rights.columns[key.table][key.column]
			if column.names {
				note(&said, fmt.aprintf("sorts %s.%s without a language", store.app.tables[key.table].name, column.name))
			}
		}
	}

	slice.sort(said[:])
	for &remark in said {
		if strings.has_suffix(remark, " without a language") {
			remark = fmt.aprintf("%s: names that start with เ แ โ ใ ไ come after ฮ", remark)
		}
	}
	slice.sort(goes[:])
	for table in goes {
		append(&said, fmt.aprintf("goes through all of %s", table))
	}
	return said[:]
}

// DAYS are what strftime writes of a day, a week, a month or a year.
@(private = "file")
DAYS :: []string{"%d", "%e", "%F", "%G", "%g", "%j", "%m", "%u", "%U", "%V", "%w", "%W", "%Y"}

// days says whether a call of a date function cuts a time column into days in UTC.
@(private = "file")
days :: proc(store: ^Store, name: string, op: Op, origins: map[int]Origin, texts: map[int]string, values: map[int]bool) -> string {
	rights := &store.rights
	moment := 0
	switch name {
	case "date", "datetime":
	case "strftime":
		moment = 1
		format := texts[op.p2] if op.p1 & 1 != 0 else ""
		found := false
		for day in DAYS {
			found ||= strings.contains(format, day)
		}
		if !found {
			return ""
		}
	case:
		return ""
	}
	origin, known := origins[op.p2 + moment]
	if op.p2 == 0 || !known || origin.column < 0 || !rights.columns[origin.table][origin.column].time {
		return ""
	}
	for i in moment + 1 ..< 32 {
		if op.p1 & (1 << uint(i)) == 0 {
			continue
		}
		modifier := texts[op.p2 + i]
		if values[op.p2 + i] || strings.has_prefix(modifier, "+") || strings.has_prefix(modifier, "-") {
			return ""
		}
	}
	return fmt.aprintf("cuts %s.%s into days without a time zone: a day starts at 07:00 in Thailand", store.app.tables[origin.table].name, rights.columns[origin.table][origin.column].name)
}
