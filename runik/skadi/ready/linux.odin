#+build linux
package skadi_ready

@(require) import "base:runtime"
@(require) import "core:fmt"
@(require) import "core:sys/linux"
@(require) import "core:sys/posix"
@(require) import io "../io"

when !PRETENDED {

	@(private) raw :: #force_inline proc(fd: i32) -> linux.Fd { return linux.Fd(fd) }
	@(private) said :: #force_inline proc(n: int, e: linux.Errno) -> int { return n if e == nil else -int(e) }

	@(private) poll_make :: proc() -> i32 { fd, e := linux.epoll_create1({.FDCLOEXEC}); fmt.assertf(e == nil, "epoll: %v", e); return i32(fd) }

	// Everything is said once, when it changes, and never taken back. So one call is enough for the life of most connections.
	@(private)
	sys_watch :: proc(poll, fd: i32) {
		ev := linux.EPoll_Event{events = {.IN, .RDHUP, .ET}}
		ev.data.fd = raw(fd)
		linux.epoll_ctl(raw(poll), .ADD, raw(fd), &ev)
	}
	@(private)
	sys_watch_writes :: proc(poll, fd: i32, watched: bool) {
		ev := linux.EPoll_Event{events = {.IN, .RDHUP, .OUT, .ET}}
		ev.data.fd = raw(fd)
		linux.epoll_ctl(raw(poll), .MOD if watched else .ADD, raw(fd), &ev)
	}
	@(private) sys_unwatch :: proc(poll, fd: i32, _: bool) { linux.epoll_ctl(raw(poll), .DEL, raw(fd), nil) }

	// sys_listen is for the descriptors of others. Whoever wants to hear a thing once is not told again before he asks. What stays is said
	// each time that somebody looks and it is still so.
	@(private)
	sys_listen :: proc(poll, fd: i32, _, want: [2]Mode, known: bool) -> int {
		ev: linux.EPoll_Event
		ev.data.fd = raw(fd)
		if want[0] != .No { ev.events += {.IN} }
		if want[1] != .No { ev.events += {.OUT} }
		if want[0] != .Stays && want[1] != .Stays { ev.events += {.ONESHOT} }
		return said(0, linux.epoll_ctl(raw(poll), .MOD if known else .ADD, raw(fd), &ev))
	}
	@(private) sys_forget :: proc(poll, fd: i32, _: [2]Mode) { linux.epoll_ctl(raw(poll), .DEL, raw(fd), nil) }

	// is_ready asks whether something can be read, or written, at this moment.
	is_ready :: proc(fd: i32, out: bool) -> bool {
		p := [1]linux.Poll_Fd{{fd = raw(fd), events = {.OUT} if out else {.IN}}}
		n, _ := linux.poll(p[:], 0)
		return n > 0
	}

	@(private)
	sys_wait :: proc(e: ^Engine, at_most: i64) {
		events: [256]linux.EPoll_Event = ---
		t := linux.Time_Spec{uint(at_most / 1_000_000), uint(at_most % 1_000_000 * 1000)}
		n, err := linux.epoll_pwait2(raw(e.poll), &events[0], len(events), &t, nil)
		if err != nil { return }
		for ev in events[:n] {
			if i32(ev.data.fd) == e.bell { e.rung = true; continue }
			happened(e, i32(ev.data.fd), .IN in ev.events, .OUT in ev.events, ev.events & {.RDHUP, .HUP, .ERR} != {})
		}
	}

	@(private)
	sys_accept :: proc(fd: i32) -> int {
		for { got, e := linux.accept(raw(fd), &linux.Sock_Addr_In{}, {.CLOEXEC, .NONBLOCK}); if e != .EINTR { return said(int(got), e) } }
	}
	@(private) sys_recv :: proc(fd: i32, b: []u8) -> int { for { n, e := linux.recv(raw(fd), b, {}); if e != .EINTR { return said(n, e) } } }
	@(private) sys_peek :: proc(fd: i32, b: []u8) -> int { for { n, e := linux.recv(raw(fd), b, {.PEEK}); if e != .EINTR { return said(n, e) } } }
	@(private) sys_send :: proc(fd: i32, b: []u8) -> int { for { n, e := linux.send(raw(fd), b, {.NOSIGNAL}); if e != .EINTR { return said(n, e) } } }
	// A look at everything that is there, without a copy: the kernel only counts. It also says when the client is gone.
	@(private) sys_unread :: proc(fd: i32) -> int {
		n, e := linux.recv(raw(fd), transmute([]u8)runtime.Raw_Slice{nil, 0x7fffffff}, {.PEEK, .TRUNC, .DONTWAIT})
		// As long as something lies there, the kernel says how much that is, and not that nobody is behind it any more. The error waits.
		gone: i32
		if n > 0 { if _, bad := linux.getsockopt(raw(fd), linux.SOL_SOCKET, .ERROR, &gone); bad == nil && io.is_the_end(gone) { return io.RESET } }
		return n if e == nil else 0 if e == .EAGAIN else -int(e)
	}
	@(private) sys_untaken :: proc(fd: i32) -> int { n: i32; r := int(linux.ioctl(raw(fd), 0x5411, uintptr(&n))); return int(n) if r == 0 else r }
	@(private) sys_shutdown :: proc(fd: i32, both: bool) -> int { return said(0, linux.shutdown(raw(fd), .RDWR if both else .WR)) }
	@(private) sys_close :: proc(fd: i32) -> int { return said(0, linux.close(raw(fd))) }

	// make_bell lets other threads end the waiting of this one. Each time that somebody rings the kernel says so anew, and nobody has to
	// read the number that is in it.
	make_bell :: proc(e: ^Engine) -> bool {
		fd, err := linux.eventfd(0, {.CLOEXEC, .NONBLOCK})
		if err != nil { return false }
		ev := linux.EPoll_Event{events = {.IN, .ET}}
		ev.data.fd = fd
		if linux.epoll_ctl(raw(e.poll), .ADD, fd, &ev) != nil { linux.close(fd); return false }
		e.bell = i32(fd)
		return true
	}
	ring_bell :: proc "contextless" (e: ^Engine) { one: u64 = 1; linux.write(linux.Fd(e.bell), ([^]u8)(&one)[:8]) }

	@(private) forget_poll :: proc(e: ^Engine) { linux.close(raw(e.poll)); if e.bell >= 0 { linux.close(raw(e.bell)) } }

	clock :: proc() -> i64 { t: posix.timespec; posix.clock_gettime(.MONOTONIC, &t); return i64(t.tv_sec) * 1_000_000 + i64(t.tv_nsec) / 1000 }      // as in ../ring

}
