#+vet explicit-allocators
package http_server

import "core:c"
import "core:nbio"
import "core:sys/linux"
import "core:sys/linux/uring"

// _submit_early hands what this thread has started to the kernel, when half of the ring of io_uring is full of it.
//
// nbio does that once in a tick. What does not fit into the ring waits in a line, and nbio tries all of that line
// again after every 128 things that happened. With 32,000 busy connections a single tick took four seconds.
@(private)
_submit_early :: proc(l: ^nbio.Event_Loop) {
	if nbio.backend(l) != .IO_Uring {
		return
	}
	ring := &l.uring.ring
	if int(uring.sq_ready(ring)) > len(ring.sq.sqes) / 2 {
		_, _ = uring.submit(ring) // when it cannot, nbio tries again at the end of the tick, and says so
	}
}

// _accept_now takes in a client that waits at the door already.
@(private)
_accept_now :: proc(listener: nbio.TCP_Socket) -> (client: nbio.TCP_Socket, remote: nbio.Endpoint, ok: bool) {
	address: linux.Sock_Addr_Any
	fd, err := linux.accept(linux.Fd(listener), &address, {.NONBLOCK})
	if err != nil {
		return
	}
	#partial switch address.family {
	case .INET:
		remote = {nbio.IP4_Address(address.sin_addr), int(address.sin_port)}
	case .INET6:
		remote = {nbio.IP6_Address(transmute([8]u16be)address.sin6_addr), int(address.sin6_port)}
	}
	return nbio.TCP_Socket(fd), remote, true
}

// _recv_now gives what has come already, and 0 when that is nothing.
@(private)
_recv_now :: proc(socket: nbio.TCP_Socket, buf: []byte) -> int {
	n, err := linux.recv(linux.Fd(socket), buf, {.DONTWAIT})
	return n if err == nil else 0
}

foreign import libc "system:c"
foreign libc {
	@(linkage="weak") // musl has none
	malloc_trim :: proc "c" (pad: c.size_t) -> c.int ---
}

// _give_memory_back hands what is free in malloc to the system, which malloc itself does only with the end of its heap.
// It took 14 ms for 900 MB.
@(private)
_give_memory_back :: proc() {
	if malloc_trim != nil {
		malloc_trim(0)
	}
}
