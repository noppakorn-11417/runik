// The framework inside the sandbox. It holds no data and decides nothing: every word becomes a question to
// the host, sandbox.odin, which checks it against the contract. After every turn the host puts the memory
// back as it was before, so nothing in here is cleaned up and nothing survives.
#+build freestanding
package runik

import "base:intrinsics"
import "base:runtime"
import "core:reflect"

// The only way out.
foreign import host "runik"

@(default_calling_convention = "c")
foreign host {
	// ask_host puts a question and returns the size of the answer, 0 when there is none.
	@(link_name = "ask")
	ask_host :: proc(question: ^Question) -> int ---
	// take_answer has the last answer written to an address.
	@(link_name = "take")
	take_answer :: proc(to: rawptr) ---
}

App :: struct {
	is_ready:    bool, // the contract has been read
	tables:      [dynamic]typeid, // in the order of the contract
	data:        [dynamic]typeid, // of @data, in that order too
	routes:      [dynamic]Operation, // in that order too
	fingerprint: u64,
	kept:        int, // where the memory ends that the contract still needs
	desk:        ^Desk, // of every turn. Before the first one it is somewhere else
}

// Operation is what is needed in here of a Route. The host copies all of it back after every turn, so it is no more than
// a turn looks at.
@(private)
Operation :: struct {
	pattern:         string,
	call:            proc(t: ^Turn, handler, caps, input: rawptr),
	handler:         rawptr,
	caps:            typeid,
	input:           typeid,
	data:            typeid,
	caller:          typeid,
	caller_at:       uintptr,
	state:           typeid,
	state_at:        uintptr,
	operation_at:    uintptr,
	gifts:           []Gift,
	is_step:         bool,
	is_look_up:      bool,
	knows_operation: bool,
}

@(private)
this_app: App

@(private)
Turn :: struct {
	next: ^Start, // what runs after this, nil when nothing does
}

// A Cap has room for this. In here nothing looks at it: a question says which table it is about.
@(private)
Table :: struct {}

@(private)
Page :: struct {}

@(private)
Limit :: struct {}

@(private)
Shape :: struct {}

// run is called once when an instance is new, to read the contract, and then once for every turn. A turn may have steps
// before its handler and after it: the host says what comes next, until nothing is left.
run :: proc "contextless" (contract: proc(app: ^App)) {
	context = runtime.default_context()
	context.allocator = {take_memory, nil}
	context.temp_allocator = context.allocator
	context.assertion_failure_proc = crash
	context.logger = {log_to_host, nil, .Debug, {}}
	context.random_generator = {chance_from_host, nil}
	if this_app.is_ready {
		start := &this_app.desk.start
		if this_app.desk.free == 0 { // the input had no room
			this_app.desk.free = int(uintptr(this_app.desk)) + size_of(Desk)
			this_app.desk.end = intrinsics.wasm_memory_size(0) * PAGE
			start = answer(Start, {verb = .Start})
		}
		for start != nil {
			start = perform(&this_app.routes[start.operation], start)
		}
		return
	}

	first := Desk {
		free = int(uintptr(&__heap_base)),
		end  = intrinsics.wasm_memory_size(0) * PAGE,
	}
	this_app.desk = &first
	assert(answer(Start, {verb = .Start}).operation == DESCRIBE)
	#force_no_inline runtime._startup_runtime()
	this_app.kept = first.free
	contract(&this_app)
	this_app.is_ready = true
	// Every turn has its desk on a page behind all of this, and always some room there.
	desk := (first.free + DESK_PAGE - 1) &~ (DESK_PAGE - 1)
	if missing := desk + PAGE - first.end; missing > 0 {
		assert(intrinsics.wasm_memory_grow(0, uintptr(missing + PAGE - 1) / PAGE) >= 0, OUT_OF_MEMORY)
	}
	described := Question{verb = .Describe, value = this_app.fingerprint, limit = int(uintptr(&__global_base)), used = u64(desk)}
	when DEV {
		// The list is only for this question. Memory that is not zero after it would be copied before every turn.
		before := first.free
		types := types_of_app()
		described.id = Id(address_of(&types))
		this_app.desk = (^Desk)(uintptr(desk))
		ask_host(&described)
		runtime.mem_zero(rawptr(uintptr(before)), first.free - before)
	} else {
		this_app.desk = (^Desk)(uintptr(desk))
		ask_host(&described)
	}
}

