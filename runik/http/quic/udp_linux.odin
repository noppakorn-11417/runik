package quic

import "base:intrinsics"
import "core:mem"
import "core:net"
import "core:sys/linux"

CAN_BATCH :: true

@(private)
Control :: struct {
	len:   uint,
	level: i32,
	type:  i32,
	value: i32,
	_:     i32,
}

@(private)
System_In :: struct {
	iov:     [MOST][1]linux.IO_Vec,
	control: [MOST]Control,
	msgs:    [MOST]linux.MMsg_Hdr,
}

@(private)
System_Out :: struct {
	iov:     [MOST][1]linux.IO_Vec,
	control: [MOST]Control,
	msgs:    [MOST]linux.MMsg_Hdr,
}

@(private)
allow_gro :: proc(socket: net.UDP_Socket) -> bool {
	on := i32(1)
	return linux.setsockopt(linux.Fd(socket), linux.SOL_UDP, linux.Socket_UDP_Option.GRO, &on) == .NONE
}

// share lets every thread have a socket of its own on the same port. A client always comes to the same one.
share :: proc(socket: net.UDP_Socket) -> bool {
	on := i32(1)
	return linux.setsockopt(linux.Fd(socket), linux.SOL_SOCKET, linux.Socket_Option.REUSEPORT, &on) == .NONE
}

// buffers asks for room in the kernel. Without rights it gives at most net.core.rmem_max, and says so.
buffers :: proc(socket: net.UDP_Socket, bytes: int) -> (receive: int) {
	size := i32(bytes)
	fd := linux.Fd(socket)
	if linux.setsockopt(fd, linux.SOL_SOCKET, linux.Socket_Option.RCVBUFFORCE, &size) != .NONE {
		linux.setsockopt(fd, linux.SOL_SOCKET, linux.Socket_Option.RCVBUF, &size)
	}
	if linux.setsockopt(fd, linux.SOL_SOCKET, linux.Socket_Option.SNDBUFFORCE, &size) != .NONE {
		linux.setsockopt(fd, linux.SOL_SOCKET, linux.Socket_Option.SNDBUF, &size)
	}
	got: i32
	linux.getsockopt(fd, linux.SOL_SOCKET, linux.Socket_Option.RCVBUF, &got)
	return int(got) / 2
}

receive :: proc(r: ^Receiver, socket: net.UDP_Socket) -> int {
	sys := &r.system
	for i in 0 ..< r.mode.most_in {
		sys.iov[i][0] = {&r.buf[i * r.size], uint(r.size)}
		sys.msgs[i].hdr = {
			name    = &r.from[i].data,
			namelen = size_of(r.from[i].data),
			iov     = sys.iov[i][:],
			control = mem.ptr_to_bytes(&sys.control[i]) if r.mode.gro else nil,
		}
	}
	// `linux.recvmmsg` of dev-2026-12a leaves out the last argument, the timeout, so the kernel takes what the register has
	// for a pointer, and mostly answers EFAULT.
	flags := linux.Socket_Msg{.DONTWAIT}
	n := int(intrinsics.syscall(linux.SYS_recvmmsg, uintptr(socket), uintptr(&sys.msgs[0]), uintptr(r.mode.most_in), uintptr(transmute(i32)flags), 0))
	r.calls += 1
	if n < 0 {
		return 0
	}
	for i in 0 ..< n {
		m := &sys.msgs[i]
		r.from[i].len = u32(m.hdr.namelen)
		r.len[i] = int(m.len)
		r.segment[i] = int(m.len)
		if c := &sys.control[i]; len(m.hdr.control) >= size_of(Control) - 4 && c.level == 17 && c.type == i32(linux.Socket_UDP_Option.GRO) {
			r.segment[i] = int(c.value)
		}
		r.datagrams += (r.len[i] + r.segment[i] - 1) / max(r.segment[i], 1)
	}
	return n
}

// send says whether the kernel took everything. If not, call it again when the socket can be written.
send :: proc(s: ^Sender, socket: net.UDP_Socket) -> bool {
	sys := &s.system
	for s.sent < s.count {
		n := 0
		for &out in s.outs[s.sent:s.count] {
			if n == s.mode.most_out {
				break
			}
			sys.iov[n][0] = {&s.buf[out.at], uint(out.len)}
			sys.msgs[n].hdr = {
				name    = &out.to.data,
				namelen = i32(out.to.len),
				iov     = sys.iov[n][:],
			}
			if out.len > out.segment {
				sys.control[n] = {len = 18, level = 17, type = i32(linux.Socket_UDP_Option.SEGMENT), value = i32(out.segment)}
				sys.msgs[n].hdr.control = mem.ptr_to_bytes(&sys.control[n])[:24]
			}
			s.datagrams += (out.len + out.segment - 1) / out.segment
			n += 1
		}
		took, err := linux.sendmmsg(linux.Fd(socket), sys.msgs[:n], {.DONTWAIT, .NOSIGNAL})
		s.calls += 1
		#partial switch err {
		case .NONE:
			s.sent += took
		case .EAGAIN, .ENOBUFS:
			return false
		case .EINTR:
		case:
			s.sent += 1 // this one cannot go: a packet that is lost
		}
	}
	s.sent, s.count, s.used = 0, 0, 0
	return true
}
