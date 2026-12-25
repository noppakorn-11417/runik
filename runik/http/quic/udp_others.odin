#+build !linux
package quic

import "core:c"
import "core:net"
import "core:sys/posix"

CAN_BATCH :: false

@(private) System_In  :: struct {}
@(private) System_Out :: struct {}

@(private)
allow_gro :: proc(socket: net.UDP_Socket) -> bool {
	return false
}

// share is not of use here: only one of the sockets on a port would get anything.
share :: proc(socket: net.UDP_Socket) -> bool {
	return false
}

buffers :: proc(socket: net.UDP_Socket, bytes: int) -> (receive: int) {
	size := c.int(bytes)
	for option in ([?]posix.Sock_Option{.RCVBUF, .SNDBUF}) {
		posix.setsockopt(posix.FD(socket), posix.SOL_SOCKET, option, &size, size_of(size))
	}
	return bytes
}

receive :: proc(r: ^Receiver, socket: net.UDP_Socket) -> int {
	for i in 0 ..< r.mode.most_in {
		length := posix.socklen_t(size_of(r.from[i].data))
		n := posix.recvfrom(posix.FD(socket), &r.buf[i * r.size], c.size_t(r.size), {}, (^posix.sockaddr)(&r.from[i].data), &length)
		r.calls += 1
		if n < 0 {
			return i
		}
		r.from[i].len = u32(length)
		r.len[i], r.segment[i] = n, n
		r.datagrams += 1
	}
	return r.mode.most_in
}

send :: proc(s: ^Sender, socket: net.UDP_Socket) -> bool {
	for s.sent < s.count {
		out := &s.outs[s.sent]
		n := posix.sendto(posix.FD(socket), &s.buf[out.at], c.size_t(out.len), {}, (^posix.sockaddr)(&out.to.data) if out.to.len > 0 else nil, posix.socklen_t(out.to.len))
		s.calls += 1
		if n < 0 && (posix.errno() == .EAGAIN || posix.errno() == .ENOBUFS) {
			return false
		}
		s.datagrams += 1
		s.sent += 1
	}
	s.sent, s.count, s.used = 0, 0, 0
	return true
}
