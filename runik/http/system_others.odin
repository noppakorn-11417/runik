#+build !linux
#+vet explicit-allocators
package http_server

import "core:nbio"

@(private)
_submit_early :: proc(_: ^nbio.Event_Loop) {}

@(private)
_accept_now :: proc(_: nbio.TCP_Socket) -> (client: nbio.TCP_Socket, remote: nbio.Endpoint, ok: bool) {
	return
}

@(private)
_recv_now :: proc(_: nbio.TCP_Socket, _: []byte) -> int {
	return 0
}

@(private)
_give_memory_back :: proc() {}
