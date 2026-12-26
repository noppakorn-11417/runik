#+build !freestanding
package runik

import "base:intrinsics"
import "base:runtime"
import "core:fmt"
import "core:mem"
import "core:os"
import "core:reflect"
import "core:slice"
import "core:strings"
import "core:sync"
import "core:sys/posix"
import "wasmtime"

// The sandbox runs the handlers of an app inside a WebAssembly module. A handler that crashes, never ends
// or takes too much memory fails its own request, and the program goes on. Every turn starts with the same
// memory, so a handler cannot remember anything either.
//
// The module is the same source built for freestanding_wasm64p32. There `int` is as wide as here and plain
// data lies in memory the same way, except that a pointer is an offset into the memory of the instance. So
// values cross as they are: this side copies them, moves the pointers, and trusts none of what comes out.

// MODULE is the path of the module. A program built with it has the module inside and runs its handlers
// there. Without it they run natively, which is for debugging and for AddressSanitizer.
MODULE :: #config(RUNIK_MODULE, "")

// WORK_LIMIT is what a handler may do from its first line to its last, in instructions of the module, more or
// less. A loop that does not end is stopped after a tenth of a second. A handler that only looks through what
// it read runs out of memory before it runs out of this.
@(private)
WORK_LIMIT :: 200_000_000

// A handler starts again after each answer that it had to wait for, and does once more what it did before. All
// the starts of a turn together may do so many times as much as one. That is enough to ask as often as a
// handler may, and it keeps a request from holding a processor for minutes.
@(private = "file")
ALL_STARTS :: 5

// When an instance is thrown away, the pool wipes this much of it itself. It has the kernel replace the
// rest, which interrupts every other core.
@(private = "file")
POOL_WIPES :: 320 * mem.Kilobyte

// A turn starts with the first of these sizes of the stack, and only that is wiped after it. A handler that needs more
// runs again with the next one, up to all that there is, and every later turn of its operation starts with that. Those of
// the example apps need 600 to 1,400 bytes.
@(private = "file", rodata)
STACKS := [?]int{1536, 4 * mem.Kilobyte, max(int)}

// What a turn that wrote into the constants of the module fails with.
@(private = "file")
WROTE_CONSTANTS :: "it writes into the constants of its module"

// An instance that handed out more memory than this in a turn is thrown away.
@(private = "file")
MOST_KEPT :: 1 * mem.Megabyte

// What a question costs the handler, because the work for it is done here, at every start again.
@(private = "file")
WORK_OF_ASKING :: 200
@(private = "file")
BYTES_FOR_ONE_WORK :: 4 // of what goes in and comes out

@(private)
Sandbox :: struct {
	engine:  ^wasmtime.Engine,
	ready:   ^wasmtime.Instance_Pre, // the module, compiled and linked. nil runs handlers natively
	data_at: int, // where the data of the module begins in its memory. Below it is the stack
	data:    []byte, // that data, as it is when an instance is ready for a turn. All other memory is zero
	fixed:   [2]int, // the pages between these addresses hold only constants, see fixed_pages. Empty when none do
	heap_at: int, // where the memory that a turn is given begins, with its desk
	idle:    [64]^Room, // that no thread keeps for itself, see `mine`
	rooms:   int, // so many there are
}

// Room is one instance of the module. To make one takes longer than most turns, so it is used again once
// its memory is as it was. A room where something went wrong is thrown away.
@(private)
Room :: struct {
	visit:  Visit,
	of:     ^wasmtime.Instance_Pre, // the module, as in Sandbox.ready
	store:  ^wasmtime.Store,
	inside: ^wasmtime.Context,
	turn:   wasmtime.Func,
	base:   [^]byte, // of its memory, which never moves
	size:   int, // of that memory, when it asked for something last. It only grows
	stack:  wasmtime.Global, // how far its stack goes down
	top:    int, // where its stack began in the last run: one of STACKS
	is_at:  int, // what that global holds: `top` after a run to its end. 0 when nobody knows
	constants: [2]int, // Sandbox.fixed, for on_fault
	still:  [2]int, // between these addresses the processor lets nobody write: the pages of the data. See on_fault
	moved:  [32]u32, // those pages all the same, once a turn has written there. They are copied back after every turn
	count:  int, // of them
	trap:   ^wasmtime.Trap, // that has stopped a run before, see trap_to_stop
	seen:   [8]About_Type,
	broken: bool, // something wrote into the constants, see on_fault
}

// Visit is one turn in a room, from its first question to its last.
@(private)
Visit :: struct {
	outside: runtime.Context,
	scratch: Memory, // for answering one question, until the next one
	memory:  wasmtime.Memory,
	using stay: Stay,
}

// Stay is what is known during a visit. Nothing of it is left for the next one.
@(private)
Stay :: struct {
	start:   Start,
	turn:    ^Turn, // nil when the module only describes its contract
	desk:    ^Desk, // where the module has its desk. nil when there was no room for one
	answer:  Answer, // to the last question, until the handler takes it
	given:   int, // bytes that went in
	taken:   int, // bytes of rows and responses that came out
	used:    int, // the end of the memory that was handed out
	work:    int, // what this side has done for it before it ran
	one:     [1]rawptr, // the values of an answer that has one
	strain:  int, // the largest part of a limit that it used, in percent
	is_late: bool, // the starts before this one have left it less than one may do
	is_done: bool,
	lends:   bool, // the texts of what it returns are used while it stands still, so they stay in its memory
	is_deep: bool, // it trapped where it ran out of its stack, or out of its memory in another way
	problem: string, // why this side stopped the handler
	sees:    u64, // the fingerprint of the contract in the module
	heap_at: int, // as the module describes it
}

// Answer is a value for the handler, or a list of rows. Nothing is copied before the handler has room.
@(private)
Answer :: struct {
	type:    ^runtime.Type_Info, // of each value
	values:  []rawptr,
	is_list: bool,
	seen:    ^About_Type, // of the type
	size:    int,
}

// About_Type is what a room has found out about a type of what goes in: every turn of an operation gets the same ones.
@(private)
About_Type :: struct {
	type:    ^runtime.Type_Info,
	texts:   Texts,
	are_all: bool, // they are all that a value points at
}

// A string or a slice in the memory of the module.
@(private = "file")
Slice_Inside :: struct {
	address: u32,
	_:       u32,
	len:     int,
}
#assert(size_of(Slice_Inside) == size_of(runtime.Raw_Slice) && size_of(Slice_Inside) == size_of(runtime.Raw_String))

