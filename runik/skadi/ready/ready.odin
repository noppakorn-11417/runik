// package skadi_ready lets a server of ../core run where there is no io_uring: with epoll and with kqueue. Those kernels only
// say that something can be read or written now. So this does the reading and the writing, and says what came of it in the
// words of io_uring: a receive stays armed, a buffer comes out of a common heap, a cancel is a request like the others.
//
// The server cannot tell the difference. What is different is what each thing costs: here every receive and every send is a
// call of its own, and there they go into the kernel together. So no call is made that can be left out:
//
//	- A read that gets less than it could take has emptied the socket, and nobody asks a second time.
//	- The kernel is only told of a descriptor when there is nothing to read any more. Told before, it would report what we
//	  are reading already.
//	- It says when something can be written only to those who once could not.
//
// Somebody else can wait for a descriptor of his own too, such as the connection to a database. Then nothing is read here: he is only
// told that he can. The kernel is asked at once, and not at the end of the round, because the number may be somebody else's by then.
//
// Every call to the kernel has a name that begins with sys_. linux.odin and darwin.odin have the real ones, and
// pretended.odin those of the simulation.
package skadi_ready

import "base:runtime"
import io "../io"

// Bug is a mistake that the simulation puts in, and has to find. See PLANTED in ../core.
Bug :: enum {
	None,
	Short_Read_Hides_The_End,         // less than it could take, so it is empty, although the kernel has said that the end is there
	Heard_By_Nobody,                  // something came while no receive was armed, and the kernel says it only once
	Nobody_Told_Of_The_Writer,        // a send has to wait, and the kernel does not know that anybody wants to write
	Too_Much_At_Once_Forgotten,       // one had its share, and what is left in its socket waits until something new comes
	Old_One_Under_The_New_Number,     // a descriptor is closed, and the next one with this number is taken for it
	No_Buffer_Not_Said,               // no buffer is free, and the receive stays armed as if nothing had come
	Canceled_And_Not_Said,            // the cancel has its answer, and the request that it has ended has none
	Full_Is_Free,                     // a buffer has no more room, and somebody still reads a piece of it when it is filled anew
	Told_One_Lost_The_Other,          // two wait for the same descriptor, to read and to write. The kernel tells one, and forgets both
	New_One_Not_Known,                // a descriptor is closed, and the kernel is asked to change what it knows of the next one with this number
	Taken_Back_And_Still_Told,        // nobody waits any more, and the kernel goes on to say so
	Refused_And_Still_Told,           // the kernel has taken the one who writes and refused the one who reads, and goes on to say so to nobody
	Left_And_Still_Told,              // somebody else has the descriptor, and the kernel goes on to tell us of it
}

Fd :: struct {
	watched, writes:   bool,       // the kernel says when something changes: that something came, and that there is room again
	readable, hup:     bool,       // perhaps something can be read. When this says no, the socket was empty, and the kernel says when
	                               // that changes, whether a receive is armed or not. `hup`: the end is there too
	queued:            bool,       // it stands in the list of those that can go on
	reads, sends:      bool,       // a receive is armed, or an accept, and a send has to wait
	what:              enum u8 { Client, Door, Other },
	reader, writer:    io.User,
	using _: struct #raw_union { data: []u8, other: Other },
}
#assert(size_of(Fd) == 40)

// Other is a descriptor that is not a client's. Whoever waits for it only wants to hear that he can read, or write.
Other :: struct {
	stays: [2]bool,                // he wants to hear it each time, the reader and the writer
	has:   [2]Mode,                // what the kernel was asked for, and has not done yet
	known: bool,                   // the kernel has heard of it, unless the number is somebody else's by now
}
Mode :: enum u8 { No, Once, Stays }

PLANTED :: #config(SKADI_SIM, false)
planted :: #force_inline proc "contextless" (e: ^Engine, bug: Bug) -> bool { when PLANTED { return e.bug == bug } else { return false } }

Engine :: struct {
	poll:   i32,
	fds:    [dynamic]Fd,           // by their number
	work:   [dynamic]i32,          // descriptors that can go on
	turn:   [dynamic]i32,          // the same list, while it is gone through
	done:   [dynamic]io.Completion,
	at:     int,                   // so many of them have been taken
	free:   [dynamic]u16,          // buffers. The last one that came back is still warm, so it goes first
	pool:   []u8,
	size:   int,
	stride: int,
	bell:   i32,                   // what another thread rings when it has something for this one. -1: nobody does
	rung:   bool,                  // and somebody has, since `take` was called
	dense:  bool,                  // what comes is put behind what came before
	pieces: [dynamic]io.Pieces,    // then this is for each buffer,
	filling: int,                  // and this one is being filled. -1: none
	share:  int,                   // so many buffers one connection may fill before the others have their turn
	apart:  bool,                  // whether the kernel keeps those who read apart from those who write, as kqueue does. Only for the simulation
	bug:    Bug,
}

