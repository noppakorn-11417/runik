// package skadi_buf is a [dynamic]u8 without the allocator that each one would carry: 16 bytes and not 40. Whoever has one knows from which
// memory it is.
package skadi_buf

import "base:runtime"

Buf :: struct { data: [^]u8, len, cap: u32 }

bytes :: #force_inline proc(b: Buf) -> []u8 { return b.data[:b.len] }

reserve :: proc(b: ^Buf, n: int, memory: runtime.Allocator) -> runtime.Allocator_Error {
	if n <= int(b.cap) { return nil }
	if n > int(max(u32)) { return .Out_Of_Memory }       // the length has 32 bits, so an answer of 4 GB and more is refused
	data := runtime.mem_alloc_non_zeroed(n, 16, memory) or_return
	if b.len > 0 { copy(data, b.data[:b.len]) }
	if b.data != nil { runtime.mem_free_with_size(b.data, int(b.cap), memory) }
	b.data, b.cap = raw_data(data), u32(n)
	return nil
}

// room makes room for so many bytes more. Whoever asks for a little again and again gets twice as much each time.
@(require_results)
room :: proc(b: ^Buf, more: int, memory: runtime.Allocator) -> bool {
	need := int(b.len) + more
	return need <= int(b.cap) || reserve(b, max(need, 2 * int(b.cap) if b.len > 0 else 0), memory) == nil
}

// There is room: whoever calls has asked for it.
append :: #force_inline proc(b: ^Buf, data: []u8) {
	need := int(b.len) + len(data)
	assert(need <= int(b.cap))
	copy(b.data[b.len:need], data)
	b.len = u32(need)
}

delete :: proc(b: ^Buf, memory: runtime.Allocator) { if b.data != nil { runtime.mem_free_with_size(b.data, int(b.cap), memory) }; b^ = {} }

// drop takes so many bytes away from the beginning.
drop :: proc(b: ^Buf, n: int) { rest := int(b.len) - n; copy(b.data[:rest], b.data[n:int(b.len)]); b.len = u32(rest) }
