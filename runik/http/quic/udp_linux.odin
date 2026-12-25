package quic

import "base:intrinsics"
import "core:mem"
import "core:net"
import "core:sys/linux"

CAN_BATCH :: true

@(private="file") IPPROTO_IP       :: 0
@(private="file") IPPROTO_IPV6     :: 41
@(private="file") IP_PKTINFO       :: 8
@(private="file") IPV6_RECVPKTINFO :: 49
@(private="file") IPV6_PKTINFO     :: 50

@(private="file")
Cmsg_Hdr :: struct {
	len:   uint,
	level: i32,
	type:  i32,
}

@(private="file")
In_Pktinfo :: struct {
	ifindex:  u32,
	spec_dst: [4]u8,
	addr:     [4]u8,
}

@(private="file")
In6_Pktinfo :: struct {
	addr:    [16]u8,
	ifindex: u32,
}

@(private="file")
Control_Buf :: struct #align (8) {
	data: [96]u8,
}

@(private)
System_In :: struct {
	iov:     [MOST][1]linux.IO_Vec,
	control: [MOST]Control_Buf,
	msgs:    [MOST]linux.MMsg_Hdr,
}

@(private)
System_Out :: struct {
	iov:     [MOST][1]linux.IO_Vec,
	control: [MOST]Control_Buf,
	msgs:    [MOST]linux.MMsg_Hdr,
}

@(private="file")
cmsg_align :: #force_inline proc(n: uint) -> uint {
	return (n + 7) & ~uint(7)
}

@(private)
allow_gro :: proc(socket: net.UDP_Socket) -> bool {
	on := i32(1)
	return linux.setsockopt(linux.Fd(socket), linux.SOL_UDP, linux.Socket_UDP_Option.GRO, &on) == .NONE
}

// enable_pktinfo asks the kernel to report the destination local IP on each received datagram.
enable_pktinfo :: proc(socket: net.UDP_Socket, is_v6: bool) -> bool {
	on := i32(1)
	level := i32(IPPROTO_IPV6 if is_v6 else IPPROTO_IP)
	opt := i32(IPV6_RECVPKTINFO if is_v6 else IP_PKTINFO)
	return intrinsics.syscall(linux.SYS_setsockopt, uintptr(socket), uintptr(level), uintptr(opt), uintptr(&on), size_of(on)) == 0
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
			control = sys.control[i].data[:],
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
		r.local[i] = {}
		ctrl := m.hdr.control
		for off := uint(0); off + size_of(Cmsg_Hdr) <= uint(len(ctrl)); {
			hdr := (^Cmsg_Hdr)(&ctrl[off])
			if hdr.len < size_of(Cmsg_Hdr) || off + hdr.len > uint(len(ctrl)) {
				break
			}
			body := ctrl[off + size_of(Cmsg_Hdr) : off + hdr.len]
			if hdr.level == 17 && hdr.type == i32(linux.Socket_UDP_Option.GRO) && len(body) >= 2 {
				r.segment[i] = int((^u16)(raw_data(body))^)
			} else if hdr.level == IPPROTO_IP && hdr.type == IP_PKTINFO && len(body) >= size_of(In_Pktinfo) {
				pi := (^In_Pktinfo)(raw_data(body))
				r.local[i] = {family = 4, ifindex = pi.ifindex}
				copy(r.local[i].addr[:4], pi.spec_dst[:])
			} else if hdr.level == IPPROTO_IPV6 && hdr.type == IPV6_PKTINFO && len(body) >= size_of(In6_Pktinfo) {
				pi6 := (^In6_Pktinfo)(raw_data(body))
				r.local[i] = {family = 6, ifindex = pi6.ifindex, addr = pi6.addr}
			}
			step := cmsg_align(hdr.len)
			if step == 0 {
				break
			}
			off += step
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
			ctrl := sys.control[n].data[:]
			off := uint(0)
			if out.len > out.segment {
				seg_len := uint(size_of(Cmsg_Hdr) + size_of(u16))
				hdr := (^Cmsg_Hdr)(&ctrl[off])
				hdr^ = {len = seg_len, level = 17, type = i32(linux.Socket_UDP_Option.SEGMENT)}
				val := u16(out.segment)
				mem.copy(&ctrl[off + size_of(Cmsg_Hdr)], &val, size_of(val))
				off += cmsg_align(seg_len)
			}
			if out.local.family == 4 {
				pi_len := uint(size_of(Cmsg_Hdr) + size_of(In_Pktinfo))
				hdr := (^Cmsg_Hdr)(&ctrl[off])
				hdr^ = {len = pi_len, level = IPPROTO_IP, type = IP_PKTINFO}
				pi := In_Pktinfo{}
				copy(pi.spec_dst[:], out.local.addr[:4])
				mem.copy(&ctrl[off + size_of(Cmsg_Hdr)], &pi, size_of(pi))
				off += cmsg_align(pi_len)
			} else if out.local.family == 6 {
				pi6_len := uint(size_of(Cmsg_Hdr) + size_of(In6_Pktinfo))
				hdr := (^Cmsg_Hdr)(&ctrl[off])
				hdr^ = {len = pi6_len, level = IPPROTO_IPV6, type = IPV6_PKTINFO}
				pi6 := In6_Pktinfo{addr = out.local.addr, ifindex = out.local.ifindex}
				mem.copy(&ctrl[off + size_of(Cmsg_Hdr)], &pi6, size_of(pi6))
				off += cmsg_align(pi6_len)
			}
			if off > 0 {
				sys.msgs[n].hdr.control = ctrl[:off]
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
