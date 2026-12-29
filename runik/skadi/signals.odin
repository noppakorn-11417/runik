package skadi

import "core:c/libc"

@(private) heard_by: ^Server

@(private)
hear_signals :: proc(s: ^Server) {
	heard_by = s
	libc.signal(libc.SIGINT, heard)
	libc.signal(libc.SIGTERM, heard)
}

@(private)
hear_no_signals :: proc() {
	libc.signal(libc.SIGINT, nil)
	libc.signal(libc.SIGTERM, nil)
	heard_by = nil
}

@(private)
heard :: proc "c" (sig: i32) {
	libc.signal(sig, nil)      // from now on it does what it always does, so the next one ends the program
	if heard_by != nil { stop(heard_by) }
}