@(private)
open_sandbox :: proc(app: ^App, module_bytes: []byte) -> (problem: string) {
	s := &app.sandbox
	config := wasmtime.config_new()
	wasmtime.config_consume_fuel_set(config, true)
	wasmtime.config_max_wasm_stack_set(config, 512 * mem.Kilobyte)
	wasmtime.config_concurrency_support_set(config, false)
	// Instances get their memory from a pool. If each one mapped and unmapped its own, that work would
	// queue up in the kernel, and on Linux 12 threads would do less than one. A thread runs one turn at a
	// time, and there are never as many threads as this.
	at_once := u32(16 + 2 * os.get_processor_core_count())
	pool := wasmtime.pooling_allocation_config_new()
	defer wasmtime.pooling_allocation_config_delete(pool)
	wasmtime.pooling_allocation_config_total_core_instances_set(pool, at_once)
	wasmtime.pooling_allocation_config_total_memories_set(pool, at_once)
	wasmtime.pooling_allocation_config_total_tables_set(pool, at_once)
	wasmtime.pooling_allocation_config_max_memory_size_set(pool, MEMORY_LIMIT)
	wasmtime.pooling_allocation_config_linear_memory_keep_resident_set(pool, POOL_WIPES)
	wasmtime.pooling_allocation_config_table_keep_resident_set(pool, POOL_WIPES)
	// With room for every address that 32 bits can name, the module needs no bounds checks: a wrong one
	// lands where nothing is mapped, and traps. This takes addresses, not memory.
	wasmtime.config_memory_reservation_set(config, 4 * mem.Gigabyte)
	wasmtime.config_memory_guard_size_set(config, 32 * mem.Megabyte)
	wasmtime.pooling_allocation_strategy_set(config, pool)
	// A write into the constants of a room has to come to on_fault before wasmtime. On macOS wasmtime would take
	// it through a Mach port of its own, and never ask.
	wasmtime.config_macos_use_mach_ports_set(config, false)
	s.engine = wasmtime.engine_new_with_config(config)
	sync.once_do(&faults.once, take_faults) // after wasmtime, which takes them when it makes an engine

	module: ^wasmtime.Module
	if error := wasmtime.module_new(s.engine, raw_data(module_bytes), len(module_bytes), &module); error != nil {
		return text_of(error)
	}
	defer wasmtime.module_delete(module)

	linker := wasmtime.linker_new(s.engine)
	defer wasmtime.linker_delete(linker)
	define :: proc(linker: ^wasmtime.Linker, name: cstring, returns: []wasmtime.Value_Kind, callback: wasmtime.Callback) {
		types :: proc(kinds: []wasmtime.Value_Kind) -> (list: wasmtime.Value_Types) {
			room: [1]^wasmtime.Value_Type
			for kind, i in kinds {
				room[i] = wasmtime.valtype_new(kind)
			}
			wasmtime.valtype_vec_new(&list, len(kinds), &room[0])
			return
		}
		params, results := types({.I32}), types(returns)
		type := wasmtime.functype_new(&params, &results)
		defer wasmtime.functype_delete(type)
		HERE :: "runik" // as guest.odin calls this side
		wasmtime.linker_define_func_unchecked(linker, HERE, len(HERE), name, len(name), type, callback, nil, nil)
	}
	define(linker, "ask", {.I64}, on_ask)
	define(linker, "take", {}, on_take)
	// A module that wants anything else from outside does not get past this.
	if error := wasmtime.linker_instantiate_pre(linker, module, &s.ready); error != nil {
		return text_of(error)
	}

	room: ^Room
	if room, problem = make_room(s); problem != "" {
		problem = fmt.aprintf("the sandbox does not start: %s", problem)
		close_room(s, room)
		return
	}
	if room.visit.sees != app.fingerprint {
		close_room(s, room)
		return "the module in this program was built from another contract: build it again with ./release"
	}
	s.data_at, s.heap_at = room.visit.used, room.visit.heap_at
	memory := memory_of(room)
	end := len(memory)
	for end > s.data_at && memory[end - 1] == 0 {
		end -= 1
	}
	s.data = slice.clone(memory[s.data_at:end], app.memory)
	if s.fixed = fixed_pages(module_bytes); s.fixed[0] < s.data_at || s.fixed[1] > s.heap_at {
		s.fixed = {}
	}
	fix(s, room)
	put_back(s, room)
	give(s, room)
	return ""
}

// fixed_pages finds the pages that hold only constants: those inside data segments that the compiler made for
// constants, .rodata and .odinti (the types), as the names of the segments in the module say. wasm-ld puts the
// zeros of .bss behind every segment that it writes out, so between two segments there is only padding. Odin
// keeps a constant of a handler there, but what a handler gets of one is a copy: `days := DAYS` is an array on
// its stack. So only a module that was not built from handlers can write there.
@(private = "file")
fixed_pages :: proc(module: []byte) -> (fixed: [2]int) {
	Segment :: struct {
		start, end: int,
		name:       string,
	}
	at := 8 // behind the magic number and the version
	number :: proc(module: []byte, at: ^int) -> int {
		n, shift := 0, uint(0)
		for at^ < len(module) && shift < 64 {
			b := module[at^]
			at^ += 1
			n |= int(b & 0x7f) << shift
			shift += 7
			if b < 0x80 {
				return n
			}
		}
		at^ = len(module) + 1 // past the end, which ends every loop below
		return 0
	}
	segments: [dynamic]Segment
	segments.allocator = context.temp_allocator
	names := make(map[int]string, context.temp_allocator)
	for at < len(module) {
		id := module[at]
		at += 1
		size := number(module, &at)
		end := min(at + size, len(module))
		switch id {
		case 11: // data
			count := number(module, &at) // not in the loop: Odin asks for the bound again in every round
			for _ in 0 ..< count {
				if at >= end {
					break
				}
				flags := number(module, &at)
				if flags == 2 {
					number(module, &at) // the memory, which is always 0
				}
				start := -1
				if flags != 1 {
					// Where it goes has to be a plain number: i32.const, and then the end of the expression.
					if at >= end || module[at] != 0x41 {
						return
					}
					at += 1
					start = int(u32(number(module, &at)))
					if at >= end || module[at] != 0x0b {
						return
					}
					at += 1
				}
				length := number(module, &at)
				append(&segments, Segment{start, start + length, ""})
				at += length
			}
		case 0: // custom
			length := number(module, &at)
			if at + length <= end && string(module[at:][:length]) == "name" {
				at += length
				for at < end {
					kind := module[at]
					at += 1
					part_size := number(module, &at)
					part_end := at + part_size
					if kind == 9 { // the names of data segments
						count := number(module, &at)
						for _ in 0 ..< count {
							index := number(module, &at)
							name_size := number(module, &at)
							if at + name_size <= part_end {
								names[index] = string(module[at:][:name_size])
							}
							at += name_size
						}
					}
					at = part_end
				}
			}
		}
		at = end
	}
	for &segment, i in segments {
		segment.name = names[i]
	}
	slice.sort_by(segments[:], proc(a, b: Segment) -> bool {return a.start < b.start})
	page := int(posix.sysconf(._PAGESIZE))
	for i := 0; i < len(segments); i += 1 {
		is_constant :: proc(s: Segment) -> bool {
			return s.start >= 0 && (s.name == ".rodata" || strings.has_prefix(s.name, ".rodata.") || s.name == ".odinti")
		}
		if !is_constant(segments[i]) {
			continue
		}
		start, end := segments[i].start, segments[i].end
		for i + 1 < len(segments) && is_constant(segments[i + 1]) {
			i += 1
			end = segments[i].end
		}
		start, end = mem.align_forward_int(start, page), mem.align_backward_int(end, page)
		if end - start > fixed[1] - fixed[0] {
			fixed = {start, end}
		}
	}
	return
}

// fix has the processor keep all whole pages below the desk of a room read-only. Nothing changes there in a turn, unless the
// app has a variable of its own. So nothing has to be copied after a turn but the pages where somebody did write.
@(private = "file")
fix :: proc(s: ^Sandbox, room: ^Room) {
	start, end := mem.align_forward_int(s.data_at, faults.page), mem.align_backward_int(s.heap_at, faults.page)
	if start < end && posix.mprotect(&room.base[start], uint(end - start), {.READ}) == .OK {
		room.still, room.constants = {start, end}, s.fixed
	}
}

@(private = "file")
unfix :: proc "contextless" (room: ^Room) {
	if room.still[0] < room.still[1] {
		posix.mprotect(&room.base[room.still[0]], uint(room.still[1] - room.still[0]), {.READ, .WRITE})
	}
	room.still, room.count = {}, 0
}

@(private = "file", thread_local)
running: ^Room // whose handler runs on this thread

@(private = "file")
faults: struct {
	once:      sync.Once,
	page:      int, // the size of one
	segv, bus: posix.sigaction_t, // what was there before on_fault
}

