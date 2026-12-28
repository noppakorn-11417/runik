#+build !freestanding
package runik

import "base:runtime"
import "core:fmt"
import "core:mem"
import "core:nbio"
import "core:os"
import "core:reflect"
import "core:slice"
import "core:strings"
import "core:sync"
import "core:thread"
import "core:time"
import "core:unicode/utf8"
import "live"

App :: struct {
	routes:      [dynamic]Route,
	router:      Made_Router, // that finds one of them for a request, see router.odin
	tables:      [dynamic]^Table, // of the database
	data:        [dynamic]^Table, // of @data, which no adapter sees: see data.odin
	data_folder: string, // where the files of @data are read from, "" for those inside the program
	queries:     map[u64]^Query, // the SQL of the app, by the hash of its text
	pages:       []runtime.Load_Directory_File,
	web:         map[string]^Web_File, // by path, see web.odin
	token:       Token, // what the callers of the app have, see token.odin
	keys:        ^Keys, // of the tokens. nil where nobody serves, as in stories. Another thread puts new ones there
	patience:    time.Duration, // how long the database may work on one question. 0 is the usual 5 seconds
	threads:     int, // that answer requests at most. 0 is one for each processor, and an adapter may make it fewer
	learns:      bool, // ./dev gives it queries after it opened, and the adapter reads each when a turn asks it first
	no_database: bool, // it opened without its database, so an operation with a table answers 503
	problem:     string, // the first thing that is wrong with the contract
	fingerprint: u64, // of the contract, to compare with the one in the sandbox
	sandbox:     Sandbox,
	memory:      runtime.Allocator, // of all of the above
	adapter:     ^Adapter, // nil for an app without a database
	held:        rawptr, // what the adapter keeps for the app
	// A store to try things in, for stories, replay and a record. Turns go one at a time there, each can be
	// undone, and each says what it changed.
	tries:       bool,
	line:        sync.Mutex, // of the next two
	busy:        bool,
	waiting:     [dynamic]^Turn,
	record:      ^os.File, // every request is written here in the form of a story. nil keeps no record
	trail:       Trail, // what was done to the store, for a line with a stream, which is run twice from the same rows
	hasher:      Hasher, // works out the hashes of passwords, see password.odin
	opened:      time.Tick, // where the counters of limit.odin begin
	quiet:       bool, // serve writes no line for each request
	compress:    bool, // serve sends answers and files of web as brotli or gzip, see compress.odin
	has_cookies: bool, // an operation takes the token of its caller from a cookie, or gives one out, see cookie.odin
	hub:         ^live.Hub, // of whoever listens. nil while nobody serves the app
	looks:       Looks, // when they are looked at again
	plain_cookie: bool, // serve gives out one that works without HTTPS
	origins:     []string, // other sites whose pages may call the app, as in https://www.example.com
	headers:     [][2]string, // a name and a value, for pages and files of web
	asks_headers: string, // those that a page of another site may send, see cookie.odin
	says_headers: string, // and those that it may read
}

Outcome :: struct {
	status:   int,
	allow:    string, // for a 405, and for an OPTIONS: the methods that this path has
	response: string, // JSON of all that the handler has returned, empty when that is nothing
	page:     string, // what goes to the client instead, when `content` says what it is: HTML, a text, or JSON without what goes into headers. Then only a store to try things in has the JSON of all, and somebody who goes on listening
	content:  string, // the Content-Type of `page`, empty when the client gets `response`
	is_empty: bool, // the client gets no body, whatever `response` says
	is_file:  bool, // `page` has the bytes of a file, and a client can ask for a part of them
	headers:  [][2]string, // that the handler has returned
	cookie:   Maybe(string), // for the browser of the client: a new token, or "" when its cookie goes away
	is_secret: bool, // a token goes out with it: nobody may keep it, and its length would tell something if it were compressed
	writes:   string, // JSON of what the turn wrote, empty when it wrote nothing. Only a store to try things in says
	fault:    string, // set when the handler broke a rule of the framework
	strain:   int, // the largest part of a limit of the sandbox that the turn used, in percent
	now:      Time, // of the turn
	log:      string, // what the handler wrote with core:log, a line each
}

// Turn is one request, from the moment it has an operation until its answer may be sent. Its handler can
// run more than once on the way: it ends where it has to wait for an answer, and starts again from its first
// line with the answers it has. A handler always does the same with the same answers, so nobody can tell.
Turn :: struct {
	app:      ^App,
	route:    ^Route,
	now:      Time,
	id:       u64, // of a live request, see log.odin
	since:    time.Tick, // when it came
	input:    rawptr, // what the client gave, as the operation takes it
	caller:   rawptr, // who sends it, for an operation that wants to know. nil for the others
	is_old:   bool, // that comes from a token of some age, so a step looks it up first
	by:       Carrier, // how that token came
	ends:     Time, // and until when it is good
	renewed:  rawptr, // what that step has returned: who sends it, as of now. nil when it did not run
	memory:   runtime.Allocator, // of the turn. It lasts until the answer is sent
	over:     proc(t: ^Turn), // is called when the turn has its outcome, on the thread that started it. May be nil
	ctx:      rawptr, // of whoever started it
	held:     rawptr, // what the adapter keeps for it
	tries:    int, // how often it started from nothing, because another turn was in the way
	out:      Outcome,
	failure:  typeid, // what the operation failed with, nil when it succeeded
	// For a store to try things in.
	at:       string, // the line of a story or a record this turn comes from, empty for a live one
	native:   bool, // the handler runs as a part of this program, and not in the sandbox
	judge:    proc(t: ^Turn) -> (keep: bool), // decides whether what the handler changed stays
	writes:   []Write, // what it changed
	kept:     bool,
	live_sent: bool, // the adapter put its Live messages in the same transaction as the change
	attempt:  Attempt,
	needed:   int, // bytes that the handler took in the sandbox, in its last run
	// Its log and its random numbers, see log.odin and chance.odin. A handler that starts again keeps the seed.
	logged:   strings.Builder, // in this run
	seed:     Seed,
	seeded:   bool,
	chance:   ^runtime.Default_Random_State, // of a handler in this program, in this run
	// What it runs, one after the other: the steps before the handler, the handler, the steps after it.
	order:    []Part,
	place:    int, // which of them runs now
	given:    []rawptr, // what those before have returned, see Part.keeps. A run that starts again gives the same
	tells:    [dynamic]Telling, // what its runs have told, for when all of it is saved
	told:     int, // so many of them in this run
	told_size: int, // bytes in all of them
	stays:    bool, // it only finds out whether somebody may go on listening. Nothing of it is saved
	flow:     ^Flow, // that it is a piece of, for an operation with a stream, see stream.odin
	began:    time.Tick, // for such a piece: when the database was there for it
	is_too_large: bool, // it failed because it asked, read or did more than a turn may. With a smaller piece it may not
	goes_on:  bool, // one of them in this program has returned, and the next one can run

	// The rest is how it gets there.
	home:     ^nbio.Event_Loop, // of the thread that started it. No two threads have the same
	begun:    bool, // the adapter knows of it
	phase:    enum u8 {
		Begins,
		Asks,
		Lets_Go, // before it waits for the hash of a password
		Ends,
	},
	asked:    int, // questions in this run of the handler
	heard:    [dynamic]^Ask, // every answer so far, in the order of the questions
	hashed:   [dynamic]^Hashed, // what it knows of passwords by now. It keeps this when it starts from nothing
	work:     int, // of all its runs in the sandbox since the turn began, see WORK_LIMIT
	stop:     enum u8 {
		No,
		Waits, // for an answer, which starts the handler again
		Again, // the whole turn starts from nothing
		Hashes, // and so it does when somebody has worked out a hash
		Over, // it has its outcome, whatever the handler does now
	},
	frames:   uintptr, // an address just above the stack frames of a handler in this program
	blocks:   bool, // the handler cannot start again, so its thread waits inside the question
	step:     Step, // of a question that blocks
	has_step: bool,
	until:    time.Tick, // of the time that it lets pass, on the clock that never goes back
	waited:   bool, // that time has passed, for a handler that blocks
	waits:    int, // how many it has waited for so far. When it starts from nothing it does not wait for those again
	anew:     bool, // such a handler starts from nothing, in `play`, where the thread may wait
	is_over:  bool,
}

