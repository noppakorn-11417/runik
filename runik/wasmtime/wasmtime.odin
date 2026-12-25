// The part of the C API of wasmtime that sandbox.odin uses. ./setup downloads the library. It is linked
// only into a program that has its handlers in a module, because nothing else calls any of this.
//
// Reference: https://docs.wasmtime.dev/c-api
package wasmtime

when ODIN_OS == .Darwin {
	foreign import lib "../../.odin/wasmtime/lib/libwasmtime.a"
} else {
	foreign import lib {"../../.odin/wasmtime/lib/libwasmtime.a", "system:pthread", "system:dl", "system:m"}
}

Config :: struct {}
Engine :: struct {}
Module :: struct {}
Linker :: struct {}
Instance_Pre :: struct {}
Store :: struct {}
Context :: struct {}
Caller :: struct {}
Error :: struct {}
Trap :: struct {}
Function_Type :: struct {}
Value_Type :: struct {}

Instance :: struct {
	store_id: u64,
	private:  uint,
}

Func :: struct {
	store_id: u64,
	private:  rawptr,
}

Memory :: struct {
	using _:   struct {
		store_id: u64,
		private1: u32,
	},
	private2: u32,
}

Global :: struct {
	store_id: u64,
	private1: u32,
	private2: u32,
	private3: u32,
}

// A value with its kind in front.
Kind_And_Value :: struct {
	kind: Value_Kind,
	of:   struct #raw_union {
		i32: i32,
		_:   [4]u64,
	},
}

Extern :: struct {
	kind: Extern_Kind,
	of:   struct #raw_union {
		func:   Func,
		global: Global,
		memory: Memory,
		_:      [3]u64,
	},
}

Extern_Kind :: enum u8 {
	Func   = 0,
	Global = 1,
	Memory = 3,
}

// Value is an argument or a result in a callback.
Value :: struct #raw_union {
	i32: i32,
	i64: i64,
	_:   [2]u64,
}

Value_Kind :: enum u8 {
	I32 = 0,
	I64 = 1,
}

Bytes :: struct {
	size: uint,
	data: [^]byte,
}

Pool :: struct {}

Frame :: struct {}

Frames :: struct {
	size: uint,
	data: [^]^Frame,
}

Value_Types :: struct {
	size: uint,
	data: [^]^Value_Type,
}

Trap_Code :: enum u8 {
	Stack_Overflow           = 0,
	Memory_Out_Of_Bounds     = 1,
	Integer_Overflow         = 6,
	Integer_Division_By_Zero = 7,
	Unreachable_Code_Reached = 9,
	Interrupt                = 10,
	Out_Of_Fuel              = 11,
}

Callback :: #type proc "c" (env: rawptr, caller: ^Caller, values: [^]Value, count: uint) -> ^Trap

@(default_calling_convention = "c", link_prefix = "wasm_")
foreign lib {
	config_new :: proc() -> ^Config ---
	engine_new_with_config :: proc(config: ^Config) -> ^Engine --- // takes the config
	engine_delete :: proc(engine: ^Engine) ---
	valtype_new :: proc(kind: Value_Kind) -> ^Value_Type ---
	functype_new :: proc(params, results: ^Value_Types) -> ^Function_Type --- // takes the types
	functype_delete :: proc(type: ^Function_Type) ---
	valtype_vec_new :: proc(out: ^Value_Types, size: uint, data: [^]^Value_Type) ---
	trap_message :: proc(trap: ^Trap, out: ^Bytes) ---
	trap_trace :: proc(trap: ^Trap, out: ^Frames) ---
	frame_vec_delete :: proc(frames: ^Frames) ---
	trap_delete :: proc(trap: ^Trap) ---
	byte_vec_delete :: proc(bytes: ^Bytes) ---
}

