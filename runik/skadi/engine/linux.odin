#+build linux
package skadi_engine

@(require) import io "../io"
@(require) import ready "../ready"
@(require) import ring "../ring"

when !PRETENDED {

	Engine :: struct { by_ready, dense: bool, e: ready.Engine, r: ring.Ring }

	@(private)
	has_ring :: proc() -> (is_there, dense: bool) {
		r: ring.Ring
		pool: [8 * 64]u8
		if ring.make_ring(&r, pool[:], 64, 64, true) == nil { ring.destroy_ring(&r); return true, true }
		if ring.make_ring(&r, pool[:], 64, 64, false) == nil { ring.destroy_ring(&r); return true, false }
		return false, false
	}

	start :: proc(e: ^Engine, by_ready, dense: bool, pool: []u8, size, stride: int) -> bool {
		e.by_ready, e.dense = by_ready, dense
		if by_ready { ready.make_engine(&e.e, pool, size, stride); e.e.dense = dense; return ready.make_bell(&e.e) }
		return ring.make_ring(&e.r, pool, size, stride, dense) == nil && ring.make_bell(&e.r)
	}
	destroy :: proc(e: ^Engine) { if e.by_ready { ready.destroy_engine(&e.e) } else { ring.destroy_ring(&e.r) } }

	ask :: #force_inline proc(e: ^Engine, op: io.Op) { if e.by_ready { ready.ask(&e.e, op) } else { ring.ask(&e.r, op) } }
	take :: proc(e: ^Engine, out: []io.Completion, at_most: i64) -> (done: []io.Completion, more: bool) {
		if e.by_ready { return ready.take(&e.e, out, at_most) }
		return ring.take(&e.r, out, at_most)
	}
	ring_bell :: proc "contextless" (e: ^Engine) { if e.by_ready { ready.ring_bell(&e.e) } else { ring.ring_bell(&e.r) } }

	is_ready :: ring.is_ready
	clock    :: ring.clock

}