// Attempt is a turn of a handler that may be wrong. Only caught.odin looks at it.
@(private)
Attempt :: struct {
	mistake: int, // the one that is switched on, or 0
	limit:   int, // of work, 0 for the usual one
	work:    int, // that it took
	passed:  ^Passed, // where to put the ones it came by, or nil
	query:   ^Query, // the wrong text of a query that the mistake makes, or nil
	without: ^Left_Out, // the step that does not run, or nil
}

// Left_Out is a step that an operation does without.
@(private)
Left_Out :: struct {
	route: int, // the number of the operation
	part:  int, // the place of the step in Route.order
}

// A handler that asks more questions than this fails.
@(private)
MOST_QUESTIONS :: 1000

// How long the database may work on one question, when the app does not say.
@(private)
PATIENCE :: 5 * time.Second

// A turn that lost against others this often gives up.
@(private)
MOST_TRIES :: 64

// open reads the contract and opens the database of the app, if it has one. `address` says where that is,
// in the words of its adapter. With a module, as in the bytes of a .wasm file, the handlers run in the
// sandbox. The app keeps using context.allocator.
open :: proc(app: ^App, contract: proc(app: ^App), address := "", module: []byte = nil) -> (problem: string) {
	if problem = read_contract(app, contract, module); problem != "" {
		return
	}
	has_live := false
	for route in app.routes {
		if route.hears != nil {
			has_live = true
			break
		}
	}
	needs_adapter := len(app.tables) > 0 || (has_live && the_adapter != nil && the_adapter.publish != nil)
	switch {
	case too_many_adapters:
		return "an app has one database, and this program was built with two adapters"
	case app.no_database || !needs_adapter:
		return "" // nothing to keep, so nothing is opened
	case the_adapter == nil:
		return `the contract has tables, and the app has no database: name one in contract.tsp, as in @database("...")`
	case app.tries && the_adapter.trying == nil:
		return fmt.aprintf("no story can run on %s: it cannot say which rows a turn changed, or undo one", the_adapter.name)
	}
	if app.patience == 0 {
		app.patience = PATIENCE
	}
	app.adapter = the_adapter
	return app.adapter.open(app, address)
}

// read_contract is what open does before the database.
@(private)
read_contract :: proc(app: ^App, contract: proc(app: ^App), module: []byte) -> (problem: string) {
	app.memory, app.opened = context.allocator, tick_now()
	app.routes.allocator = context.allocator
	app.tables.allocator = context.allocator
	app.data.allocator = context.allocator
	app.waiting.allocator = context.allocator
	app.queries = make(map[u64]^Query)
	app.router = the_router
	contract(app)
	note_names(app)
	if app.router.find != nil && !is_made_for(app.router, app.routes[:]) {
		complain(app, app.router.loc, "this router is for other routes than the contract has: run ./generate")
	}
	if app.problem == "" {
		order_parts(app)
		find_rooms(app)
	}
	if app.problem == "" {
		app.problem = unused_page(app)
	}
	if app.problem == "" {
		app.problem = web_in_the_way(app)
	}
	if app.problem == "" {
		closed_login(app)
	}
	if app.problem != "" {
		return app.problem
	}
	for r in app.routes {
		app.has_cookies ||= .Cookie in r.takes || r.gives == .Cookie
	}
	when MODULE != "" {
		if module != nil {
			return open_sandbox(app, module)
		}
	}
	return ""
}

close :: proc(app: ^App) {
	when DEV {
		dev_close(app)
	}
	context.allocator = app.memory
	if app.adapter != nil {
		app.adapter.close(app)
	}
	for table in app.tables {
		for index in table.indexes {
			delete(index.fields)
		}
		delete(table.indexes)
		free(table)
	}
	delete(app.tables)
	for table in app.data {
		free(table)
	}
	delete(app.data)
	for r in app.routes {
		delete(r.failures)
		delete(r.taken)
		delete(r.grants)
		delete(r.data_caps)
		delete(r.parts)
		delete(r.fields)
		delete(r.from_path)
		delete(r.before)
		delete(r.after)
		delete(r.gifts)
		delete(r.room)
		delete(r.limit.counters)
		delete(r.says)
		delete(r.shape.headers)
		delete(r.varies)
		for part in r.when_old {
			delete(part.feeds)
		}
		delete(r.when_old) // r.order is a part of it
		if r.page != nil {
			delete(r.page.pieces)
			free(r.page)
		}
	}
	delete(app.routes)
	close_keys(app)
	close_hasher(&app.hasher)
	delete(app.token.kind)
	for _, query in app.queries {
		free(query)
	}
	delete(app.queries)
	close_web(app)
	delete(app.waiting)
	delete(app.problem)
	delete(app.asks_headers)
	delete(app.says_headers)
	when MODULE != "" {
		close_sandbox(&app.sandbox)
	}
	os.close(app.record)
}

