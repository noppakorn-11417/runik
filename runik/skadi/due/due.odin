// package skadi_due says which of very many things has to be looked at by now.
//
// A server gives each connection a time that moves away with every request, and hardly any of these times ever comes. So this is
// no list and no wheel: two bytes for each thing, side by side, and SIMD goes over all of them when the first one is due. A time
// that moves away is not even written down. Then the entry is too early, somebody looks, and puts in the right one.
//
//	put    not later than this. An earlier entry stays
//	take   what is due now, at most so many at once, and they have no entry any more. Whoever takes one puts it in again
//	next   until then there is nothing to do
package skadi_due

import "base:intrinsics"
import "core:simd"

Table :: struct {
	time:    []u16,      // in ticks, and only the last 16 bits of them
	shift:   uint,       // a tick is 1 << shift of whatever the clock counts
	first:   i64,        // the earliest entry, or earlier
	walking: bool,       // a pass was too long for one call, and goes on at `at`
	at:      int,
	seen:    i64,        // the earliest entry that this pass has left behind
}

NEVER   :: max(i64)
NOTHING :: 0xffff        // no entry. The tick with this number does not exist: what belongs there is looked at one tick later
FAR     :: 30_000        // a time further away than this many ticks is looked at in vain: once in half an hour with ticks of 65 ms
WIDE    :: 32

@(private) Times :: #simd[WIDE]u16
@(private) Left  :: #simd[WIDE]i16

make_table :: proc(t: ^Table, count: int, shift: uint) {
	t^ = {time = make([]u16, (count + WIDE - 1) &~ (WIDE - 1)), shift = shift, first = NEVER}
	for &e in t.time { e = NOTHING }
}
destroy_table :: proc(t: ^Table) { delete(t.time) }

// put says that `which` has to be looked at when it is `at`, or at most one tick later.
put :: #force_inline proc(t: ^Table, which: u32, at, now: i64) #no_bounds_check {
	// What is over is due now, however long ago it was. An entry can only be so far away from now, before and after it.
	k := now >> t.shift
	if at > now { k = (at + (1 << t.shift) - 1) >> t.shift if at < (k + FAR) << t.shift else k + FAR }
	if u16(k) == NOTHING { k += 1 }
	e := &t.time[which]
	if e^ != NOTHING && i16(u16(k) - e^) >= 0 { return }
	e^ = u16(k)
	t.first, t.seen = min(t.first, k), min(t.seen, k)
}

// all_now makes every entry due, and with `nothing_too` also those that are none.
all_now :: proc(t: ^Table, now: i64, nothing_too := false) {
	k := now >> t.shift
	if u16(k) == NOTHING { k -= 1 }
	for &e in t.time { e = u16(k) if nothing_too || e != NOTHING else NOTHING }
	if nothing_too || t.first != NEVER || t.walking { t.first, t.walking = k, false }
}

next :: #force_inline proc(t: ^Table) -> i64 { return 0 if t.walking else NEVER if t.first == NEVER else t.first << t.shift }

take :: proc(t: ^Table, now: i64, out: []u32) -> []u32 #no_bounds_check {
	k := now >> t.shift
	// Whoever has slept for longer than 16 bits can count, such as a notebook over night, looks at everything.
	if t.first != NEVER && k - t.first > 32_000 { all_now(t, now) }
	if !t.walking {
		if k < t.first { return nil }
		t.walking, t.at, t.seen = true, 0, NEVER
	}
	left_of :: #force_inline proc(block: Times, here: Times) -> Left {
		return simd.select(simd.lanes_eq(block, (Times)(u16(NOTHING))), (Left)(i16(max(i16))), transmute(Left)simd.sub(block, here))
	}
	keep :: #force_inline proc(t: ^Table, k: i64, least: Left) { if x := simd.reduce_min(least); x != max(i16) { t.seen = min(t.seen, k + i64(x)) } }
	n := 0
	here := (Times)(u16(k))
	least := (Left)(i16(max(i16)))
	for ; t.at < len(t.time); t.at += WIDE {
		// Memory for numbers of 16 bits need not begin where a vector of 64 bytes could, and x86 does not forgive that.
		block := (^Times)(&t.time[t.at])
		left := left_of(intrinsics.unaligned_load(block), here)
		if simd.reduce_min(left) <= 0 {
			for i in t.at ..< t.at + WIDE {
				if t.time[i] == NOTHING || i16(t.time[i] - u16(k)) > 0 { continue }
				if n == len(out) { keep(t, k, least); return out }
				out[n] = u32(i)
				n += 1
				t.time[i] = NOTHING
			}
			left = left_of(intrinsics.unaligned_load(block), here)
		}
		least = simd.min(least, left)
	}
	keep(t, k, least)
	t.walking, t.first = false, t.seen
	return out[:n]
}

// looked_at is for checks: when somebody looks at this one, at the latest.
looked_at :: proc(t: ^Table, which: u32, now: i64) -> i64 {
	if t.time[which] == NOTHING { return NEVER }
	k := now >> t.shift
	at := k + i64(i16(t.time[which] - u16(k)))
	return NEVER if at < t.first && !t.walking else at << t.shift
}