// on_fault is where the processor refuses an access, before wasmtime. A write into the data of the room whose handler runs
// on this thread makes the page writable, and is done then. It may come from the code of the module, or from a copy that
// wasmtime does in its own code, where a fault would end the whole program. From then on the page is copied back after every
// turn. When it holds constants the room is marked too, and the turn fails. Every other fault goes on to wasmtime, and
// through it to whatever came first.
@(private = "file")
on_fault :: proc "c" (signal: posix.Signal, info: ^posix.siginfo_t, state: rawptr) {
	at := uintptr(info.si_addr)
	if room := running; room != nil {
		if inside := int(at - uintptr(room.base)); at >= uintptr(room.base) && inside >= room.still[0] && inside < room.still[1] {
			page := inside - inside % faults.page
			if page >= room.constants[0] && page < room.constants[1] {
				intrinsics.volatile_store(&room.broken, true)
			}
			if room.count == len(room.moved) {
				unfix(room) // so many that all of them may as well be copied
				return
			}
			posix.mprotect(&room.base[page], uint(faults.page), {.READ, .WRITE})
			room.moved[room.count] = u32(page)
			room.count += 1
			return
		}
	}
	before := &faults.segv if signal == .SIGSEGV else &faults.bus
	switch {
	case .SIGINFO in before.sa_flags:
		before.sa_sigaction(signal, info, state)
	case uintptr(rawptr(before.sa_handler)) > 1: // neither the default nor ignored
		before.sa_handler(signal)
	case:
		// The default: the program ends, when the access comes again.
		posix.sigaction(signal, before, nil)
	}
}

@(private = "file")
take_faults :: proc() {
	faults.page = int(posix.sysconf(._PAGESIZE))
	ours := posix.sigaction_t {
		sa_sigaction = on_fault,
		sa_flags     = {.SIGINFO, .ONSTACK, .SA_NODEFER},
	}
	posix.sigemptyset(&ours.sa_mask)
	posix.sigaction(.SIGSEGV, &ours, &faults.segv)
	posix.sigaction(.SIGBUS, &ours, &faults.bus)
}

@(private)
close_sandbox :: proc(s: ^Sandbox) {
	leave_room(s)
	for room in s.idle {
		close_room(s, room)
	}
	assert(s.rooms == 0, "a thread that had turns has ended without leave_thread, or it goes on")
	if s.ready != nil {
		wasmtime.instance_pre_delete(s.ready)
	}
	if s.engine != nil {
		wasmtime.engine_delete(s.engine)
	}
	delete(s.data)
	s^ = {}
}

@(private)
perform_in_sandbox :: proc(t: ^Turn) {
	s := &t.app.sandbox
	began := sync.atomic_load_explicit(&t.route.stack, .Relaxed)
	size, work := began, t.work
	room: ^Room
	problem: string
	strain: int
	for {
		if room, problem = enter(s); problem != "" {
			break
		}
		problem = run_turn(s, room, t, STACKS[size])
		strain = room.visit.strain
		if !room.visit.is_deep {
			if size != began {
				sync.atomic_store_explicit(&t.route.stack, size, .Relaxed)
			}
			break
		}
		if room.broken || room.top == s.data_at {
			break
		}
		// It may have run out of the stack that it was given. A handler that traps has kept nothing, so it runs again with
		// more and with the answers it has heard, as if this time had not been.
		close_room(s, room)
		t.work = work
		forget_run(t)
		size += 1
	}
	if t.stop != .No {
		// It was stopped at a question, and starts again when the answer is there.
		leave(s, room)
		return
	}
	if problem != "" && t.out.fault == "" {
		fail(t, problem)
	}
	t.out.strain = strain
	if problem == "" {
		leave(s, room)
	} else {
		close_room(s, room) // not before fail, because the words of the problem are in there
	}
}

// mine is the room of this thread between two turns, as good as new. Taking it from a place that others look at would take
// longer than some handlers do.
@(private = "file", thread_local)
mine: ^Room

// start_of tells the module what runs now, and for which operation.
@(private = "file")
start_of :: proc(t: ^Turn) -> Start {
	return {operation = runs_now(t).number, now = t.now, whole = t.route.number}
}

// run_turn lets the handler of a turn run once in a room with its steps, to the end or to a question that has to wait.
// Its stack is as large as `stack`, or all that lies below the data of the module.
@(private = "file")
run_turn :: proc(s: ^Sandbox, room: ^Room, t: ^Turn, stack: int) -> (problem: string) {
	v := &room.visit
	v.start, v.turn, v.outside = start_of(t), t, context
	if !hand_over(s, room, t) {
		return v.problem
	}
	room.top = min(stack, s.data_at)
	if room.is_at != room.top {
		// A run that was stopped at a question has left the pointer down there, because nobody went back through
		// the procedures it was in.
		top := wasmtime.Kind_And_Value {
			kind = .I32,
		}
		top.of.i32 = i32(room.top)
		if error := wasmtime.global_set(room.inside, &room.stack, &top); error != nil {
			return text_of(error)
		}
	}
	problem = run_module(room)
	room.is_at = room.top if problem == "" else 0
	if intrinsics.volatile_load(&room.broken) {
		problem = WROTE_CONSTANTS
	}
	return
}

// hand_over puts what a turn runs first where its memory begins, and the input of that behind it. For the limits that is
// the same as if the module had asked for them.
@(private = "file")
hand_over :: proc(s: ^Sandbox, room: ^Room, t: ^Turn) -> bool {
	v := &room.visit
	memory := room.base[:room.size]
	free := s.heap_at + size_of(Desk)
	if free > len(memory) {
		return true
	}
	if r := runs_now(t); r.input != nil {
		context.allocator = allocator_of(&v.scratch)
		prepare(v, {type = request_type(r), values = one_value(v, input_of(t))}) or_return
		if free + v.answer.size <= len(memory) {
			write_answer(memory, free, &v.answer)
			v.start.input = free
			free = mem.align_forward_int(free + v.answer.size, 8)
			v.work = WORK_OF_ASKING + v.answer.size / BYTES_FOR_ONE_WORK
		} else {
			v.given -= v.answer.size
		}
		v.answer = {}
	}
	v.desk = (^Desk)(&memory[s.heap_at])
	v.desk^ = {
		start = v.start,
		free  = free,
		end   = len(memory),
	}
	v.used = free
	v.given += size_of(Start)
	v.work += WORK_OF_ASKING + size_of(Start) / BYTES_FOR_ONE_WORK
	return true
}

// enter finds a room that is as good as new.
@(private = "file")
enter :: proc(s: ^Sandbox) -> (room: ^Room, problem: string) {
	if room = mine; room != nil && room.of == s.ready {
		mine = nil
		return
	}
	for &place in s.idle { // that another thread has left behind
		if sync.atomic_load_explicit(&place, .Relaxed) != nil {
			if room = sync.atomic_exchange(&place, nil); room != nil {
				return
			}
		}
	}
	if room, problem = make_room(s); problem == "" {
		put_back(s, room)
		fix(s, room)
	}
	return
}

@(private = "file")
leave :: proc(s: ^Sandbox, room: ^Room) {
	if room.visit.used > MOST_KEPT {
		close_room(s, room)
		return
	}
	put_back(s, room)
	if DEV || mine != nil {
		give(s, room) // ./dev closes the module while its threads go on
	} else {
		mine = room
	}
}

// give leaves a room to whichever thread needs one next.
@(private = "file")
give :: proc(s: ^Sandbox, room: ^Room) {
	for &place in s.idle {
		if _, is_free := sync.atomic_compare_exchange_strong(&place, nil, room); is_free {
			return
		}
	}
	close_room(s, room)
}

