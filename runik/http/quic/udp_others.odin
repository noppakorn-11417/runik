#+build !linux
package quic

import "core:c"
import "core:mem"
import "core:net"
import "core:sys/posix"

CAN_BATCH :: false

@(private) System_In  :: struct {}
@(private) System_Out :: struct {}

@(private="file") IPPROTO_IP       :: 0
@(private="file") IPPROTO_IPV6     :: 41
@(private="file") IP_PKTINFO       :: 26 when ODIN_OS == .Darwin else 0
@(private="file") IPV6_RECVPKTINFO :: 61 when ODIN_OS == .Darwin else 0
@(private="file") IPV6_PKTINFO     :: 46 when ODIN_OS == .Darwin else 0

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
cmsg_align :: #force_inline proc(n: uint) -> uint {
	when ODIN_OS == .Darwin {
		return (n + 3) & ~uint(3)
	} else {
		return (n + 7) & ~uint(7)
	}
}

@(private)
allow_gro :: proc(socket: net.UDP_Socket) -> bool {
	return false
}

// enable_pktinfo asks the kernel to report the destination local IP on each received datagram.
enable_pktinfo :: proc(socket: net.UDP_Socket, is_v6: bool) -> bool {
	when ODIN_OS == .Darwin {
		on := c.int(1)
		level := c.int(IPPROTO_IPV6 if is_v6 else IPPROTO_IP)
		opt := c.int(IPV6_RECVPKTINFO if is_v6 else IP_PKTINFO)
		return posix.setsockopt(posix.FD(socket), level, transmute(posix.Sock_Option)opt, &on, size_of(on)) == .OK
	} else {
		return false
	}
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
		ctrl_buf: struct #align (8) {
			data: [96]u8,
		}
		ctrl := ctrl_buf.data[:]
		iov := posix.iovec{iov_base = &r.buf[i * r.size], iov_len = c.size_t(r.size)}
		msg := posix.msghdr{
			msg_name       = &r.from[i].data,
			msg_namelen    = posix.socklen_t(size_of(r.from[i].data)),
			msg_iov        = &iov,
			msg_iovlen     = 1,
			msg_control    = &ctrl[0],
			msg_controllen = posix.socklen_t(len(ctrl)),
		}
		n := posix.recvmsg(posix.FD(socket), &msg, {})
		r.calls += 1
		if n < 0 {
			return i
		}
		r.from[i].len = u32(msg.msg_namelen)
		r.len[i], r.segment[i] = int(n), int(n)
		r.local[i] = {}
		when ODIN_OS == .Darwin {
			hdr_size := uint(size_of(posix.cmsghdr))
			clen := uint(msg.msg_controllen)
			for off := uint(0); off + hdr_size <= clen; {
				hdr := (^posix.cmsghdr)(&ctrl[off])
				hlen := uint(hdr.cmsg_len)
				if hlen < hdr_size || off + hlen > clen {
					break
				}
				body := ctrl[off + cmsg_align(hdr_size) : off + hlen]
				if hdr.cmsg_level == IPPROTO_IP && hdr.cmsg_type == IP_PKTINFO && len(body) >= size_of(In_Pktinfo) {
					pi := (^In_Pktinfo)(raw_data(body))
					r.local[i] = {family = 4, ifindex = pi.ifindex}
					copy(r.local[i].addr[:4], pi.spec_dst[:])
				} else if hdr.cmsg_level == IPPROTO_IPV6 && hdr.cmsg_type == IPV6_PKTINFO && len(body) >= size_of(In6_Pktinfo) {
					pi6 := (^In6_Pktinfo)(raw_data(body))
					r.local[i] = {family = 6, ifindex = pi6.ifindex, addr = pi6.addr}
				}
				step := cmsg_align(hlen)
				if step == 0 {
					break
				}
				off += step
			}
		}
		r.datagrams += 1
	}
	return r.mode.most_in
}

send :: proc(s: ^Sender, socket: net.UDP_Socket) -> bool {
	for s.sent < s.count {
		out := &s.outs[s.sent]
		iov := posix.iovec{iov_base = &s.buf[out.at], iov_len = c.size_t(out.len)}
		msg := posix.msghdr{
			msg_name    = (^posix.sockaddr)(&out.to.data) if out.to.len > 0 else nil,
			msg_namelen = posix.socklen_t(out.to.len),
			msg_iov     = &iov,
			msg_iovlen  = 1,
		}
		ctrl_buf: struct #align (8) {
			data: [64]u8,
		}
		ctrl := ctrl_buf.data[:]
		when ODIN_OS == .Darwin {
			hdr_size := cmsg_align(uint(size_of(posix.cmsghdr)))
			if out.local.family == 4 {
				total := hdr_size + size_of(In_Pktinfo)
				hdr := (^posix.cmsghdr)(&ctrl[0])
				hdr^ = {cmsg_len = posix.socklen_t(total), cmsg_level = IPPROTO_IP, cmsg_type = IP_PKTINFO}
				pi := In_Pktinfo{}
				copy(pi.spec_dst[:], out.local.addr[:4])
				mem.copy(&ctrl[hdr_size], &pi, size_of(pi))
				msg.msg_control = &ctrl[0]
				msg.msg_controllen = posix.socklen_t(cmsg_align(total))
			} else if out.local.family == 6 {
				total := hdr_size + size_of(In6_Pktinfo)
				hdr := (^posix.cmsghdr)(&ctrl[0])
				hdr^ = {cmsg_len = posix.socklen_t(total), cmsg_level = IPPROTO_IPV6, cmsg_type = IPV6_PKTINFO}
				pi6 := In6_Pktinfo{addr = out.local.addr, ifindex = out.local.ifindex}
				mem.copy(&ctrl[hdr_size], &pi6, size_of(pi6))
				msg.msg_control = &ctrl[0]
				msg.msg_controllen = posix.socklen_t(cmsg_align(total))
			}
		}
		n := posix.sendmsg(posix.FD(socket), &msg, {})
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