@(default_calling_convention = "c", link_prefix = "wasmtime_")
foreign lib {
	config_consume_fuel_set :: proc(config: ^Config, on: bool) ---
	config_max_wasm_stack_set :: proc(config: ^Config, size: uint) ---
	config_concurrency_support_set :: proc(config: ^Config, on: bool) ---
	config_memory_reservation_set :: proc(config: ^Config, size: u64) ---
	config_memory_guard_size_set :: proc(config: ^Config, size: u64) ---
	config_macos_use_mach_ports_set :: proc(config: ^Config, on: bool) ---
	pooling_allocation_config_new :: proc() -> ^Pool ---
	pooling_allocation_config_delete :: proc(pool: ^Pool) ---
	pooling_allocation_config_total_core_instances_set :: proc(pool: ^Pool, count: u32) ---
	pooling_allocation_config_total_memories_set :: proc(pool: ^Pool, count: u32) ---
	pooling_allocation_config_total_tables_set :: proc(pool: ^Pool, count: u32) ---
	pooling_allocation_config_max_memory_size_set :: proc(pool: ^Pool, size: uint) ---
	pooling_allocation_config_linear_memory_keep_resident_set :: proc(pool: ^Pool, size: uint) ---
	pooling_allocation_config_table_keep_resident_set :: proc(pool: ^Pool, size: uint) ---
	pooling_allocation_strategy_set :: proc(config: ^Config, pool: ^Pool) ---

	module_new :: proc(engine: ^Engine, wasm: [^]byte, size: uint, out: ^^Module) -> ^Error ---
	module_delete :: proc(module: ^Module) ---
	linker_new :: proc(engine: ^Engine) -> ^Linker ---
	linker_delete :: proc(linker: ^Linker) ---
	linker_define_func_unchecked :: proc(linker: ^Linker, module: cstring, module_size: uint, name: cstring, name_size: uint, type: ^Function_Type, callback: Callback, env: rawptr, finalizer: rawptr) -> ^Error ---
	linker_instantiate_pre :: proc(linker: ^Linker, module: ^Module, out: ^^Instance_Pre) -> ^Error ---
	instance_pre_instantiate :: proc(ready: ^Instance_Pre, store: ^Context, out: ^Instance, trap: ^^Trap) -> ^Error ---
	instance_pre_delete :: proc(ready: ^Instance_Pre) ---
	instance_export_get :: proc(store: ^Context, instance: ^Instance, name: cstring, name_size: uint, out: ^Extern) -> bool ---
	global_get :: proc(store: ^Context, global: ^Global, out: ^Kind_And_Value) ---
	global_set :: proc(store: ^Context, global: ^Global, value: ^Kind_And_Value) -> ^Error ---

	store_new :: proc(engine: ^Engine, data: rawptr, finalizer: rawptr) -> ^Store ---
	store_context :: proc(store: ^Store) -> ^Context ---
	store_limiter :: proc(store: ^Store, memory_size, table_elements, instances, tables, memories: i64) ---
	store_delete :: proc(store: ^Store) ---
	context_get_data :: proc(store: ^Context) -> rawptr ---
	context_set_fuel :: proc(store: ^Context, fuel: u64) -> ^Error ---
	context_get_fuel :: proc(store: ^Context, fuel: ^u64) -> ^Error ---
	caller_context :: proc(caller: ^Caller) -> ^Context ---
	func_call :: proc(store: ^Context, func: ^Func, args: rawptr, arg_count: uint, results: rawptr, result_count: uint, trap: ^^Trap) -> ^Error ---
	func_call_unchecked :: proc(store: ^Context, func: ^Func, args_and_results: [^]Value, count: uint, trap: ^^Trap) -> ^Error ---
	memory_data :: proc(store: ^Context, memory: ^Memory) -> [^]byte ---
	memory_data_size :: proc(store: ^Context, memory: ^Memory) -> uint ---

	trap_new :: proc(message: cstring, size: uint) -> ^Trap ---
	trap_new_code :: proc(code: Trap_Code) -> ^Trap ---
	trap_code :: proc(trap: ^Trap, code: ^Trap_Code) -> bool ---
	frame_func_name :: proc(frame: ^Frame) -> ^Bytes --- // belongs to the frame
	error_message :: proc(error: ^Error, out: ^Bytes) ---
	error_delete :: proc(error: ^Error) ---
}
