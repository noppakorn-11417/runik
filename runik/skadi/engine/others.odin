#+build !linux
package skadi_engine

@(require) import io "../io"
@(require) import ready "../ready"

when !PRETENDED {

	Engine :: struct { e: ready.Engine }

	@(private) has_ring :: proc() -> (is_there, dense: bool) { return false, false }

	start :: proc(e: ^Engine, _, dense: bool, pool: []u8, size, stride: int) -> bool { ready.make_engine(&e.e, pool, size, stride); e.e.dense = dense; return ready.make_bell(&e.e) }
	destroy :: proc(e: ^Engine) { ready.destroy_engine(&e.e) }

	ask       :: #force_inline proc(e: ^Engine, op: io.Op) { ready.ask(&e.e, op) }
	take      :: proc(e: ^Engine, out: []io.Completion, at_most: i64) -> (done: []io.Completion, more: bool) { return ready.take(&e.e, out, at_most) }
	ring_bell :: proc "contextless" (e: ^Engine) { ready.ring_bell(&e.e) }

	is_ready :: ready.is_ready
	clock    :: ready.clock

}
