package skadi_engine

@(require) import io "../io"

// Pretended is what the world of ../sim does for an engine. It knows by the address whose engine it is.
Pretended :: struct {
	start:     proc(e: ^Engine, pool: []u8, size, stride: int) -> bool,
	destroy:   proc(e: ^Engine),
	ask:       proc(e: ^Engine, op: io.Op),
	take:      proc(e: ^Engine, out: []io.Completion, at_most: i64) -> (done: []io.Completion, more: bool),
	ring_bell: proc "contextless" (e: ^Engine),
	is_ready:  proc(fd: i32, out: bool) -> bool,
	clock:     proc() -> i64,
}

when PRETENDED {

	Engine :: struct { by_ready, dense: bool, thread: int }

	kernel: Pretended

	@(private) has_ring :: proc() -> (is_there, dense: bool) { return true, true }

	start :: proc(e: ^Engine, by_ready, dense: bool, pool: []u8, size, stride: int) -> bool { e.by_ready, e.dense = by_ready, dense; return kernel.start(e, pool, size, stride) }
	destroy   :: proc(e: ^Engine) { kernel.destroy(e) }
	ask       :: proc(e: ^Engine, op: io.Op) { kernel.ask(e, op) }
	take      :: proc(e: ^Engine, out: []io.Completion, at_most: i64) -> (done: []io.Completion, more: bool) { return kernel.take(e, out, at_most) }
	ring_bell :: proc "contextless" (e: ^Engine) { kernel.ring_bell(e) }
	is_ready  :: proc(fd: i32, out: bool) -> bool { return kernel.is_ready(fd, out) }
	clock     :: proc() -> i64 { return kernel.clock() }

}
