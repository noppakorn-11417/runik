#+build darwin, freebsd, openbsd, netbsd
#+vet explicit-allocators
package http_server

import "core:container/queue"
import "core:nbio"
import "core:sys/kqueue"
import "core:sys/posix"

// _go_on takes back what nbio could not, and says whether there was any of that. Then the event loop can go on.
//
// nbio sends the changes of a tick in one kevent. To take back the wait for a socket that is closed by then fails, which
// does no harm, and kevent gives back each of those. But nbio has room for 128. With one more kevent stops there, and
// nbio hands that out as an error of its loop. Nothing is lost by then: it still has all of the changes. So these are
// taken back one by one. The others go out with the next tick, and to send one of them twice changes nothing.
@(private)
_go_on :: proc(l: ^nbio.Event_Loop) -> bool {
	kept := 0
	for change in l.pending {
		if .Delete in change.flags {
			at_once: posix.timespec
			_, _ = kqueue.kevent(l.kqueue, {change}, nil, &at_once)
		} else {
			l.pending[kept] = change
			kept += 1
		}
	}
	defer resize(&l.pending, kept)
	return kept < len(l.pending)
}

@(private)
_take_from_host :: proc(socket: nbio.TCP_Socket) -> bool {
	return nbio.associate_socket(socket) == nil
}

// guest_descriptor can be read when something has happened in the event loop of nbio on this thread.
guest_descriptor :: proc() -> i32 {
	return i32(nbio.current_thread_event_loop().kqueue)
}

// guest_has_more tells whether something waits that only the next guest_round does.
guest_has_more :: proc() -> bool {
	l := nbio.current_thread_event_loop()
	return l.queue.count > 0 || queue.len(l.completed) > 0 || len(l.pending) > 0
}