// leave_room is for a thread that has no more turns.
@(private)
leave_room :: proc(s: ^Sandbox) {
	if room := mine; room != nil && room.of == s.ready {
		mine = nil
		give(s, room)
	}
}

// put_back makes the memory what it was before the turn.
@(private = "file")
put_back :: proc(s: ^Sandbox, room: ^Room) {
	v := &room.visit
	// Above where its stack began, the last run cannot have written: the stack grows down.
	mem.zero(room.base, min(room.top, s.data_at))
	still := room.still if room.still[0] < room.still[1] else {s.heap_at, s.heap_at}
	copy_back(s, room, s.data_at, still[0])
	for page in room.moved[:room.count] {
		copy_back(s, room, int(page), int(page) + faults.page)
	}
	copy_back(s, room, still[1], s.heap_at)
	mem.zero(&room.base[s.heap_at], max(v.used - s.heap_at, 0))
	when SANITIZED {
		// The module says itself how much it used, and where its stack is, and the processor says what was written below that.
		// ./check does not take the word of either.
		memory, end := memory_of(room), s.data_at + len(s.data)
		assert(mem.check_zero(memory[:s.data_at]) && mem.compare(memory[s.data_at:end], s.data) == 0 && mem.check_zero(memory[end:]), "a turn left something in its memory for the next one")
	}
	empty_memory(&v.scratch)
	v.stay = {}
}

// copy_back is for a part of what lies between the stack and the desk. What was zero there is not in the data.
@(private = "file")
copy_back :: proc(s: ^Sandbox, room: ^Room, start, end: int) {
	if start >= end {
		return
	}
	middle := clamp(s.data_at + len(s.data), start, end)
	mem.copy_non_overlapping(&room.base[start], raw_data(s.data)[start - s.data_at:], middle - start)
	mem.zero(&room.base[middle], end - middle)
}

// make_room makes an instance and lets it get ready: it reads its contract and describes it.
@(private = "file")
make_room :: proc(s: ^Sandbox) -> (room: ^Room, problem: string) {
	room = new(Room, runtime.heap_allocator())
	room.of = s.ready
	sync.atomic_add(&s.rooms, 1)
	v := &room.visit
	v.start = {operation = DESCRIBE}
	v.outside = context
	v.scratch.arena.minimum_block_size = 16 * mem.Kilobyte
	room.store = wasmtime.store_new(s.engine, v, nil)
	wasmtime.store_limiter(room.store, MEMORY_LIMIT, -1, -1, -1, -1)
	room.inside = wasmtime.store_context(room.store)
	wasmtime.context_set_fuel(room.inside, WORK_LIMIT)

	instance: wasmtime.Instance
	trap: ^wasmtime.Trap
	error := wasmtime.instance_pre_instantiate(s.ready, room.inside, &instance, &trap)
	if problem = what_stopped(v, error, trap); problem != "" {
		return
	}
	memory, turn, stack: wasmtime.Extern
	if !wasmtime.instance_export_get(room.inside, &instance, "memory", 6, &memory) || memory.kind != .Memory {
		return room, "the module does not export its memory"
	}
	if !wasmtime.instance_export_get(room.inside, &instance, "turn", 4, &turn) || turn.kind != .Func {
		return room, "the module does not export the procedure turn"
	}
	if !wasmtime.instance_export_get(room.inside, &instance, "__stack_pointer", 15, &stack) || stack.kind != .Global {
		return room, "the module does not export the pointer of its stack"
	}
	v.memory, room.turn, room.stack = memory.of.memory, turn.of.func, stack.of.global
	room.top = max(int) // it got ready with the stack that it set itself, and may have written below the data anywhere
	room.base = wasmtime.memory_data(room.inside, &v.memory)
	return room, run_module(room)
}

@(private = "file")
close_room :: proc(s: ^Sandbox, room: ^Room) {
	if room != nil {
		unfix(room) // the pool wipes the memory of an instance that is closed, in its own code
		if room.trap != nil {
			wasmtime.trap_delete(room.trap)
		}
		wasmtime.store_delete(room.store)
		free_memory(&room.visit.scratch)
		sync.atomic_sub(&s.rooms, 1)
		free(room, runtime.heap_allocator())
	}
}

@(private = "file")
run_module :: proc(room: ^Room) -> (problem: string) {
	v := &room.visit
	limit, before := WORK_LIMIT, 0
	if v.turn != nil {
		when MISTAKES {
			if v.turn.attempt.limit > 0 {
				limit = v.turn.attempt.limit
			}
		}
		before = v.turn.work
	}
	may_do := min(limit, ALL_STARTS * limit - before)
	v.is_late = may_do < limit
	wasmtime.context_set_fuel(room.inside, u64(max(may_do - v.work, 0)))
	trap: ^wasmtime.Trap
	error: ^wasmtime.Error
	running = room
	if v.turn == nil {
		error = wasmtime.func_call(room.inside, &room.turn, nil, 0, nil, 0, &trap)
	} else {
		// The first call has seen that the procedure takes nothing and returns nothing.
		nothing: wasmtime.Value
		error = wasmtime.func_call_unchecked(room.inside, &room.turn, &nothing, 0, &trap)
	}
	running = nil
	work_left: u64
	wasmtime.context_get_fuel(room.inside, &work_left)
	work := may_do - int(work_left)
	if v.turn != nil {
		v.turn.work += work
		when MISTAKES {
			v.turn.attempt.work = work
		}
	}
	memory_used := max(v.used, v.given, v.taken)
	v.strain = max(work * 100 / limit, (before + work) * 100 / (ALL_STARTS * limit), memory_used * 100 / MEMORY_LIMIT)
	problem = what_stopped(v, error, trap)
	if problem == "" && !v.is_done {
		problem = "it ended without an answer"
	}
	return
}

// what_stopped is empty when nothing did. It takes the error and the trap.
@(private = "file")
what_stopped :: proc(v: ^Visit, error: ^wasmtime.Error, trap: ^wasmtime.Trap) -> (problem: string) {
	trap := trap
	switch {
	case v.problem != "":
		problem = v.problem
		if room := container_of(v, Room, "visit"); room.trap == nil {
			room.trap, trap = trap, nil
		}
	case trap != nil:
		problem = why(v, trap)
	case error != nil:
		return text_of(error)
	}
	if trap != nil {
		wasmtime.trap_delete(trap)
	}
	if error != nil {
		wasmtime.error_delete(error)
	}
	return
}

@(private = "file")
why :: proc(v: ^Visit, trap: ^wasmtime.Trap) -> string {
	what: string
	code: wasmtime.Trap_Code
	has_code := wasmtime.trap_code(trap, &code)
	#partial switch code {
	case .Out_Of_Fuel:
		what = "it does too much: a loop in it does not end, or it goes through far too many rows"
		if v.turn != nil {
			v.turn.is_too_large = true
		}
		if v.is_late {
			what = "it does too much: after each answer of the database it starts again from its first line, and all its starts together take too long. Ask for more at once, or do the work after the last question"
		}
	case .Stack_Overflow, .Memory_Out_Of_Bounds:
		// Its stack is at the start of the memory, so running out of that leaves the memory.
		what = "it calls itself too many times"
		v.is_deep = code == .Memory_Out_Of_Bounds
	case .Integer_Division_By_Zero, .Unreachable_Code_Reached:
		// Odin checks for the zero itself. Its other checks say more, and come as a Crash.
		what = "it divides by zero"
	case:
		has_code = false
	}
	if !has_code {
		message: wasmtime.Bytes
		wasmtime.trap_message(trap, &message)
		defer wasmtime.byte_vec_delete(&message)
		return strings.clone(strings.trim_right_null(string(message.data[:message.size])))
	}

	frames: wasmtime.Frames
	wasmtime.trap_trace(trap, &frames)
	defer wasmtime.frame_vec_delete(&frames)
	if frames.size > 0 {
		if name := wasmtime.frame_func_name(frames.data[0]); name != nil {
			return fmt.aprintf("%s, in %s", what, string(name.data[:name.size]))
		}
	}
	return what
}