when DEV {
	// types_of_app lists every type that the package of the app declares, for the program of ./dev.
	@(private)
	types_of_app :: proc() -> []Type_Seen {
		app := type_info_of(this_app.routes[0].caps).variant.(^runtime.Type_Info_Named).pkg
		types: [dynamic]Type_Seen
		for type in runtime.type_table {
			if type == nil {
				continue
			}
			if named, is_named := type.variant.(^runtime.Type_Info_Named); is_named && named.pkg == app {
				append(&types, Type_Seen{transmute(u64)type.id, mix_of(type), named.name})
			}
		}
		return types[:]
	}
}

@(private)
add_table :: proc(app: ^App, name: string, row_type: typeid, loc: runtime.Source_Code_Location) {
	append(&app.tables, row_type)
	mix_table(&app.fingerprint, name, row_type)
	app.kept = app.desk.free
}

@(private)
add_data :: proc(app: ^App, name: string, row_type: typeid, loc: runtime.Source_Code_Location) {
	append(&app.data, row_type)
	mix_table(&app.fingerprint, name, row_type)
	app.kept = app.desk.free
}

// add_token does nothing in here: a handler gets who is calling, and nothing of the token.
@(private)
add_token :: proc(app: ^App, caller: typeid, life: string, loc: runtime.Source_Code_Location) {}

@(private)
add_index :: proc(app: ^App, row_type: typeid, fields: []string, is_unique: bool, taken: typeid, status: int, loc: runtime.Source_Code_Location) {
	mix_fields(&app.fingerprint, "unique" if is_unique else "index", row_type, fields)
}

@(private)
add_route :: proc(app: ^App, route: Route) {
	r := route
	find_gifts(&r, app.routes[:]) // the host has complained already when one is lost
	mix_route(&app.fingerprint, &r)
	gifts: [64]Gift
	count := copy(gifts[:], r.gifts[:])
	assert(count == len(r.gifts), "too many steps before an operation")
	// What has been added to memory since the last one is the lists of this Route, and nobody needs those any more.
	runtime.mem_zero(rawptr(uintptr(app.kept)), app.desk.free - app.kept)
	app.desk.free = app.kept
	append(&app.routes, Operation {
		pattern         = r.pattern,
		call            = r.call,
		handler         = r.handler,
		caps            = r.caps,
		input           = r.input,
		data            = r.data,
		caller          = r.caller,
		caller_at       = r.caller_at,
		state           = r.state,
		state_at        = r.state_at,
		operation_at    = r.operation_at,
		is_step         = r.is_step,
		is_look_up      = r.is_look_up,
		knows_operation = r.knows_operation,
	})
	if count > 0 {
		o := &app.routes[len(app.routes) - 1]
		o.gifts = make([]Gift, count)
		copy(o.gifts, gifts[:count])
	}
	app.kept = app.desk.free
}

@(private)
perform :: proc(r: ^Operation, start: ^Start) -> (next: ^Start) {
	caps_type := type_info_of(r.caps)
	caps, _ := runtime.mem_alloc(caps_type.size, caps_type.align)
	fields := runtime.type_info_base(caps_type).variant.(^runtime.Type_Info_Struct)
	for i in 0 ..< fields.field_count {
		if fields.types[i].id == Time {
			(^Time)(&caps[fields.offsets[i]])^ = start.now
		}
	}
	if r.caller != nil {
		runtime.mem_copy_non_overlapping(&caps[r.caller_at], answer(byte, {verb = .Caller}), type_info_of(r.caller).size)
	}
	if r.state != nil {
		runtime.mem_copy_non_overlapping(&caps[r.state_at], answer(byte, {verb = .State}), type_info_of(r.state).size)
	}
	if r.knows_operation {
		(^string)(&caps[r.operation_at])^ = this_app.routes[start.whole].pattern
	}
	for gift in r.gifts {
		runtime.mem_copy_non_overlapping(&caps[fields.offsets[gift.field]], answer(byte, {verb = .Gift, limit = gift.step}), fields.types[gift.field].size)
	}
	input: rawptr
	if r.input != nil {
		input = rawptr(uintptr(start.input)) if start.input != 0 else answer(byte, {verb = .Input})
	}
	when MISTAKES {
		switched_on = answer(int, {verb = .Mistake})^
	}
	t: Turn
	r.call(&t, r.handler, raw_data(caps), input)
	return t.next
}