AGAIN       :: io.AGAIN    // nothing to read, or no room to write
NEVER_WAITS :: -1          // about a file: not permitted
EXISTS      :: -17

// make_engine takes its memory from the context.allocator that is there now, also for what grows later. Whoever asks for something may have
// another one by then, and that may be gone after a request.
make_engine :: proc(e: ^Engine, pool: []u8, size, stride: int) {
	for a in ([?]^runtime.Allocator{&e.fds.allocator, &e.work.allocator, &e.turn.allocator, &e.done.allocator, &e.free.allocator, &e.pieces.allocator}) { if a.procedure == nil { a^ = context.allocator } }
	clear(&e.fds); clear(&e.work); clear(&e.turn); clear(&e.done); clear(&e.free); clear(&e.pieces)
	e.poll, e.at, e.pool, e.size, e.stride, e.share, e.bug, e.dense, e.filling, e.bell, e.rung = poll_make(), 0, pool, size, stride, 16, .None, false, -1, -1, false
	resize(&e.pieces, len(pool) / stride if len(pool) > 0 else 0)
}

destroy_engine :: proc(e: ^Engine) { forget_poll(e); delete(e.fds); delete(e.work); delete(e.turn); delete(e.done); delete(e.free); delete(e.pieces) }

@(private)
of :: proc(e: ^Engine, fd: i32) -> ^Fd {
	for int(fd) >= len(e.fds) { append(&e.fds, Fd{}) }
	return &e.fds[fd]
}

@(private)
post :: #force_inline proc(e: ^Engine, user: io.User, res: int, flags := io.Flags{}, buffer: u16 = 0, at: u32 = 0) { append(&e.done, io.Completion{user = user, res = i32(res), flags = flags, buffer = buffer, at = at}) }

@(private)
queue :: #force_inline proc(e: ^Engine, fd: i32, f: ^Fd) { if !f.queued { f.queued = true; append(&e.work, fd) } }

ask :: proc(e: ^Engine, op: io.Op) {
	switch op.kind {
	case .Give:
		// The first time each of them comes, nobody has had a piece of it.
		p := &e.pieces[op.buffer]
		if !e.dense || p.out == 0 || io.came_back(p) || planted(e, .Full_Is_Free) && p.full { append(&e.free, op.buffer) }
	case .Accept, .Recv:
		f := of(e, op.fd)
		if f.what == .Other { taken_over(e, f) }
		f.reader, f.reads, f.what = op.user, true, .Door if op.kind == .Accept else .Client
		if !f.watched { f.readable = true }
		if f.readable { queue(e, op.fd, f) }
	case .Send:
		f := of(e, op.fd)
		if f.what == .Other { taken_over(e, f) }
		if n := sys_send(op.fd, op.data); n != AGAIN || op.now { post(e, op.user, n); return }
		f.writer, f.data, f.sends = op.user, op.data, true
		// When there is room already, the kernel says so at once.
		if !f.writes && !planted(e, .Nobody_Told_Of_The_Writer) { sys_watch_writes(e.poll, op.fd, f.watched); f.watched, f.writes = true, true }
	case .Unread:   post(e, op.user, sys_unread(op.fd))
	case .Untaken:  post(e, op.user, sys_untaken(op.fd))
	case .Shutdown: post(e, op.user, sys_shutdown(op.fd, op.both))      // the kernel says so to whoever waits
	case .Close:
		f := of(e, op.fd)
		stop(e, f, {})
		// When it stands in the list it stays there. The next one with this number may come before anybody goes through it.
		if !planted(e, .Old_One_Under_The_New_Number) { f^ = {queued = f.queued} }
		post(e, op.user, sys_close(op.fd))
	case .Leave:
		f := of(e, op.fd)
		if !planted(e, .Left_And_Still_Told) {
			if f.watched { sys_unwatch(e.poll, op.fd, f.writes) }
			f^ = {queued = f.queued}
		}
		post(e, op.user, 0)
	case .Cancel:
		// Its own answer comes first, as with io_uring.
		at := len(e.done)
		post(e, op.user, io.NOT_FOUND)
		if stop(e, of(e, op.fd), op.target) > 0 { e.done[at].res = 0 }
	case .Wait:
		f := of(e, op.fd)
		if f.what != .Other { f^ = {queued = f.queued, what = .Other} }
		if op.out { f.writer, f.sends = op.user, true } else { f.reader, f.reads = op.user, true }
		f.other.stays[1 if op.out else 0] = op.stays
		listen(e, op.fd, f)
	case .Unwait:
		f := of(e, op.fd)
		if f.what != .Other || stop(e, f, op.target) == 0 { post(e, op.user, io.NOT_FOUND) } else if !planted(e, .Taken_Back_And_Still_Told) { listen(e, op.fd, f) }
	case .None, .Stray, .Bell:
	}
}

