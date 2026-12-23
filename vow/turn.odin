package vow

import "base:runtime"
import "core:fmt"
import "core:mem"
import "core:os"
import "core:reflect"
import "core:strings"
import "core:sync"

App :: struct {
	routes:       []Route,
	tables:       [dynamic]^Rows,
	memory:       runtime.Allocator, // of the store
	writer:       sync.Mutex, // held by the one turn that may write, until its change is saved and applied
	lock:         sync.RW_Mutex, // of the rows: shared while a handler reads, exclusive while they change
	database:     Database, // takes the place of the journal file when it has a url
	journal:      ^os.File, // nil keeps no journal
	journal_end:  i64,
	journal_lock: sync.Mutex, // turns that only read write their lines at the same time
	check_purity: bool,
}

Outcome :: struct {
	status:   int,
	response: string, // JSON, empty when the handler gives no body
	inputs:   string, // JSON of what the framework supplied besides the request
	effects:  []string, // "put Note {...}" or "del Note 3"
	fault:    string, // set when the handler broke a rule of the framework
}

// Inputs is everything a handler gets that is not in the request. Replay needs it to be exact.
@(private)
Inputs :: struct {
	fresh: map[string]Id `json:"fresh,omitempty"`,
}

@(private)
Turn :: struct {
	app:     ^App,
	route:   ^Route,
	text:    string, // the request as JSON
	request: rawptr, // the request as the struct the handler takes
	inputs:  Inputs,
	effects: [dynamic]Effect,
	out:     Outcome,
}

// open checks every signature, then loads the state from `store`: a postgres:// URL or the path of a
// journal file. Without either the state lives in memory only. The rows use context.allocator.
open :: proc(app: ^App, routes: []Route, store := "") -> (problem: string) {
	app.routes = routes
	app.memory = context.allocator
	app.tables.allocator = context.allocator
	for &r, i in routes {
		problem = settle(&r)
		for side in r.needs {
			if problem == "" && (side.kind == .Read || side.kind == .Fresh) {
				problem = add_table(app, side)
			}
		}
		for side in r.gives {
			if problem == "" && (side.kind == .Put || side.kind == .Del) {
				problem = add_table(app, side)
			}
		}
		for earlier in routes[:i] {
			if problem == "" && collide(earlier, r) {
				problem = fmt.aprintf("it matches the same requests as %s", earlier.pattern)
			}
		}
		if problem != "" {
			return fmt.aprintf("%v %s: %s", r.loc, r.pattern, problem)
		}
	}
	switch {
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
	for rows in app.tables {
		for entry in rows.list {
			free_row(rows, entry.row)
		}
		delete(rows.list)
		free(rows)
	}
	delete(app.tables)
	os.close(app.journal)
	disconnect(&app.database)
}

// call finds the route for a request and runs one turn.
// The outcome lives in context.allocator, which is the memory of the turn.
call :: proc(app: ^App, method, target, body: string) -> (out: Outcome, r: ^Route) {
	context.temp_allocator = context.allocator

	path, _, query := strings.partition(target, "?")
	path_exists: bool
	r, path_exists = match(app.routes, method, path)
	if r == nil {
		if path_exists {
			return refuse(405, "Method_Not_Allowed", method), nil
		}
		return refuse(404, "Not_Found", "no such route"), nil
	}
	request, problem := bind(r, path, query, body)
	if problem != "" {
		return refuse(400, "Invalid", problem), r
	}
	return turn(app, r, request), r
}

// match picks the route for a path. Where two fit, the one with the earlier fixed segment wins.
@(private)
match :: proc(routes: []Route, method, path: string) -> (best: ^Route, path_exists: bool) {
	best_shape: u64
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
		path_exists ||= fits
		if fits && r.method == method && (best == nil || shape < best_shape) {
			best, best_shape = &r, shape
		}
	}
	return
}

// turn is the one seam. HTTP, tests, examples and replay all come through here:
//
//	(state, route, request, inputs) -> (status, response, effects)
//
// Replay passes the inputs it recorded. Such a turn is neither journaled nor applied.
@(private)
turn :: proc(app: ^App, r: ^Route, request: rawptr, recorded: Maybe(Inputs) = nil) -> Outcome {
	t := Turn {
		app     = app,
		route   = r,
		request = request,
	}
	t.text, _ = to_json({request, request_type(r).id})

	if r.writes {
		sync.lock(&app.writer)
	}
	defer if r.writes {
		sync.unlock(&app.writer)
	}
	has_database := app.database.url != ""
	if r.writes && app.database.lost {
		if problem := connect(app); problem != "" {
			fmt.eprintln("vow: still without the database:", problem)
			return refuse(503, "Unavailable", "the database cannot be reached")
		}
	}

	replaying: bool
	{
		sync.shared_guard(&app.lock)
		if t.inputs, replaying = recorded.?; !replaying {
			for side in r.needs {
				if side.kind == .Fresh {
					rows := rows_of(app, side.type)
					t.inputs.fresh[rows.name] = rows.next
				}
			}
		}
		t.out.inputs, _ = to_json(t.inputs)

		before := dump(app) if app.check_purity else ""
		run_handler(&t)
		if app.check_purity && dump(app) != before {
			fail(&t, "it changed the store without returning an effect")
		}

		// The line of a read goes in the journal file before a write can change what it saw. A database
		// only gets the reads that failed: the rest would cost a trip each, and loading does not need them.
		if !replaying && !r.writes && (!has_database || t.out.fault != "") && !record(&t) {
			return refuse(503, "Unavailable", "the journal cannot be written")
		}
	}
	if replaying || !r.writes {
		return t.out
	}

	// Saving comes first: if it fails, nothing has changed yet. Readers do not wait for the database.
	// They keep seeing the state before this turn, and no other turn can write meanwhile.
	if has_database {
		if refusal, saved := save(&t); !saved {
			return refusal
		}
	}
	sync.guard(&app.lock)
	if !has_database && !record(&t) {
		return refuse(503, "Unavailable", "the journal cannot be written")
	}
	apply(app, t.inputs, t.effects[:])
	return t.out
}

