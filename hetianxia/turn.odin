#+build !freestanding
package hetianxia

import "base:runtime"
import "core:fmt"
import "core:os"
import "core:reflect"
import "core:slice"
import "core:strings"
import "core:sync"
import "core:time"

App :: struct {
	routes:       [dynamic]Route,
	tables:       [dynamic]^Rows,
	problem:      string, // the first thing that is wrong with the contract
	fingerprint:  u64, // of the contract, to compare with the one in the sandbox
	sandbox:      Sandbox,
	memory:       runtime.Allocator, // of all of the above and of the rows
	writer:       sync.Mutex, // held by the one turn that may write, until its change is saved and applied
	lock:         sync.RW_Mutex, // of the rows: shared while a handler reads, exclusive while they change
	database:     Database, // takes the place of the journal file when it has a url
	journal:      ^os.File, // nil keeps no journal
	journal_end:  i64,
	journal_lock: sync.Mutex, // turns that only read write their lines at the same time
}

Outcome :: struct {
	status:   int,
	allow:    string, // for a 405: the methods this path does have
	response: string, // JSON, empty when there is no body
	writes:   string, // JSON of what the turn wrote, empty when it wrote nothing
	fault:    string, // set when the handler broke a rule of the framework
	strain:   int, // the largest part of a limit of the sandbox that the turn used, in percent
	now:      Time, // of the turn, as in the journal
}

@(private)
Turn :: struct {
	app:       ^App,
	route:     ^Route,
	now:       Time,
	at:        string, // the line of a story or a journal this turn comes from, empty for a live one
	input:     string, // as JSON
	effects:   [dynamic]Effect, // in the order the handler wrote them
	changed:   map[^Rows][dynamic]Entry, // what each table has now that it did not have before, in id order
	next:      map[^Rows]Id, // of the next new row, for tables this turn already added to
	looked_at: int, // how many rows a find went through
	failure:   typeid, // what the handler failed with, nil when it succeeded
	out:       Outcome,
	attempt:   Attempt,
}

// Attempt is a turn of a handler that may be wrong. Only caught.odin looks at it.
@(private)
Attempt :: struct {
	mistake: int, // the one that is switched on, or 0
	limit:   int, // of work, 0 for the usual one
	work:    int, // that it took
	passed:  ^Passed, // where to put the ones it came by, or nil
}

// open reads the contract, then loads the state from `store`: a postgres:// URL or the path of a journal
// file. Without either the state lives in memory only. With a module, as in the bytes of a .wasm file, the
// handlers run in the sandbox. The app keeps using context.allocator.
open :: proc(app: ^App, contract: proc(app: ^App), store := "", module: []byte = nil) -> (problem: string) {
	app.memory = context.allocator
	app.routes.allocator = context.allocator
	app.tables.allocator = context.allocator
	contract(app)
	if app.problem != "" {
		return app.problem
	}
	when MODULE != "" {
		if module != nil {
			problem = open_sandbox(app, module)
		}
	}
	switch {
	case problem != "":
		return
	case store == "":
		return ""
	case is_database(store):
		app.database.url = store
		return connect(app)
	}
	return restore(app, store)
}

close :: proc(app: ^App) {
	context.allocator = app.memory
	empty(app)
	for rows in app.tables {
		delete(rows.list)
		free(rows)
	}
	delete(app.tables)
	for r in app.routes {
		delete(r.failures)
		delete(r.grants)
	}
	delete(app.routes)
	delete(app.problem)
	when MODULE != "" {
		close_sandbox(&app.sandbox)
	}
	os.close(app.journal)
	disconnect(&app.database)
}

// call answers one request. The outcome lives in context.allocator, which is the memory of the turn.
call :: proc(app: ^App, method, target, body: string) -> (out: Outcome, r: ^Route) {
	context.temp_allocator = context.allocator
	asked, fits := read_request(app, method, target, body)
	switch {
	case !fits:
	case asked.route.writes:
		write_turns(app, {&asked})
	case:
		read_turn(app, &asked)
	}
	return asked.out, asked.route
}

// Asked is a request on its way to an answer.
@(private)
Asked :: struct {
	route:  ^Route,
	input:  rawptr,
	memory: runtime.Allocator, // what the turn allocates from
	out:    Outcome,
}

// read_request finds the operation for a request and puts its input together. When there is none, or the
// input does not fit, it answers at once.
@(private)
read_request :: proc(app: ^App, method, target, body: string) -> (asked: Asked, fits: bool) {
	asked.memory = context.allocator
	path, _, query := strings.partition(target, "?")
	allow: string
	asked.route, allow = match(app.routes[:], method, path)
	if asked.route == nil {
		if allow == "" {
			asked.out = refuse(404, "not_found", "no such route")
			return
		}
		asked.out = refuse(405, "method_not_allowed", method)
		asked.out.allow = allow
		return
	}
	problem: string
	if asked.input, problem = bind(asked.route, path, query, body); problem != "" {
		asked.out = refuse(400, "invalid", problem)
		return
	}
	return asked, true
}