// taken_over: somebody has closed his descriptor while he waited for it, and now a client has the number. He may not do that, but he
// hears of it.
@(private)
taken_over :: proc(e: ^Engine, f: ^Fd) {
	if f.reads { post(e, f.reader, io.BAD) }
	if f.sends { post(e, f.writer, io.BAD) }
	f^ = {queued = f.queued}
}

// listen tells the kernel who waits for a descriptor now, when it does not know that.
@(private)
listen :: proc(e: ^Engine, fd: i32, f: ^Fd) {
	o := &f.other
	mode :: proc(waits, stays: bool) -> Mode { return .No if !waits else .Stays if stays else .Once }
	want := [2]Mode{mode(f.reads, o.stays[0]), mode(f.sends, o.stays[1])}
	if want == o.has { return }
	res := 0
	if want == {} { sys_forget(e.poll, fd, o.has) } else {
		res = sys_listen(e.poll, fd, o.has, want, o.known)
		// The number is somebody else's by now, or it is one that was here before.
		if (res == io.NOT_FOUND || res == EXISTS) && !planted(e, .New_One_Not_Known) { res = sys_listen(e.poll, fd, o.has, want, !o.known) }
	}
	o.has, o.known = want, want != {}
	if res >= 0 { return }
	// Both hear of it, and nobody waits any more. What the kernel had of them before goes too.
	if !planted(e, .Refused_And_Still_Told) { sys_forget(e.poll, fd, {.Stays, .Stays}) }
	// A file has no end to wait for, and epoll does not take it. It can always be read, and io_uring says so.
	if res == NEVER_WAITS { res = 1 }
	o.has, o.known = {}, false
	if f.reads { f.reads = false; post(e, f.reader, res) }
	if f.sends { f.sends = false; post(e, f.writer, res) }
}

// heard: whoever waits for a descriptor can go on.
@(private)
heard :: proc(e: ^Engine, fd: i32, f: ^Fd, in_, out: bool) {
	o := &f.other
	// Whoever wanted to hear it once has heard it. With epoll that is one word for both.
	stays := o.has[0] == .Stays || o.has[1] == .Stays
	if apart(e) {
		if in_ && o.has[0] == .Once { o.has[0] = .No }
		if out && o.has[1] == .Once { o.has[1] = .No }
	} else if !stays { o.has = {} }
	if in_ && f.reads { f.reads = o.stays[0]; post(e, f.reader, 1, {.More} if f.reads else {}) }
	if out && f.sends { f.sends = o.stays[1]; post(e, f.writer, 1, {.More} if f.sends else {}) }
	if !planted(e, .Told_One_Lost_The_Other) && (f.reads || f.sends || stays) { listen(e, fd, f) }
}
@(private)
apart :: #force_inline proc(e: ^Engine) -> bool { when PRETENDED { return e.apart } else { return ODIN_OS != .Linux } }

// stop ends the requests of a descriptor: the one with this name, or all of them.
@(private)
stop :: proc(e: ^Engine, f: ^Fd, target: io.User) -> (n: int) {
	if f.reads && (target == {} || f.reader == target) { f.reads = false; if !planted(e, .Canceled_And_Not_Said) { post(e, f.reader, io.CANCELED) }; n += 1 }
	if f.sends && (target == {} || f.writer == target) { f.sends = false; post(e, f.writer, io.CANCELED); n += 1 }
	return
}

// empty: there is nothing to read any more, so from now on the kernel has to say when something comes. What has come since we
// looked it says at once.
@(private)
empty :: proc(e: ^Engine, fd: i32, f: ^Fd) {
	f.readable = false
	if !f.watched { sys_watch(e.poll, fd); f.watched = true }
}