// call answers one request, and comes back when the turn is over. It is how tests ask, on a thread that may
// get an event loop. The outcome lives in context.allocator, which is the memory of the turn. `caller` is who asks, for
// an operation that wants to know, and with `is_old` a step looks that up first.
call :: proc(app: ^App, method, target, body: string, caller: rawptr = nil, is_old := false, headers: [][2]string = nil) -> (out: Outcome, r: ^Route) {
	context.temp_allocator = context.allocator
	nbio.ensure_thread_event_loop()
	input: rawptr
	fits: bool
	if r, input, fits = read_request(app, method, target, headers, body, {caller = caller}, &out); !fits {
		return
	}
	if r.stream != .None {
		return call_in_pieces(app, r, input, caller if r.caller != nil else nil, is_old, body), r
	}
	t := Turn {
		app    = app,
		route  = r,
		now    = time_now(),
		id     = next_request(),
		input  = input,
		caller = caller if r.caller != nil else nil,
		is_old = is_old,
		memory = context.allocator,
	}
	play(&t)
	return t.out, r
}

// play starts a turn and comes back when it is over, for whoever has nothing else to do meanwhile. A handler
// in this program waits inside its questions, and the event loop cannot wait inside one of its own callbacks.
// So when such a handler has to start from nothing, it does that here.
play :: proc(t: ^Turn) {
	// What a turn waits for may be on another thread, and the event loop knows nothing of that. Without this it would
	// not sleep until it is woken.
	nbio.work_acquire()
	defer nbio.work_release()
	start(t)
	for !t.is_over {
		if t.anew {
			t.anew = false
			begin(t)
		} else {
			nbio.tick()
		}
	}
	leave_thread(t.app)
}

// read_request finds the operation for a request and puts its input together. When there is none, nobody knows who
// asks, or the input does not fit, the answer is in `out`. admit may have found the operation and the caller before.
@(private)
read_request :: proc(app: ^App, method, target: string, sent: Request_Headers, body: string, admitted: Admitted, out: ^Outcome) -> (route: ^Route, input: rawptr, fits: bool) {
	found: Found = ---
	route = find_route(app, method, target, &found)
	if route == nil {
		switch {
		case found.allow == "":
			out^ = refuse(404, "not_found", "no such route")
		case method == "OPTIONS":
			out^ = {status = 200} // this only asks what the address can do
		case:
			out^ = refuse(405, "method_not_allowed", method)
		}
		out.allow = found.allow
		return
	}
	if route.messages && admitted.route == nil {
		out^ = no_websocket() // this is a request, and only a message has an input for it
		return
	}
	if route.caller != nil && admitted.caller == nil {
		out^ = unauthenticated()
		return
	}
	problem: string
	if input, problem = bind(route, target, &found, sent, body); problem != "" {
		out^ = refuse(400, "invalid", problem)
		return
	}
	return route, input, true
}

// match picks the route for a path. Where two fit, the one with the earlier fixed segment wins. Without
// one it says which methods the routes have that fit the path best. A HEAD is a GET without the body, and nobody has to
// write a handler for OPTIONS.
@(private)
match :: proc(routes: []Route, method, path: string) -> (best: ^Route, allow: string) {
	slashes := strings.count(path, "/")
	for &r in routes {
		if len(r.parts) == slashes + 1 && (best == nil || r.params < best.params) && r.method == method && fits(&r, path) {
			best = &r
		}
	}
	if best != nil {
		return
	}
	least := max(u64)
	methods: [dynamic; 16]string
	for &r in routes {
		if len(r.parts) != slashes + 1 || r.params > least || !fits(&r, path) {
			continue
		}
		if r.params < least {
			least = r.params
			clear(&methods)
		}
		if !slice.contains(methods[:], r.method) {
			append(&methods, r.method)
			if r.method == "GET" {
				append(&methods, "HEAD")
			}
		}
	}
	if len(methods) > 0 {
		if !slice.contains(methods[:], "OPTIONS") { // which a contract by hand may have
			append(&methods, "OPTIONS")
		}
		allow = strings.join(methods[:], ", ")
	}
	return

	// A path with as many parts as the route.
	fits :: proc(r: ^Route, path: string) -> bool {
		rest := path
		for part, i in r.parts {
			end := strings.index_byte(rest, '/')
			value := rest if end < 0 else rest[:end]
			behind := len(r.parts) - 1 - i
			is_param := r.params & (1 << uint(behind)) != 0
			if value == "" if is_param else value != part {
				return false
			}
			rest = rest[end + 1:]
		}
		return true
	}
}

// start is where a turn sets out, on a thread that has an event loop. It comes back at once, or when a
// handler in this program has run, and `over` is called on the same thread when the turn has its outcome.
// HTTP, stories and replay all come through here:
//
//	(the rows, now, operation, input) -> (status, response, and in a store to try things in: writes)
start :: proc(t: ^Turn) {
	t.home = nbio.current_thread_event_loop()
	if t.app.tries && !(t.flow != nil && t.flow.has_store) {
		// One at a time, so that a record can be played again and gives the same.
		sync.guard(&t.app.line)
		if t.app.busy {
			append(&t.app.waiting, t)
			return
		}
		t.app.busy = true
	}
	begin(t)
}

@(private)
begin :: proc(t: ^Turn) {
	context.allocator, context.temp_allocator = t.memory, t.memory
	if t.flow != nil {
		// Nobody else has a turn in there before the stream is over. Only the thread of run_native would wait for itself then.
		t.flow.has_store = t.app.tries && t.at == "" && runs_here(t)
	}
	if t.order == nil {
		t.order = t.route.to_stay if t.stays else t.route.when_old if t.is_old else t.route.order
		if len(t.order) > 1 || t.stays { // the handler of one that stays keeps its answer for steps that do not come
			t.given = make([]rawptr, len(t.route.before) + 1)
		}
		when MISTAKES {
			if left := t.attempt.without; left != nil && left.route == t.route.number {
				order := make([dynamic]Part, 0, len(t.order))
				append(&order, ..t.order)
				ordered_remove(&order, left.part)
				t.order = order[:]
			}
		}
	}
	if t.app.no_database && stores(t) {
		unavailable(t, "the app runs without its database")
		finished(t)
		return
	}
	if t.app.adapter == nil || !stores(t) {
		run_handler(t)
		return
	}
	t.phase, t.begun = .Begins, true
	take_step(t, t.app.adapter.begin(t))
}

