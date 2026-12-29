package skadi_io

// Pieces is how far one receive buffer is filled, when what comes is put behind what came before, and not each time into a buffer of its
// own. Then one buffer has room for many small things, a large thing needs few calls, and all buffers together can be so small that they stay
// in the cache. A buffer is free again when it is full and when the last piece of it has come back.
Pieces :: struct { at, out: u32, full: bool }

// filled: somebody gets so many more bytes of it, which begin at `at`. `full` says that nothing more will come into it.
filled :: #force_inline proc "contextless" (p: ^Pieces, bytes: int, full: bool) -> (at: u32) {
	at = p.at
	p.at += u32(bytes)
	p.out += 1
	p.full = full
	return
}

// came_back: somebody is done with a piece.
came_back :: #force_inline proc "contextless" (p: ^Pieces) -> (free: bool) {
	p.out -= 1
	if p.out > 0 || !p.full { return false }
	p^ = {}
	return true
}
