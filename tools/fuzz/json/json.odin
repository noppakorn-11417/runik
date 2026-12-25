// Feeds bytes from libFuzzer to the JSON reader of Runik.
package fuzz_json

import runik "fuzz_root:runik"
import "base:runtime"
import "core:fmt"
import "core:mem"

State :: enum {open, paid, sent}
Inner :: struct {
	name:  string,
	count: i64,
	note:  Maybe(string),
}
Everything :: struct {
	id:     i64,
	small:  i32,
	price:  f64,
	title:  string,
	done:   bool,
	state:  State,
	data:   runik.Bytes,
	at:     runik.Time,
	after:  Maybe(i64),
	inner:  Inner,
	list:   []Inner,
	words:  []string,
	any:    runik.Json,
}

@(export)
LLVMFuzzerInitialize :: proc "c" (argc: ^i32, argv: ^^cstring) -> i32 {
	context = runtime.default_context()
	#force_no_inline runtime._startup_runtime()
	return 0
}

@(export)
LLVMFuzzerTestOneInput :: proc "c" (data: [^]u8, size: uint) -> i32 {
	context = runtime.default_context()
	// Every value is a block of libc, so that AddressSanitizer sees its bounds. The list frees them.
	blocks: Blocks
	context.allocator = {blocks_proc, &blocks}
	defer blocks_free(&blocks)

	text := string(data[:size])
	value, problem := runik.from_json(text, type_info_of(Everything))
	if problem == "" {
		// What was taken has to be written, and read again as the same.
		once, ok := runik.to_json((^Everything)(value)^)
		if ok {
			again, second := runik.from_json(once, type_info_of(Everything))
			if second != "" {
				fmt.eprintfln("%q was taken, and its own text is refused: %s\n%s", text, second, once)
				runtime.trap()
			}
			twice, _ := runik.to_json((^Everything)(again)^)
			if once != twice {
				fmt.eprintfln("%q\n%s\n%s", text, once, twice)
				runtime.trap()
			}
		}
	}
	any_value, _ := runik.from_json(text, type_info_of(runik.Json))
	_ = any_value
	free_all(context.temp_allocator)
	return 0
}

Blocks :: struct {
	first: ^Block,
}
Block :: struct {
	next: ^Block,
	data: rawptr,
}

foreign import libc "system:c"
foreign libc {
	calloc :: proc "c" (n, size: uint) -> rawptr ---
	free   :: proc "c" (p: rawptr) ---
	memcpy :: proc "c" (a, b: rawptr, n: uint) -> rawptr ---
}

blocks_proc :: proc(data: rawptr, mode: mem.Allocator_Mode, size, alignment: int, old: rawptr, old_size: int, loc := #caller_location) -> ([]byte, mem.Allocator_Error) {
	b := (^Blocks)(data)
	switch mode {
	case .Alloc, .Alloc_Non_Zeroed, .Resize, .Resize_Non_Zeroed:
		if size == 0 {
			return nil, nil
		}
		p := calloc(1, uint(size))
		if p == nil {
			return nil, .Out_Of_Memory
		}
		node := (^Block)(calloc(1, size_of(Block)))
		node.next, node.data = b.first, p
		b.first = node
		if old != nil {
			memcpy(p, old, uint(min(size, old_size)))
		}
		return ([^]byte)(p)[:size], nil
	case .Free:
		return nil, nil
	case .Free_All:
		blocks_free(b)
		return nil, nil
	case .Query_Features, .Query_Info:
	}
	return nil, .Mode_Not_Implemented
}

blocks_free :: proc(b: ^Blocks) {
	for node := b.first; node != nil; {
		next := node.next
		free(node.data)
		free(node)
		node = next
	}
	b.first = nil
}