// take_step goes on with a turn after its adapter has said how a step went, at once or later.
@(private)
take_step :: proc(t: ^Turn, step: Step, later := false) {
	if step == .Waits {
		return
	}
	assert(nbio.current_thread_event_loop() == t.home, "an adapter goes on with a turn on another thread than the one that began it")
	if t.blocks && t.phase == .Asks {
		t.step, t.has_step = step, true // its thread is inside ask_adapter, and looks here
		return
	}
	context.allocator, context.temp_allocator = t.memory, t.memory
	switch t.phase {
	case .Begins:
		switch step {
		case .Done:
			if later && in_program(t) {
				t.anew = true // the event loop cannot wait for it
			} else {
				run_handler(t)
			}
		case .Again:
			again(t)
		case .Waits:
		case .Taken, .Refused, .Lost:
			unavailable(t, "the database cannot be reached")
			t.begun = false
			finished(t)
		}
	case .Asks:
		if answered(t, step) {
			run_handler(t) // from its first line, with one answer more
			return
		}
		#partial switch t.stop {
		case .Again:
			again(t)
		case .Over:
			ended(t)
		}
	case .Lets_Go:
		wait_for_hash(t)
	case .Ends:
		switch step {
		case .Done:
			finished(t)
		case .Again:
			again(t)
		case .Taken:
			end_taken(t, nil)
			finished(t)
		case .Refused, .Lost:
			if t.kept {
				is_later := t.flow != nil && t.flow.turns > 0
				if step == .Lost {
					unavailable(t, "the database did not answer, so this piece may not be saved. Those before it are" if is_later else "the database did not answer, so the change may not be saved")
					tell_others(t, UNSURE)
				} else {
					unavailable(t, "the database did not take this piece, so it is not saved. Those before it are" if is_later else "the database did not take the change, so nothing is saved")
				}
			}
			finished(t)
		case .Waits:
		}
	}
}

// run_handler lets the handler run once, to its end or to a question that has to wait.
@(private)
run_handler :: proc(t: ^Turn) {
	if t.heard.allocator.procedure == nil {
		t.heard.allocator, t.tells.allocator = t.memory, t.memory // its first run
		if t.flow != nil {
			t.began = tick_now()
		}
	} else {
		forget_run(t)
	}
	perform(t)
	switch t.stop {
	case .Waits:
	case .Again:
		again(t)
	case .Hashes:
		let_go(t)
	case .No, .Over:
		ended(t)
	}
}

// forget_run forgets what the last run of the handler did, besides the answers it heard: it starts again from
// its first line.
@(private)
forget_run :: proc(t: ^Turn) {
	t.asked, t.told, t.stop, t.place, t.is_too_large = 0, 0, .No, 0, false
	t.failure, t.out = nil, {}
	clear(&t.logged.buf)
	t.chance = nil
}

// again starts a turn from nothing, because others were in the way.
@(private)
again :: proc(t: ^Turn) {
	t.tries += 1
	if t.tries > MOST_TRIES {
		// Its adapter has nothing open for it, but hears that it gives up: it may keep a place for it among
		// those that start again.
		unavailable(t, "too many others change the same rows")
		t.kept, t.phase = false, .Ends
		take_step(t, t.app.adapter.finish(t, false))
		return
	}
	from_nothing(t)
}

// from_nothing starts a turn over. Its adapter has let go of what it held for it.
@(private)
from_nothing :: proc(t: ^Turn) {
	clear(&t.heard)
	clear(&t.tells)
	t.told_size, t.live_sent = 0, false
	for &answer in t.given {
		answer = nil // the rows it came from may be others now
	}
	t.renewed = nil
	t.work = 0 // it is not at fault for that
	if in_program(t) {
		t.anew = true
		return
	}
	begin(t)
}

// runs_now is the step or the handler that a turn has come to. It decides what the turn may ask at this moment.
runs_now :: proc(t: ^Turn) -> ^Route {
	return t.order[t.place].route
}

// stores says whether anybody in a turn may ask the database.
@(private)
stores :: proc(t: ^Turn) -> bool {
	return t.route.stores || t.is_old && t.app.token.look_up.stores
}

// hashes says whether anybody in a turn of this operation may ask about passwords.
@(private)
hashes :: proc(r: ^Route) -> bool {
	for part in r.when_old {
		if part.route.hashes {
			return true
		}
	}
	return false
}

// caller_of is who sends the request, as a handler gets to know it.
@(private)
caller_of :: proc(t: ^Turn) -> rawptr {
	return t.renewed if t.renewed != nil else t.caller
}

// in_program says whether the handler of a turn runs as a part of this program, and not in the sandbox.
@(private)
in_program :: proc(t: ^Turn) -> bool {
	return t.app.sandbox.ready == nil || t.native
}

// ended is where a turn has its outcome. What it changed is saved or undone before anybody hears of it.
@(private)
ended :: proc(t: ^Turn) {
	t.out.now = t.now
	keep := t.failure == nil && t.out.fault == "" && t.out.status < 500 && !t.stays
	if !t.begun {
		if keep && t.app.tries {
			t.out.writes = write_writes(nil, t.tells[:t.told])
		}
		finished(t)
		return
	}
	if t.app.tries {
		if keep && t.told > 0 {
			t.out.writes = write_writes(nil, t.tells[:t.told])
		}
		if keep && t.route.writes {
			if t.writes, t.out.writes, keep = written(t, t.app.adapter.trying.changed(t)); !keep {
				fail(t, "a row that it wrote holds " + UNWRITABLE, t.route.name)
			}
		}
		if keep && t.judge != nil {
			keep = t.judge(t)
		}
	}
	t.kept = keep
	t.phase = .Ends
	take_step(t, t.app.adapter.finish(t, keep))
}

// finished is where the turn is over for the framework too. Whoever started it hears of it last.
@(private)
finished :: proc(t: ^Turn) {
	app := t.app
	t.out.log = strings.to_string(t.logged)
	if !is_made_again(t) {
		report(t)
	}
	if app.record != nil && !t.stays && t.flow == nil {
		write_record(t)
	}
	if t.kept && app.trail.is_kept {
		append_to_trail(app, t.out.writes)
	}
	if succeeded(t) {
		tell_others(t)
	}
	next: ^Turn
	if app.tries && !(t.flow != nil && t.flow.has_store) {
		next = next_in_line(app)
	}
	t.is_over = true
	if t.over != nil {
		t.over(t) // after this the turn may be gone
	}
	begin_next(next)
}

// next_in_line is who may begin in a store where turns come one at a time, now that one is over.
@(private)
next_in_line :: proc(app: ^App) -> (next: ^Turn) {
	sync.guard(&app.line)
	if len(app.waiting) == 0 {
		app.busy = false
		return nil
	}
	next = app.waiting[0]
	ordered_remove(&app.waiting, 0)
	return
}

@(private = "file")
begin_next :: proc(next: ^Turn) {
	switch {
	case next == nil:
	case next.home == nbio.current_thread_event_loop():
		begin(next)
	case:
		begin_later(next)
	}
}

// begin_later is for a turn on another thread, or behind what this one does now.
@(private)
begin_later :: proc(next: ^Turn) {
	call_there(next.home, next, proc(_: ^nbio.Operation, next: ^Turn) {
		begin(next)
	})
}