// finish hands over the results of the handler, or of a step. What they point at is still in this memory.
@(private)
finish :: proc(t: ^Turn, results: ..any) {
	done := Finish {
		frames = address_of(t),
		used   = u64(this_app.desk.free),
	}
	for result in results {
		if !is_failure(result.id) {
			done.data = address_of(result.data)
		} else if done.failure = int(reflect.get_union_variant_raw_tag(result)); done.failure > 0 {
			done.message = (^string)(result.data)^
		}
	}
	when MISTAKES {
		ask_host(&Question{verb = .Passed, value = address_of(&passed)})
	}
	t.next = answer(Start, {verb = .Finish, value = address_of(&done)})
}

// tools/mistakes writes calls of these three into a copy of the handlers. A real handler cannot use them,
// because they are not in vocabulary.txt and only there with MISTAKES.
when MISTAKES {
	mistake :: #force_inline proc "contextless" (number: int) -> bool {
		passed[number / 64] |= 1 << uint(number % 64)
		return number == switched_on
	}

	forget :: proc "contextless" (is_forgotten: bool, value: Maybe($T)) -> Maybe(T) {
		return nil if is_forgotten else value
	}

	// ignore stands between a call and its `or_return`. What the call says went wrong is gone after it.
	ignore :: proc {
		ignore_alone,
		ignore_after_one,
		ignore_after_two,
	}

	@(private)
	ignore_alone :: proc "contextless" (is_ignored: bool, err: $E) -> E {
		when intrinsics.type_is_boolean(E) {
			return err || E(is_ignored)
		} else {
			return {} if is_ignored else err
		}
	}

	@(private)
	ignore_after_one :: proc "contextless" (is_ignored: bool, a: $A, err: $E) -> (A, E) {
		return a, ignore_alone(is_ignored, err)
	}

	@(private)
	ignore_after_two :: proc "contextless" (is_ignored: bool, a: $A, b: $B, err: $E) -> (A, B, E) {
		return a, b, ignore_alone(is_ignored, err)
	}

	@(private)
	switched_on: int // the number of a mistake, or 0
	@(private)
	passed: Passed
}

// ask is how a word reaches the database from in here. tables.odin has the other one. When the answer is not
// there yet, the host stops the turn here, and runs it again from the start when it is.
@(private)
ask :: proc(cap: ^Cap($Row, $Key, $Allowed, $Error), question: Question) -> []Row {
	question := question
	question.used = u64(this_app.desk.free)
	question.table = number_of(Row)
	rows := answer([]Row, question)
	return rows^ if rows != nil else nil
}

// ask_to_create is how runik.create and create_many reach the database from in here. Only the ids come back: the rows are here
// already, and a large one would not fit twice.
@(private)
ask_to_create :: proc(cap: ^Cap($Row, $Key, $Allowed, $Error), rows: []Row) {
	ids := answer([]Id, {verb = .Create, table = number_of(Row), value = address_of(raw_data(rows)), limit = len(rows), used = u64(this_app.desk.free)})
	for id, i in ids^ {
		rows[i].id = Key(id)
	}
}

// number_of finds a table by the type of its rows. Those of @data count from -1 down, and the host answers for them itself.
@(private)
number_of :: proc(row: typeid) -> (number: int) {
	for row_type, i in this_app.tables {
		if row_type == row {
			number = i
		}
	}
	for row_type, i in this_app.data {
		if row_type == row {
			number = -1 - i
		}
	}
	return
}

// ask_sql is how query, query_one and execute reach the host from in here. The host has the text of the SQL,
// and knows it by its hash.
@(private)
ask_sql :: proc(sql: ^Sql($Allowed, $Error), key: u64, $Row: typeid, wants: Wants, values: []any) -> []Row {
	list := make([]Sql_Value, len(values))
	for value, i in values {
		list[i] = {transmute(u64)value.id, address_of(value.data)}
	}
	about := Sql_Question {
		query  = key,
		row    = transmute(u64)typeid_of(Row),
		values = list,
		wants  = wants,
		used   = u64(this_app.desk.free),
	}
	rows := answer([]Row, {verb = .Query, value = address_of(&about)})
	return rows^ if rows != nil else nil
}

// ask_to_wait is how runik.wait reaches the host from in here. When the time has not passed yet, the host stops
// the turn here, and runs it again from the start when it has.
@(private)
ask_to_wait :: proc(w: ^Wait, duration: Time) {
	ask_host(&Question{verb = .Wait, limit = int(duration), used = u64(this_app.desk.free)})
}

// ask_to_tell is how runik.tell reaches the host from in here.
@(private)
ask_to_tell :: proc(to: ^Tell($What), what: ^What) {
	ask_host(&Question{verb = .Tell, id = Id(transmute(i64)typeid_of(What)), value = address_of(what), used = u64(this_app.desk.free)})
}