// room is where the next bytes go, or nothing when no buffer is free.
@(private)
room :: proc(e: ^Engine) -> (id: int, at: u32, to: []u8) {
	if !e.dense {
		if len(e.free) == 0 { return -1, 0, nil }
		id = int(pop(&e.free))
		return id, 0, e.pool[id * e.stride:][:e.size]
	}
	if e.filling >= 0 {
		p := &e.pieces[e.filling]
		// When nobody has a piece of it, it begins anew. That is the warmest memory there is.
		if p.out == 0 { p.at = 0 }
		if e.size - int(p.at) < max(e.size / 8, 1) { p.full = true; e.filling = -1 }
	}
	if e.filling < 0 {
		if len(e.free) == 0 { return -1, 0, nil }
		e.filling = int(pop(&e.free))
		e.pieces[e.filling] = {}
	}
	p := e.pieces[e.filling]
	return e.filling, p.at, e.pool[e.filling * e.stride + int(p.at):][:e.size - int(p.at)]
}

// go_on lets a descriptor go as far as it can now, but not so far that the others have to wait for long.
@(private)
go_on :: proc(e: ^Engine, fd: i32) {
	f := &e.fds[fd]
	f.queued = false
	if f.what == .Door { let_in(e, fd); return }
	for n := 0; f.reads && f.readable; n += 1 {
		if n == e.share { if !planted(e, .Too_Much_At_Once_Forgotten) { queue(e, fd, f) }; return }
		id, at, to := room(e)
		if id < 0 {
			// io_uring says so only when there is something to read.
			byte: [1]u8
			got := sys_peek(fd, byte[:])
			if got == AGAIN { empty(e, fd, f); break }
			if planted(e, .No_Buffer_Not_Said) { break }
			f.reads = false
			post(e, f.reader, io.NO_BUFFERS if got > 0 else got)
			break
		}
		got := sys_recv(fd, to)
		if got > 0 {
			if e.dense { io.filled(&e.pieces[id], got, got == len(to)); if got == len(to) { e.filling = -1 } }
			post(e, f.reader, got, {.Buffer, .More}, u16(id), at)
			// Unless the end stands behind it.
			if got < len(to) && (!f.hup || planted(e, .Short_Read_Hides_The_End)) { empty(e, fd, f) }
			continue
		}
		if !e.dense { append(&e.free, u16(id)) }
		if got == AGAIN { empty(e, fd, f); break }
		f.reads = false
		post(e, f.reader, got)
	}
}

// let_in takes everybody who waits outside.
@(private)
let_in :: proc(e: ^Engine, fd: i32) {
	for n := 0; e.fds[fd].reads && e.fds[fd].readable; n += 1 {
		f := &e.fds[fd]
		if n == 4 * e.share { queue(e, fd, f); return }
		got := sys_accept(fd)
		if got == AGAIN { empty(e, fd, f); return }
		post(e, f.reader, got, {.More} if got >= 0 else {})
		if got < 0 { f.reads = false; return }
	}
}

@(private)
work :: proc(e: ^Engine) {
	e.turn, e.work = e.work, e.turn
	for fd in e.turn { go_on(e, fd) }
	clear(&e.turn)
}

// happened is for the kernels: something has changed at a descriptor.
happened :: proc(e: ^Engine, fd: i32, in_, out, hup: bool) {
	if int(fd) >= len(e.fds) { return }
	f := &e.fds[fd]
	if f.what == .Other {
		// With kqueue the end of what comes in is no news for whoever writes.
		heard(e, fd, f, in_ || hup && !apart(e), out || hup && !apart(e))
		return
	}
	f.hup |= hup
	if (in_ || hup) && (f.reads || !planted(e, .Heard_By_Nobody)) { f.readable = true; if f.reads { queue(e, fd, f) } }
	if (out || hup) && f.sends {
		if n := sys_send(fd, f.data); n != AGAIN { f.sends = false; post(e, f.writer, n) }
	}
}

// take gives what has happened, and waits for something to happen, at most so many microseconds. A signal ends the waiting, and so does
// something that nobody was waiting for: then there is nothing in `done`. `more`: not all of it has fitted into `out`.
take :: proc(e: ^Engine, out: []io.Completion, at_most: i64) -> (done: []io.Completion, more: bool) {
	e.rung = false
	if e.at == len(e.done) {
		clear(&e.done)
		e.at = 0
		if len(e.work) > 0 { work(e) }
		sys_wait(e, at_most if len(e.done) == 0 else 0)
		if len(e.work) > 0 { work(e) }
	}
	n := copy(out, e.done[e.at:])
	e.at += n
	return out[:n], e.at < len(e.done)
}
