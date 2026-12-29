#+vet explicit-allocators
package http_server

import "core:c"
import "core:container/queue"
import "core:nbio"
import "core:sys/linux"
import "core:sys/linux/uring"
import "core:sys/posix"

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

// _share_port lets other sockets listen on the port of this one. Both of them have to say so before they are bound.
@(private)
_share_port :: proc(socket: nbio.TCP_Socket) {
	REUSEPORT :: posix.Sock_Option(15)
	yes := b32(true)
	posix.setsockopt(posix.FD(socket), posix.SOL_SOCKET, REUSEPORT, &yes, size_of(yes))
}

// _waiting_at_door says how many clients the kernel has let in that no thread has accepted yet.
@(private)
_waiting_at_door :: proc(listener: nbio.TCP_Socket) -> int {
	TCP_INFO :: posix.Sock_Option(11)
	info: [8]u32 // the start of struct tcp_info. For a listener, tcpi_unacked is the length of the line
	size := posix.socklen_t(size_of(info))
	if posix.getsockopt(posix.FD(listener), posix.IPPROTO_TCP, TCP_INFO, &info, &size) != .OK {
		return 0
	}
	return int(info[6])
}

// _accept_now takes in a client that waits at the door already.
@(private)
_accept_now :: proc(listener: nbio.TCP_Socket) -> (client: nbio.TCP_Socket, remote: nbio.Endpoint, ok: bool) {
	address: linux.Sock_Addr_Any
	fd, err := linux.accept(linux.Fd(listener), &address, {.NONBLOCK})
	if err != nil {
		return
	}
	if nbio.backend() == .EPoll {
		_ = nbio.associate_socket(nbio.TCP_Socket(fd)) // its number may have been somebody else's before
	}
	#partial switch address.family {
	case .INET:
		remote = {nbio.IP4_Address(address.sin_addr), int(address.sin_port)}
	case .INET6:
		remote = {nbio.IP6_Address(transmute([8]u16be)address.sin6_addr), int(address.sin6_port)}
	}
	return nbio.TCP_Socket(fd), remote, true
}

foreign import libc "system:c"
foreign libc {
	@(linkage="weak") // musl has none
	malloc_trim :: proc "c" (pad: c.size_t) -> c.int ---
}

// _kept_for says how much memory the kernel has in use for a socket: for what came and nobody has read yet, and for what the
// client has not taken.
@(private)
_kept_for :: proc(socket: nbio.TCP_Socket) -> int {
	MEMINFO :: posix.Sock_Option(55)
	info: struct {received, most_received, sending, most_sending, ready, to_send, options, came_meanwhile, lost: u32}
	size := posix.socklen_t(size_of(info))
	if posix.getsockopt(posix.FD(socket), posix.SOL_SOCKET, MEMINFO, &info, &size) != .OK {
		return 0
	}
	return int(info.received) + int(info.to_send) + int(info.came_meanwhile)
}

// _confirmed_by says how many bytes have arrived at the other side since it connected. With them is what came there although
// something in front of it was lost: on a slow line it can take many seconds until that comes once more.
@(private)
_confirmed_by :: proc(socket: nbio.TCP_Socket) -> int {
	TCP_INFO :: posix.Sock_Option(11)
	info: struct { // the start of struct tcp_info
		_:           [16]u8,
		snd_mss:     u32,
		_:           [2]u32,
		sacked:      u32, // packets behind a gap
		_:           [22]u32,
		bytes_acked: u64, // since Linux 4.1
	}
	#assert(offset_of(info.sacked) == 28 && offset_of(info.bytes_acked) == 120)
	size := posix.socklen_t(size_of(info))
	if posix.getsockopt(posix.FD(socket), posix.IPPROTO_TCP, TCP_INFO, &info, &size) != .OK || size < size_of(info) {
		return -1
	}
	return int(info.bytes_acked) + int(info.sacked) * int(info.snd_mss)
}

// _give_memory_back hands what is free in malloc to the system, which malloc itself does only with the end of its heap.
// It took 14 ms for 900 MB.
@(private)
_give_memory_back :: proc() {
	if malloc_trim != nil {
		malloc_trim(0)
	}
}

// _take_from_host makes a socket of the host one of nbio on this thread. A call may not wait for it any more, and its number may have been
// somebody else's before.
@(private)
_take_from_host :: proc(socket: nbio.TCP_Socket) -> bool {
	FIONBIO :: 0x5421
	yes: i32 = 1
	nbio.disassociate_socket(socket)
	return linux.ioctl(linux.Fd(socket), FIONBIO, uintptr(&yes)) == 0
}

// guest_descriptor can be read when something has happened in the event loop of nbio on this thread. That one has to be epoll: a ring of
// io_uring does not say everything.
guest_descriptor :: proc() -> i32 {
	return i32(nbio.current_thread_event_loop().epoll.epfd)
}

// guest_has_more tells whether something waits that only the next guest_round does.
guest_has_more :: proc() -> bool {
	l := nbio.current_thread_event_loop()
	return l.queue.count > 0 || queue.len(l.epoll.completed) > 0 || len(l.epoll.dirty_fds) > 0
}
