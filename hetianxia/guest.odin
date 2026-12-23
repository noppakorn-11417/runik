// The framework inside the sandbox. It holds no data and decides nothing: every word becomes a question to
// the host, sandbox.odin, which checks it against the contract. An instance of the module lives for one
// turn, so nothing in here is cleaned up and nothing survives.
#+build freestanding
package hetianxia

import "base:intrinsics"
import "base:runtime"
import "core:reflect"

// The only way out.
foreign import host "hetianxia"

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
	start:       Start,
	tables:      [dynamic]typeid, // in the order of the contract
	listed:      int, // operations the contract has gone through
	fingerprint: u64,
}

@(private)
this_app: App

@(private)
Turn :: struct {
	route: ^Route,
}

// A Cap has room for this. In here nothing looks at it: a question says which table it is about.
@(private)
Rows :: struct {}

// run performs the turn that the host has for this instance.
run :: proc "contextless" (contract: proc(app: ^App)) {
	context = runtime.default_context()
	context.allocator = {take_memory, nil}
	context.temp_allocator = context.allocator
	context.assertion_failure_proc = crash
	memory = {uintptr(&__heap_base), uintptr(intrinsics.wasm_memory_size(0)) * PAGE}
	#force_no_inline runtime._startup_runtime()

	this_app.start = answer(Start, {verb = .Start})^
	contract(&this_app)
	if this_app.start.operation == DESCRIBE {
		ask_host(&Question{verb = .Describe, value = this_app.fingerprint})
	}
}

@(private)
add_table :: proc(app: ^App, name: string, row_type: typeid, loc: runtime.Source_Code_Location) {
	append(&app.tables, row_type)
	if app.start.operation == DESCRIBE {
		mix_table(&app.fingerprint, name, row_type)
	}
}

// is_wanted lets `route` skip every operation but the one of this turn.
@(private)
is_wanted :: proc(app: ^App) -> bool {
	app.listed += 1
	return app.listed - 1 == app.start.operation || app.start.operation == DESCRIBE
}

@(private)
add_route :: proc(app: ^App, route: Route) {
	r := route
	if app.start.operation == DESCRIBE {
		mix_route(&app.fingerprint, &r)
		return
	}
	caps_type := type_info_of(r.caps)
	caps, _ := runtime.mem_alloc(caps_type.size, caps_type.align)
	fields := runtime.type_info_base(caps_type).variant.(^runtime.Type_Info_Struct)
	for i in 0 ..< fields.field_count {
		if fields.types[i].id == Time {
			(^Time)(&caps[fields.offsets[i]])^ = app.start.now
		}
	}
	input: rawptr
	if r.input != nil {
		input = answer(byte, {verb = .Input})
	}
	t := Turn{&r}
	r.call(&t, raw_data(caps), input)
}

// finish hands over the results of the handler. What they point at is still in this memory.
@(private)
finish :: proc(t: ^Turn, results: ..any) {
	done := Finish {
		frames = address_of(t),
	}
	for result in results {
		if _, is_error := runtime.type_info_base(type_info_of(result.id)).variant.(^runtime.Type_Info_Union); !is_error {
			done.data = address_of(result.data)
		} else if done.failure = int(reflect.get_union_variant_raw_tag(result)); done.failure > 0 {
			done.message = (^string)(result.data)^
		}
	}
	ask_host(&Question{verb = .Finish, value = address_of(&done)})
}

// ask is how a word reaches the store from in here. store.odin has the other one.
@(private)
ask :: proc(cap: ^Cap($Row, $Allowed), question: Question) -> []Row {
	question := question
	for row_type, i in this_app.tables {
		if row_type == Row {
			question.table = i
		}
	}
	rows := answer([]Row, question)
	return rows^ if rows != nil else nil
}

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

// crash is what a failed bounds check or assertion of the handler comes to.
@(private)
crash :: proc(prefix, message: string, loc: runtime.Source_Code_Location) -> ! {
	report := Crash{prefix, message, loc.file_path, int(loc.line)}
	ask_host(&Question{verb = .Crash, value = address_of(&report)}) // the host does not come back from this
	intrinsics.trap()
}

@(private)
PAGE :: 64 * 1024

@(private)
memory: struct {
	free, end: uintptr,
}

// The linker puts this where the data of the module ends.
foreign {
	@(private)
	__heap_base: byte
}

// take_memory only moves forward. The whole memory goes when the turn is over.
@(private)
take_memory :: proc(_: rawptr, mode: runtime.Allocator_Mode, size, alignment: int, old_memory: rawptr, old_size: int, loc := #caller_location) -> ([]byte, runtime.Allocator_Error) {
	#partial switch mode {
	case .Free, .Free_All:
		return nil, nil
	case .Alloc, .Alloc_Non_Zeroed, .Resize, .Resize_Non_Zeroed:
		if size <= old_size {
			return ([^]byte)(old_memory)[:size], nil
		}
		at := uintptr(old_memory)
		if old_memory == nil || at + uintptr(old_size) != memory.free {
			at = (memory.free + uintptr(alignment - 1)) & ~uintptr(alignment - 1)
		}
		if missing := i64(at) + i64(size) - i64(memory.end); missing > 0 {
			// Asking the host is slow, so it is better to ask for more than this.
			pages := uintptr((missing + PAGE - 1) / PAGE)
			if intrinsics.wasm_memory_grow(0, max(pages, 16)) >= 0 {
				pages = max(pages, 16)
			} else if intrinsics.wasm_memory_grow(0, pages) < 0 {
				crash(OUT_OF_MEMORY, "", loc)
			}
			memory.end += pages * PAGE
		}
		memory.free = at + uintptr(size)
		if old_memory != nil && at != uintptr(old_memory) {
			runtime.mem_copy_non_overlapping(rawptr(at), old_memory, old_size)
		}
		return ([^]byte)(at)[:size], nil
	}
	return nil, .Mode_Not_Implemented
}
