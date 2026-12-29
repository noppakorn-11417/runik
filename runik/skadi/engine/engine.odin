// package skadi_engine is one kernel or the other behind the same words: io_uring or epoll on Linux, kqueue on macOS. An engine belongs to
// the thread that has started it. Only `ring_bell` is for others.
//
//	start      with the buffers of a server, or without any
//	ask        for something, in the words of ../io
//	take       gives what has happened, and waits for something to happen, at most so many microseconds. A bell ends the waiting
//	is_ready   whether something can be read from a descriptor, or written to it, at this moment
//
// linux.odin and others.odin have the real ones, and pretended.odin the one of the simulation.
package skadi_engine

import "core:sync"
import "core:thread"

// With -define:SKADI_SIM=true the world of ../sim stands here.
PRETENDED :: #config(SKADI_SIM, false)

Best :: struct { ring, dense: bool }

@(private) best_once:  sync.Once
@(private) best_found: Best

// best says whether io_uring is allowed here, and whether it can fill buffers bit by bit. It tries that once, on a thread that is gone
// afterwards: a thread that has had a ring gets work from the kernel even after the ring is closed, and that interrupts whatever it waits for
// next. The one that asks belongs to somebody else.
best :: proc() -> Best {
	sync.once_do(&best_once, proc() {
		t := thread.create_and_start(proc() { best_found.ring, best_found.dense = has_ring() })
		if t == nil { return }
		thread.join(t)
		thread.destroy(t)
	})
	return best_found
}