// How many threads are in call_there at this moment.
@(private = "file")
calling_there: int

// call_there runs a call on the event loop of another thread. nbio puts it into the queue of that loop first, and then
// wakes the loop. The other thread may find the call before it is woken, and a loop is gone when its thread ends. So
// each of them does leave_thread before that. An adapter that has threads of its own calls with this as well.
call_there :: proc(home: ^nbio.Event_Loop, p: $T, call: proc(_: ^nbio.Operation, p: T)) {
	sync.atomic_add(&calling_there, 1)
	nbio.next_tick_poly(p, call, l = home)
	sync.atomic_sub(&calling_there, 1)
}

// leave_thread is for a thread that had turns and may end now. It comes back when nobody wakes its event loop any more.
// `play` does it, so this is only for whoever calls `start`.
leave_thread :: proc(app: ^App) {
	if app.adapter != nil && app.adapter.leave != nil {
		app.adapter.leave(app)
	}
	leave_room(&app.sandbox)
	for sync.atomic_load(&calling_there) > 0 {
		thread.yield()
	}
}

// ask_adapter gives a handler the answer to its next question: the one it got before, or a new one from
// the adapter. Without an answer the run of the handler ends here, and t.stop says why.
@(private)
ask_adapter :: proc(t: ^Turn, question: Ask) -> (answer: ^Ask, goes_on: bool) {
	if t.stop != .No {
		return nil, false // only a handler in this program gets this far
	}
	q := question
	q.by = t.place
	n := t.asked
	t.asked += 1
	if n < len(t.heard) {
		answer = t.heard[n]
		if !same_question(answer^, q) {
			fail(t, SOMETHING_ELSE)
			t.stop = .Over
			return nil, false
		}
		return answer, true
	}
	if q.verb == .Find && q.field != EVERY_ROW && plain_type(fields_of(q.table).types[q.field]).id == Bytes {
		// runik.find does not compile for this, so only a module that somebody made asks it.
		fail(t, fmt.aprintf("it looks for rows of %s by bytes", q.table.name))
		t.stop = .Over
		return nil, false
	}
	if q.table != nil && q.table.is_data && n < MOST_QUESTIONS {
		// No database has these rows, and nothing waits for them.
		answer = new_clone(q, t.memory)
		answer.rows = rows_of_data(answer, t.memory)
		append(&t.heard, answer)
		return answer, true
	}
	switch {
	case !t.begun:
		fail(t, "it asks for rows, and this app has no database")
	case n + t.told >= MOST_QUESTIONS:
		fail_too_large(t, fmt.aprintf("it asks more than %d questions", MOST_QUESTIONS))
	case q.verb == .Create || q.verb == .Update:
		if !can_be_read_back(q.value, q.limit if q.verb == .Create else 1, q.table) {
			fail(t, fmt.aprintf("a row of %s holds " + UNWRITABLE, q.table.name))
		}
	}
	if t.out.fault != "" {
		t.stop = .Over
		return nil, false
	}
	answer = new_clone(q, t.memory)
	append(&t.heard, answer)
	t.phase = .Asks
	t.has_step = false
	step := t.app.adapter.ask(t, answer)
	if step == .Waits && t.blocks {
		for !t.has_step {
			nbio.tick()
		}
		step = t.step
	}
	return answer, answered(t, step)
}

// can_be_read_back says whether rows hold only what can be stored: what JSON can hold. Bytes always can, so nobody makes
// a text of them for this.
@(private)
can_be_read_back :: proc(rows: rawptr, count: int, table: ^Table) -> bool {
	fields := fields_of(table)
	b := strings.builder_make(0, 512)
	for n in 0 ..< count {
		for i in 0 ..< fields.field_count {
			value, type := rawptr(row_at(rows, n, table) + fields.offsets[i]), fields.types[i]
			if plain_type(type).id == Bytes || is_maybe(type) && !has_value(value, type) {
				continue
			}
			clear(&b.buf)
			write_json(&b, value, type) or_return
		}
	}
	return true
}

// answered says whether the handler can go on after its last question.
@(private)
answered :: proc(t: ^Turn, step: Step) -> bool {
	answer := t.heard[len(t.heard) - 1]
	switch step {
	case .Done:
		return true
	case .Waits:
		t.stop = .Waits
	case .Again:
		t.stop = .Again
	case .Taken:
		end_taken(t, answer.taken)
		t.stop = .Over
	case .Refused:
		// What the database says about a query may name the file and the line already.
		name := answer.table.name if answer.query == nil else about(answer.query)
		fail(t, answer.problem if strings.has_prefix(answer.problem, name) else fmt.aprintf("%s: %s", name, answer.problem))
		t.is_too_large = answer.is_too_large
		t.stop = .Over
	case .Lost:
		say_lost(answer.problem)
		unavailable(t, "the database did not answer")
		t.stop = .Over
	}
	return false
}

// ask_with_sql gives a handler the answer to SQL of the app, as ask_adapter does for a word. The values are in
// the memory of the turn already.
@(private)
ask_with_sql :: proc(t: ^Turn, key: u64, row: ^runtime.Type_Info, wants: Wants, values: []any) -> (answer: ^Ask, goes_on: bool) {
	if t.stop != .No {
		return nil, false
	}
	query := t.app.queries[key]
	switch {
	case query == nil || query.wrong != 0:
		fail(t, "it runs SQL that is not a file in the folder queries of this app")
	case runs_now(t).sql == {}:
		fail(t, fmt.aprintf("it runs %s, and its operation has no SQL", about(query)))
	case wants == .Count && runs_now(t).sql & {.Create, .Update, .Delete} == {}:
		fail(t, fmt.aprintf("it changes rows with %s, and its operation may only read", about(query)))
	case not_plain_alone(row, .Row) != "":
		fail(t, fmt.aprintf("it wants the rows of %s as %s", about(query), not_plain_alone(row, .Row)))
	}
	for value, i in values {
		if t.out.fault != "" {
			break
		}
		if problem := not_plain_alone(type_info_of(value.id), .Column); problem != "" {
			fail(t, fmt.aprintf("$%d of %s: %s", i + 1, about(query), problem))
		}
	}
	if t.out.fault != "" {
		t.stop = .Over
		return nil, false
	}
	when MISTAKES {
		// While a mistake is on that made this query wrong, the adapter gets the wrong text.
		if t.attempt.query != nil && t.attempt.query.name == query.name {
			query = t.attempt.query
		}
	}
	// Stories and caught count how often a query is asked. A live app only needs to know whether it was, and a
	// count would be a line of the processor that every thread writes for every request.
	if t.app.tries || sync.atomic_load_explicit(&query.asked, .Relaxed) == 0 {
		sync.atomic_add(&query.asked, 1)
	}
	if answer, goes_on = ask_adapter(t, {verb = .Query, query = query, values = values, counts = wants == .Count, row = row}); !goes_on {
		return
	}
	switch {
	case wants == .Count && answer.rows == nil:
		counted := new(Changed, t.memory)
		counted.rows = answer.changed
		answer.rows = make([]rawptr, 1, t.memory)
		answer.rows[0] = counted
	case (wants == .One || wants == .Only_One) && len(answer.rows) > 1:
		fail(t, fmt.aprintf("%s gives %d rows, and query_one wants one", about(query), len(answer.rows)))
	case wants == .Only_One && len(answer.rows) == 0:
		fail(t, fmt.aprintf("%s gives no row, and the handler has no failure for that", about(query)))
	}
	if t.out.fault != "" {
		t.stop = .Over
		return nil, false
	}
	return answer, true
}

