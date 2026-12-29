// Package waits is for whoever waits until something can be read from a socket, or written to it: a connection to a database, a
// WebSocket. On a thread that has a loop of skadi they wait there, together with the requests, and on any other in the event loop
// of nbio.
//
// Where skadi is in front, the event loop of nbio goes round inside of the other one. Waiting there works as well, but then the kernel
// is asked four times more whenever something comes.
package waits

import "base:runtime"
import "core:nbio"
import "core:net"
import "core:time"
import "../skadi/loop"

Way :: loop.Way

// Wait is somebody who waits. {} is nobody.
Wait :: struct {
	op:  ^nbio.Operation,
	ref: loop.Ref,
}

@(private, thread_local)
here: struct {
	loop:   ^loop.Loop,
	memory: runtime.Allocator, // the context.allocator of whoever is called
	after:  proc(),
}

// use_loop says that this thread has a loop of skadi, or with nil that it has none any more. `after` is called after everybody who
// waited there, because what he does can be something for the event loop of nbio too.
use_loop :: proc(l: ^loop.Loop, after: proc() = nil) {
	here = {l, context.allocator, after}
}

// for_socket calls once, when it is worth a try, or when nothing has come until the limit. Now and then there is nothing after all.
// For each socket one may wait to read and one to write.
for_socket :: proc(socket: net.TCP_Socket, way: Way, who: ^$T, call: proc(who: ^T, is_late: bool), limit: time.Duration = 0) -> Wait {
	if here.loop != nil {
		return {ref = loop.wait_for(here.loop, socket, way, who, call, proc(who: ^T, call: proc(who: ^T, is_late: bool), e: loop.Event) {
				context.allocator = here.memory
				call(who, e == .Late)
				here.after()
			}, limit)}
	}
	events := nbio.Poll_Events{.Receive} if way == .In else {.Send}
	return {op = nbio.poll_poly2(socket, events, who, call, proc(op: ^nbio.Operation, who: ^T, call: proc(who: ^T, is_late: bool)) {
			call(who, op.poll.result == .Timeout)
		}, timeout = limit if limit > 0 else nbio.NO_TIMEOUT)}
}

// give_up: nobody is called for this one any more, and nobody waits. That comes before the socket is closed.
give_up :: proc(w: ^Wait) {
	switch {
	case w.op != nil:
		nbio.remove(w.op)
	case w.ref != {} && here.loop != nil:
		loop.take_back(here.loop, w.ref)
	}
	w^ = {}
}

// round is another number in each round of the loop.
round :: proc() -> i64 {
	return i64(here.loop.round) if here.loop != nil else nbio.now()._nsec
}
