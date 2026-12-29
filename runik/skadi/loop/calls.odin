package skadi_loop

import "core:time"

// Each of these takes a procedure and what it gets: nothing, one value of at most 16 bytes, or two of at most 8. That is copied, so it
// needs no memory that somebody has to free.
//
//	loop.after(l, time.Second, line, proc(line: ^Line) { ... })
//	loop.wait_for(l, fd, .In, line, proc(line: ^Line, e: loop.Event) { ... }, limit = 5 * time.Second)

next  :: proc { next_0, next_1, next_2 }
after :: proc { after_0, after_1, after_2 }

// tell is for every thread. When it says yes, this call happens on the thread of the loop, once. When it says no, the loop has come to its
// end, and whoever called keeps what he wanted to give away.
tell  :: proc { tell_0, tell_1, tell_2 }

// wait_for calls once, when the descriptor can be read or written, or when the limit is up. One may wait to read and one to write: a second one is a
// mistake that ends the program, and says where.
wait_for :: proc { wait_for_0, wait_for_1, wait_for_2 }

// watch calls in every round in which the descriptor can be read, or written, until it is taken back. Who does not read what is there is
// called again and again. With epoll and kqueue this is cheaper than waiting anew each time.
watch :: proc { watch_0, watch_1, watch_2 }

next_0 :: proc(l: ^Loop, call: proc()) -> Ref { return next_call(l, call_0(call)) }
next_1 :: proc(l: ^Loop, a: $A, call: proc(a: A)) -> Ref { return next_call(l, call_1(a, call)) }
next_2 :: proc(l: ^Loop, a: $A, b: $B, call: proc(a: A, b: B)) -> Ref { return next_call(l, call_2(a, b, call)) }

after_0 :: proc(l: ^Loop, d: time.Duration, call: proc()) -> Ref { return after_call(l, d, call_0(call)) }
after_1 :: proc(l: ^Loop, d: time.Duration, a: $A, call: proc(a: A)) -> Ref { return after_call(l, d, call_1(a, call)) }
after_2 :: proc(l: ^Loop, d: time.Duration, a: $A, b: $B, call: proc(a: A, b: B)) -> Ref { return after_call(l, d, call_2(a, b, call)) }

tell_0 :: proc(l: ^Loop, call: proc()) -> bool { return tell_call(l, call_0(call)) }
tell_1 :: proc(l: ^Loop, a: $A, call: proc(a: A)) -> bool { return tell_call(l, call_1(a, call)) }
tell_2 :: proc(l: ^Loop, a: $A, b: $B, call: proc(a: A, b: B)) -> bool { return tell_call(l, call_2(a, b, call)) }

wait_for_0 :: proc(l: ^Loop, fd: $F, way: Way, call: proc(e: Event), limit: time.Duration = 0, loc := #caller_location) -> Ref { return wait_call(l, i32(fd), way, event_0(call), false, limit, loc) }
wait_for_1 :: proc(l: ^Loop, fd: $F, way: Way, a: $A, call: proc(a: A, e: Event), limit: time.Duration = 0, loc := #caller_location) -> Ref { return wait_call(l, i32(fd), way, event_1(a, call), false, limit, loc) }
wait_for_2 :: proc(l: ^Loop, fd: $F, way: Way, a: $A, b: $B, call: proc(a: A, b: B, e: Event), limit: time.Duration = 0, loc := #caller_location) -> Ref { return wait_call(l, i32(fd), way, event_2(a, b, call), false, limit, loc) }

watch_0 :: proc(l: ^Loop, fd: $F, way: Way, call: proc(e: Event), loc := #caller_location) -> Ref { return wait_call(l, i32(fd), way, event_0(call), true, 0, loc) }
watch_1 :: proc(l: ^Loop, fd: $F, way: Way, a: $A, call: proc(a: A, e: Event), loc := #caller_location) -> Ref { return wait_call(l, i32(fd), way, event_1(a, call), true, 0, loc) }
watch_2 :: proc(l: ^Loop, fd: $F, way: Way, a: $A, b: $B, call: proc(a: A, b: B, e: Event), loc := #caller_location) -> Ref { return wait_call(l, i32(fd), way, event_2(a, b, call), true, 0, loc) }

@(private) WORD :: size_of(uintptr)

call_0 :: proc(what: proc()) -> Call { return {what = rawptr(what), run = proc(c: ^Call, _: Event) { (proc())(c.what)() }} }
call_1 :: proc(a: $A, what: proc(a: A)) -> (c: Call) where size_of(A) <= 2 * WORD, align_of(A) <= WORD {
	c = {what = rawptr(what), run = proc(c: ^Call, _: Event) { (proc(a: A))(c.what)((^A)(&c.args)^) }}
	(^A)(&c.args)^ = a
	return
}
call_2 :: proc(a: $A, b: $B, what: proc(a: A, b: B)) -> (c: Call) where size_of(A) <= WORD, size_of(B) <= WORD {
	c = {what = rawptr(what), run = proc(c: ^Call, _: Event) { (proc(a: A, b: B))(c.what)((^A)(&c.args[0])^, (^B)(&c.args[1])^) }}
	(^A)(&c.args[0])^ = a
	(^B)(&c.args[1])^ = b
	return
}
event_0 :: proc(what: proc(e: Event)) -> Call { return {what = rawptr(what), run = proc(c: ^Call, e: Event) { (proc(e: Event))(c.what)(e) }} }
event_1 :: proc(a: $A, what: proc(a: A, e: Event)) -> (c: Call) where size_of(A) <= 2 * WORD, align_of(A) <= WORD {
	c = {what = rawptr(what), run = proc(c: ^Call, e: Event) { (proc(a: A, e: Event))(c.what)((^A)(&c.args)^, e) }}
	(^A)(&c.args)^ = a
	return
}
event_2 :: proc(a: $A, b: $B, what: proc(a: A, b: B, e: Event)) -> (c: Call) where size_of(A) <= WORD, size_of(B) <= WORD {
	c = {what = rawptr(what), run = proc(c: ^Call, e: Event) { (proc(a: A, b: B, e: Event))(c.what)((^A)(&c.args[0])^, (^B)(&c.args[1])^, e) }}
	(^A)(&c.args[0])^ = a
	(^B)(&c.args[1])^ = b
	return
}