@(private = "file")
text_of :: proc(error: ^wasmtime.Error) -> string {
	message: wasmtime.Bytes
	wasmtime.error_message(error, &message)
	defer wasmtime.byte_vec_delete(&message)
	defer wasmtime.error_delete(error)
	return strings.clone(string(message.data[:message.size]))
}

@(private = "file")
memory_of :: proc(room: ^Room) -> []byte {
	room.size = int(wasmtime.memory_data_size(room.inside, &room.visit.memory))
	return room.base[:room.size]
}

@(private = "file")
on_ask :: proc "c" (_: rawptr, _: ^wasmtime.Caller, values: [^]wasmtime.Value, _: uint) -> ^wasmtime.Trap {
	room := running
	if room == nil {
		return wasmtime.trap_new("", 0) // the module asks before anybody runs it
	}
	v := &room.visit
	context = v.outside

	if intrinsics.volatile_load(&room.broken) {
		// What it asks could depend on what it wrote there.
		return wasmtime.trap_new("", 0)
	}
	v.answer = {}
	// The module writes on its desk when its memory has grown. If that is not true, it is taken for smaller than it is.
	memory := room.base[:room.size]
	if v.desk == nil || v.desk.end != room.size {
		memory = memory_of(room)
	}
	question: Question // it points at nothing, so it is only copied
	taken := v.taken
	if bytes, is_there := reach(v, memory, u64(u32(values[0].i32)), 1, size_of(Question)); is_there {
		mem.copy_non_overlapping(&question, raw_data(bytes), size_of(Question))
		v.taken = taken
		is_new := question.verb <= .Query && v.turn != nil && v.turn.asked >= len(v.turn.heard)
		// A new question to the database and its answer have to last as long as the turn, because the handler may
		// start again and get the answer once more. So does a response. The rest is over with the next question.
		// If it stayed, a loop that only asks would fill the memory of this side, and one that writes would leave
		// every row there again at every start.
		lasts := is_new || question.verb == .Finish
		if !lasts {
			empty_memory(&v.scratch)
		}
		context.allocator = context.allocator if lasts else allocator_of(&v.scratch)
		answer_question(v, memory, &question)
	}
	if v.problem != "" {
		return trap_to_stop(v)
	}

	values[0].i64 = i64(v.answer.size)
	if v.is_done {
		return nil // nothing comes after it that could be too much
	}
	work := u64(WORK_OF_ASKING + (v.answer.size + v.taken - taken) / BYTES_FOR_ONE_WORK)
	left: u64
	wasmtime.context_get_fuel(room.inside, &left)
	if work > left {
		return wasmtime.trap_new_code(.Out_Of_Fuel)
	}
	wasmtime.context_set_fuel(room.inside, left - work)
	return nil
}

@(private = "file")
on_take :: proc "c" (_: rawptr, _: ^wasmtime.Caller, values: [^]wasmtime.Value, _: uint) -> ^wasmtime.Trap {
	room := running
	if room == nil {
		return wasmtime.trap_new("", 0)
	}
	v := &room.visit
	context = v.outside

	if v.answer.size == 0 {
		stop(v, "it takes an answer that is not there")
		return wasmtime.trap_new("", 0)
	}
	memory := memory_of(room)
	to := int(u32(values[0].i32))
	if to % 8 != 0 || to + v.answer.size > len(memory) {
		stop(v, "it wants the answer where there is no room for it")
		return wasmtime.trap_new("", 0)
	}
	write_answer(memory, to, &v.answer)
	v.answer = {}
	return nil
}

// trap_to_stop ends a run when this side knows why, which is what every question does that has to wait. For a new trap
// Wasmtime finds out where in the module the run was, and that takes longer than a short handler. One that has ended a
// run already knows a place, and nobody asks it for that, so the room keeps it for the next time.
@(private = "file")
trap_to_stop :: proc(v: ^Visit) -> (trap: ^wasmtime.Trap) {
	room := container_of(v, Room, "visit")
	trap, room.trap = room.trap, nil
	return trap if trap != nil else wasmtime.trap_new_code(.Interrupt)
}

@(private = "file")
stop :: proc(v: ^Visit, problem: string, is_too_large := false) -> bool {
	if v.problem == "" {
		v.problem = problem
		if is_too_large && v.turn != nil {
			v.turn.is_too_large = true
		}
	}
	return false
}