@(private)
SOMETHING_ELSE :: "it asked something else when it started again. A handler has to do the same every time"

// A handler may let this much time pass at once, and no more.
@(private)
MOST_WAIT :: MINUTE

// let_time_pass is runik.wait. It is a question like the others, but for the event loop of the thread of the
// turn and not for the adapter. The run of the handler ends here, a timer starts it again, and then it has
// its answer. A turn that lets time pass holds nothing meanwhile: not even a connection to the database,
// because it may only wait before its first question there. A store to try things in does not wait at all,
// as the time of a turn there is the one in its line.
@(private)
let_time_pass :: proc(t: ^Turn, duration: Time) -> (goes_on: bool) {
	if t.stop != .No {
		return false // only a handler in this program gets this far
	}
	q := Ask{verb = .Wait, limit = int(duration), by = t.place}
	n := t.asked
	t.asked += 1
	if n < len(t.heard) {
		if !same_question(t.heard[n]^, q) {
			fail(t, SOMETHING_ELSE)
			t.stop = .Over
			return false
		}
		return true
	}
	has_asked := false // the database. A row of data comes from no database, and neither does the hash of a password
	waits := 0
	for heard in t.heard {
		waits += int(heard.verb == .Wait)
		has_asked ||= heard.verb <= .Query && (heard.table == nil || !heard.table.is_data)
	}
	switch {
	case duration < 0 || duration > MOST_WAIT:
		fail(t, fmt.aprintf("it waits %d microseconds, and a wait is from 0 to a minute", i64(duration)))
	case n >= MOST_QUESTIONS:
		fail(t, fmt.aprintf("it asks more than %d questions", MOST_QUESTIONS))
	case has_asked:
		fail(t, "it waits after it has asked the database, which would keep a connection for nothing: wait first")
	}
	if t.out.fault != "" {
		t.stop = .Over
		return false
	}
	append(&t.heard, new_clone(q, t.memory))
	if duration == 0 || t.app.tries || waits < t.waits {
		return true
	}
	t.waits += 1
	t.until = time.tick_add(tick_now(), time.Duration(duration) * time.Microsecond)
	t.waited = false
	wake_up_later(t)
	if t.blocks {
		for !t.waited {
			nbio.tick()
		}
		return true
	}
	t.stop = .Waits
	return false
}

// wake_up_later starts the handler again when its time has passed. The timer of the system may fire a little
// early, so it looks at the clock itself, and waits for the rest.
@(private = "file")
wake_up_later :: proc(t: ^Turn) {
	nbio.timeout_poly(time.tick_diff(tick_now(), t.until), t, proc(_: ^nbio.Operation, t: ^Turn) {
		if time.tick_diff(tick_now(), t.until) > 0 {
			wake_up_later(t)
		} else if t.blocks {
			t.waited = true // its thread is inside let_time_pass, and looks here
		} else {
			context.allocator, context.temp_allocator = t.memory, t.memory
			run_handler(t) // from its first line, with one answer more
		}
	})
}

// about names a query where somebody can find it.
@(private)
about :: proc(query: ^Query) -> string {
	return fmt.aprintf("queries/%s", query.name)
}

// same_question says whether a handler asks what it asked at this place before. The row that it writes and what
// it looks for are a part of that. The type of the rows is one too: the answer is there in the first one. And nobody
// gets an answer that somebody else in the turn has asked for, who may have other rights.
@(private)
same_question :: proc(before, now: Ask) -> bool {
	if before.verb != now.verb || before.by != now.by || before.row != now.row || before.table != now.table || before.id != now.id ||
	   before.field != now.field || before.limit != now.limit || before.newest != now.newest ||
	   before.query != now.query || before.counts != now.counts || !same_values(before.values, now.values) {
		return false
	}
	#partial switch now.verb {
	case .Create:
		// The first ones have got their ids from the database since.
		for i in 0 ..< now.limit {
			a, b := row_at(before.value, i, now.table), row_at(now.value, i, now.table)
			(^Id)(b + now.table.id_at)^ = (^Id)(a + now.table.id_at)^
			same(rawptr(a), rawptr(b), now.row) or_return
		}
	case .Update:
		return same(before.value, now.value, now.row)
	case .Find:
		return now.field == EVERY_ROW || same(before.value, now.value, fields_of(now.table).types[now.field])
	case .Hash, .Fits:
		return same_hashed((^Hashed)(before.value), (^Hashed)(now.value))
	}
	return true
}

@(private)
same_values :: proc(a, b: []any) -> bool {
	if len(a) != len(b) {
		return false
	}
	for value, i in a {
		if value.id != b[i].id || !same(value.data, b[i].data, type_info_of(value.id)) {
			return false
		}
	}
	return true
}

// end_taken gives the turn the failure that the contract has for a value that is there already.
@(private)
end_taken :: proc(t: ^Turn, index: ^Index) {
	if index == nil {
		fail(t, "the database refused a value that is there already, and nothing in the contract says that it is unique")
		return
	}
	field := json_name(fields_of(index.table), index.fields[0])
	if index.taken.type == nil {
		fail(t, fmt.aprintf("it gave two rows of %s the same %s. The contract says that it is unique, and names no failure for that: @unique(SomeFailure)", index.table.name, field))
		return
	}
	if !slice.contains(runs_now(t).taken[:], index.taken.type) {
		fail(t, fmt.aprintf("it gave two rows of %s the same %s, and the contract does not say that it can fail with %s", index.table.name, field, code_of(index.taken.type)))
		return
	}
	t.failure = index.taken.type
	t.out = refuse(index.taken.status, code_of(index.taken.type), fmt.aprintf("this %s is taken", field))
}

