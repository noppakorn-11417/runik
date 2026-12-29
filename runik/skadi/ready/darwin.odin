#+build darwin
package skadi_ready

@(require) import "core:c"
@(require) import "core:fmt"
@(require) import "core:sys/kqueue"
@(require) import "core:sys/posix"
@(require) import io "../io"

when !PRETENDED {

	foreign import libc "system:System"
	@(private, default_calling_convention = "c")
	foreign libc { ioctl :: proc(fd: c.int, what: c.ulong, #c_vararg rest: ..any) -> c.int --- }

	@(private) raw :: #force_inline proc(fd: i32) -> posix.FD { return posix.FD(fd) }

	// said gives the numbers of Linux, which the server knows.
	@(private)
	said :: proc(n: int) -> int {
		if n >= 0 { return n }
		#partial switch e := posix.errno(); e {
		case .EAGAIN:       return AGAIN
		case .EPIPE:        return io.PIPE
		case .ECONNRESET:   return io.RESET
		case .ECONNABORTED: return io.ABORTED
		case .ENOTCONN:     return io.NOT_CONNECTED
		case .EMFILE:       return io.TOO_MANY
		case .ENFILE:       return io.NO_FILES
		case .ENOMEM:       return io.NO_MEMORY
		case .ENOBUFS:      return io.NO_BUFFERS
		case .EBADF:        return io.BAD
		case: return -int(e)
		}
	}

	@(private) poll_make :: proc() -> i32 { k, e := kqueue.kqueue(); fmt.assertf(e == nil, "kqueue: %v", e); return i32(k) }

	@(private)
	sys_watch :: proc(poll, fd: i32) {
		ev := [1]kqueue.KEvent{{ident = uintptr(fd), filter = .Read, flags = {.Add, .Clear}}}
		_, _ = kqueue.kevent(kqueue.KQ(poll), ev[:], nil, nil)
	}
	@(private)
	sys_watch_writes :: proc(poll, fd: i32, watched: bool) {
		ev := [2]kqueue.KEvent{{ident = uintptr(fd), filter = .Write, flags = {.Add, .Clear}}, {ident = uintptr(fd), filter = .Read, flags = {.Add, .Clear}}}
		_, _ = kqueue.kevent(kqueue.KQ(poll), ev[:1 if watched else 2], nil, nil)
	}
	@(private)
	sys_unwatch :: proc(poll, fd: i32, writes: bool) {
		ev := [2]kqueue.KEvent{{ident = uintptr(fd), filter = .Read, flags = {.Delete}}, {ident = uintptr(fd), filter = .Write, flags = {.Delete}}}
		_, _ = kqueue.kevent(kqueue.KQ(poll), ev[:2 if writes else 1], nil, nil)
	}

	// sys_listen is for the descriptors of others. Whoever wants to hear a thing once is not told again before he asks. What stays is said
	// each time that somebody looks and it is still so. Here those who read and those who write are two things.
	//
	// kqueue says nothing about a file that was read to its end, and so whoever waits for one would wait for ever. epoll does not take a file
	// at all, and here it is the same.
	@(private)
	sys_listen :: proc(poll, fd: i32, has, want: [2]Mode, _: bool) -> int {
		about: posix.stat_t
		if posix.fstat(raw(fd), &about) == .OK && posix.S_ISREG(about.st_mode) { return NEVER_WAITS }
		for filter, i in ([2]kqueue.Filter{.Read, .Write}) {
			if want[i] == has[i] { continue }
			ev := [1]kqueue.KEvent{{ident = uintptr(fd), filter = filter, flags = {.Delete} if want[i] == .No else {.Add, .One_Shot} if want[i] == .Once else {.Add}}}
			_, err := kqueue.kevent(kqueue.KQ(poll), ev[:], nil, nil)
			if err != nil && want[i] != .No { return said(-1) }
		}
		return 0
	}
	@(private) sys_forget :: proc(poll, fd: i32, has: [2]Mode) { sys_listen(poll, fd, has, {}, true) }

	// is_ready asks whether something can be read, or written, at this moment.
	is_ready :: proc(fd: i32, out: bool) -> bool {
		p := posix.pollfd{fd = raw(fd), events = {.OUT} if out else {.IN}}
		return posix.poll(&p, 1, 0) > 0
	}

	@(private)
	sys_wait :: proc(e: ^Engine, at_most: i64) {
		events: [256]kqueue.KEvent = ---
		t := posix.timespec{posix.time_t(at_most / 1_000_000), c.long(at_most % 1_000_000 * 1000)}
		n, err := kqueue.kevent(kqueue.KQ(e.poll), nil, events[:], &t)
		if err != nil { return }
		for ev in events[:n] {
			if ev.filter == .User { e.rung = true; continue }
			happened(e, i32(ev.ident), ev.filter == .Read, ev.filter == .Write, .EOF in ev.flags)
		}
	}

	@(private)
	sys_accept :: proc(fd: i32) -> int {
		for {
			got := posix.accept(raw(fd), nil, nil)
			if got < 0 { if posix.errno() == .EINTR { continue }; return said(-1) }
			posix.fcntl(got, .SETFD, i32(posix.FD_CLOEXEC))
			posix.fcntl(got, .SETFL, transmute(i32)posix.O_Flags{.NONBLOCK})
			return int(got)
		}
	}
	@(private) sys_recv :: proc(fd: i32, b: []u8) -> int { for { n := posix.recv(raw(fd), raw_data(b), len(b), {}); if n >= 0 || posix.errno() != .EINTR { return said(int(n)) } } }
	@(private) sys_peek :: proc(fd: i32, b: []u8) -> int { for { n := posix.recv(raw(fd), raw_data(b), len(b), {.PEEK}); if n >= 0 || posix.errno() != .EINTR { return said(int(n)) } } }
	@(private) sys_send :: proc(fd: i32, b: []u8) -> int { for { n := posix.send(raw(fd), raw_data(b), len(b), {.NOSIGNAL}); if n >= 0 || posix.errno() != .EINTR { return said(int(n)) } } }
	@(private) sys_unread :: proc(fd: i32) -> int {
		n: c.int
		if ioctl(fd, 0x4004667f, &n) != 0 { return said(-1) }
		// As long as something lies there, the kernel says how much that is, and not that nobody is behind it any more. The error waits.
		gone: c.int
		size := posix.socklen_t(size_of(gone))
		if n > 0 {
			if posix.getsockopt(raw(fd), posix.SOL_SOCKET, .ERROR, &gone, &size) == .OK {
				#partial switch posix.Errno(gone) {
				case .ECONNRESET, .EPIPE, .ETIMEDOUT: return io.RESET
				}
			}
			return int(n)
		}
		// Nothing is there. Is anybody?
		byte: [1]u8
		got := sys_peek(fd, byte[:])
		return got if got < 0 && got != AGAIN else 0
	}
	@(private) sys_untaken :: proc(fd: i32) -> int {
		n: c.int
		size := posix.socklen_t(size_of(n))
		return int(n) if posix.getsockopt(raw(fd), posix.SOL_SOCKET, posix.Sock_Option(0x1024), &n, &size) == .OK else said(-1)
	}
	@(private) sys_shutdown :: proc(fd: i32, both: bool) -> int { return said(0 if posix.shutdown(raw(fd), .RDWR if both else .WR) == .OK else -1) }
	@(private) sys_close :: proc(fd: i32) -> int { return said(0 if posix.close(raw(fd)) == .OK else -1) }

	// make_bell lets other threads end the waiting of this one.
	make_bell :: proc(e: ^Engine) -> bool {
		ev := [1]kqueue.KEvent{{ident = 0, filter = .User, flags = {.Add, .Clear}}}
		_, err := kqueue.kevent(kqueue.KQ(e.poll), ev[:], nil, nil)
		e.bell = 0
		return err == nil
	}
	ring_bell :: proc "contextless" (e: ^Engine) {
		ev := [1]kqueue.KEvent{{ident = 0, filter = .User}}
		ev[0].fflags.user = {.Trigger}
		_, _ = kqueue.kevent(kqueue.KQ(e.poll), ev[:], nil, nil)
	}

	@(private) forget_poll :: proc(e: ^Engine) { posix.close(raw(e.poll)) }

	clock :: proc() -> i64 { t: posix.timespec; posix.clock_gettime(.MONOTONIC, &t); return i64(t.tv_sec) * 1_000_000 + i64(t.tv_nsec) / 1000 }

}
