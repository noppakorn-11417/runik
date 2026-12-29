package skadi_loop

import "core:time"
import engine "../engine"

// The times of a loop are a heap in which everybody has four children: the first one is on top, and whoever comes last mostly stays at the
// bottom, because the usual limit is the same for all. Hardly any limit is ever up. So whoever is taken back leaves his entry where it is,
// and when more than half of them are for nobody, all of those go at once.

@(private)
Entry :: struct { at: i64, order, slot: u32 }

// Two at the same time are called in the order in which they were set.
@(private)
earlier :: #force_inline proc "contextless" (a, b: Entry) -> bool { return a.at < b.at || a.at == b.at && i32(a.order - b.order) < 0 }

// set_time looks at the clock itself, because the round may have begun long ago. The clock has cut off a part of a microsecond, so there is
// one more: nobody is called too early.
@(private)
set_time :: proc(l: ^Loop, slot: u32, d: time.Duration) {
	ns := max(i64(d), 0)
	now := engine.clock() if !planted(l, .Time_Of_The_Round) else l.now
	l.order += 1
	s := &l.slots[slot]
	s.order, s.timed = l.order, true
	add(&l.times, Entry{})
	rise(l.times[:], len(l.times) - 1, {now + ns / 1000 + (2 if ns % 1000 > 0 else 1), l.order, slot})
}

@(private)
is_dead :: #force_inline proc(l: ^Loop, e: Entry) -> bool {
	s := &l.slots[e.slot]
	return !s.timed || s.order != e.order && !planted(l, .Time_Of_Somebody_Else)
}

// first_time is when the first one is to be called.
@(private)
first_time :: proc(l: ^Loop) -> i64 {
	for len(l.times) > 0 {
		if !is_dead(l, l.times[0]) { return l.times[0].at }
		drop_first(l)
		l.dead -= 1
	}
	return NEVER
}

@(private)
times_up :: proc(l: ^Loop) {
	for len(l.times) > 0 && l.times[0].at <= l.now {
		e := l.times[0]
		drop_first(l)
		if is_dead(l, e) { l.dead -= 1; continue }
		s := &l.slots[e.slot]
		s.timed = false
		if s.state == .Ending { engine.ask(&l.engine, unwait(l, e.slot)); continue }
		call, waits := s.call, s.state != .Time
		event := Event.Ready
		if waits {
			// The kernel says only so much at a time, and this thread may have been away. So before anybody is blamed, there is a look.
			if planted(l, .Late_Without_A_Look) || !engine.is_ready(s.fd, s.way == .Out) { event = .Late }
			l.waits[s.fd][s.way] = 0
		}
		over(l, e.slot)
		call.run(&call, event)
	}
}

@(private)
rise :: proc(h: []Entry, i: int, e: Entry) #no_bounds_check {
	i := i
	for i > 0 {
		up := (i - 1) / 4
		if !earlier(e, h[up]) { break }
		h[i] = h[up]
		i = up
	}
	h[i] = e
}

@(private)
sink :: proc(h: []Entry, i: int, e: Entry, children := 4) #no_bounds_check {
	i := i
	for {
		k := 4 * i + 1
		if k >= len(h) { break }
		best := k
		for j in k + 1 ..< min(k + children, len(h)) { if earlier(h[j], h[best]) { best = j } }
		if !earlier(h[best], e) { break }
		h[i] = h[best]
		i = best
	}
	h[i] = e
}

@(private)
drop_first :: proc(l: ^Loop) {
	last := pop(&l.times)
	if len(l.times) > 0 { sink(l.times[:], 0, last, 2 if planted(l, .Heap_With_Two_Children) else 4) }
}

@(private)
sweep :: proc(l: ^Loop) {
	n := 0
	for e in l.times { if !is_dead(l, e) { l.times[n] = e; n += 1 } }
	resize(&l.times, n)
	l.dead = 0
	if n < 2 || planted(l, .Swept_And_Not_Sorted) { return }
	for i := (n - 2) / 4; i >= 0; i -= 1 { sink(l.times[:], i, l.times[i]) }
}