// input_of puts together what the step or the handler that runs now gets. Whatever its fields point at is shared.
@(private)
input_of :: proc(t: ^Turn) -> rawptr {
	part := &t.order[t.place]
	if part.route == t.route {
		return t.input // so it is for a step that a story asks by itself
	}
	input := new_value(request_type(part.route))
	for f in part.feeds {
		from: rawptr
		switch f.source {
		case .Input:
			from = t.input
		case .Answer:
			from = t.given[len(t.route.before)]
		case .Token:
			from = t.caller
		}
		mem.copy(rawptr(uintptr(input) + f.to), rawptr(uintptr(from) + f.from), f.size)
	}
	return input
}

// perform runs the handler once, with its steps: in the sandbox, or as a part of this program when there is none.
@(private)
perform :: proc(t: ^Turn) {
	when MODULE != "" {
		if t.app.sandbox.ready != nil && !t.native {
			perform_in_sandbox(t)
			return
		}
	}
	t.blocks = true
	above: int
	t.frames = uintptr(&above)
	perform_in_program(t)
}

// caps_of fills in the caps of the step or the handler that runs now.
@(private = "file")
caps_of :: proc(t: ^Turn) -> rawptr {
	r := runs_now(t)
	type := type_info_of(r.caps)
	caps := new_value(type)
	Raw_Cap :: struct {
		turn:  ^Turn,
		table: ^Table,
	}
	for grant in r.grants {
		at := uintptr(caps) + grant.at
		switch {
		case grant.is_sql || grant.waits || grant.hashes || grant.tells != nil:
			(^^Turn)(at)^ = t
		case grant.table == nil:
			(^Time)(at)^ = t.now
		case:
			(^Raw_Cap)(at)^ = {t, grant.table}
		}
	}
	for grant in r.data_caps {
		(^Raw_Cap)(uintptr(caps) + grant.at)^ = {t, grant.table}
	}
	if r.caller != nil {
		mem.copy(rawptr(uintptr(caps) + r.caller_at), caller_of(t), type_info_of(r.caller).size)
	}
	if r.state != nil {
		mem.copy(rawptr(uintptr(caps) + r.state_at), t.flow.state, type_info_of(r.state).size)
	}
	if r.knows_operation {
		(^string)(uintptr(caps) + r.operation_at)^ = t.route.pattern
	}
	fields := runtime.type_info_base(type).variant.(^runtime.Type_Info_Struct)
	for gift in r.gifts {
		if t.given[gift.step] != nil { // a step that caught has left out gives nothing
			mem.copy(rawptr(uintptr(caps) + fields.offsets[gift.field]), t.given[gift.step], fields.types[gift.field].size)
		}
	}
	return caps
}

@(private = "file")
perform_in_program :: proc(t: ^Turn) {
	context.user_ptr = t
	context.logger = {log_in_turn, t, .Debug, {}}
	context.random_generator = {chance_in_turn, t}
	// Odin cannot recover from a failed bounds check, so without the sandbox the process dies. A record
	// keeps the request that did it, and the lines of the handler come out first.
	context.assertion_failure_proc = proc(prefix, message: string, loc: runtime.Source_Code_Location) -> ! {
		t := (^Turn)(context.user_ptr)
		fail(t, fmt.aprintf("%s: %s", prefix, message))
		t.out.log = strings.to_string(t.logged)
		if t.at == "" {
			report(t)
			write_gathered()
			if t.app.record != nil {
				write_record(t)
			}
		} else {
			fmt.eprintf("%s: ", t.at)
		}
		input, _ := to_json({t.input, request_type(t.route).id})
		fmt.eprintfln("%s crashed on %s %s", runs_now(t).name, t.route.pattern, input)
		if t.at != "" {
			fmt.eprint(logged_lines(t.out.log))
		}
		runtime.default_assertion_failure_proc(prefix, message, loc)
	}
	for {
		r := runs_now(t)
		input := input_of(t)
		if len(t.order) > 1 && r.input != nil {
			// In the sandbox each of them gets a copy, and what one does with it is nothing to the next.
			input = copy_of(input, type_info_of(r.input))
		}
		t.goes_on = false
		r.call(t, r.handler, caps_of(t), input)
		if !t.goes_on {
			return
		}
	}
}

// finish receives the results of a handler in this program, or of a step. What they point at still belongs to the turn.
@(private)
finish :: proc(t: ^Turn, results: ..any) {
	data: any
	failure: int
	message: string
	for result in results {
		if is_failure(result.id) {
			if failure = int(reflect.get_union_variant_raw_tag(result)); failure > 0 {
				message = (^string)(result.data)^
			}
			continue
		}
		data = result
		if t.stop == .No && dangles(data.data, type_info_of(data.id), t.frames) {
			fail(t, DANGLING)
		}
	}
	if kept := kept_for_later(t); kept != nil && data != nil && failure == 0 && t.stop == .No {
		kept^ = copy_of(data.data, type_info_of(data.id)) // `results` is gone when somebody after this asks for it
	}
	t.goes_on = conclude(t, data.data, failure, message)
}

// kept_for_later is where the answer of the one that runs now goes, when somebody after it asks for that.
@(private)
kept_for_later :: proc(t: ^Turn) -> ^rawptr {
	switch keeps := t.order[t.place].keeps; keeps {
	case FOR_NOBODY:
		return nil
	case AS_CALLER:
		return &t.renewed
	case:
		return &t.given[keeps]
	}
}

@(private)
DANGLING :: "the response holds a slice of the handler's own stack; build it with make or append"

// conclude takes what a handler or a step returned, and says whether something comes after it. After the last one, or
// after one that failed, the turn has its outcome. `failure` counts its failures from 1, and is 0 when it succeeded.
// What somebody after it asks for is in Turn.given already.
@(private)
conclude :: proc(t: ^Turn, data: rawptr, failure: int, message: string) -> (goes_on: bool) {
	if t.stop != .No || t.out.fault != "" {
		return false // it has its outcome, and the handler went on
	}
	is_last := failure > 0 || t.place == len(t.order) - 1
	if t.asked < len(t.heard) && (is_last || t.heard[t.asked].by == t.place) {
		fail(t, SOMETHING_ELSE) // or rather nothing: what it asked before may have changed a row
		return false
	}
	if failure > 0 {
		kind := runs_now(t).failures[failure - 1]
		t.failure = kind.type
		t.out = refuse(kind.status, code_of(kind.type), message)
		return false
	}
	if !is_last {
		if t.order[t.place].keeps == AS_CALLER {
			if _, fits := claims_of(t, t.renewed); !fits {
				t.renewed = nil
				return false
			}
		}
		t.place += 1
		return true
	}
	answer(t, data if runs_now(t) == t.route else t.given[len(t.route.before)])
	return false
}