// match picks the route for a path. Where two fit, the one with the earlier fixed segment wins. Without
// one it says which methods the path has.
@(private)
match :: proc(routes: []Route, method, path: string) -> (best: ^Route, allow: string) {
	best_shape: u64
	others: [dynamic; 16]string
	for &r in routes {
		names, values := r.path, path
		shape: u64 // one bit per segment, set for a parameter
		fits := strings.count(names, "/") == strings.count(values, "/")
		for name in strings.split_iterator(&names, "/") {
			value, _ := strings.split_iterator(&values, "/")
			is_param := strings.has_prefix(name, ":")
			shape = shape << 1 | u64(is_param)
			fits &&= value != "" if is_param else value == name
		}
		switch {
		case !fits:
		case r.method != method:
			if !slice.contains(others[:], r.method) {
				append(&others, r.method)
			}
		case best == nil || shape < best_shape:
			best, best_shape = &r, shape
		}
	}
	if best == nil && len(others) > 0 {
		allow = strings.join(others[:], ", ")
	}
	return
}

// read_turn performs a request that cannot change anything. Any number of them run at the same time.
@(private)
read_turn :: proc(app: ^App, asked: ^Asked) {
	t := Turn {
		app   = app,
		route = asked.route,
		now   = time_now(),
	}
	sync.shared_guard(&app.lock)
	perform(&t, asked.input)
	t.out.now = t.now
	asked.out = t.out

	// The line of a read goes in the journal file before a write can change what it saw. A database only
	// gets the reads that failed: the rest would cost a trip each, and loading does not need them.
	if (app.database.url == "" || t.out.fault != "") && !record(app, {t}) {
		asked.out = refuse(503, "unavailable", "the journal cannot be written")
	}
}

// Turns that wait to be saved together take no longer than this, or the first would wait for the last.
@(private = "file")
TOGETHER_FOR :: 5 * time.Millisecond
@(private = "file")
TOGETHER_BYTES :: 16 * 1024 * 1024

// write_turns performs requests that may change something, one after the other, and saves them together:
// to save takes longer than to perform, and saving many takes hardly longer than saving one. Each sees what
// the ones before it wrote. Nobody else does, and nobody gets an answer, before all of it is saved.
//
// It returns how many it answered, from the first. That is not all of them when they take too long.
@(private)
write_turns :: proc(app: ^App, asked: []^Asked) -> (done: int) {
	sync.guard(&app.writer)
	return write_while_alone(app, asked)
}

@(private = "file")
write_while_alone :: proc(app: ^App, asked: []^Asked) -> (done: int) {
	answer_all :: proc(asked: []^Asked, message: string) -> int {
		for one in asked {
			context.allocator = one.memory
			one.out = refuse(503, "unavailable", message)
		}
		return len(asked)
	}

	if app.database.lost {
		if problem := connect(app); problem != "" {
			fmt.eprintln("hetianxia: still without the database:", problem)
			return answer_all(asked, "the database cannot be reached")
		}
	}

	turns := make([]Turn, len(asked))
	begun := time.tick_now()
	bytes := 0
	latest: ^Turn // that succeeded
	{
		sync.shared_guard(&app.lock)
		for one in asked {
			t := &turns[done]
			done += 1
			context.allocator, context.temp_allocator = one.memory, one.memory
			t^ = {
				app   = app,
				route = one.route,
				now   = time_now(),
			}
			go_on_from(t, latest)
			perform(t, one.input)
			t.out.now = t.now
			if t.out.fault == "" && t.failure == nil {
				latest = t
			}
			bytes += len(t.input) + len(t.out.response) + len(t.out.writes)
			if bytes > TOGETHER_BYTES || time.tick_since(begun) > TOGETHER_FOR {
				break
			}
		}
	}
	turns = turns[:done]

	// Saving comes first: if it fails, nothing has changed yet. Readers do not wait for the database.
	// They keep seeing the state before these turns, and no other turn can write meanwhile.
	if app.database.url != "" {
		switch save(app, turns, latest) {
		case .Saved:
		case .Lost:
			return answer_all(asked[:done], "the database did not answer, so the change may not be saved")
		case .Refused:
			if done == 1 {
				return answer_all(asked[:1], "the database refused the change")
			}
			// One of them is to blame. The others may have built on it, so each starts again, on its own.
			for i in 0 ..< done {
				write_while_alone(app, asked[i:][:1])
			}
			return
		}
	}
	sync.guard(&app.lock)
	if app.database.url == "" && !record(app, turns) {
		return answer_all(asked[:done], "the journal cannot be written")
	}
	for &t, i in turns {
		apply(app, t.effects[:])
		asked[i].out = t.out
	}
	return
}

// go_on_from lets a turn start where another one ended that is not saved yet.
@(private = "file")
go_on_from :: proc(t, before: ^Turn) {
	if before == nil {
		return
	}
	for rows, changed in before.changed {
		t.changed[rows] = slice.clone_to_dynamic(changed[:])
	}
	for rows, id in before.next {
		t.next[rows] = id
	}
}

