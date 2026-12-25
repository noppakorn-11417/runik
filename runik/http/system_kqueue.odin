#+build darwin, freebsd, openbsd, netbsd
#+vet explicit-allocators
package http_server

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
