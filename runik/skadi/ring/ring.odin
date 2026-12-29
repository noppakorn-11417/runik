#+build linux
// package skadi_ring lets a server of ../core run on the real io_uring: a request becomes an entry, a completion becomes
// a completion, and nothing is decided here.
package skadi_ring

import "base:intrinsics"
import "core:fmt"
import "core:sys/linux"
import "core:sys/linux/uring"
import "core:sys/posix"
import io "../io"

Buf     :: struct { addr: u64, len: u32, bid, tail: u16 }
Buf_Reg :: struct { ring_addr: u64, ring_entries: u32, bgid, flags: u16, resv: [3]u64 }

// An entry as the kernel sees it. core:sys/linux names its fields too, but not all that are needed here.
Sqe :: struct {
	opcode, flags: u8, ioprio: u16, fd: i32, off, addr: u64, len, op_flags: u32, user_data: u64,
	buf_group, personality: u16, file_index: i32, addr3, pad: u64,
}
#assert(size_of(Sqe) == 64)

OP_POLL, OP_UNPOLL, OP_ACCEPT, OP_CANCEL, OP_CLOSE, OP_SEND, OP_RECV, OP_ASK_SOCKET :: 6, 7, 13, 14, 19, 26, 27, 46
POLL_IN, POLL_OUT, POLL_MULTI :: 1, 4, 1
QUIET             :: 1 << 6      // no completion for what has gone well
UNTAKEN           :: 1       // what a socket can be asked: SOCKET_URING_OP_SIOCOUTQ, since Linux 6.7
MSG_PEEK, MSG_TRUNC :: 0x02, 0x20
MULTISHOT_ACCEPT  :: 1 << 0
MULTISHOT_RECV    :: 1 << 1
BUFFER_SELECT     :: 1 << 5
CANCEL_ALL, CANCEL_FD :: 1 << 0, 1 << 1
MSG_NOSIGNAL      :: 0x4000
MSG_DONTWAIT      :: 0x40
CLOEXEC           :: 0o2000000
F_BUFFER, F_MORE  :: 1 << 0, 1 << 1
F_BUF_MORE        :: 1 << 4      // the next completion goes on in the same buffer
DENSE_BUFFERS     :: 2           // IOU_PBUF_RING_INC, since Linux 6.12

Ring :: struct {
	ring:    uring.Ring,
	bufs:    [^]Buf,
	mask:    u16,
	tail:    u16,
	pool:    []u8,
	size:    int,          // of a buffer
	stride:  int,          // from one to the next
	bell:    i32,          // what another thread rings when it has something for this one. -1: nobody does
	rung:    bool,         // and somebody has, since `take` was called
	extra:   [dynamic]io.Completion,   // what was done with a call of its own, and not by the ring
	dense:   bool,         // what comes is put behind what came before, and not each time into a buffer of its own
	pieces:  []io.Pieces,  // then this is for each buffer
	given:   int,
	bufs_size: uint,
}

// can_be_dense asks the kernel whether it can put one thing behind the other in the same buffer. Linux can since 6.12.
can_be_dense :: proc() -> bool {
	r: uring.Ring
	p := uring.DEFAULT_PARAMS
	if uring.init(&r, &p, 8) != nil { return false }
	defer uring.destroy(&r)
	page, e := linux.mmap(0, 4096, {.READ, .WRITE}, {.PRIVATE, .ANONYMOUS})
	if e != nil { return false }
	defer linux.munmap(page, 4096)
	reg := Buf_Reg{ring_addr = u64(uintptr(page)), ring_entries = 8, flags = DENSE_BUFFERS}
	return linux.io_uring_register(r.fd, .REGISTER_PBUF_RING, &reg, 1) == nil
}