// perform is the one seam. HTTP, tests, stories and replay all come through here:
//
//	(state, now, operation, input) -> (status, response, writes)
//
// It leaves the state alone. Everything the handler did is in the turn.
@(private)
perform :: proc(t: ^Turn, input: rawptr) {
	t.input, _ = to_json({input, request_type(t.route).id})
	when MODULE != "" {
		if t.app.sandbox.ready != nil {
			perform_in_sandbox(t, input)
			return
		}
	}
	caps := new_value(type_info_of(t.route.caps))
	for grant in t.route.grants {
		Raw_Cap :: struct {
			turn: ^Turn,
			rows: ^Rows,
		}
		at := uintptr(caps) + grant.at
		if grant.rows == nil {
			(^Time)(at)^ = t.now
		} else {
			(^Raw_Cap)(at)^ = {t, grant.rows}
		}
	}

	context.user_ptr = t
	// Odin cannot recover from a failed bounds check, so without the sandbox the process still dies.
	// The journal keeps the request that did it.
	context.assertion_failure_proc = proc(prefix, message: string, loc: runtime.Source_Code_Location) -> ! {
		t := (^Turn)(context.user_ptr)
		fail(t, fmt.aprintf("%s: %s", prefix, message))
		if t.at == "" {
			record(t.app, {t^})
		} else {
			fmt.eprintf("%s: ", t.at)
		}
		fmt.eprintfln("%s crashed on %s %s", t.route.name, t.route.pattern, t.input)
		runtime.default_assertion_failure_proc(prefix, message, loc)
	}
	t.route.call(t, caps, input)
}

// finish receives the results of a handler in this program. What they point at still belongs to the turn.
@(private)
finish :: proc(t: ^Turn, results: ..any) {
	data: rawptr
	failure: int
	message: string
	for result in results {
		type := type_info_of(result.id)
		if _, is_error := runtime.type_info_base(type).variant.(^runtime.Type_Info_Union); is_error {
			if failure = int(reflect.get_union_variant_raw_tag(result)); failure > 0 {
				message = (^string)(result.data)^
			}
		} else if data = result.data; dangles(data, type, uintptr(t)) {
			fail(t, DANGLING)
		}
	}
	conclude(t, data, failure, message)
}

@(private)
DANGLING :: "the response holds a slice of the handler's own stack; build it with make or append"

// conclude turns what a handler returned into the outcome of the turn. `failure` counts the failures of the
// operation from 1, and is 0 when it succeeded.
@(private)
conclude :: proc(t: ^Turn, data: rawptr, failure: int, message: string) {
	if t.out.fault != "" {
		clear(&t.effects) // the handler went on after a fault
		return
	}
	if failure > 0 {
		kind := t.route.failures[failure - 1]
		t.failure = kind.type
		t.out = refuse(kind.status, code_of(kind.type), message)
		clear(&t.effects)
		return
	}
	t.out.status = 204
	if data != nil {
		ok: bool
		if t.out.response, ok = to_json({data, t.route.data}); !ok {
			fail(t, "the response holds " + UNWRITABLE)
			return
		}
		t.out.status = 200
	}

	for &effect in t.effects {
		if effect.row == nil {
			continue
		}
		ok: bool
		if effect.json, ok = to_json({effect.row, effect.rows.type}); !ok {
			fail(t, fmt.aprintf("a row of %s holds " + UNWRITABLE, effect.rows.name))
			return
		}
	}
	t.out.writes = write_effects(t.effects[:])
}

@(private)
UNWRITABLE :: "something that could not be read back: a number or a time that JSON does not have, an enum value without a name, or a text that is not UTF-8 or has a zero in it"

@(private)
FRAMES :: 64 * 1024

// dangles finds slices that point into a frame the handler has already left, such as a literal
// `{a, b}` stored in a field. The compiler warns about most of them, not all. The Turn itself sits
// just above those frames, and a heap address cannot be inside them.
@(private)
dangles :: proc(value: rawptr, type: ^runtime.Type_Info, turn: uintptr) -> bool {
	#partial switch t in runtime.type_info_base(type).variant {
	case ^runtime.Type_Info_Slice:
		elements := (^runtime.Raw_Slice)(value)
		if elements.len == 0 {
			return false
		}
		if turn - uintptr(elements.data) < FRAMES {
			return true
		}
		for i in 0 ..< elements.len {
			if dangles(rawptr(uintptr(elements.data) + uintptr(i * t.elem_size)), t.elem, turn) {
				return true
			}
		}
	case ^runtime.Type_Info_Union:
		return has_value(value, type) && dangles(value, t.variants[0], turn)
	case ^runtime.Type_Info_Struct:
		for i in 0 ..< t.field_count {
			if dangles(rawptr(uintptr(value) + t.offsets[i]), t.types[i], turn) {
				return true
			}
		}
	}
	return false
}

// fail turns the outcome into a 500 that wrote nothing.
@(private)
fail :: proc(t: ^Turn, fault: string) {
	t.out = refuse(500, "fault", "the handler failed")
	t.out.fault = fmt.aprintf("%s: %s", t.route.name, fault)
	clear(&t.effects)
	clear(&t.changed) // a handler in this program goes on, and must not find what is gone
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