// answer writes what the operation has returned, for the client.
@(private = "file")
answer :: proc(t: ^Turn, data: rawptr) {
	r := t.route
	t.out.status = r.status
	if r.gives == .No_Cookie {
		t.out.cookie = ""
	}
	if t.flow != nil && !take_piece(t, data) {
		return
	}
	if data == nil {
		return
	}
	if gives_token(r) {
		give_token(t, data)
		return
	}
	has_headers := len(r.shape.headers) > 0
	if has_headers && !answer_headers(t, data) {
		return
	}
	kind := Body.Json if r.shape.body == nil else body_kind(r.shape.body)
	if (r.page == nil && kind == .Json && !has_headers) || r.hears != nil || t.app.tries {
		ok: bool
		if t.out.response, ok = to_json({data, r.data}); !ok {
			fail(t, "the response holds " + UNWRITABLE)
			return
		}
	}
	if r.shape.body == nil {
		t.out.is_empty = true
		return
	}
	body := any{rawptr(uintptr(data) + r.shape.at), r.shape.body.id}
	if r.page != nil {
		known := sync.atomic_load_explicit(&r.page.size, .Relaxed)
		b := strings.builder_make(0, max(4 * mem.Kilobyte, known + known / 8))
		if problem := write_page(&b, r.page, body.data); problem != "" {
			fail(t, problem)
			return
		}
		if size := len(b.buf); size > known + known / 16 || size < known / 2 {
			sync.atomic_store_explicit(&r.page.size, size, .Relaxed) // seldom, because all threads read it
		}
		t.out.page, t.out.content = strings.to_string(b), "text/html; charset=utf-8"
	} else if kind == .Text {
		ok: bool
		if t.out.page, ok = as_text(body); !ok {
			fail(t, "the response holds " + UNWRITABLE)
			return
		}
		t.out.content = r.content if r.content != "" else PLAIN_TEXT
	} else if kind == .Bytes {
		t.out.page = string((^Bytes)(body.data)^)
		t.out.content = r.content if r.content != "" else "application/octet-stream"
	} else if kind == .File {
		answer_file(t, (^File)(body.data))
	} else if has_headers {
		b := strings.builder_make(0, 512)
		if !(write_rest(&b, data, r.shape.body) if r.shape.is_rest else write_json(&b, body.data, r.shape.body)) {
			fail(t, "the response holds " + UNWRITABLE)
			return
		}
		t.out.page, t.out.content = strings.to_string(b), "application/json"
	}
}

// as_text writes a value that is a whole answer the way it would stand in a URL: 55, true, a text as it is,
// 2026-12-23T09:00:02.000Z.
@(private)
as_text :: proc(value: any) -> (text: string, ok: bool) {
	if value.id == Time {
		return time_text((^Time)(value.data)^)
	}
	if _, is_string := runtime.type_info_base(type_info_of(value.id)).variant.(^runtime.Type_Info_String); is_string {
		text = (^string)(value.data)^
		return text, utf8.valid_string(text) && strings.index_byte(text, 0) < 0
	}
	return to_json(value) // a number and a bool look the same in JSON
}

@(private)
UNWRITABLE :: "something that could not be read back: a number or a time that JSON does not have, an enum value without a name, a text that is not UTF-8 or has a zero in it, or a runik.Json deeper than 64 levels or larger than 16 MB"

@(private)
FRAMES :: 64 * 1024

// dangles finds slices that point into a frame the handler has already left, such as a literal
// `{a, b}` stored in a field. The compiler warns about most of them, not all. `frames` is an address
// just above those frames, and a heap address cannot be inside them.
@(private)
dangles :: proc(value: rawptr, type: ^runtime.Type_Info, frames: uintptr) -> bool {
	looked: int
	return dangles_below(value, type, frames, 0, &looked)
}

// A list of a Json can be in itself. So dangles_below goes no deeper than a Json may be, and looks at no more
// than a response may hold. The writer refuses the rest.
@(private = "file")
dangles_below :: proc(value: rawptr, type: ^runtime.Type_Info, frames: uintptr, depth: int, looked: ^int) -> bool {
	#partial switch t in runtime.type_info_base(type).variant {
	case ^runtime.Type_Info_Slice:
		elements := (^runtime.Raw_Slice)(value)
		if elements.len == 0 {
			return false
		}
		if frames - uintptr(elements.data) < FRAMES {
			return true
		}
		if looked^ += elements.len * t.elem_size; looked^ > MEMORY_LIMIT || is_flat(t.elem) {
			return false
		}
		for i in 0 ..< elements.len {
			if dangles_below(rawptr(uintptr(elements.data) + uintptr(i * t.elem_size)), t.elem, frames, depth, looked) {
				return true
			}
		}
	case ^runtime.Type_Info_Union:
		variant := variant_of(value, type)
		if variant == nil {
			return false
		}
		if _, is_list := variant.variant.(^runtime.Type_Info_Slice); is_list && type.id == Json {
			return depth < JSON_DEPTH && dangles_below(value, variant, frames, depth + 1, looked)
		}
		return dangles_below(value, variant, frames, depth, looked)
	case ^runtime.Type_Info_Struct:
		for i in 0 ..< t.field_count {
			if dangles_below(rawptr(uintptr(value) + t.offsets[i]), t.types[i], frames, depth, looked) {
				return true
			}
		}
	}
	return false
}

// fail turns the outcome into a 500, and nothing that the turn changed stays. `handler` is who is at fault: the one that
// runs now, or else its name is given.
@(private)
fail :: proc(t: ^Turn, fault: string, handler := "") {
	context.allocator = t.memory // a question that is asked again is in memory that does not last as long
	t.failure = nil
	t.out = refuse(500, "fault", "the handler failed")
	t.out.fault = fmt.aprintf("%s: %s", handler if handler != "" else runs_now(t).name, fault)
}

// fail_too_large is for a turn that went over what one may do. The piece of a stream is made again then, with fewer rows.
@(private)
fail_too_large :: proc(t: ^Turn, fault: string) {
	fail(t, fault)
	t.is_too_large = true
}

@(private)
unavailable :: proc(t: ^Turn, message: string) {
	t.failure = nil
	t.out = refuse(503, "unavailable", message)
}

@(private)
Error_Body :: struct {
	error:   string,
	message: string,
}

// refuse never fails. In a message a character that cannot be written becomes one that says so.
@(private)
refuse :: proc(status: int, code, message: string) -> Outcome {
	b := strings.builder_make(0, 64 + len(message))
	strings.write_string(&b, `{"error":`)
	write_text(&b, code)
	strings.write_string(&b, `,"message":`)
	write_text(&b, message)
	strings.write_byte(&b, '}')
	return {status = status, response = strings.to_string(b)}
}