// make_ring takes the receive buffers of the server. Their number has to be a power of two, or none when nobody receives here. The kernel
// only listens to the thread that has made the ring. An error says that io_uring is not allowed here, as in Docker, or that the kernel is too old: before 6.1.
make_ring :: proc(r: ^Ring, pool: []u8, size, stride: int, dense: bool) -> linux.Errno {
	r^ = {pool = pool, size = size, stride = stride, dense = dense, bell = -1}
	r.extra.allocator = context.allocator       // whoever asks for something may have another one by then
	count := len(pool) / stride if len(pool) > 0 else 0
	assert(count & (count - 1) == 0, "the number of buffers has to be a power of two")
	p := uring.DEFAULT_PARAMS
	p.flags += {.SUBMIT_ALL, .SINGLE_ISSUER, .DEFER_TASKRUN, .CQSIZE}
	p.cq_entries = 4096
	uring.init(&r.ring, &p, 1024) or_return
	if count == 0 { return nil }
	r.bufs_size = uint(count * size_of(Buf) + 4095) &~ 4095
	page, e := linux.mmap(0, r.bufs_size, {.READ, .WRITE}, {.PRIVATE, .ANONYMOUS})
	if e != nil { uring.destroy(&r.ring); return e }
	r.bufs, r.mask = ([^]Buf)(page), u16(count - 1)
	reg := Buf_Reg{ring_addr = u64(uintptr(page)), ring_entries = u32(count), flags = DENSE_BUFFERS if dense else 0}
	if e = linux.io_uring_register(r.ring.fd, .REGISTER_PBUF_RING, &reg, 1); e != nil { linux.munmap(page, r.bufs_size); uring.destroy(&r.ring); return e }
	if dense { r.pieces = make([]io.Pieces, count) }
	return nil
}

destroy_ring :: proc(r: ^Ring) {
	if r.bell >= 0 { linux.close(linux.Fd(r.bell)) }
	uring.destroy(&r.ring)
	if r.bufs_size > 0 { linux.munmap(r.bufs, r.bufs_size) }
	delete(r.pieces); delete(r.extra)
}

// make_bell lets other threads end the waiting of this one. The request stays, and each time that somebody rings it says so. Nobody has
// to read the number that is in it.
make_bell :: proc(r: ^Ring) -> bool {
	fd, err := linux.eventfd(0, {.CLOEXEC, .NONBLOCK})
	if err != nil { return false }
	r.bell = i32(fd)
	arm_bell(r)
	return true
}
@(private)
arm_bell :: proc(r: ^Ring) {
	s := entry(r)
	s.opcode, s.fd, s.len, s.op_flags, s.user_data = OP_POLL, r.bell, POLL_MULTI, POLL_IN, transmute(u64)io.User{kind = .Bell}
}
ring_bell :: proc "contextless" (r: ^Ring) { one: u64 = 1; linux.write(linux.Fd(r.bell), ([^]u8)(&one)[:8]) }

@(private)
entry :: proc(r: ^Ring) -> ^Sqe {
	for {
		if s, ok := uring.get_sqe(&r.ring); ok { s^ = {}; return (^Sqe)(s) }
		uring.submit(&r.ring)
	}
}

ask :: proc(r: ^Ring, op: io.Op) {
	if op.kind == .Give {
		r.given += 1
		// The first time each of them comes, it is new.
		if r.dense && r.given > len(r.pieces) && !io.came_back(&r.pieces[op.buffer]) { return }
		b := &r.bufs[r.tail & r.mask]
		b.addr, b.len, b.bid = u64(uintptr(&r.pool[int(op.buffer) * r.stride])), u32(r.size), op.buffer
		r.tail += 1
		intrinsics.atomic_store_explicit(&r.bufs[0].tail, r.tail, .Release)
		return
	}
	if op.kind == .Shutdown {
		// Through the ring it takes 35 to 49 us, because since Linux 6.3 another thread does it, and 0.2 us like this.
		e := linux.shutdown(linux.Fd(op.fd), .RDWR if op.both else .WR)
		append(&r.extra, io.Completion{user = op.user, res = -i32(e)})
		return
	}
	if op.kind == .Leave { append(&r.extra, io.Completion{user = op.user}); return }       // the kernel knows nothing of it that is not asked for
	// As long as something lies there unread, the kernel says how much that is, and not that nobody is behind it any more.
	if op.kind == .Unread && is_gone(op.fd) { append(&r.extra, io.Completion{user = op.user, res = io.RESET}); return }
	s := entry(r)
	s.fd, s.user_data = op.fd, transmute(u64)op.user
	switch op.kind {
	case .Accept:   s.opcode, s.ioprio, s.op_flags = OP_ACCEPT, MULTISHOT_ACCEPT, CLOEXEC
	case .Recv:     s.opcode, s.ioprio, s.flags = OP_RECV, MULTISHOT_RECV, BUFFER_SELECT
	case .Send:     s.opcode, s.addr, s.len, s.op_flags = OP_SEND, u64(uintptr(raw_data(op.data))), u32(len(op.data)), MSG_NOSIGNAL | (MSG_DONTWAIT if op.now else 0)
	case .Unread:   s.opcode, s.len, s.op_flags = OP_RECV, 0x7fffffff, MSG_PEEK | MSG_TRUNC | MSG_DONTWAIT     // it only counts
	case .Untaken:  s.opcode, s.off = OP_ASK_SOCKET, UNTAKEN
	case .Close:    s.opcode = OP_CLOSE
	case .Cancel:
		s.opcode = OP_CANCEL
		if op.target == {} { s.op_flags = CANCEL_ALL | CANCEL_FD } else { s.fd, s.addr = -1, transmute(u64)op.target }
	case .Wait:     s.opcode, s.op_flags = OP_POLL, POLL_OUT if op.out else POLL_IN      // once, also for one that stays: then it is asked again
	case .Unwait:   s.opcode, s.fd, s.addr, s.flags = OP_UNPOLL, -1, transmute(u64)op.target, QUIET
	case .None, .Give, .Stray, .Shutdown, .Leave, .Bell:
	}
}