// ask_of_password is how runik.hash and runik.fits reach the host from in here. When nobody has worked out the hash yet,
// the host stops the turn here, and runs it again from the start when it is there.
@(private)
ask_of_password :: proc(passwords: ^Passwords($Error), verb: Verb, hash: Password, text: string) -> (made: Password, is_right: bool) {
	asked := Password_Question{string(hash), text}
	said := answer(Password_Answer, {verb = verb, value = address_of(&asked), used = u64(this_app.desk.free)})
	return Password(said.made), said.is_right
}

// queries and pages do nothing in here: the host has the SQL and the HTML of the app.
queries :: proc(app: ^App, files: []runtime.Load_Directory_File) {}
pages :: proc(app: ^App, files: []runtime.Load_Directory_File) {}

// answer asks, and returns what came back: a T, with everything it points at behind it.
@(private)
answer :: proc($T: typeid, question: Question) -> ^T {
	question := question
	size := ask_host(&question)
	if size == 0 {
		return nil
	}
	room, _ := runtime.mem_alloc_non_zeroed(size, 8)
	take_answer(raw_data(room))
	return (^T)(raw_data(room))
}

// log_to_host is context.logger in here. The host keeps the lines until the turn is over.
@(private)
log_to_host :: proc(_: rawptr, level: runtime.Logger_Level, text: string, _: runtime.Logger_Options, location := #caller_location) {
	line := Log_Line{level, text, location.file_path, int(location.line)}
	ask_host(&Question{verb = .Log, value = address_of(&line)})
}

// chance is the generator of the turn. It gets its seed from the host the first time a handler wants a number,
// and that is the same seed again when the handler starts again.
@(private)
chance_from_host :: proc(_: rawptr, mode: runtime.Random_Generator_Mode, p: []byte) {
	desk := this_app.desk
	if desk.chance == 0 {
		chance := new(runtime.Default_Random_State)
		runtime.default_random_generator_proc(chance, .Reset, answer(Seed, {verb = .Seed})[:])
		desk.chance = address_of(chance)
	}
	runtime.default_random_generator_proc(rawptr(uintptr(desk.chance)), mode, p)
}

// crash is what a failed bounds check or assertion of the handler comes to.
@(private)
crash :: proc(prefix, message: string, loc: runtime.Source_Code_Location) -> ! {
	report := Crash{prefix, message, loc.file_path, int(loc.line)}
	ask_host(&Question{verb = .Crash, value = address_of(&report)}) // the host does not come back from this
	intrinsics.trap()
}

@(private)
PAGE :: 64 * 1024

// The linker puts these where the data of the module begins and where it ends. The stack is below it.
foreign {
	@(private)
	__global_base: byte
	@(private)
	__heap_base:   byte
}

// take_memory only moves forward. The host wipes all of it when the turn is over.
@(private)
take_memory :: proc(_: rawptr, mode: runtime.Allocator_Mode, size, alignment: int, old_memory: rawptr, old_size: int, loc := #caller_location) -> ([]byte, runtime.Allocator_Error) {
	#partial switch mode {
	case .Free, .Free_All:
		return nil, nil
	case .Alloc, .Alloc_Non_Zeroed, .Resize, .Resize_Non_Zeroed:
		if size <= old_size {
			return ([^]byte)(old_memory)[:size], nil
		}
		desk := this_app.desk
		at := int(uintptr(old_memory))
		if old_memory == nil || at + old_size != desk.free {
			at = (desk.free + alignment - 1) &~ (alignment - 1)
		}
		if missing := at + size - desk.end; missing > 0 {
			// Asking the host is slow, so it is better to ask for more than this.
			pages := uintptr((missing + PAGE - 1) / PAGE)
			if intrinsics.wasm_memory_grow(0, max(pages, 16)) >= 0 {
				pages = max(pages, 16)
			} else if intrinsics.wasm_memory_grow(0, pages) < 0 {
				crash(OUT_OF_MEMORY, "", loc)
			}
			desk.end += int(pages) * PAGE
		}
		desk.free = at + size
		if old_memory != nil && at != int(uintptr(old_memory)) {
			runtime.mem_copy_non_overlapping(rawptr(uintptr(at)), old_memory, old_size)
		}
		return ([^]byte)(uintptr(at))[:size], nil
	}
	return nil, .Mode_Not_Implemented
}
