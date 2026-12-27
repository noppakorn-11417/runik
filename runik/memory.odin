#+build !freestanding
package runik

import "base:runtime"
import "core:c/libc"
import "core:mem"

// AddressSanitizer only knows the bounds an allocator tells it. An arena is one block to it, and
// Odin's heap allocator pads every allocation. So a sanitized build gives each piece its own libc
// allocation of the exact size, and a read past the end or after the turn is caught.
@(private)
SANITIZED :: .Address in ODIN_SANITIZER_FLAGS

// Memory is what a turn allocates from. It is freed all at once and can be used again.
@(private)
Memory :: struct {
	arena:  runtime.Arena,
	pieces: [dynamic]rawptr,
}

@(private)
allocator_of :: proc(memory: ^Memory) -> runtime.Allocator {
	when SANITIZED {
		memory.pieces.allocator = runtime.heap_allocator()
		return {exact_allocator_proc, &memory.pieces}
	} else {
		memory.arena.backing_allocator = runtime.heap_allocator()
		return runtime.arena_allocator(&memory.arena)
	}
}

@(private)
free_memory :: proc(memory: ^Memory) {
	when SANITIZED {
		for piece in memory.pieces {
			libc.free(piece)
		}
		delete(memory.pieces)
		memory.pieces = {}
	} else {
		runtime.arena_destroy(&memory.arena)
	}
}

// empty_memory frees everything in it, and keeps a block for what comes next.
@(private)
empty_memory :: proc(memory: ^Memory) {
	when SANITIZED {
		free_memory(memory)
	} else {
		runtime.arena_free_all(&memory.arena)
	}
}

@(private)
size_of_memory :: proc(memory: ^Memory) -> int {
	when SANITIZED {
		return 0 // nobody has counted it
	} else {
		return int(memory.arena.total_capacity)
	}
}

@(private)
store_allocator :: proc() -> runtime.Allocator {
	when SANITIZED {
		return {exact_allocator_proc, nil}
	} else {
		return runtime.heap_allocator()
	}
}

// With a list in allocator_data, pieces live until the whole list is freed, like in an arena.
@(private)
exact_allocator_proc :: proc(allocator_data: rawptr, mode: runtime.Allocator_Mode, size, alignment: int, old_memory: rawptr, old_size: int, loc := #caller_location) -> ([]byte, runtime.Allocator_Error) {
	pieces := (^[dynamic]rawptr)(allocator_data)
	switch mode {
	case .Alloc, .Alloc_Non_Zeroed, .Resize, .Resize_Non_Zeroed:
		if size == 0 {
			return nil, nil
		}
		ptr: rawptr
		if alignment <= 16 {
			ptr = libc.malloc(uint(size))
		} else {
			ptr = libc.aligned_alloc(uint(alignment), uint(mem.align_forward_int(size, alignment)))
		}
		if ptr == nil {
			return nil, .Out_Of_Memory
		}
		mem.zero(ptr, size)
		if old_memory != nil {
			mem.copy(ptr, old_memory, min(size, old_size))
		}
		if pieces != nil {
			append(pieces, ptr)
		} else {
			libc.free(old_memory)
		}
		return mem.byte_slice(ptr, size), nil
	case .Free:
		if pieces == nil {
			libc.free(old_memory)
		}
		return nil, nil
	case .Free_All, .Query_Features, .Query_Info:
	}
	return nil, .Mode_Not_Implemented
}
