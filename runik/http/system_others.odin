#+build !linux
#+vet explicit-allocators
package http_server

import "core:nbio"

@(private)
_submit_early :: proc(_: ^nbio.Event_Loop) {}

@(private)
_share_port :: proc(_: nbio.TCP_Socket) {}

@(private)
_waiting_at_door :: proc(_: nbio.TCP_Socket) -> int {
	return 0
}

@(private)
_accept_now :: proc(_: nbio.TCP_Socket) -> (client: nbio.TCP_Socket, remote: nbio.Endpoint, ok: bool) {
	return
}

@(private)
_kept_for :: proc(_: nbio.TCP_Socket) -> int {
	return 0
}

// _confirmed_by is not needed here: kqueue says that there is room as soon as 2 KB are free.
@(private)
_confirmed_by :: proc(_: nbio.TCP_Socket) -> int {
	return -1
}

@(private)
_give_memory_back :: proc() {}
