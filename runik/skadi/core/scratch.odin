package skadi_core

import "base:runtime"

// Scratch is the temp_allocator of a handler: what it takes there is gone after its answer. Most handlers take nothing, and then this costs
// nothing. The first block stays, so that hardly anything goes to the heap.
Scratch :: struct {
	block:   []u8,
	used:    int,
	more:    [dynamic][]u8,          // for whoever needs more than that
	backing: runtime.Allocator,
}

make_scratch :: proc(x: ^Scratch, size: int, backing: runtime.Allocator) {
	x.backing = backing
	x.more.allocator = backing
	x.block = make([]u8, size, backing)
}
destroy_scratch :: proc(x: ^Scratch) { reset_scratch(x); delete(x.more); delete(x.block, x.backing) }

@(private)
reset_scratch :: #force_inline proc(x: ^Scratch) {
	x.used = 0
	if len(x.more) > 0 { for b in x.more { delete(b, x.backing) }; clear(&x.more) }
}

scratch_allocator :: proc(x: ^Scratch) -> runtime.Allocator { return {scratch_proc, x} }

@(private)
scratch_proc :: proc(data: rawptr, mode: runtime.Allocator_Mode, size, alignment: int, old: rawptr, old_size: int, loc := #caller_location) -> ([]byte, runtime.Allocator_Error) {
	x := (^Scratch)(data)
	take :: proc(x: ^Scratch, size, alignment: int, zero: bool) -> ([]byte, runtime.Allocator_Error) {
		if size == 0 { return nil, nil }
		base := uintptr(raw_data(x.block))
		at := int(runtime.align_forward_uintptr(base + uintptr(x.used), uintptr(max(alignment, 1))) - base)
		if at + size <= len(x.block) {
			x.used = at + size
			b := x.block[at:][:size]
			if zero { runtime.mem_zero(raw_data(b), size) }
			return b, nil
		}
		b, err := make([]u8, size + alignment, x.backing)
		if err != nil { return nil, err }
		append(&x.more, b)
		at = int(runtime.align_forward_uintptr(uintptr(raw_data(b)), uintptr(max(alignment, 1))) - uintptr(raw_data(b)))
		return b[at:][:size], nil
	}
	switch mode {
	case .Alloc:            return take(x, size, alignment, true)
	case .Alloc_Non_Zeroed: return take(x, size, alignment, false)
	case .Resize, .Resize_Non_Zeroed:
		if old != nil && size <= old_size { return ([^]byte)(old)[:size], nil }
		// The last piece can grow where it is.
		if base := raw_data(x.block); old != nil && uintptr(old) + uintptr(old_size) == uintptr(base) + uintptr(x.used) && int(uintptr(old) - uintptr(base)) + size <= len(x.block) {
			x.used += size - old_size
			b := ([^]byte)(old)[:size]
			if mode == .Resize { runtime.mem_zero(raw_data(b[old_size:]), size - old_size) }
			return b, nil
		}
		b, err := take(x, size, alignment, mode == .Resize)
		if err != nil { return nil, err }
		if old != nil { copy(b, ([^]byte)(old)[:old_size]) }
		return b, nil
	case .Free:             return nil, nil
	case .Free_All:         reset_scratch(x); return nil, nil
	case .Query_Features:
		if set := (^runtime.Allocator_Mode_Set)(old); set != nil { set^ = {.Alloc, .Alloc_Non_Zeroed, .Resize, .Resize_Non_Zeroed, .Free, .Free_All, .Query_Features} }
		return nil, nil
	case .Query_Info:       return nil, .Mode_Not_Implemented
	}
	return nil, nil
}
