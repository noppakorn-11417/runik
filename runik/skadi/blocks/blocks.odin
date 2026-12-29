// package skadi_blocks keeps the blocks that are given back, for the next one who asks. One thread, one cache.
package skadi_blocks

import "base:runtime"

// A small answer, a connection with TLS or its handshake, a page, a record that is not whole and what is around it, and 64 KB of an answer in records.
@(private, rodata)
CLASSES := [7]int{512, 1536, 4 << 10, 9 << 10, 17 << 10, 34 << 10, 67 << 10}
@(private, rodata)
KEPT    := [7]int{256, 256, 256, 227, 120, 60, 31}        // of each class at most so many, and not more than 2 MB
HEADER  :: 16        // which class a block has, or how large it is when it has none: `free` does not say that

Cache :: struct {
	backing: runtime.Allocator,
	free:    [7][dynamic]rawptr,
	holds:   proc(bytes: int) -> bool,       // hears of so many bytes more, or less, that somebody has. When it says no to more, there is none. May be nil
}

make_cache :: proc(c: ^Cache, backing: runtime.Allocator) { c.backing = backing; for &f in c.free { f.allocator = backing } }

destroy_cache :: proc(c: ^Cache) {
	for &f, i in c.free { for p in f { runtime.mem_free_with_size(p, CLASSES[i] + HEADER, c.backing) }; delete(f) }
}

allocator :: proc(c: ^Cache) -> runtime.Allocator { return {cache_proc, c} }

@(private)
class_of :: #force_inline proc(size: int) -> int { for s, i in CLASSES { if size <= s { return i } }; return -1 }

@(private)
take :: proc(c: ^Cache, size: int, zero: bool) -> ([]byte, runtime.Allocator_Error) {
	k := class_of(size)
	whole := CLASSES[k] if k >= 0 else size
	if c.holds != nil && !c.holds(whole) { return nil, .Out_Of_Memory }
	base: rawptr
	if k >= 0 && len(c.free[k]) > 0 { base = pop(&c.free[k]) } else {
		b, err := runtime.mem_alloc_non_zeroed(whole + HEADER, 16, c.backing)
		if err != nil {
			if c.holds != nil { c.holds(-whole) }
			return nil, err
		}
		base = raw_data(b)
	}
	(^[2]int)(base)^ = {k, whole}
	p := ([^]byte)(uintptr(base) + HEADER)
	if zero { runtime.mem_zero(p, size) }
	return p[:size], nil
}

@(private)
give :: proc(c: ^Cache, old: rawptr) {
	base := rawptr(uintptr(old) - HEADER)
	k := (^int)(base)^
	if c.holds != nil { c.holds(-(^[2]int)(base)[1]) }
	if k >= 0 && len(c.free[k]) < KEPT[k] { append(&c.free[k], base) } else { runtime.mem_free(base, c.backing) }
}

@(private)
cache_proc :: proc(data: rawptr, mode: runtime.Allocator_Mode, size, alignment: int, old: rawptr, old_size: int, loc := #caller_location) -> ([]byte, runtime.Allocator_Error) {
	c := (^Cache)(data)
	assert(alignment <= 16, "more alignment than the cache gives", loc)
	switch mode {
	case .Alloc:            return take(c, size, true)
	case .Alloc_Non_Zeroed: return take(c, size, false)
	case .Free:             if old != nil { give(c, old) }; return nil, nil
	case .Resize, .Resize_Non_Zeroed:
		if old == nil { return take(c, size, mode == .Resize) }
		if size == 0 { give(c, old); return nil, nil }
		k := (^int)(uintptr(old) - HEADER)^
		if k >= 0 && size <= CLASSES[k] {
			p := ([^]byte)(old)
			if mode == .Resize && size > old_size { runtime.mem_zero(&p[old_size], size - old_size) }
			return p[:size], nil
		}
		b, err := take(c, size, mode == .Resize)
		if err != nil { return nil, err }
		copy(b, ([^]byte)(old)[:min(old_size, size)])
		give(c, old)
		return b, nil
	case .Free_All:       return nil, .Mode_Not_Implemented
	case .Query_Features:
		if set := (^runtime.Allocator_Mode_Set)(old); set != nil { set^ = {.Alloc, .Alloc_Non_Zeroed, .Resize, .Resize_Non_Zeroed, .Free, .Query_Features} }
		return nil, nil
	case .Query_Info:     return nil, .Mode_Not_Implemented
	}
	return nil, nil
}