@(private)
run_handler :: proc(t: ^Turn) {
	context.user_ptr = t
	// Odin cannot recover from a failed bounds check, so the process still dies.
	// The journal keeps the request that did it.
	context.assertion_failure_proc = proc(prefix, message: string, loc: runtime.Source_Code_Location) -> ! {
		t := (^Turn)(context.user_ptr)
		fail(t, fmt.aprintf("%s: %s", prefix, message))
		record(t)
		fmt.eprintfln("vow: %s failed on %s %s", t.route.name, t.route.pattern, t.text)
		runtime.default_assertion_failure_proc(prefix, message, loc)
	}
	t.route.call(t, t.route.handler)
}

// finish receives the results of the handler. Rows and text still belong to the turn.
@(private)
finish :: proc(t: ^Turn, results: ..any) {
	for result, i in results {
		if t.route.gives[i].kind == .Refusal {
			if refusal := refusal_kind(reflect.union_variant_typeid(result)); refusal != nil {
				inputs := t.out.inputs
				t.out = refuse(refusal.status, refusal.name, (^string)(result.data)^)
				t.out.inputs = inputs
				return
			}
		}
	}

	t.out.status = 204
	texts: [dynamic]string
	for result, i in results {
		if dangles(result.data, type_info_of(result.id), uintptr(t)) {
			fail(t, fmt.aprintf("result %d holds a slice of the handler's own stack; build it with make or append", i))
			return
		}
		side := t.route.gives[i]
		if side.kind == .Body {
			t.out.status = 200
			ok: bool
			if t.out.response, ok = to_json(result); !ok {
				fail(t, "the response holds a number that is not finite")
				return
			}
		}
		if side.kind != .Put && side.kind != .Del {
			continue
		}

		// Put and Del have one field, so an effect is laid out like its row or its id.
		effects := runtime.Raw_Slice{result.data, 1}
		if side.many {
			effects = (^runtime.Raw_Slice)(result.data)^
		}
		size := type_info_of(side.type).size if side.kind == .Put else size_of(Id)
		for j in 0 ..< effects.len {
			text, fault := add_effect(t, side, rawptr(uintptr(effects.data) + uintptr(j * size)))
			if fault != "" {
				fail(t, fault)
				return
			}
			append(&texts, text)
		}
	}
	t.out.effects = texts[:]
}

// add_effect copies one effect out of the results, which are gone once the handler's call is over.
@(private)
add_effect :: proc(t: ^Turn, side: Side, data: rawptr) -> (text: string, fault: string) {
	rows := rows_of(t.app, side.type)
	if side.kind == .Del {
		id := (^Id)(data)^
		append(&t.effects, Effect{kind = .Del, rows = rows, id = id})
		return fmt.aprintf("del %s %d", rows.name, i64(id)), ""
	}

	size := type_info_of(side.type).size
	row, _ := mem.alloc(size)
	mem.copy(row, data, size)
	id := (^Id)(uintptr(row) + rows.id_at)^
	if id == 0 {
		return "", fmt.aprintf("it returned a vow.Put(%s) without an id", rows.name)
	}
	json_text, ok := to_json({row, side.type})
	if !ok {
		return "", fmt.aprintf("a vow.Put(%s) holds a number that is not finite", rows.name)
	}
	append(&t.effects, Effect{.Put, rows, id, row, json_text})
	return fmt.aprintf("put %s %s", rows.name, json_text), ""
}

// dangles finds slices that point into a frame the handler has already left, such as a literal
// `{a, b}` stored in a field. The compiler warns about most of them, not all. The Turn itself sits
// just above those frames, and a heap address cannot be inside them.
@(private)
dangles :: proc(value: rawptr, type: ^runtime.Type_Info, turn: uintptr) -> bool {
	FRAMES :: 64 * 1024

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

// fail turns the outcome into a 500 with no effects.
@(private)
fail :: proc(t: ^Turn, fault: string) {
	inputs := t.out.inputs
	t.out = refuse(500, "Fault", "the handler failed")
	t.out.inputs = inputs
	t.out.fault = fmt.aprintf("%s: %s", t.route.name, fault)
	clear(&t.effects)
}

@(private)
Refusal_Kind :: struct {
	type:   typeid,
	status: int,
	name:   string,
}

@(private)
refusal_kinds := [?]Refusal_Kind {
	{Invalid, 400, "Invalid"},
	{Forbidden, 403, "Forbidden"},
	{Not_Found, 404, "Not_Found"},
	{Conflict, 409, "Conflict"},
}

@(private)
refusal_kind :: proc(type: typeid) -> ^Refusal_Kind {
	for &kind in refusal_kinds {
		if kind.type == type {
			return &kind
		}
	}
	return nil
}

@(private)
refuse :: proc(status: int, error, message: string) -> Outcome {
	Body :: struct {
		error:   string,
		message: string,
	}
	text, _ := to_json(Body{error, message})
	return {status = status, response = text}
}