// answer_question is where the module meets the contract. The compiler has checked the handlers, but a
// module is only bytes, so every right is checked again.
@(private = "file")
answer_question :: proc(v: ^Visit, memory: []byte, q: ^Question) -> bool {
	t := v.turn
	#partial switch q.verb {
	case .Start:
		return prepare(v, {type = type_info_of(Start), values = one_value(v, &v.start)})
	case .Describe:
		if t != nil || q.limit < 0 || q.limit > len(memory) || q.used > u64(len(memory)) || q.used % align_of(Desk) != 0 {
			return stop(v, "it describes its contract at the wrong time")
		}
		v.sees, v.used, v.heap_at = q.value, q.limit, int(q.used)
		when DEV {
			seen: []Type_Seen
			copy_out(v, memory, u64(q.id), type_info_of([]Type_Seen), &seen, 0) or_return
			if problem := types_differ(seen); problem != "" {
				return stop(v, problem)
			}
		}
		v.is_done = true
		return true
	}
	if t == nil || v.is_done {
		return stop(v, "it asks for something outside its turn")
	}
	when MISTAKES {
		#partial switch q.verb {
		case .Mistake:
			return prepare(v, {type = type_info_of(int), values = one_value(v, &t.attempt.mistake)})
		case .Passed:
			bytes := reach(v, memory, q.value, 1, size_of(Passed)) or_return
			if t.attempt.passed != nil {
				for &bits, i in t.attempt.passed {
					bits |= ([^]u64)(raw_data(bytes))[i] // a stream comes by here once for each piece
				}
			}
			return true
		}
	}

	r := runs_now(t) // what it may do is what this one may, and not what the others around it may
	#partial switch q.verb {
	case .Input:
		return prepare(v, {type = request_type(r), values = one_value(v, input_of(t))})
	case .Caller:
		if r.caller == nil {
			return stop(v, "it asks who is calling, and its caps have no caller")
		}
		return prepare(v, {type = type_info_of(r.caller), values = one_value(v, caller_of(t))})
	case .State:
		if r.state == nil || t.flow == nil {
			return stop(v, "it asks what came of the pieces before, and its operation has no stream")
		}
		return prepare(v, {type = type_info_of(r.state), values = one_value(v, t.flow.state)})
	case .Gift:
		for gift in r.gifts {
			if gift.step != q.limit {
				continue
			}
			type := runtime.type_info_base(type_info_of(r.caps)).variant.(^runtime.Type_Info_Struct).types[gift.field]
			value := t.given[gift.step]
			if value == nil {
				value = new_value(type) // of a step that caught has left out
			}
			return prepare(v, {type = type, values = one_value(v, value)})
		}
		return stop(v, "it asks for what a step before it has returned, and there is no such step")
	case .Finish:
		done: Finish // its message is all that it points at, and there is one only when it failed
		bytes := reach(v, memory, q.value, 1, size_of(Finish)) or_return
		mem.copy_non_overlapping(&done, raw_data(bytes), size_of(Finish))
		if done.failure > 0 {
			copy_text_out(v, memory, &done.message) or_return
		}
		if done.used > u64(len(memory)) {
			return stop(v, "it was given more memory than there is")
		}
		v.used = int(done.used)
		if done.failure < 0 || done.failure > len(r.failures) {
			return stop(v, "it failed in a way the contract does not have")
		}
		data: rawptr
		kept := kept_for_later(t)
		switch {
		case done.failure > 0 || r.data == nil:
		case kept != nil && kept^ != nil:
			// It has returned this in an earlier run. Another copy at every start could fill the memory of this side.
			data = kept^
		case kept != nil || r == t.route:
			type := type_info_of(r.data)
			data = new_value(type)
			// A page and JSON are written in conclude, before the module goes on.
			v.lends = kept == nil && (r.page != nil || r.shape.body == nil || body_kind(r.shape.body) == .Json)
			defer v.lends = false
			copy_out(v, memory, done.data, type, data, done.frames) or_return
			if kept != nil {
				kept^ = data
			}
		}
		if conclude(t, data, done.failure, done.message) {
			v.start = start_of(t)
			return prepare(v, {type = type_info_of(Start), values = one_value(v, &v.start)})
		}
		v.is_done = true
		t.needed = v.used - t.app.sandbox.heap_at
		return true
	case .Log:
		line: Log_Line
		copy_out(v, memory, q.value, type_info_of(Log_Line), &line, 0) or_return
		return add_line(t, line.level, line.text, line.file, line.line) || stop(v, "it logs at a level that core:log does not have")
	case .Seed:
		return prepare(v, {type = type_info_of(Seed), values = one_value(v, seed_of(t))})
	case .Wait:
		if !r.waits {
			return stop(v, "it waits, and its operation has no @waits")
		}
		if q.used > u64(len(memory)) {
			return stop(v, "it was given more memory than there is")
		}
		v.used = int(q.used)
		return let_time_pass(t, Time(q.limit)) || stop(v, STOPPED)
	case .Hash, .Fits:
		if !r.hashes {
			return stop(v, "it asks about a password, and its operation has no @hashes")
		}
		asked: Password_Question
		copy_out(v, memory, q.value, type_info_of(Password_Question), &asked, 0) or_return
		if q.used > u64(len(memory)) {
			return stop(v, "it was given more memory than there is")
		}
		v.used = int(q.used)
		hashed, goes_on := ask_of_hash(t, q.verb, asked.hash, asked.text)
		if !goes_on {
			return stop(v, STOPPED)
		}
		return prepare(v, {type = type_info_of(Password_Answer), values = one_value(v, new_clone(Password_Answer{hashed.made, hashed.is_right}))})
	case .Tell:
		type: typeid
		for grant in r.grants {
			if grant.tells != nil && transmute(i64)grant.tells == i64(q.id) {
				type = grant.tells
			}
		}
		if type == nil {
			return stop(v, "it tells something that its operation has no @tells for")
		}
		what := new_value(type_info_of(type))
		copy_out(v, memory, q.value, type_info_of(type), what, 0) or_return
		if q.used > u64(len(memory)) {
			return stop(v, "it was given more memory than there is")
		}
		v.used = int(q.used)
		return tell_when_saved(t, type, what) || stop(v, STOPPED)
	case .Crash:
		crash: Crash
		copy_out(v, memory, q.value, type_info_of(Crash), &crash, 0) or_return
		return stop(v, fmt.aprintf("%s%s%s, at %s:%d", crash.prefix, ": " if crash.message != "" else "", crash.message, crash.file, crash.line), is_too_large = crash.prefix == OUT_OF_MEMORY)
	case .Query:
		return answer_sql(v, memory, q)
	case .Read, .Find, .Create, .Update, .Drop:
	case:
		return stop(v, "it asks a question that does not exist")
	}

	NEEDS := [Verb]Rights {
		.Read     = {.Read},
		.Find     = {.Read},
		.Create   = {.Create},
		.Update   = {.Update},
		.Drop     = {.Delete},
		.Query    = {},
		.Wait     = {},
		.Start    = {},
		.Input    = {},
		.Finish   = {},
		.Crash    = {},
		.Describe = {},
		.Log      = {},
		.Seed     = {},
		.Caller   = {},
		.Gift     = {},
		.Hash     = {},
		.Fits     = {},
		.Tell     = {},
		.State    = {},
		.Mistake  = {},
		.Passed   = {},
	}
	table: ^Table
	for grant in r.grants {
		if q.table >= 0 && q.table < len(t.app.tables) && grant.table == t.app.tables[q.table] && NEEDS[q.verb] <= grant.rights {
			table = grant.table
		}
	}
	for grant in r.data_caps {
		if q.table < 0 && -1 - q.table < len(t.app.data) && grant.table == t.app.data[-1 - q.table] && NEEDS[q.verb] <= grant.rights {
			table = grant.table
		}
	}
	if table == nil {
		return stop(v, fmt.aprintf("it asks to %v table %d, which the contract does not let it", q.verb, q.table))
	}
	type := type_info_of(table.type)

	#partial switch q.verb {
	case .Create:
		if q.limit < 1 {
			return stop(v, "it creates no row")
		}
		bytes := reach(v, memory, q.value, q.limit, type.size) or_return
		rows, _ := mem.alloc_bytes_non_zeroed(len(bytes), type.align)
		copy(rows, bytes)
		copy_out_elements(v, memory, type, raw_data(rows), q.limit, 0, 0) or_return
		q.value = address_of(raw_data(rows))
	case .Update:
		row := new_value(type)
		copy_out(v, memory, q.value, type, row, 0) or_return
		q.value = address_of(row)
	case .Find:
		// More rows than this cannot fit, whatever is in them.
		q.limit = min(q.limit, MEMORY_LIMIT / type.size + 1)
		if q.field == EVERY_ROW {
			break
		}
		fields := runtime.type_info_base(type).variant.(^runtime.Type_Info_Struct)
		if q.field < 0 || q.field >= int(fields.field_count) {
			return stop(v, "it looks for a field that does not exist")
		}
		wanted := new_value(fields.types[q.field])
		copy_out(v, memory, q.value, fields.types[q.field], wanted, 0) or_return
		q.value = address_of(wanted)
	}
	if q.used > u64(len(memory)) {
		return stop(v, "it was given more memory than there is")
	}
	v.used = int(q.used)
	answer, goes_on := ask_adapter(t, {
		verb   = q.verb,
		row    = type,
		table  = table,
		id     = q.id,
		field  = q.field,
		value  = rawptr(uintptr(q.value)),
		limit  = q.limit,
		newest = q.newest,
	})
	switch {
	case !goes_on:
		return stop(v, STOPPED)
	case q.verb == .Create:
		ids := make([]Id, q.limit)
		for &id, i in ids {
			id = (^Id)(row_at(answer.value, i, table) + table.id_at)^
		}
		return prepare(v, {type = type_info_of([]Id), values = one_value(v, new_clone(ids))})
	case len(answer.rows) == 0:
		return true
	}
	return prepare(v, {type = type, values = answer.rows, is_list = true})
}

// answer_sql answers SQL of the app. The module names the query, the type of its rows and of each value by
// numbers, and each has to be one that this program knows and that can cross.
@(private = "file")
answer_sql :: proc(v: ^Visit, memory: []byte, q: ^Question) -> bool {
	about: Sql_Question
	copy_out(v, memory, q.value, type_info_of(Sql_Question), &about, 0) or_return
	if about.used > u64(len(memory)) {
		return stop(v, "it was given more memory than there is")
	}
	v.used = int(about.used)
	if about.wants > max(Wants) {
		return stop(v, "it wants something of SQL that does not exist")
	}
	row := crossing_type(about.row, .Row)
	if row == nil || (about.wants == .Count) != (row.id == Changed) {
		return stop(v, "it wants the rows of SQL in a type that cannot cross")
	}
	values := make([]any, len(about.values))
	for value, i in about.values {
		type := crossing_type(value.type, .Column)
		if type == nil {
			return stop(v, fmt.aprintf("it gives SQL a value $%d of a type that cannot cross", i + 1))
		}
		at := new_value(type)
		copy_out(v, memory, value.at, type, at, 0) or_return
		values[i] = {at, type.id}
	}
	answer, goes_on := ask_with_sql(v.turn, about.query, row, about.wants, values)
	switch {
	case !goes_on:
		return stop(v, STOPPED)
	case len(answer.rows) == 0:
		return true
	}
	return prepare(v, {type = row, values = answer.rows, is_list = true})
}

