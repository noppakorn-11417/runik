package skadi_loop

import "base:runtime"
import engine "../engine"

// Own is a loop for a thread that has no server.
@(private)
Own :: struct { loop: Loop, memory: runtime.Allocator, users: int }

@(thread_local, private) own: ^Own

// begin gives the loop of this thread, and makes one when there is none. It goes on for as long as somebody calls `tick`. Whoever has called
// this calls `end` once. In a thread of a server it is the one that is there.
begin :: proc(by_ready := false) -> (l: ^Loop, ok: bool) {
	if own == nil {
		if mine != nil { return mine, true }
		o := new(Own)
		if o == nil { return nil, false }
		o.memory = context.allocator
		best := engine.best()
		if !start(&o.loop, by_ready || !best.ring || !best.dense, true) { free(o); return nil, false }
		own = o
	}
	own.users += 1
	return &own.loop, true
}

// end is for whoever has called `begin`. With the last one the loop goes, and whoever still waits is not called.
end :: proc() {
	if own == nil { return }
	own.users -= 1
	if own.users > 0 { return }
	o := own
	own = nil
	close(&o.loop)
	leave(&o.loop)
	destroy(&o.loop)
	free(o, o.memory)
}