// take hands everything in and waits for something to happen, at most so many microseconds. `more` says that not all of
// it has fitted into `out`.
take :: proc(r: ^Ring, out: []io.Completion, at_most: i64) -> (done: []io.Completion, more: bool) {
	r.rung = false
	wait := linux.Time_Spec{uint(at_most / 1_000_000), uint(at_most % 1_000_000 * 1000)}
	waits := at_most > 0 && len(r.extra) == 0
	_, err := uring.submit(&r.ring, 1 if waits else 0, &wait if waits else nil)
	#partial switch err {
	case nil, .EINTR, .EBUSY, .EAGAIN, .ETIME:
	case: fmt.panicf("io_uring: %v", err)
	}
	early := copy(out, r.extra[:])
	if early > 0 { remove_range(&r.extra, 0, early) }
	ready := int(uring.cq_ready(&r.ring))
	n := min(ready, len(out) - early)
	head := r.ring.cq.head^
	got := early
	for i in 0 ..< n {
		c := r.ring.cq.cqes[(head + u32(i)) & r.ring.cq.mask]
		flags := transmute(u32)c.flags
		if (transmute(io.User)c.user_data).kind == .Bell {
			r.rung = true
			if flags & F_MORE == 0 { arm_bell(r) }
			continue
		}
		x := &out[got]
		got += 1
		x^ = {user = transmute(io.User)c.user_data, res = c.res, buffer = u16(flags >> 16)}
		if flags & F_MORE != 0 { x.flags += {.More} }
		switch {
		case flags & F_BUFFER == 0:
		case !r.dense: x.flags += {.Buffer}
		case c.res > 0: x.flags += {.Buffer}; x.at = io.filled(&r.pieces[x.buffer], int(c.res), flags & F_BUF_MORE == 0)
		case:
			// Nothing came, so nothing of the buffer was used, and the kernel still has it. Whether it says so depends on its version.
		}
		if x.user.kind == .Unread && c.res == io.AGAIN { x.res = 0 }
	}
	uring.cq_advance(&r.ring, u32(n))
	return out[:got], n < ready || len(r.extra) > 0
}

// is_gone asks for the error that the socket would tell next. The kernel forgets it with this.
@(private)
is_gone :: proc(fd: i32) -> bool { e: i32; _, err := linux.getsockopt(linux.Fd(fd), linux.SOL_SOCKET, .ERROR, &e); return err == nil && io.is_the_end(e) }

// is_ready asks whether something can be read, or written, at this moment.
is_ready :: proc(fd: i32, out: bool) -> bool {
	p := [1]linux.Poll_Fd{{fd = linux.Fd(fd), events = {.OUT} if out else {.IN}}}
	n, _ := linux.poll(p[:], 0)
	return n > 0
}

// clock is in microseconds. It asks libc, which finds the time in a page that the kernel shares with everybody: 14 ns. A call to the kernel takes
// ten times as long, and every round needs two.
clock :: proc() -> i64 { t: posix.timespec; posix.clock_gettime(.MONOTONIC, &t); return i64(t.tv_sec) * 1_000_000 + i64(t.tv_nsec) / 1000 }