// crossing_type is the type that a typeid of the module names, when this program has it and its values can
// be copied in and out as they are.
@(private = "file")
crossing_type :: proc(id: u64, kept: Kept) -> ^runtime.Type_Info {
	type := type_info_of(transmute(typeid)id)
	if type == nil || transmute(u64)type.id != id || not_plain_alone(type, kept) != "" {
		return nil
	}
	return type
}

// What stops a module whose turn ends at a question: Turn.stop says why.
@(private = "file")
STOPPED :: "stopped"

@(private = "file")
one_value :: proc(v: ^Visit, value: rawptr) -> []rawptr {
	v.one[0] = value
	return v.one[:]
}

// prepare works out how much room an answer needs.
@(private = "file")
prepare :: proc(v: ^Visit, answer: Answer) -> bool {
	v.answer = answer
	seen := &container_of(v, Room, "visit").seen
	about := &seen[uintptr(answer.type) / size_of(runtime.Type_Info) % len(seen)]
	if about.type != answer.type {
		about^ = {
			type = answer.type,
		}
		about.are_all = add_texts(&about.texts, answer.type, 0, goes_in = true)
	}
	v.answer.seen = about
	size := size_of(Slice_Inside) if answer.is_list else 0
	size += len(answer.values) * mem.align_forward_int(answer.type.size, 8)
	for value in answer.values {
		if about.are_all {
			for at in about.texts.at[:about.texts.count] {
				size += len((^string)(uintptr(value) + at)^)
			}
		} else {
			size += size_behind(value, answer.type)
		}
		if v.given + size > MEMORY_LIMIT {
			return stop(v, "it reads more than 16 MB: find by a field, or take a page with limit", is_too_large = true)
		}
	}
	v.answer.size = size
	v.given += size
	return true
}

// Texts is where the texts of a type are, when it points at nothing else. A list of rows asks for them once, and not
// for the type of every field of every row. What goes into the module may have its bytes there too, which are copied like a
// text. What comes out may not, because a list is looked at more closely than a text.
@(private)
Texts :: struct {
	at:    [16]uintptr,
	count: int,
}

@(private = "file")
texts_of :: proc(type: ^runtime.Type_Info) -> (texts: Texts, are_all: bool) {
	are_all = add_texts(&texts, type, 0, goes_in = false)
	return
}

@(private = "file")
add_texts :: proc(texts: ^Texts, type: ^runtime.Type_Info, at: uintptr, goes_in: bool) -> bool {
	#partial switch t in runtime.type_info_base(type).variant {
	case ^runtime.Type_Info_Slice:
		return goes_in && t.elem_size == 1 && is_flat(t.elem) && add_texts(texts, type_info_of(string), at, goes_in)
	case ^runtime.Type_Info_String:
		if texts.count == len(texts.at) {
			return false
		}
		texts.at[texts.count] = at
		texts.count += 1
		return true
	case ^runtime.Type_Info_Struct:
		for i in 0 ..< t.field_count {
			add_texts(texts, t.types[i], at + t.offsets[i], goes_in) or_return
		}
		return true
	}
	return is_flat(type)
}

// size_behind is the room for everything a value points at.
@(private)
size_behind :: proc(value: rawptr, type: ^runtime.Type_Info) -> (size: int) {
	if type.id == Json {
		return json_size_behind((^Json)(value))
	}
	#partial switch t in runtime.type_info_base(type).variant {
	case ^runtime.Type_Info_String:
		return len((^string)(value)^)
	case ^runtime.Type_Info_Slice:
		elements := (^runtime.Raw_Slice)(value)
		size = elements.len * t.elem_size + t.elem.align
		if is_flat(t.elem) {
			return
		}
		for i in 0 ..< elements.len {
			size += size_behind(rawptr(uintptr(elements.data) + uintptr(i * t.elem_size)), t.elem)
		}
	case ^runtime.Type_Info_Union:
		if variant := variant_of(value, type); variant != nil {
			return size_behind(value, variant)
		}
	case ^runtime.Type_Info_Struct:
		for i in 0 ..< t.field_count {
			size += size_behind(rawptr(uintptr(value) + t.offsets[i]), t.types[i])
		}
	}
	return
}

// json_size_behind is size_behind for a Json. It does not ask the type of every element of a document.
@(private = "file")
json_size_behind :: proc(value: ^Json) -> (size: int) {
	switch v in value^ {
	case string:
		return len(v)
	case []Json:
		size = len(v) * size_of(Json) + align_of(Json)
		for &element in v {
			size += json_size_behind(&element)
		}
	case []Json_Member:
		size = len(v) * size_of(Json_Member) + align_of(Json_Member)
		for &member in v {
			size += len(member.name) + json_size_behind(&member.value)
		}
	case bool, i64, f64:
	}
	return
}

@(private = "file")
write_answer :: proc(memory: []byte, to: int, answer: ^Answer) {
	at := to
	if answer.is_list {
		(^Slice_Inside)(&memory[to])^ = {
			address = u32(to + size_of(Slice_Inside)),
			len     = len(answer.values),
		}
		at += size_of(Slice_Inside)
	}
	size := answer.type.size
	free := at + len(answer.values) * size
	texts := &answer.seen.texts
	for value, i in answer.values {
		if size == 0 {
			break
		}
		row := rawptr(&memory[at + i * size])
		mem.copy(row, value, size)
		if answer.seen.are_all {
			for text in texts.at[:texts.count] {
				copy_text_in(memory, &free, rawptr(uintptr(row) + text))
			}
		} else {
			copy_in(memory, &free, row, answer.type)
		}
	}
}

// copy_in puts what a value points at in the memory of the module. The value itself is there already, with
// the pointers of this side, and gets the new ones.
@(private = "file")
copy_in :: proc(memory: []byte, free: ^int, value: rawptr, type: ^runtime.Type_Info) {
	if type.id == Json {
		copy_json_in(memory, free, (^Json)(value))
		return
	}
	#partial switch t in runtime.type_info_base(type).variant {
	case ^runtime.Type_Info_String:
		copy_text_in(memory, free, value)
	case ^runtime.Type_Info_Slice:
		elements := (^runtime.Raw_Slice)(value)^
		free^ = mem.align_forward_int(free^, t.elem.align)
		at := free^
		(^Slice_Inside)(value)^ = {
			address = u32(at),
			len     = elements.len,
		}
		if elements.len == 0 || t.elem_size == 0 {
			return
		}
		free^ += elements.len * t.elem_size
		mem.copy(&memory[at], elements.data, elements.len * t.elem_size)
		if is_flat(t.elem) {
			return
		}
		for i in 0 ..< elements.len {
			copy_in(memory, free, &memory[at + i * t.elem_size], t.elem)
		}
	case ^runtime.Type_Info_Union:
		if variant := variant_of(value, type); variant != nil {
			copy_in(memory, free, value, variant)
		}
	case ^runtime.Type_Info_Struct:
		for i in 0 ..< t.field_count {
			copy_in(memory, free, rawptr(uintptr(value) + t.offsets[i]), t.types[i])
		}
	}
}

