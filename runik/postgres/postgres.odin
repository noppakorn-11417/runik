// Postgres as the database of an app. The framework itself knows nothing of what is in here: an app gets
// it by naming it in its contract, @database("postgres").
//
//	the tables of the contract   a column for each field; lists and models are jsonb, a time is timestamptz, bytes are bytea
//	a role for each set of rights  an operation runs as the role of what its contract lets it do
//	runik_turns              an empty table that turns lock, so that one which keeps losing gets its way.
//	                             An app that only reads makes none, and changes no table
//
// A turn that writes is a serializable transaction. A turn that reads is one statement, or a snapshot when
// its handler asks more than once. Nothing waits: see line.odin.
package postgres

import runik ".."
import "base:runtime"
import "core:c"
import "core:dynlib"
import "core:fmt"
import "core:hash"
import "core:nbio"
import "core:os"
import "core:reflect"
import "core:slice"
import "core:strconv"
import "core:strings"
import "core:sync"
import "core:time"
import "core:unicode/utf8"

adapter := runik.Adapter {
	name     = "postgres",
	open     = open,
	close    = close,
	migrate  = migrate,
	begin    = begin,
	ask      = ask,
	finish   = finish,
	publish   = publish,
	leave    = leave,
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

// The part of the C client that is used. It is loaded when an app opens its database, so building an app
// needs no Postgres.
Libpq :: struct {
	connectdbParams:   proc "c" (keywords, values: [^]cstring, expand_url: c.int) -> rawptr,
	status:            proc "c" (conn: rawptr) -> c.int,
	errorMessage:      proc "c" (conn: rawptr) -> cstring,
	finish:            proc "c" (conn: rawptr),
	exec:              proc "c" (conn: rawptr, query: cstring) -> rawptr,
	resultStatus:      proc "c" (result: rawptr) -> c.int,
	resultErrorField:  proc "c" (result: rawptr, field: c.int) -> cstring,
	ntuples:           proc "c" (result: rawptr) -> c.int,
	nfields:           proc "c" (result: rawptr) -> c.int,
	getvalue:          proc "c" (result: rawptr, row, column: c.int) -> cstring,
	clear:             proc "c" (result: rawptr),
	escapeLiteral:     proc "c" (conn: rawptr, text: cstring, length: c.size_t) -> cstring,
	freemem:           proc "c" (memory: rawptr),
	enterPipelineMode: proc "c" (conn: rawptr) -> c.int,
	exitPipelineMode:  proc "c" (conn: rawptr) -> c.int,
	prepare:           proc "c" (conn: rawptr, name, query: cstring, n: c.int, types: rawptr) -> rawptr,
	sendQuery:         proc "c" (conn: rawptr, query: cstring) -> c.int,
	sendPrepare:       proc "c" (conn: rawptr, name, query: cstring, n: c.int, types: rawptr) -> c.int,
	describePrepared:  proc "c" (conn: rawptr, name: cstring) -> rawptr,
	sendQueryPrepared: proc "c" (conn: rawptr, name: cstring, n: c.int, values: [^]rawptr, lengths, formats: [^]c.int, result_format: c.int) -> c.int,
	getResult:         proc "c" (conn: rawptr) -> rawptr,
	getlength:         proc "c" (result: rawptr, row, column: c.int) -> c.int,
	getisnull:         proc "c" (result: rawptr, row, column: c.int) -> c.int,
	nparams:           proc "c" (result: rawptr) -> c.int,
	paramtype:         proc "c" (result: rawptr, n: c.int) -> u32,
	fname:             proc "c" (result: rawptr, n: c.int) -> cstring,
	ftype:             proc "c" (result: rawptr, n: c.int) -> u32,
	cmdTuples:         proc "c" (result: rawptr) -> cstring,
	notifies:          proc "c" (conn: rawptr) -> ^PGnotify,
	flush:             proc "c" (conn: rawptr) -> c.int,
	socket:            proc "c" (conn: rawptr) -> c.int,
	backendPID:        proc "c" (conn: rawptr) -> c.int,
	setnonblocking:    proc "c" (conn: rawptr, on: c.int) -> c.int,
	consumeInput:      proc "c" (conn: rawptr) -> c.int,
	isBusy:            proc "c" (conn: rawptr) -> c.int,
	sendPipelineSync:  proc "c" (conn: rawptr) -> c.int,
	setChunkedRowsMode: proc "c" (conn: rawptr, rows: c.int) -> c.int, // libpq 17 and later
	setSingleRowMode:  proc "c" (conn: rawptr) -> c.int,
	__handle:          dynlib.Library,
}

pq: Libpq
@(private = "file")
pq_once: sync.Once

CONNECTION_OK :: 0
COMMAND_OK :: 1
TUPLES_OK :: 2
FATAL_ERROR :: 7
PIPELINE_SYNC :: 10
PIPELINE_ABORTED :: 11
TUPLES_CHUNK :: 12
SINGLE_TUPLE :: 9
NOT_NULL_VIOLATION :: "23502"
INSUFFICIENT_PRIVILEGE :: "42501"
UNIQUE_VIOLATION :: "23505"
SERIALIZATION_FAILURE :: "40001"
DEADLOCK :: "40P01"
LOCK_NOT_AVAILABLE :: "55P03"
QUERY_CANCELED :: "57014"

// What a session that answers requests may do. The patience of the app stops a statement, and a transaction
// that does nothing for as long, which a turn left behind. A lock is waited for this long. The owner has none of
// these: it builds indexes.
LOCK_PATIENCE :: 500 * time.Millisecond
TEMP_FILE_LIMIT_KB :: 64 * 1024 // Postgres measures this limit in kilobytes.

// While a program makes the tables, indexes and roles fit its contract, it holds this lock of its session.
// Two that open at the same moment would otherwise make the same things, and one of them would fail.
OPENING :: 7311

PGnotify :: struct {
	channel: cstring,
	backend: c.int,
	payload: cstring,
	next:    ^PGnotify,
}

// A store to try things in is a schema named after the connection that made it, as runik_try_4711.
MY_TRY :: "select 'runik_try_' || pg_backend_pid()"
TRIES_OF_THE_GONE :: `select nspname from pg_namespace where nspname ~ '^runik_try_[0-9]+$' and substring(nspname from '[0-9]+$')::int not in (select pid from pg_stat_activity)`

// Store is what an app has open.
Store :: struct {
	app:       ^runik.App,
	url:       string,
	owner:     Database, // makes tables and roles when the app opens. An app that learns nothing later ends it before the first request
	schema:    string, // where the tables are
	session:   string, // what every connection is told first
	limits:    string, // what one that answers requests is told as well, after it has prepared every statement: preparing waits for locks
	tries:     bool,
	learns:    bool, // queries come after it opened, so the owner stays to read them
	words:     []Words, // the statements of the five words, for each table
	roles:     []Role, // for each operation
	taken:     map[string]^runik.Index, // by the name of the unique index in Postgres
	sequences: string, // one statement that says where the next ids are
	shapes:    map[u64]^Shape, // every statement that a connection runs, by the hash of its text
	shape_list: [dynamic]^Shape,
	lines_each: int, // connections that a thread has at most
	lock:      sync.Mutex, // of the lines and of late
	lines:     [dynamic]^Line,
	// A query that was not there when the app opened, which only a store to try things in learns.
	late:      map[u64]^Shape,
	me:        string, // the role that owns the tables
	reading:   sync.Mutex, // of the owner, while Postgres reads a query for somebody
	read:      map[[2]u64]string, // for a role and a query: why it may not, or nothing. The text names the operation as OPERATION
	made_up:   bool, // the tables hold the rows that plans.odin makes up, to see what a query goes through
	live:      ^Live_Worker,
	live_shape: ^Shape,
	live_channel: string,
}

Statement :: struct {
	key:  u64,
	text: string,
}

Words :: struct {
	read, create, create_many, update, drop: Statement,
	// 3 for no field and for each field: forward, newest, newest before a row. A field that is empty is found by
	// other words, because Postgres uses an index for `= $3` and for `is null`, and for nothing that means both.
	find, find_empty:           []Statement,
}

Role :: struct {
	name:      string, // empty for an operation without a table
	order:     Statement, // set role
	asks_more: bool, // a turn of its operation asks more than once, so it needs a snapshot
}

// Database is a connection that waits for its answers.
Database :: struct {
	url:  string,
	conn: rawptr,
	lock: sync.Mutex,
}

Sql_Error :: struct {
	state:   string,
	message: string, // empty when there is no error
}

// sql runs statements and returns the rows of the last one, as text. Several statements in one text are one
// transaction, and one trip to the server.
sql :: proc(db: ^Database, text: string) -> (rows: [][]string, err: Sql_Error) {
	if text == "" {
		return
	}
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
	err.state = strings.clone_from_cstring(pq.resultErrorField(result, 'C'))
	err.message = strings.trim_space(strings.clone_from_cstring(pq.errorMessage(db.conn)))
	if err.message == "" {
		err.message = "the server did not say why"
	}
	return
}

// dial connects and waits until it is in. `name` is what the server shows of the connection, so that one can
// tell those that answer requests from the one that makes the tables.
dial :: proc(db: ^Database, name: cstring) -> (problem: string) {
	sync.once_do(&pq_once, load_libpq)
	if pq.connectdbParams == nil {
		return "cannot load libpq: install it (macOS: brew install libpq, Debian: apt install libpq5), or set LIBPQ to the path of the library"
	}
	// Without these a network that goes silent holds up a write for as long as the system likes, which can
	// be hours. They come before the URL, so whatever the URL says wins.
	keywords := [?]cstring{"connect_timeout", "tcp_user_timeout", "keepalives_idle", "keepalives_interval", "keepalives_count", "application_name", "dbname", nil}
	values := [?]cstring{"5", "5000", "5", "2", "3", name, strings.clone_to_cstring(db.url), nil}
	db.conn = pq.connectdbParams(&keywords[0], &values[0], 1)
	if pq.status(db.conn) != CONNECTION_OK {
		problem = strings.trim_space(strings.clone_from_cstring(pq.errorMessage(db.conn)))
		pq.finish(db.conn)
		db.conn = nil
	}
	return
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

// broken says why a connection is gone, or nothing while it works.
broken :: proc(db: ^Database) -> string {
	sync.guard(&db.lock)
	if pq.status(db.conn) == CONNECTION_OK {
		return ""
	}
	message := strings.trim_space(strings.clone_from_cstring(pq.errorMessage(db.conn)))
	return message if message != "" else "the connection to the database broke"
}

literal :: proc(db: ^Database, text: string) -> string {
	sync.guard(&db.lock)
	quoted := pq.escapeLiteral(db.conn, strings.clone_to_cstring(text), len(text))
	defer pq.freemem(rawptr(quoted))
	return strings.clone_from_cstring(quoted)
}

open :: proc(app: ^runik.App, address: string) -> (problem: string) {
	if !strings.has_prefix(address, "postgres://") && !strings.has_prefix(address, "postgresql://") {
		return "this app keeps its rows in Postgres: set DATABASE_URL to something like postgres://user:password@127.0.0.1:5432/name"
	}
	store := new(Store, app.memory)
	store^ = {
		app    = app,
		url    = strings.clone(address, app.memory),
		tries  = app.tries,
		learns = app.tries || app.learns,
		taken  = make(map[string]^runik.Index, app.memory),
		lines  = make([dynamic]^Line, app.memory),
		shapes = make(map[u64]^Shape, app.memory),
		shape_list = make([dynamic]^Shape, app.memory),
		late   = make(map[u64]^Shape, app.memory),
		read   = make(map[[2]u64]string, app.memory),
	}
	store.owner.url = store.url
	app.held = store
	if problem = dial(&store.owner, "runik owner"); problem != "" {
		return
	}
	if rows, err := sql(&store.owner, "show server_version_num"); err.message != "" {
		return err.message
	} else if problem = fits_version((strconv.parse_int(rows[0][0]) or_else 0) / 10000, len(app.queries) > 0); problem != "" {
		return
	}
	if len(app.tables) > 0 {
		if store.lines_each, problem = share_lines(store); problem != "" {
			return
		}
	} else {
		store.lines_each = 1
	}

	caller := context.allocator
	scratch: runtime.Arena
	defer runtime.arena_destroy(&scratch)
	context.allocator = runtime.arena_allocator(&scratch)
	if problem = open_tables(store); problem != "" {
		return strings.clone(problem, caller)
	}
	if has_live_routes(app) && !store.tries {
		start_live(store)
	}
	if !store.learns {
		// Postgres has said all it has to say. So no request waits for this connection, nor fails when it is gone.
		pq.finish(store.owner.conn)
		store.owner.conn = nil
	}
	return ""
}

// The versions of Postgres on which all attacks and tests pass. The check of queries reads their inner form, and
// another version may write it otherwise and let something through without a word.
CHECKED_VERSIONS :: [?]int{17, 18}

// fits_version says why an app does not open on this version of Postgres. One without queries opens on every
// version.
fits_version :: proc(major: int, has_queries: bool) -> string {
	versions := CHECKED_VERSIONS
	if !has_queries || slice.contains(versions[:], major) {
		return ""
	}
	list := strings.builder_make()
	for version, i in versions {
		fmt.sbprintf(&list, "%s%d", "" if i == 0 else " and " if i == len(versions) - 1 else ", ", version)
	}
	return fmt.aprintf("this app has queries, and their check is tried on Postgres %s only: this server is Postgres %d", strings.to_string(list), major)
}

// share_lines says how many connections a thread of the server may have. All threads together have at most as
// many as DATABASE_CONNECTIONS says, and without it half of what the server allows: so the next version of the
// app can start before this one stops. A thread needs two, one of them for changes, and connects when it needs
// one. So with fewer than two for each processor, fewer threads answer requests.
@(private = "file")
share_lines :: proc(store: ^Store) -> (each: int, problem: string) {
	allowed := 0
	if rows, err := sql(&store.owner, "show max_connections"); err.message == "" {
		allowed = strconv.parse_int(rows[0][0]) or_else 0
	}
	together := strconv.parse_int(os.get_env("DATABASE_CONNECTIONS", context.temp_allocator)) or_else allowed / 2
	if together < 2 {
		return 0, fmt.aprintf("the app may have %d connections to the database, and needs 2 at least: set DATABASE_CONNECTIONS, or raise max_connections (%d)", together, allowed)
	}
	processors := os.get_processor_core_count()
	threads: int
	each, threads = shares(together, processors)
	if !store.tries && threads < processors {
		store.app.threads = threads
		fmt.eprintfln("runik: %d connections to the database give %d of %d processors a thread: set DATABASE_CONNECTIONS to %d, or raise max_connections, to use them all", together, threads, processors, 2 * processors)
	}
	if !store.tries && together > allowed {
		fmt.eprintfln("runik: the app may have %d connections, and the database allows %d: lower DATABASE_CONNECTIONS, or some requests get a 503 when many come at once", together, allowed)
	}
	return each, ""
}

// shares says how many threads answer with so many connections together, two at least for each, and how many
// connections each of them has.
shares :: proc(together, processors: int) -> (each, threads: int) {
	threads = min(processors, together / 2)
	return clamp(together / threads, 2, MOST_LINES), threads
}

@(private = "file")
open_tables :: proc(store: ^Store) -> (problem: string) {
	app := store.app
	db := &store.owner
	// A store to try things in is a schema of its own, so only its roles are shared with others: see give_rights.
	if !store.tries {
		if problem = hold_opening(db); problem != "" {
			return
		}
	}
	defer if !store.tries {
		sql(db, fmt.tprintf("select pg_advisory_unlock(%d)", OPENING))
	}
	// The time zone and the way text is compared are the same for everybody, whatever the server was set up with.
	session := strings.builder_make(app.memory)
	strings.write_string(&session, "set client_min_messages = warning; set client_encoding = 'UTF8'; set timezone = 'UTC';")
	if store.tries {
		// A store to try things in is a schema of its own, in the database of the app. So the app's own rows are
		// never touched, and the stories run on the very server, version and extensions that the app runs on.
		// The schema of a connection that is gone is of a run that ended without dropping it.
		gone, err := sql(db, TRIES_OF_THE_GONE)
		for row in gone {
			sql(db, fmt.aprintf(`drop schema if exists "%s" cascade`, row[0]))
		}
		mine: [][]string
		if mine, err = sql(db, MY_TRY); err.message != "" {
			return err.message
		}
		store.schema = strings.clone(mine[0][0], app.memory)
		if _, err = sql(db, fmt.aprintf(`create schema "%s"`, store.schema)); err.message != "" {
			return err.message
		}
		fmt.sbprintf(&session, `set search_path = "%s", public; set synchronous_commit = off;`, store.schema)
	} else {
		rows, err := sql(db, "select coalesce(current_schema(), '')")
		if err.message != "" {
			return err.message
		}
		if rows[0][0] == "" {
			return "the database has no schema to make the tables in: see search_path"
		}
		store.schema = strings.clone(rows[0][0], app.memory)
		// Postgres looks a name up in the schema that is called like the role first, and a turn takes the role
		// of its operation. So what a name means would depend on who asks: here it never does. public comes
		// after, as in a store to try things in, for the functions of an extension.
		fmt.sbprintf(&session, `set search_path = "%s", public;`, store.schema)
	}
	store.session = strings.to_string(session)
	if _, err := sql(db, store.session); err.message != "" {
		return err.message
	}
	store.limits = fmt.aprintf("set statement_timeout = %d; set lock_timeout = %d; set idle_in_transaction_session_timeout = %d; set temp_file_limit = %d;",
		i64(app.patience / time.Millisecond), i64(LOCK_PATIENCE / time.Millisecond), i64(app.patience / time.Millisecond), TEMP_FILE_LIMIT_KB, allocator = app.memory)

	problems := make([dynamic]string)
	for table in app.tables {
		if wrong := fit_table(store, table); wrong != "" {
			append(&problems, wrong)
		}
	}
	if len(problems) > 0 {
		return strings.join(problems[:], "\n")
	}
	if problem = give_rights(store); problem != "" {
		return
	}
	if store.tries {
		if problem = watch_writes(store); problem != "" {
			return
		}
	}
	write_words(store)
	if problem = read_queries(store); problem != "" {
		return
	}
	if problem = learn_shapes(store); problem != "" {
		return
	}
	return "" if store.tries else read_rights(store)
}

// read_rights lets Postgres read every query as the role of every operation that has SQL, before the first
// request. A role is shared by the operations with the same rights, and one trip reads a query for all roles.
@(private = "file")
read_rights :: proc(store: ^Store) -> (problem: string) {
	app := store.app
	roles: [dynamic]string
	for r in app.routes {
		role := store.roles[r.number].name
		if r.sql != {} && role != "" && !slice.contains(roles[:], role) {
			append(&roles, role)
		}
	}
	if len(roles) == 0 {
		return ""
	}
	for query in queries_of(app) {
		if query.wrong != 0 {
			continue
		}
		abouts, lost := read_query_as(&store.owner, roles[:], OPERATION, name_of(query), query.text, types_of(store, query))
		if lost != "" {
			return lost // not a refusal: nobody knows yet what Postgres would say
		}
		for role, i in roles {
			store.read[{role_key(role), query.key}] = strings.clone(abouts[i].refused, app.memory)
		}
	}
	return ""
}

// OPERATION stands for the operation in what is read for a role, and becomes the one that asks.
@(private = "file")
OPERATION :: "{operation}"

@(private = "file")
role_key :: proc(role: string) -> u64 {
	return hash.fnv64a(transmute([]byte)role)
}

// read_queries lets Postgres read every query of the app before the first request, as the role that owns the
// tables. So an app with a query that calls the clock, or that uses a table outside its contract, does not open.
// What depends on the rights of an operation is read when it asks for the first time: see may_ask.
@(private = "file")
read_queries :: proc(store: ^Store) -> (problem: string) {
	db := &store.owner
	if problem = learn_to_read(db, store.schema, store.app.tables[:]); problem != "" {
		return
	}
	who, err := sql(db, "select current_user")
	if err.message != "" {
		return err.message
	}
	store.me = strings.clone(who[0][0], store.app.memory)
	for query in queries_of(store.app) {
		if !asks_for_thai(query.text) {
			continue
		}
		// Every Postgres has the rules of Thai, under a name that no other database knows.
		if _, err = sql(db, fmt.aprintf(`create collation if not exists "%s".th (provider = icu, locale = 'th')`, store.schema)); err.message != "" {
			return fmt.aprintf("%s: collate th: %s", name_of(query), err.message)
		}
		break
	}
	for query in queries_of(store.app) {
		if query.wrong == 0 {
			about, lost := read_query(db, store.me, "", name_of(query), query.text, nil)
			if lost != "" {
				return lost
			}
			if about.refused != "" {
				return about.refused
			}
		}
	}
	return ""
}

// asks_for_thai says whether a query puts names in the order of Thai: `order by name collate th`.
@(private = "file")
asks_for_thai :: proc(text: string) -> bool {
	words := strings.fields(strings.to_lower(text, context.temp_allocator), context.temp_allocator)
	for word, i in words {
		if word == "collate" && i + 1 < len(words) && strings.trim_right(words[i + 1], ",);") == "th" {
			return true
		}
	}
	return false
}

// queries_of gives the queries of an app in the order of their names, the right ones first, so that a wrong
// one finds the right one before it. Then the app always says the same about them.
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

// may_ask says why an operation may not ask a query, or nothing. A live app has read every pair when it opened.
// Where queries come later, the owner is asked the first time, and when that connection is gone, `lost` says
// why: that is nobody's fault, and nothing is remembered.
@(private = "file")
may_ask :: proc(store: ^Store, route: ^runik.Route, query: ^runik.Query) -> (said: string, lost: bool) {
	role := store.roles[route.number].name
	key := [2]u64{role_key(role), query.key}
	if !store.learns {
		// What a live app read when it opened does not change any more, so nobody waits for anybody here.
		known: bool
		if said, known = store.read[key]; !known {
			return "it was not read when the app opened", false
		}
	} else {
		sync.guard(&store.reading)
		known: bool
		if said, known = store.read[key]; !known {
			about, problem := read_query(&store.owner, role, OPERATION, name_of(query), query.text, types_of(store, query))
			if problem != "" {
				return problem, true
			}
			said = strings.clone(about.refused, store.app.memory)
			store.read[key] = said
		}
	}
	replaced, _ := strings.replace_all(said, OPERATION, route.pattern)
	return replaced, false
}

// types_of gives the types of the parameters of a query as every connection prepares it. A text that was made
// wrong on purpose has those of the right one, and may leave one of them out.
types_of :: proc(store: ^Store, query: ^runik.Query) -> []u32 {
	if shape, known := store.shapes[query.key]; known {
		return shape.params
	}
	sync.guard(&store.lock)
	if shape, known := store.late[query.key]; known {
		return shape.params
	}
	return nil
}

// learn_shapes reads every statement that a connection may run once, before the first request: what goes in
// and what comes out. So an app with a query that does not fit its tables does not open, and a connection
// prepares them all before it is handed to the event loop, with the types learned here.
@(private = "file")
learn_shapes :: proc(store: ^Store) -> (problem: string) {
	db := &store.owner
	learn :: proc(store: ^Store, statement: Statement) -> (problem: string) {
		if statement.key in store.shapes {
			return ""
		}
		shape: ^Shape
		if shape, problem, _ = shape_of(store, statement, nil); problem != "" {
			return
		}
		store.shapes[statement.key] = shape
		append(&store.shape_list, shape)
		return ""
	}
	for query in queries_of(store.app) {
		if query.wrong == 0 {
			if problem = learn(store, {query.key, query.text}); problem != "" {
				return fmt.aprintf("%s: %s", name_of(query), problem)
			}
			continue
		}
		// A query that is wrong on purpose has the parameters of the right one, and the database may refuse it.
		shape, refused, lost := shape_of(store, {query.key, query.text}, right_one(store, query))
		switch {
		case lost:
			return fmt.aprintf("%s: %s", name_of(query), refused)
		case refused == "":
			store.shapes[query.key] = shape
			append(&store.shape_list, shape)
		case:
			query.refused = strings.clone(refused, store.app.memory)
		}
	}
	for text in ([]string{WRITES, READS, TAKE_PART, TAKE_ALL, "commit", "rollback", "reset role", GONE}) {
		if text == GONE && !store.tries {
			continue // only a store to try things in notes what changed
		}
		if (text == TAKE_PART || text == TAKE_ALL) && !writes_any(store.app) {
			continue // there is no runik_turns, see give_rights
		}
		if problem = learn(store, statement_of(text)); problem != "" {
			return
		}
	}
	for role in store.roles {
		if role.name != "" {
			if problem = learn(store, role.order); problem != "" {
				return
			}
		}
	}
	if has_live_routes(store.app) {
		store.live_channel = live_channel_of(store.schema)
		statement := statement_of("select pg_notify($1, $2)")
		if problem = learn(store, statement); problem != "" {
			return
		}
		store.live_shape = store.shapes[statement.key]
	}
	for w in store.words {
		for statement in ([]Statement{w.read, w.create, w.create_many, w.update, w.drop}) {
			if problem = learn(store, statement); problem != "" {
				return
			}
		}
		for list in ([][]Statement{w.find, w.find_empty}) {
			for statement in list {
				if statement.text == "" {
					continue // nobody looks by this field, or it cannot be empty
				}
				if problem = learn(store, statement); problem != "" {
					return
				}
			}
		}
	}
	// The owner only needed them to learn their shapes.
	sql(db, "deallocate all")
	return ""
}

// shape_of prepares a statement on the owner and asks what goes in and what comes out. With a shape to follow,
// its parameters have the types of that one.
shape_of :: proc(store: ^Store, statement: Statement, follow: ^Shape) -> (shape: ^Shape, problem: string, lost: bool) {
	db := &store.owner
	context.allocator = store.app.memory
	name := fmt.caprintf("s%x", statement.key)
	types := follow.params if follow != nil else nil
	result := pq.prepare(db.conn, name, strings.clone_to_cstring(statement.text, context.temp_allocator), c.int(len(types)), raw_data(types))
	defer pq.clear(result)
	if pq.resultStatus(result) != COMMAND_OK {
		fault := result_fault(db.conn, result)
		// Postgres that could not answer said nothing about the statement.
		return nil, fault.message, broken(db) != "" || not_asked(fault.state)
	}
	about := pq.describePrepared(db.conn, name)
	defer pq.clear(about)
	if pq.nparams(about) > MOST_VALUES {
		return nil, fmt.aprintf("it has more than %d parameters", MOST_VALUES), false
	}
	shape = new(Shape)
	shape^ = {
		name   = name,
		text   = statement.text,
		chunk  = CHUNK,
		params = make([]u32, pq.nparams(about)),
		types  = make([]u32, pq.nfields(about)),
		names  = make([]string, pq.nfields(about)),
	}
	for &p, i in shape.params {
		p = pq.paramtype(about, c.int(i))
	}
	for &t, i in shape.types {
		t = pq.ftype(about, c.int(i))
		shape.names[i] = strings.clone_from_cstring(pq.fname(about, c.int(i)))
		if t == BYTEA {
			shape.chunk = 1 // such a row may have 10 MB, and what a turn may read is counted when a piece is there
		}
	}
	return
}

// right_one is the shape of the query that a wrong one was made from.
@(private = "file")
right_one :: proc(store: ^Store, wrong: ^runik.Query) -> ^Shape {
	for _, query in store.app.queries {
		if query.wrong == 0 && query.name == wrong.name {
			return store.shapes[query.key]
		}
	}
	return nil
}

// learn_late learns a query that was not there when the app opened: a wrong one that caught.odin adds while it
// tries the stories, or one that ./dev takes over. A connection prepares it when it needs it first.
@(private = "file")
learn_late :: proc(store: ^Store, query: ^runik.Query) -> (problem: string, lost: bool) {
	sync.guard(&store.reading)
	sync.guard(&store.lock)
	if query.key in store.late {
		return "", false
	}
	follow: ^Shape
	for _, other in store.app.queries {
		if other.wrong == 0 && other.name == query.name {
			follow = store.shapes[other.key]
		}
	}
	shape: ^Shape
	if shape, problem, lost = shape_of(store, {query.key, query.text}, follow); problem != "" {
		return
	}
	sql(&store.owner, fmt.tprintf("deallocate %s", shape.name))
	store.late[query.key] = shape
	return "", false
}

close :: proc(app: ^runik.App) {
	store := (^Store)(app.held)
	if store == nil {
		return
	}
	stop_live(store)
	if my.store == store && nbio.backend() != .None {
		leave(app) // the loop of this thread may end after this
		// What still waits on the event loop of this thread is too late from now on. The loops of other
		// threads, and this one when the server has stopped, are gone already.
		nbio.remove(my.expiry)
		nbio.remove(my.silence)
		my.expiry, my.silence = nil, nil
		for line in my.lines {
			if line.reader != nil {
				nbio.remove(line.reader)
			}
			if line.writer != nil {
				nbio.remove(line.writer)
			}
			line.reader, line.writer = nil, nil
			if line.conn != nil {
				nbio.disassociate_socket(line.socket)
			}
		}
	}
	for line in store.lines {
		line.connection += 1
		line.state = .Down
		if line.conn != nil {
			pq.finish(line.conn)
			line.conn = nil
		}
	}
	if store.owner.conn != nil {
		if store.tries {
			sql(&store.owner, fmt.tprintf(`drop schema if exists "%s" cascade`, store.schema))
		}
		pq.finish(store.owner.conn)
	}
	if my.store == store {
		my.store = nil
	}
	delete(store.lines)
	delete(store.taken)
	app.held = nil
}

// fit_table creates a table, or adds the columns that new fields of its row type need. A table can be there
// before the app, and have columns that the contract does not name: those are left alone. A column fits when
// data can go the way the contract lets it go: into the field when the table is read, and into the column as
// well when an operation writes the table. Nothing is changed in a column that is there, and every column that
// does not fit is named, one line for each.
@(private = "file")
fit_table :: proc(store: ^Store, table: ^runik.Table) -> (problem: string) {
	db := &store.owner
	fields := runik.fields_of(table)
	name := fmt.aprintf(`"%s"`, table.name)
	existing, err := sql(db, fmt.aprintf(`select column_name, data_type, is_nullable,
		(column_default is not null or is_identity = 'YES' or is_generated = 'ALWAYS')::text, coalesce(character_maximum_length, 0)::text
		from information_schema.columns where table_schema = current_schema() and table_name = %s order by ordinal_position`, literal(db, table.name)))
	if err.message != "" {
		return err.message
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
	b := strings.builder_make()
	problems := strings.builder_make()
	wrong :: proc(problems: ^strings.Builder, format: string, args: ..any) {
		if len(problems.buf) > 0 {
			strings.write_byte(problems, '\n')
		}
		fmt.sbprintf(problems, format, ..args)
	}

	present := make([]bool, fields.field_count)
	counts_ids := false
	for column in existing {
		at := -1
		for i in 0 ..< int(fields.field_count) {
			if runik.json_name(fields, i) == column[0] {
				at = i
			}
		}
		may_be_null, has_default, length := column[2] == "YES", column[3] == "true", strconv.parse_int(column[4]) or_else 0
		if at < 0 {
			if written && !may_be_null && !has_default {
				wrong(&problems, "table %s, column %s: the contract does not name it, it may not be null and has no default, and operations write this table", table.name, column[0])
			}
			continue
		}
		present[at] = true
		type := fields.types[at]
		field := fmt.aprintf("%v.%s", table.type, fields.names[at])
		kind := fmt.aprintf("%s(%d)", column[1], length) if length > 0 else column[1]
		is_id := fields.names[at] == "id"
		reads, writes := fits(type, column[1], length)
		switch {
		case !reads:
			wrong(&problems, "table %s, column %s: it is %s, and %s is a %s, which cannot hold every value of it", table.name, column[0], kind, field, runik.type_text(type))
		case written && !writes && !is_id:
			wrong(&problems, "table %s, column %s: it is %s, and cannot hold every value of %s, a %s, which operations write", table.name, column[0], kind, field, runik.type_text(type))
		}
		switch {
		case may_be_null && !runik.is_maybe(type):
			wrong(&problems, "table %s, column %s: it may be null, and %s is a %s: make the field optional", table.name, column[0], field, runik.type_text(type))
		case written && !may_be_null && runik.is_maybe(type):
			wrong(&problems, "table %s, column %s: it may not be null, and operations write %s, which may be empty", table.name, column[0], field)
		case is_id && !has_default:
			// A table that an earlier version of the framework made counted its ids itself. An app that only
			// reads it, or that is not the one that made it, leaves it as it is.
			counts_ids = .Create in rights
		}
	}
	// A table that no operation writes is somebody else's, and the app does not change it.
	changes := written || len(existing) == 0
	for i in 0 ..< int(fields.field_count) {
		if !present[i] && !changes {
			wrong(&problems, "table %s has no column %s for %v.%s, and no operation writes the table, so the app does not add it: add the column, or take the field out", table.name, runik.json_name(fields, i), table.type, fields.names[i])
		}
	}
	if len(problems.buf) > 0 {
		return strings.to_string(problems)
	}
	if counts_ids {
		if problem = count_ids(store, table); problem != "" {
			return
		}
	}

	if len(existing) == 0 {
		fmt.sbprintf(&b, "create table %s (", name)
	}
	for i in 0 ..< fields.field_count {
		if present[i] {
			continue
		}
		if len(existing) > 0 {
			fmt.sbprintf(&b, "alter table %s add column ", name)
		} else if i > 0 {
			strings.write_string(&b, ", ")
		}
		type := column_type(fields.types[i])
		// How a database puts text in order was settled when somebody made it. This way it is the same in all of
		// them, and a story says what happens everywhere. A query can name a language.
		fmt.sbprintf(&b, `"%s" %s%s`, runik.json_name(fields, i), type, ` collate "C"` if type == "text" else "")
		if fields.names[i] == "id" {
			// In a store to try things in the ids of each table are apart: 1, 1001, 2001. So a story fails when a
			// handler or a query takes the id of one table for the id of another. `restart identity` goes back there.
			fmt.sbprintf(&b, " generated by default as identity (start with %d) primary key", 1000 * table.number + 1 if store.tries else 1)
		} else if !runik.is_maybe(fields.types[i]) {
			strings.write_string(&b, " not null")
		}
		if len(existing) > 0 {
			strings.write_byte(&b, ';')
		}
	}
	if len(existing) == 0 {
		strings.write_string(&b, ");")
	}
	if _, err = sql(db, strings.to_string(b)); err.state == NOT_NULL_VIOLATION {
		return fmt.aprintf("%s. Make the new field optional, or give the rows a value first", err.message)
	} else if err.message != "" {
		return err.message
	}

	// One that holds all columns of a @unique means the same: a value that it refuses gives the failure of the
	// contract. When it is exactly that, the app makes no second one.
	relation := literal(db, fmt.aprintf(`"%s".%s`, store.schema, name))
	there, there_err := indexes_of(db, relation)
	if there_err != "" {
		return there_err
	}
	made := make([]bool, len(table.indexes))
	for row in there {
		if row.unique && row.valid {
			explained := false
			for &index, n in table.indexes {
				wanted := contract_columns(fields, &index)
				if index.unique && all_in(wanted, row.columns) {
					explained = true
					made[n] ||= holds(row, wanted)
				}
			}
			if explained || rights & {.Create, .Update} == {} {
				continue
			}
			if row.name == own_index(table.name, row.columns, true) {
				// The framework made it for a @unique that is gone. It refuses what the contract now allows.
				return fmt.aprintf(`table %s has the unique index "%s" on %s, and the contract has no @unique for it any more: put @unique back, or drop the index with: drop index "%s"."%s"`, table.name, row.name, strings.join(row.columns, ", "), store.schema, row.name)
			}
			// Somebody else made it, maybe for a reason that a contract cannot say, such as lower(email).
			fmt.eprintfln(`runik: table %s has the unique index "%s", which the contract does not name: a value that it refuses gives a 500`, table.name, row.name)
		}
	}

	// What the contract says about the fields: rows are found by them, or their value is in one row only. For
	// finding them any index on exactly these columns in this order does, whatever its name.
	for &index, n in table.indexes {
		wanted := contract_columns(fields, &index)
		for row in there {
			made[n] ||= !index.unique && row.valid && row.whole && slice.equal(row.columns, wanted)
		}
		if made[n] {
			continue
		}
		if !changes {
			fmt.eprintfln("runik: table %s has no %sindex on %s, and no operation writes the table, so the app does not make one", table.name, "unique " if index.unique else "", strings.join(wanted, ", "))
			continue
		}
		columns := strings.builder_make()
		for column, i in wanted {
			fmt.sbprintf(&columns, `%s"%s"`, ", " if i > 0 else "", column)
		}
		label := own_index(table.name, wanted, index.unique)
		_, err = sql(db, fmt.aprintf(`create %sindex if not exists "%s" on %s (%s)`, "unique " if index.unique else "", label, name, strings.to_string(columns)))
		switch {
		case err.state == UNIQUE_VIOLATION:
			_, _, which := strings.partition(err.message, "DETAIL:")
			return fmt.aprintf("two rows of table %s have the same %s, and the contract says that it is unique. Change one of them first: %s", table.name, strings.to_string(columns), strings.trim_space(which))
		case err.message != "":
			return err.message
		}
	}

	// `if not exists` does nothing when something of that name is there, whatever it is. So the catalog says
	// whether each @unique holds now. Its names are the ones that a refused value brings: Postgres cuts a name
	// at 63 bytes.
	there, there_err = indexes_of(db, relation)
	if there_err != "" {
		return there_err
	}
	for &index in table.indexes {
		if !index.unique {
			continue
		}
		wanted := contract_columns(fields, &index)
		found := false
		for row in there {
			found ||= holds(row, wanted)
			if row.unique && row.valid && all_in(wanted, row.columns) {
				store.taken[strings.clone(row.name, store.app.memory)] = &index
			}
		}
		if found || !changes {
			continue
		}
		ours := own_index(table.name, wanted, true)
		for row in there {
			if row.name != ours {
				continue
			}
			why := make([dynamic]string)
			if !row.unique {append(&why, "it is not unique")}
			if !row.valid {append(&why, "it is not valid, as a failed create index concurrently leaves it")}
			if !row.immediate {append(&why, "Postgres checks it only at commit")}
			if !row.whole {append(&why, "it holds for some rows only, or for an expression")}
			if len(row.columns) != len(wanted) || !all_in(wanted, row.columns) {append(&why, fmt.tprintf("it is on %s", strings.join(row.columns, ", ")))}
			return fmt.aprintf(`table %s needs a unique index on %s, and "%s" is in the way: %s. Drop it: drop index "%s"."%s"`, table.name, strings.join(wanted, ", "), ours, strings.join(why[:], ", "), store.schema, ours)
		}
		return fmt.aprintf("table %s has no unique index on %s that Postgres checks at once", table.name, strings.join(wanted, ", "))
	}
	return ""
}

// An index of a table, as the catalog has it.
@(private = "file")
Index_Row :: struct {
	name:      string,
	columns:   []string, // the plain columns of its key, in order
	unique:    bool,
	valid:     bool,
	immediate: bool, // Postgres checks it at each statement, not at commit
	whole:     bool, // no where, and no expression
}

// indexes_of reads the indexes of a table, besides its primary key.
@(private = "file")
indexes_of :: proc(db: ^Database, relation: string) -> (indexes: []Index_Row, problem: string) {
	rows, err := sql(db, fmt.aprintf(`select i.relname,
			coalesce(string_agg(a.attname, ',' order by k.n) filter (where k.attnum > 0 and k.n <= x.indnkeyatts), ''),
			x.indisunique::text, x.indisvalid::text, x.indimmediate::text, (x.indpred is null and 0 <> all(x.indkey::int2[]))::text
		from pg_index x join pg_class i on i.oid = x.indexrelid cross join lateral unnest(x.indkey::int2[]) with ordinality k(attnum, n)
			left join pg_attribute a on a.attrelid = x.indrelid and a.attnum = k.attnum
		where x.indrelid = %s::regclass and not x.indisprimary
		group by i.relname, x.indisunique, x.indisvalid, x.indimmediate, x.indpred, x.indkey, x.indnkeyatts order by i.relname`, relation))
	if err.message != "" {
		return nil, err.message
	}
	indexes = make([]Index_Row, len(rows))
	for row, i in rows {
		indexes[i] = {row[0], strings.split(row[1], ",") if row[1] != "" else nil, row[2] == "true", row[3] == "true", row[4] == "true", row[5] == "true"}
	}
	return
}

// holds says whether an index keeps a value of these columns in one row only, at once and for every row.
@(private = "file")
holds :: proc(row: Index_Row, columns: []string) -> bool {
	return row.unique && row.valid && row.immediate && row.whole && len(row.columns) == len(columns) && all_in(columns, row.columns)
}

// Postgres keeps at most so many bytes of a name.
MOST_NAME :: 63

// own_index is the name of the index that the framework makes for these columns, as Postgres keeps it. A dot is
// in no name of a table or a field, so no two tables get the same, and nobody else names an index so: one with
// that name and no @unique is one that the framework left.
@(private = "file")
own_index :: proc(table: string, columns: []string, unique: bool) -> string {
	name := fmt.aprintf("runik_%s.%s_%s", table, strings.join(columns, ","), "key" if unique else "idx")
	cut := min(len(name), MOST_NAME)
	for cut < len(name) && !utf8.rune_start(name[cut]) {
		cut -= 1
	}
	return name[:cut]
}

@(private = "file")
contract_columns :: proc(fields: ^runtime.Type_Info_Struct, index: ^runik.Index) -> []string {
	columns := make([]string, len(index.fields))
	for field, i in index.fields {
		columns[i] = runik.json_name(fields, field)
	}
	return columns
}

@(private = "file")
all_in :: proc(some, all: []string) -> bool {
	for one in some {
		if !slice.contains(all, one) {
			return false
		}
	}
	return true
}

// count_ids lets Postgres hand out the ids of a table that has none of its own. The next id is past every
// one that was used: past the rows that are there, and past what an earlier version of the framework noted
// in hetianxia_ids, which also counted rows that are gone. That table stays as it is.
@(private = "file")
count_ids :: proc(store: ^Store, table: ^runik.Table) -> (problem: string) {
	db := &store.owner
	noted := "1"
	rows, err := sql(db, "select to_regclass('hetianxia_ids') is not null")
	if err.message == "" && rows[0][0] == "t" {
		rows, err = sql(db, fmt.aprintf("select coalesce((select next from hetianxia_ids where name = %s), 1)", literal(db, table.name)))
		if err.message == "" {
			noted = rows[0][0]
		}
	}
	if err.message == "" {
		rows, err = sql(db, fmt.aprintf(`select greatest(coalesce(max("id"), 0) + 1, %s) from "%s"`, noted, table.name))
	}
	if err.message == "" {
		_, err = sql(db, fmt.aprintf(`alter table "%s" alter column "id" add generated by default as identity (start with %s)`, table.name, rows[0][0]))
	}
	return err.message
}

// fits says whether a field can hold every value of a column, which a read needs, and whether the column can
// hold every value of the field, which a write needs. Whether a value may be null is checked apart.
@(private = "file")
fits :: proc(field: ^runtime.Type_Info, column: string, length: int) -> (reads, writes: bool) {
	type := runik.plain_type(field)
	if type.id == runik.Time || type.id == runik.Bytes {
		ok := column == column_type(type)
		return ok, ok
	}
	if column_type(type) == "jsonb" {
		// Postgres cannot say which JSON a column holds. A value that does not fit is a fault of the turn that reads it.
		ok := column == "jsonb" || column == "json"
		return ok, ok
	}
	#partial switch t in runtime.type_info_base(type).variant {
	case ^runtime.Type_Info_Integer:
		bits := 16 if column == "smallint" else 32 if column == "integer" else 64 if column == "bigint" else 0
		if bits == 0 {
			return
		}
		size := 8 * type.size
		// The column that the app makes itself always does: a value that does not fit is refused when it is read.
		return (t.signed && size >= bits) || column == column_type(type), bits >= size + (0 if t.signed else 1)
	case ^runtime.Type_Info_Float:
		switch column {
		case "double precision":
			return type.size == 8, type.size <= 8
		case "real":
			return true, type.size == 4
		}
	case ^runtime.Type_Info_Boolean:
		ok := column == "boolean"
		return ok, ok
	case ^runtime.Type_Info_String:
		if column == "text" || column == "character varying" {
			return true, length == 0
		}
	case ^runtime.Type_Info_Enum:
		// As with JSON, a text that is none of its names is a fault of the turn that reads it.
		if column == "text" || column == "character varying" {
			longest := 0
			for name in t.names {
				longest = max(longest, strings.rune_count(name))
			}
			return true, length == 0 || longest <= length
		}
	}
	return
}

// write_words writes the SQL of the five words once, for each table.
@(private = "file")
write_words :: proc(store: ^Store) {
	context.allocator = store.app.memory
	app := store.app
	store.words = make([]Words, len(app.tables))
	sequences := strings.builder_make()
	for table, n in app.tables {
		fields := runik.fields_of(table)
		columns, others, places, lists, sets := strings.builder_make(), strings.builder_make(), strings.builder_make(), strings.builder_make(), strings.builder_make()
		count := 0
		for i in 0 ..< fields.field_count {
			name := runik.json_name(fields, i)
			fmt.sbprintf(&columns, `%s"%s"`, "," if i > 0 else "", name)
			if fields.names[i] == "id" {
				continue
			}
			count += 1
			fmt.sbprintf(&others, `%s"%s"`, "," if count > 1 else "", name)
			fmt.sbprintf(&places, "%s$%d", ", " if count > 1 else "", count)
			fmt.sbprintf(&lists, "%s$%d::%s[]", ", " if count > 1 else "", count, column_type(fields.types[i]))
			fmt.sbprintf(&sets, `%s"%s" = $%d`, ", " if count > 1 else "", name, count + 1)
		}
		all := strings.to_string(columns)
		w := &store.words[n]
		w.read = statement_of(fmt.aprintf(`select %s from "%s" where "id" = $1`, all, table.name))
		w.drop = statement_of(fmt.aprintf(`delete from "%s" where "id" = $1`, table.name))
		if count > 0 {
			w.create = statement_of(fmt.aprintf(`insert into "%s" (%s) values (%s) returning "id"`, table.name, strings.to_string(others), strings.to_string(places)))
			// A list for each column. The rows are made, and get their ids, in the order in which they stand in them. A dot is in no
			// name of a field.
			w.create_many = statement_of(fmt.aprintf(`insert into "%s" (%s) select %s from unnest(%s) with ordinality w(%s,".place") order by ".place" returning "id"`,
				table.name, strings.to_string(others), strings.to_string(others), strings.to_string(lists), strings.to_string(others)))
			w.update = statement_of(fmt.aprintf(`update "%s" set %s where "id" = $1`, table.name, strings.to_string(sets)))
		} else {
			w.create = statement_of(fmt.aprintf(`insert into "%s" default values returning "id"`, table.name))
			w.create_many = statement_of(fmt.aprintf(`insert into "%s" select from generate_series(1, $1::bigint) returning "id"`, table.name))
			w.update = statement_of(fmt.aprintf(`update "%s" set "id" = "id" where "id" = $1`, table.name))
		}
		w.find = make([]Statement, 3 * (int(fields.field_count) + 1))
		w.find_empty = make([]Statement, len(w.find))
		for field in -1 ..< int(fields.field_count) {
			for kind in 0 ..< 3 {
				page :: proc(all, table: string, kind: int, that: string) -> Statement {
					return statement_of(fmt.aprintf(`select %s from "%s" where "id" %s $2%s order by "id"%s limit $1`, all, table, "<" if kind == 2 else ">", that, " desc" if kind > 0 else ""))
				}
				at := (field + 1) * 3 + kind
				if field < 0 {
					w.find[at] = page(all, table.name, kind, "")
					continue
				}
				if runik.plain_type(fields.types[field]).id == runik.Bytes {
					continue // nobody looks for a row by those
				}
				name := runik.json_name(fields, field)
				// Postgres compares two jsonb and no two json, which a column of somebody else can be.
				as := "::jsonb" if column_type(fields.types[field]) == "jsonb" else ""
				w.find[at] = page(all, table.name, kind, fmt.aprintf(` and "%s"%s = $3`, name, as))
				if runik.is_maybe(fields.types[field]) {
					w.find_empty[at] = page(all, table.name, kind, fmt.aprintf(` and "%s" is null`, name))
				}
			}
		}
		fmt.sbprintf(&sequences, `%sselect last_value, is_called from "%s"."%s_id_seq"`, " union all " if n > 0 else "", store.schema, table.name)
	}
	store.sequences = strings.to_string(sequences)
}

@(private = "file")
writes_any :: proc(app: ^runik.App) -> bool {
	for r in app.routes {
		if r.writes {
			return true
		}
	}
	return false
}

@(private = "file")
hold_opening :: proc(db: ^Database) -> (problem: string) {
	_, err := sql(db, fmt.tprintf("select pg_advisory_lock(%d)", OPENING))
	return err.message
}

// give_rights makes a role for every set of rights in the contract. Postgres refuses everything else. All
// databases of a server share their roles, and only who made one may give it to somebody. So the name of a
// role is of the database and the user as well.
@(private = "file")
give_rights :: proc(store: ^Store) -> (problem: string) {
	app := store.app
	if store.tries {
		// Several stores to try things in open at the same moment, and make the same roles.
		if problem = hold_opening(&store.owner); problem != "" {
			return
		}
	}
	defer if store.tries {
		sql(&store.owner, fmt.tprintf("select pg_advisory_unlock(%d)", OPENING))
	}
	store.roles = make([]Role, len(app.routes), app.memory)
	here, here_err := sql(&store.owner, "select current_database(), current_user")
	if here_err.message != "" {
		return here_err.message
	}
	// Turns that write take part in runik_turns. An app that only reads needs none, and makes nothing.
	writes := writes_any(app)
	b := strings.builder_make()
	if writes {
		fmt.sbprintf(&b, "create table if not exists runik_turns ();")
	}
	for &r, n in app.routes {
		if !r.stores {
			continue
		}
		about := strings.builder_make()
		fmt.sbprintf(&about, "%s %s;", here[0][0], here[0][1])
		for grant in r.grants {
			if grant.table != nil {
				fmt.sbprintf(&about, "%s %v;", grant.table.name, transmute(u8)grant.rights)
			}
		}
		role := &store.roles[n]
		role.name = fmt.aprintf("runik_%x", hash.fnv64a(about.buf[:]), allocator = app.memory)
		role.order = statement_of(fmt.aprintf(`set role "%s"`, role.name, allocator = app.memory))
		fmt.sbprintf(&b, `do $$ begin if not exists (select from pg_roles where rolname = '%s') then create role "%s" nologin; end if; end $$; grant usage on schema "%s" to "%s"; grant "%s" to current_user;`, role.name, role.name, store.schema, role.name, role.name)
		if writes {
			fmt.sbprintf(&b, `grant update on runik_turns to "%s";`, role.name)
		}
		for grant in r.grants {
			if grant.table == nil {
				continue
			}
			WORDS := [runik.Right]string {
				.Read   = "select",
				.Create = "insert",
				.Update = "update",
				.Delete = "delete",
			}
			for right in grant.rights {
				fmt.sbprintf(&b, `grant %s on "%s" to "%s";`, WORDS[right], grant.table.name, role.name)
			}
			if .Read not_in grant.rights {
				fmt.sbprintf(&b, `grant select ("id") on "%s" to "%s";`, grant.table.name, role.name)
			}
		}
	}
	if _, err := sql(&store.owner, strings.to_string(b)); err.state == INSUFFICIENT_PRIVILEGE {
		return fmt.aprintf("%s\nEvery operation gets a role that has only its rights. So the user of DATABASE_URL has to own the tables, and to be allowed to make roles: alter role %s createrole", err.message, here[0][1])
	} else if err.message != "" {
		return err.message
	}
	return ""
}

begin :: proc(t: ^runik.Turn) -> runik.Step {
	store := (^Store)(t.app.held)
	h := (^Held)(t.held)
	if h == nil {
		h = new(Held, runik.memory_of(t))
		h.turn, h.store = t, store
		h.results.allocator = runik.memory_of(t)
		t.held = h
	}
	role := &store.roles[t.route.number]
	// A handler in the program cannot start again, so it cannot find out on the way that it needs a snapshot. And when a
	// login is looked up first, that is one question more: true for this turn, and not for its operation.
	h.mode = .Write if t.route.writes else .Snapshot if t.native || t.is_old || sync.atomic_load(&role.asks_more) else .Alone
	h.asked, h.ending, h.again, h.fault, h.role = 0, .No, false, {}, ""
	if store.tries && t.route.writes {
		lost: string
		if h.before, lost = ids_now(store); lost != "" {
			runik.say_lost(lost)
			return .Lost
		}
	}
	return .Done
}

ask :: proc(t: ^runik.Turn, q: ^runik.Ask) -> runik.Step {
	h := (^Held)(t.held)
	if q.verb == .Query {
		store := h.store
		_, known := store.shapes[q.query.key]
		switch {
		case q.query.refused != "":
			q.problem = q.query.refused
			return .Refused
		case !known && !store.learns:
			q.problem = "it was not read when the app opened"
			return .Refused
		case !known:
			if problem, lost := learn_late(store, q.query); lost {
				q.problem = problem
				return .Lost
			} else if problem != "" {
				q.query.refused = strings.clone(problem, store.app.memory)
				q.problem = q.query.refused
				return .Refused
			}
		}
		lost: bool
		if q.problem, lost = may_ask(store, runik.runs_now(t), q.query); lost {
			return .Lost
		} else if q.problem != "" {
			return .Refused
		}
		return ask_line(h, q, {q.query.key, q.query.text}, q.values)
	}
	w := &h.store.words[q.table.number]
	fields := runik.fields_of(q.table)
	statement: Statement
	values: []any
	#partial switch q.verb {
	case .Read, .Drop:
		statement = w.read if q.verb == .Read else w.drop
		values = make([]any, 1)
		values[0] = any{&q.id, typeid_of(runik.Id)} // the question lives as long as the turn, and it may have to wait for a line
	case .Find:
		kind := 0 if !q.newest else 1 if q.id == 0 else 2
		statement = w.find[(q.field + 1) * 3 + kind]
		limit := new(i64)
		limit^ = i64(clamp(q.limit, 0, 1 << 40)) // a page of fewer than no rows has none
		values = make([]any, 2 if q.field == runik.EVERY_ROW else 3)
		values[0], values[1] = any{limit, typeid_of(i64)}, any{&q.id, typeid_of(runik.Id)}
		if q.field != runik.EVERY_ROW {
			value := any{q.value, fields.types[q.field].id}
			if runik.is_maybe(fields.types[q.field]) && reflect.is_nil(value) {
				statement, values = w.find_empty[(q.field + 1) * 3 + kind], values[:2]
			} else {
				values[2] = value
			}
		}
	case .Create:
		many := q.limit > 1
		statement = w.create_many if many else w.create
		list := make([dynamic]any, 0, fields.field_count)
		if many && fields.field_count == 1 {
			append(&list, any{&q.limit, typeid_of(int)}) // nothing but the id
		}
		for i in 0 ..< fields.field_count {
			switch {
			case fields.names[i] == "id":
			case many:
				append(&list, any{new_clone(Column{fields.types[i], rawptr(uintptr(q.value) + fields.offsets[i]), type_info_of(q.table.type).size, q.limit}), typeid_of(Column)})
			case:
				append(&list, any{rawptr(uintptr(q.value) + fields.offsets[i]), fields.types[i].id})
			}
		}
		values = list[:]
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
	return ask_line(h, q, statement, values)
}

finish :: proc(t: ^runik.Turn, keep: bool) -> runik.Step {
	h := (^Held)(t.held)
	if h.line != nil && h.line.connection != h.connection {
		// The connection of its transaction broke, and the transaction with it.
		h.line = nil
		forget(h)
		leave_lane(h)
		return runik.not_saved(t) if keep else .Done
	}
	if keep && h.line != nil && t.told > 0 {
		publish_live_transaction(t, h)
	}
	if h.line == nil {
		// It asked nothing, or one question that needed no transaction.
		forget(h)
		leave_lane(h)
		return .Done
	}
	h.ending = .Commit if keep else .Rollback
	order_on(h.line, h, COMMIT if keep else ROLLBACK)
	send_off(h.line, h)
	return .Waits
}

// run runs SQL as the owner of the tables, outside of any turn. It is for tests.
run :: proc(app: ^runik.App, text: string) -> (problem: string) {
	db: Database
	if problem = as_owner(app, &db); problem != "" {
		return
	}
	defer pq.finish(db.conn)
	_, err := sql(&db, text)
	return err.message
}

// as_owner connects as the owner, for a test of an app that has ended the connection of its owner.
@(private = "file")
as_owner :: proc(app: ^runik.App, db: ^Database) -> (problem: string) {
	store := (^Store)(app.held)
	db.url = store.url
	if problem = dial(db, "runik test"); problem != "" {
		return
	}
	_, err := sql(db, store.session)
	return err.message
}

// cut_off ends every connection of the app that answers requests, as a server does when it goes away, and
// waits until the server has done it. It is for tests.
cut_off :: proc(app: ^runik.App) -> (problem: string) {
	store := (^Store)(app.held)
	pids := strings.builder_make(context.temp_allocator)
	strings.write_string(&pids, "0")
	{
		sync.guard(&store.lock)
		for line in store.lines {
			if line.conn != nil {
				fmt.sbprintf(&pids, ",%d", pq.backendPID(line.conn))
			}
		}
	}
	OURS := fmt.tprintf("from pg_stat_activity where pid in (%s)", strings.to_string(pids))
	db: Database
	if problem = as_owner(app, &db); problem != "" {
		return
	}
	defer pq.finish(db.conn)
	if _, err := sql(&db, fmt.tprintf("select pg_terminate_backend(pid) %s", OURS)); err.message != "" {
		return err.message
	}
	for _ in 0 ..< 200 {
		rows, err := sql(&db, fmt.tprintf("select count(*) %s", OURS))
		if err.message != "" {
			return err.message
		}
		if rows[0][0] == "0" {
			return ""
		}
		time.sleep(10 * time.Millisecond)
	}
	return "the server did not end the connections within 2 seconds"
}

// ---- a store to try things in

// What a turn changed is noted by triggers, which only a store to try things in has. They write a row as JSON, where bytes are
// base64.
GONE :: "with gone as (delete from runik_written returning n, what) select what from gone order by n"

@(private = "file")
watch_writes :: proc(store: ^Store) -> (problem: string) {
	b := strings.builder_make()
	strings.write_string(&b, `
		create table runik_written (n bigint generated always as identity, what text not null);
`)
	for table, n in store.app.tables {
		row := strings.builder_make()
		fields := runik.fields_of(table)
		for i in 0 ..< fields.field_count {
			name := runik.json_name(fields, i)
			if runik.plain_type(fields.types[i]).id == runik.Bytes {
				// Postgres breaks base64 into lines.
				fmt.sbprintf(&row, `%stranslate(encode("%s", 'base64'), chr(10), '') as "%s"`, ", " if i > 0 else "", name, name)
			} else {
				fmt.sbprintf(&row, `%s"%s"`, ", " if i > 0 else "", name)
			}
		}
		fmt.sbprintf(&b, `
		create function runik_note_%d() returns trigger language plpgsql security definer set search_path = "%s" as $$
		begin
			if tg_op = 'DELETE' then insert into runik_written (what) select json_build_array('drop', tg_table_name, id) from old_rows order by id;
			else insert into runik_written (what) select json_build_array('put', tg_table_name, json_strip_nulls(to_json(n))) from (select %s from new_rows) n order by id; end if;
			return null;
		end $$;`, n, store.schema, strings.to_string(row))
		for event in ([][2]string{{"insert", "new"}, {"update", "new"}, {"delete", "old"}}) {
			fmt.sbprintf(&b, `create trigger runik_%s after %s on "%s" referencing %s table as %s_rows for each statement execute function runik_note_%d();`, event[0], event[0], table.name, event[1], event[1], n)
		}
	}
	_, err := sql(&store.owner, strings.to_string(b))
	return err.message
}

empty :: proc(app: ^runik.App) -> (problem: string) {
	store := (^Store)(app.held)
	if !store.tries {
		return "this is not a store to try things in"
	}
	b := strings.builder_make(context.temp_allocator)
	strings.write_string(&b, "truncate runik_written")
	for table in app.tables {
		fmt.sbprintf(&b, `, "%s"`, table.name)
	}
	strings.write_string(&b, " restart identity")
	_, err := sql(&store.owner, strings.to_string(b))
	return err.message
}

// talk asks one statement on a line of this thread and waits for the answer. Only a store to try things in
// does that, between two steps of a turn that holds the line.
@(private = "file")
talk :: proc(line: ^Line, statement: Statement) -> (result: rawptr, fault: Fault) {
	assert(line.asked == 0, "the line is in use")
	pq.setnonblocking(line.conn, 0)
	defer pq.setnonblocking(line.conn, 1)
	shape := my.store.shapes[statement.key]
	send_statement(line, shape, nil, nil)
	pq.sendPipelineSync(line.conn)
	pq.flush(line.conn)
	for {
		one := pq.getResult(line.conn)
		if one == nil {
			// Between the results of two statements, or for ever when the server has ended the connection.
			if pq.status(line.conn) != CONNECTION_OK {
				fault = {state = "08006", message = strings.trim_space(strings.clone_from_cstring(pq.errorMessage(line.conn)))}
				return
			}
			continue
		}
		status := pq.resultStatus(one)
		if status == PIPELINE_SYNC {
			pq.clear(one)
			return
		}
		if status != COMMAND_OK && status != TUPLES_OK {
			if fault.message == "" {
				fault = result_fault(line.conn, one)
			}
			pq.clear(one)
		} else {
			result = one
		}
	}
}

changed :: proc(t: ^runik.Turn) -> []runik.Write {
	h := (^Held)(t.held)
	if h.line == nil {
		return nil
	}
	app := t.app
	result, fault := talk(h.line, RESET_ROLE)
	pq.clear(result)
	result = nil
	if fault.message == "" {
		result, fault = talk(h.line, statement_of(GONE))
	}
	if fault.state == "08006" {
		// The transaction went with the connection, and finish says that nothing was saved.
		down(h.line, fault.message)
		return nil
	}
	fmt.assertf(fault.message == "", "what the turn changed cannot be read: %s", fault.message)
	defer pq.clear(result)
	writes := make([]runik.Write, pq.ntuples(result))
	for &write, i in writes {
		// Each is ["put", "notes", {...}] or ["drop", "notes", 3].
		// The rows keep parts of this text, and the result is gone before they are.
		text := strings.clone_from_cstring(pq.getvalue(result, c.int(i), 0))
		is_put := strings.has_prefix(text, `["put"`)
		rest := text[strings.index(text, ",") + 1:]
		name := strings.trim(strings.trim_space(rest[:strings.index(rest, ",")]), `"`)
		body := strings.trim_space(rest[strings.index(rest, ",") + 1:len(rest) - 1])
		for table in app.tables {
			if table.name == name {
				write.table = table
			}
		}
		fmt.assertf(write.table != nil, "a row of %s changed, which is no table of the contract", name)
		if is_put {
			problem: string
			write.row, problem = runik.from_json(body, type_info_of(write.table.type))
			fmt.assertf(problem == "", "a row of %s cannot be read: %s: %s", name, problem, body)
			write.id = (^runik.Id)(uintptr(write.row) + write.table.id_at)^
		} else {
			n := 0
			for digit in body {
				n = n * 10 + int(digit - '0')
			}
			write.id = runik.Id(n)
		}
	}
	return writes
}

// ids_now says where the next id of every table is. The owner asks, and its connection may be gone.
@(private = "file")
ids_now :: proc(store: ^Store) -> (ids: string, lost: string) {
	rows, err := sql(&store.owner, store.sequences)
	if err.message != "" {
		return "", err.message
	}
	b := strings.builder_make()
	for row in rows {
		fmt.sbprintf(&b, "%s %s;", row[0], row[1])
	}
	return strings.to_string(b), ""
}

// put_ids_back makes the next ids what they were before a turn that is undone. A sequence of Postgres does
// not go back by itself.
put_ids_back :: proc(h: ^Held) {
	store := h.store
	if ids, lost := ids_now(store); lost != "" || ids == h.before {
		return // without the owner they cannot go back, and the next turn hears that the database is lost
	}
	b := strings.builder_make()
	strings.write_string(&b, "select ")
	rest := h.before
	for table, n in store.app.tables {
		one, _ := strings.split_iterator(&rest, ";")
		value, _, called := strings.partition(one, " ")
		fmt.sbprintf(&b, `%ssetval('"%s"."%s_id_seq"', %s, %s)`, ", " if n > 0 else "", store.schema, table.name, value, "true" if called == "t" else "false")
	}
	sql(&store.owner, strings.to_string(b))
}

apply :: proc(app: ^runik.App, writes: []runik.Write) -> (problem: string) {
	store := (^Store)(app.held)
	if !store.tries {
		return "this is not a store to try things in"
	}
	db := &store.owner
	b := strings.builder_make()
	for write in writes {
		name := write.table.name
		if write.row == nil {
			fmt.sbprintf(&b, `delete from "%s" where "id" = %d;`, name, i64(write.id))
		} else {
			json, _ := runik.to_json({write.row, write.table.type})
			fields := runik.fields_of(write.table)
			columns, values, without, sets := strings.builder_make(), strings.builder_make(), strings.builder_make(), strings.builder_make()
			for i in 0 ..< fields.field_count {
				column, comma := runik.json_name(fields, i), ", " if i > 0 else ""
				fmt.sbprintf(&columns, `%s"%s"`, comma, column)
				fmt.sbprintf(&sets, `%s"%s" = excluded."%s"`, comma, column, column)
				if runik.plain_type(fields.types[i]).id == runik.Bytes {
					// Postgres itself would take the base64 for the bytes.
					fmt.sbprintf(&values, `%sdecode(j ->> '%s', 'base64')`, comma, column)
					fmt.sbprintf(&without, ` - '%s'`, column)
				} else {
					fmt.sbprintf(&values, `%sr."%s"`, comma, column)
				}
			}
			fmt.sbprintf(&b, `insert into "%s" (%s) select %s from (select %s::jsonb) w(j), jsonb_populate_record(null::"%s", j%s) r on conflict ("id") do update set %s`,
				name, strings.to_string(columns), strings.to_string(values), literal(db, json), name, strings.to_string(without), strings.to_string(sets))
			strings.write_byte(&b, ';')
		}
		// The next id is past every id that was ever written.
		fmt.sbprintf(&b, `select setval('"%s"."%s_id_seq"', %d) from "%s"."%s_id_seq" where last_value + is_called::int <= %d;`, store.schema, name, i64(write.id), store.schema, name, i64(write.id))
	}
	fmt.sbprintf(&b, "truncate runik_written")
	_, err := sql(db, strings.to_string(b))
	return err.message
}