@(private = "file")
copy_text_in :: #force_inline proc(memory: []byte, free: ^int, value: rawptr) {
	text := (^string)(value)^
	(^Slice_Inside)(value)^ = {
		address = u32(free^),
		len     = len(text),
	}
	free^ += copy(memory[free^:], text)
}

// copy_json_in is copy_in for a Json.
@(private = "file")
copy_json_in :: proc(memory: []byte, free: ^int, value: ^Json) {
	switch v in value^ {
	case string:
		(^Slice_Inside)(value)^ = {
			address = u32(free^),
			len     = len(v),
		}
		free^ += copy(memory[free^:], v)
	case []Json:
		at := mem.align_forward_int(free^, align_of(Json))
		(^Slice_Inside)(value)^ = {
			address = u32(at),
			len     = len(v),
		}
		free^ = at + len(v) * size_of(Json)
		if len(v) > 0 {
			elements := ([^]Json)(&memory[at])[:len(v)]
			copy(elements, v)
			for &element in elements {
				copy_json_in(memory, free, &element)
			}
		}
	case []Json_Member:
		at := mem.align_forward_int(free^, align_of(Json_Member))
		(^Slice_Inside)(value)^ = {
			address = u32(at),
			len     = len(v),
		}
		free^ = at + len(v) * size_of(Json_Member)
		if len(v) > 0 {
			members := ([^]Json_Member)(&memory[at])[:len(v)]
			copy(members, v)
			for &member in members {
				name := member.name
				(^Slice_Inside)(&member.name)^ = {
					address = u32(free^),
					len     = len(name),
				}
				free^ += copy(memory[free^:], name)
				copy_json_in(memory, free, &member.value)
			}
		}
	case bool, i64, f64:
	}
}

// copy_out copies a value out of the memory of the module, with everything it points at. `frames` is an
// address just above the stack frames of a handler that has returned: nothing in them is worth copying.
@(private = "file")
copy_out :: proc(v: ^Visit, memory: []byte, address: u64, type: ^runtime.Type_Info, out: rawptr, frames: u64) -> bool {
	bytes := reach(v, memory, address, 1, type.size) or_return
	mem.copy(out, raw_data(bytes), type.size)
	return copy_out_behind(v, memory, type, out, frames, 0)
}

// copy_out_behind copies what a value points at. A list of a Json can be in itself, so it counts how many
// lists and objects are around, and ends at JSON_DEPTH. Every element it reaches counts to what came out.
@(private = "file")
copy_out_behind :: proc(v: ^Visit, memory: []byte, type: ^runtime.Type_Info, out: rawptr, frames: u64, depth: int) -> bool {
	if type.id == Json {
		return copy_json_out(v, memory, (^Json)(out), frames, depth)
	}
	#partial switch t in runtime.type_info_base(type).variant {
	case ^runtime.Type_Info_String:
		return copy_text_out(v, memory, out)
	case ^runtime.Type_Info_Slice:
		elements := (^Slice_Inside)(out)^
		bytes := reach(v, memory, u64(elements.address), elements.len, t.elem_size) or_return
		if elements.len > 0 && frames - u64(elements.address) < FRAMES {
			return stop(v, DANGLING)
		}
		data, _ := mem.alloc(len(bytes), t.elem.align)
		mem.copy(data, raw_data(bytes), len(bytes))
		(^runtime.Raw_Slice)(out)^ = {data, elements.len}
		return copy_out_elements(v, memory, t.elem, data, elements.len, frames, depth)
	case ^runtime.Type_Info_Union:
		switch reflect.get_union_variant_raw_tag({out, type.id}) {
		case 0:
		case 1:
			return copy_out_behind(v, memory, t.variants[0], out, frames, depth)
		case:
			return stop(v, "it has a value that is neither there nor missing")
		}
	case ^runtime.Type_Info_Struct:
		for i in 0 ..< t.field_count {
			copy_out_behind(v, memory, t.types[i], rawptr(uintptr(out) + t.offsets[i]), frames, depth) or_return
		}
	}
	return true
}

// copy_out_elements copies what each of these values points at, which lie one behind the other.
@(private = "file")
copy_out_elements :: proc(v: ^Visit, memory: []byte, type: ^runtime.Type_Info, data: rawptr, count: int, frames: u64, depth: int) -> bool {
	if is_flat(type) {
		return true
	}
	texts, are_all := texts_of(type)
	if are_all {
		for i in 0 ..< count {
			for text in texts.at[:texts.count] {
				copy_text_out(v, memory, rawptr(uintptr(data) + uintptr(i * type.size) + text)) or_return
			}
		}
		return true
	}
	for i in 0 ..< count {
		copy_out_behind(v, memory, type, rawptr(uintptr(data) + uintptr(i * type.size)), frames, depth) or_return
	}
	return true
}

@(private = "file")
copy_text_out :: #force_inline proc(v: ^Visit, memory: []byte, out: rawptr) -> bool {
	text := (^Slice_Inside)(out)^
	bytes := reach(v, memory, u64(text.address), text.len, 1) or_return
	(^string)(out)^ = string(bytes) if v.lends else strings.clone(string(bytes))
	return true
}

// The tag of a Json is the byte after the largest of its kinds. It counts them from 1, in the order of the union.
@(private)
JSON_TAG_AT :: 16

// copy_json_out is copy_out_behind for a Json.
@(private = "file")
copy_json_out :: proc(v: ^Visit, memory: []byte, value: ^Json, frames: u64, depth: int) -> bool {
	STRING, LIST, OBJECT :: 4, 5, 6
	tag := (^u8)(uintptr(value) + JSON_TAG_AT)^
	switch {
	case tag > OBJECT:
		return stop(v, "it has a runik.Json that is none of its kinds")
	case tag < STRING:
		return true
	case tag == STRING:
		text := (^Slice_Inside)(value)^
		bytes := reach(v, memory, u64(text.address), text.len, 1) or_return
		(^string)(value)^ = strings.clone(string(bytes))
		return true
	case depth == JSON_DEPTH:
		return stop(v, "it has a runik.Json " + TOO_DEEP)
	}
	list := (^Slice_Inside)(value)^
	size := size_of(Json) if tag == LIST else size_of(Json_Member)
	bytes := reach(v, memory, u64(list.address), list.len, size) or_return
	if list.len > 0 && frames - u64(list.address) < FRAMES {
		return stop(v, DANGLING)
	}
	data, _ := mem.alloc(len(bytes), align_of(Json))
	mem.copy(data, raw_data(bytes), len(bytes))
	(^runtime.Raw_Slice)(value)^ = {data, list.len}
	if tag == LIST {
		for &element in ([^]Json)(data)[:list.len] {
			copy_json_out(v, memory, &element, frames, depth + 1) or_return
		}
		return true
	}
	for &member in ([^]Json_Member)(data)[:list.len] {
		name := (^Slice_Inside)(&member.name)^
		text := reach(v, memory, u64(name.address), name.len, 1) or_return
		member.name = strings.clone(string(text))
		copy_json_out(v, memory, &member.value, frames, depth + 1) or_return
	}
	return true
}

// reach gives a piece of the memory of the module, if it is all there.
@(private = "file")
reach :: proc(v: ^Visit, memory: []byte, address: u64, count, size: int) -> (bytes: []byte, ok: bool) {
	// A type is never so large that the product could overflow.
	if address > u64(len(memory)) || count < 0 || count > len(memory) || count * max(size, 1) > len(memory) - int(address) {
		return nil, stop(v, "it points outside its memory")
	}
	if v.taken += count * size; v.taken > MEMORY_LIMIT {
		return nil, stop(v, "it writes and returns more than 16 MB", is_too_large = true)
	}
	return memory[address:][:count * size], true
}
