package live

import "base:intrinsics"
import "base:runtime"
import "core:mem"
import "core:nbio"
import "core:net"
import "core:sys/posix"
import "core:time"

import http "../http"
import nbio_tls "../http/nbio_tls"
import "../ws"

// This is how the bytes of a connection travel. nbio waits, and says when something came or when the client has taken
// something. Then `recv` and `send` are called here. So an idle connection has no buffer, nothing of it is ever in the
// hands of the kernel, and it can end at any moment.
//
// With HTTPS the bytes go through TLS, in `take_bytes` and `give_bytes`. Everything else here is the same, but for three things that
// TLS may say:
//
//	Unread        it has read more than it has given. The socket does not know of that, so nobody would call
//	Sends_First   it cannot read on before the socket takes something
//	Reads_First   it cannot send before more has come

@(private)
SHARED :: 128 * mem.Kilobyte

// now is read for every round. On Linux time.tick_now makes a call to the kernel for it, and the C library reads the same
// clock without one.
now :: proc "contextless" () -> i64 {
	when ODIN_OS == .Linux {
		at: posix.timespec
		posix.clock_gettime(.MONOTONIC, &at)
		return i64(at.tv_sec) * 1e9 + i64(at.tv_nsec)
	} else {
		return time.tick_now()._nsec
	}
}

// wait asks to be called when more comes, unless nothing of this connection may be read now. For the rest of a message
// it does not wait for ever.
@(private)
wait :: proc(c: ^Connection) {
	if c.reading != nil || c.flags & {.Busy, .Full, .Due, .Leaving, .Over} != {} {
		return
	}
	left := nbio.NO_TIMEOUT
	if c.codec.buf != nil {
		if c.began == 0 {
			c.began = now()
		}
		// What came fast saves up nothing: from the last byte on, nobody has longer than `patience`.
		earned := time.Duration(unread(&c.codec)) * time.Second / BYTES_A_SECOND
		c.began = min(c.began, now() - i64(earned))
		left = c.address.hub.patience + earned - time.Duration(now() - c.began)
		if left <= 0 {
			leave(c, TOO_SLOW)
			return
		}
	}
	events := nbio.Poll_Events{.Receive}
	if .Sends_First in c.flags {
		if c.writing != nil {
			return // that waits for the same, and comes back here
		}
		events = {.Send}
	}
	c.reading = nbio.poll_poly(c.socket, events, c, proc(op: ^nbio.Operation, c: ^Connection) {
		c.reading = nil
		switch {
		case .Leaving in c.flags:
		case op.poll.result == .Timeout: wait(c)
		case:                            came(c)
		}
	}, timeout = left)
}

MANY :: #config(LIVE_MANY, 4) // when something comes for so many at once, they go through it in a round

@(private)
AT_A_TIME :: 64 // so many of a round receive before the first of them is answered. Fewer when half of `shared` is taken, or when they are slow

@(private)
ANSWERS_WAIT :: 100_000 // so many nanoseconds the first answer of a round waits for the others

@(private)
A_ROUND :: 2_000_000 // after so many nanoseconds the requests and the timers of this thread have their turn, and then the rest

// came is for a connection for which something came. When that is one of a few, it is read and answered at once. When there are
// many, they all have their turn in a round.
@(private)
came :: proc(c: ^Connection) {
	w := &worker
	if tick := nbio.now(); tick != w.tick {
		w.tick, w.before, w.came = tick, w.came, 0
	}
	w.came += 1
	if w.before < MANY && w.came < MANY {
		w.now = now()
		receive(c)
		return
	}
	c.flags += {.Came}
	go_on_later(c)
}

// round is where many go on at once: first all of them receive, then everything is read and answered, and then all of it is
// sent. The other way, one after the other through all three, each of them finds in the processor what the last step of the
// one before has left there: the kernel, the sandbox and the kernel again. An answer that took 3 microseconds there takes 1
// here.
@(private)
round :: proc() {
	w := &worker
	w.is_due = false
	if w.at == 0 {
		w.line, w.passed = w.passed, w.line
	}
	for ends := now() + A_ROUND; w.at < len(w.passed); {
		batch: [AT_A_TIME]^Connection = ---
		n := 0
		w.now = now()
		if w.now > ends {
			w.used = 0
			ask_for_round()
			return
		}
		began := w.now
		most := clamp(int(A_ROUND / max(w.each, 1)), 2, AT_A_TIME)
		for w.used = 0; w.at < len(w.passed) && n < most && w.used < SHARED / 2; w.at += 1 {
			c := w.passed[w.at]
			has_come := .Came in c.flags
			c.flags -= {.Due, .Came}
			if .Over in c.flags {
				if .Busy not_in c.flags {
					end(c)
				}
				continue
			}
			// Who goes on after an answer may have something in TLS that nothing tells of. It needs its place now as well: later
			// there may be none left. If that is nothing yet, it stays in the round, because it may have been told to leave.
			if has_come || .Unread in c.flags && c.codec.buf == nil {
				if !fill(c) && has_come {
					got_nothing(c)
					continue
				}
			}
			if is_shared(c.codec.buf) {
				if .Unread in c.flags {
					w.used = SHARED // it reads on into the same place, so nobody else may receive behind it
				} else {
					c.codec.cap = c.codec.tail
					w.used += (c.codec.tail + 63) & ~u32(63)
				}
			}
			batch[n] = c
			n += 1
		}
		since, sent, looks := w.now, 0, 0
		for c, i in batch[:n] {
			answer_all(c)
			if i < looks && i < n - 1 {
				continue
			}
			w.now = now()
			waited := w.now - since
			each := max(waited / i64(i + 1 - sent), 1)
			if i == n - 1 || waited > ANSWERS_WAIT {
				for done in batch[sent:i + 1] {
					flush(done)
					wait(done)
				}
				since, sent, waited = w.now, i + 1, 0
			}
			// To look at the clock takes as long as half a small message. So it is left out for some of the next ones, when
			// they are far from having waited too long even if each takes twice as long as those before.
			looks = i + 1 + int(clamp((ANSWERS_WAIT - waited) / (2 * each), 0, 8))
		}
		w.each = (w.now - began) / i64(max(n, 1))
	}
	w.used, w.at = 0, 0
	clear(&w.passed)
	if len(w.line) > 0 {
		ask_for_round() // for those that came while this one took several ticks
	}
}

@(private)
receive :: proc(c: ^Connection) {
	if fill(c) {
		read(c)
	} else {
		got_nothing(c)
	}
}

// got_nothing is for a connection that was to receive, and there was nothing or it is over.
@(private)
got_nothing :: proc(c: ^Connection) {
	if .Over in c.flags {
		return
	}
	put_away(c)
	if .Leaving in c.flags {
		flush(c)
	} else {
		wait(c)
	}
}

// fill receives once, and says whether something came.
@(private)
fill :: proc(c: ^Connection) -> bool {
	space, ok := make_room_to_receive(c)
	if !ok {
		say_goodbye(c, NO_ROOM)
		return false
	}
	n, how := take_bytes(c, space)
	switch how {
	case .Done:
		c.codec.tail += u32(n)
		c.heard = worker.now
		c.flags -= {.Asked}
		return true
	case .Later:
	case .Ended:
		// The client says nothing more, and may still want its answers.
		c.flags += {.Leaving, .Silent}
	case .Broken:
		close(c)
	}
	return false
}

// Try is what became of a try to receive or to send.
@(private)
Try :: enum u8 {
	Done, // it took or gave some
	Later, // that is not possible now
	Ended, // the client has ended its half
	Broken,
}

@(private)
take_bytes :: proc(c: ^Connection, space: []u8) -> (n: int, how: Try) {
	if c.tls == nil {
		err: net.TCP_Recv_Error
		n, err = net.recv_tcp(c.socket, space)
		switch {
		case err == .Would_Block || err == .Interrupted: how = .Later
		case err != nil:                                 how = .Broken
		case n == 0:                                     how = .Ended
		}
		return
	}
	more: bool
	wants: nbio.Poll_Events
	err: nbio_tls.Error
	n, more, wants, err = c.tls.provider.vtable.recv_now(c.tls, space)
	c.flags -= {.Unread, .Sends_First}
	c.flags += {.Unread} if more else {.Sends_First} if .Send in wants else {}
	switch {
	case err == nbio_tls.TLS_Error.Close_Notify: how = .Ended
	case err != nil:                             how = .Broken
	case n == 0:                                 how = .Later
	}
	return
}

@(private)
give_bytes :: proc(c: ^Connection, bytes: []u8) -> (n: int, how: Try) {
	if c.tls == nil {
		err: net.TCP_Send_Error
		n, err = net.send_tcp(c.socket, bytes)
		switch {
		case n == len(bytes):
		case err == .Would_Block || err == .Interrupted: how = .Later
		case:                                            how = .Broken
		}
		return
	}
	wants: nbio.Poll_Events
	err: nbio_tls.Error
	n, wants, err = c.tls.provider.vtable.send_now(c.tls, bytes)
	c.flags -= {.Reads_First}
	switch {
	case err != nil:
		how = .Broken
	case n < len(bytes):
		how = .Later
		c.flags += {.Reads_First} if .Receive in wants else {}
	}
	return
}

// make_room_to_receive finds the place where the next bytes go. Everybody receives into the same memory. What is left
// of it after that, such as half a message, goes to memory of the connection, and then more comes behind it there. That
// grows with what has come and not with what the client says that it will send. It doubles at least, and what is kept is
// only moved when that makes half of the memory free. So a message in a thousand pieces is not copied a thousand times.
@(private)
make_room_to_receive :: proc(c: ^Connection) -> (space: []u8, ok: bool) {
	w := &worker
	d := &c.codec
	if d.buf == nil {
		if w.shared == nil {
			memory, err := mem.alloc_bytes_non_zeroed(SHARED, 64, runtime.heap_allocator())
			if err != nil {
				return
			}
			w.shared = raw_data(memory)
		}
		assert(w.used < SHARED, "somebody receives in a round that has no place left")
		d.buf, d.cap = w.shared[w.used:], SHARED - w.used
		d.head, d.tail, d.msg_start, d.msg_end = 0, 0, 0, 0
		return d.buf[:d.cap], true
	}
	needed := ws.wanted(d)
	kept := unread(d)
	missing := needed - ws.HEADROOM - u64(kept)
	if free := d.cap - d.tail; free >= d.cap / 4 || u64(free) >= missing {
		return d.buf[d.tail:d.cap], true
	}
	if kept <= d.cap / 2 {
		ws.move_to(d, d.buf, d.cap)
	} else {
		move_to_own(c, max(2 * int(d.cap), int(min(4 * u64(kept), needed)))) or_return
	}
	return d.buf[d.tail:d.cap], true
}

// is_shared says whether a buffer is a part of what everybody receives into.
@(private)
is_shared :: proc(buf: [^]u8) -> bool {
	return uintptr(buf) - uintptr(worker.shared) < SHARED && buf != nil
}

// unread is what a buffer holds that is still needed: the message so far, and what comes behind it.
@(private)
unread :: proc(d: ^ws.Decoder) -> u32 {
	return d.tail - d.head + (d.msg_end - d.msg_start if d.message != .Continuation else 0)
}

@(private)
move_to_own :: proc(c: ^Connection, size: int) -> (ok: bool) {
	d := &c.codec
	if !http.has_room(held_by(c), size) {
		return false
	}
	memory, err := http.lend(size)
	if err != nil {
		return false
	}
	old := d.buf
	ws.move_to(d, raw_data(memory), u32(len(memory)))
	if !is_shared(old) {
		http.take_back(old)
	}
	return true
}

// put_away leaves the shared memory to the others: what is left there and still needed goes to memory of the
// connection. When nothing is left, the connection has no buffer.
@(private)
put_away :: proc(c: ^Connection) {
	d := &c.codec
	if d.buf == nil {
		return
	}
	if ws.drained(d) || c.flags & {.Leaving, .Over} != {} {
		give_back(c)
		c.began = 0
	} else if is_shared(d.buf) && !move_to_own(c, int(min(4 * u64(unread(d)), ws.wanted(d)))) {
		give_back(c)
		say_goodbye(c, NO_ROOM)
	}
}

@(private)
give_back :: proc(c: ^Connection) {
	d := &c.codec
	if !is_shared(d.buf) {
		http.take_back(d.buf)
	}
	d.buf, d.cap = nil, 0
}

LARGE :: #config(LIVE_LARGE, 4 * mem.Kilobyte) // from here on a message is not copied before it is sent

// send_now sends pieces from where they lie, when nothing waits in front of them and there is no TLS. What the client does
// not take now is copied, and waits as anything else.
@(private)
send_now :: proc(c: ^Connection, pieces: []posix.iovec) {
	went: int
	if len(pieces) == 1 {
		went = posix.send(posix.FD(c.socket), pieces[0].iov_base, pieces[0].iov_len, {.NOSIGNAL})
	} else {
		message := posix.msghdr {
			msg_iov    = raw_data(pieces),
			msg_iovlen = type_of(posix.msghdr{}.msg_iovlen)(len(pieces)),
		}
		went = posix.sendmsg(posix.FD(c.socket), &message, {.NOSIGNAL})
	}
	if went < 0 {
		if e := posix.errno(); e != .EAGAIN && e != .EWOULDBLOCK && e != .EINTR {
			close(c)
			return
		}
		went = 0
	}
	has_taken(c, went)
	left := -went
	for piece in pieces {
		left += int(piece.iov_len)
	}
	if left == 0 {
		return
	}
	space, ok := make_room_to_send(c, left)
	if !ok {
		close(c) // half of a frame may have gone, so no other can come behind it
		return
	}
	at := 0
	for piece in pieces {
		has_gone := min(went, int(piece.iov_len))
		went -= has_gone
		rest := int(piece.iov_len) - has_gone
		intrinsics.mem_copy_non_overlapping(space[at:], ([^]u8)(piece.iov_base)[has_gone:], rest)
		at += rest
	}
	c.out.end += u32(left)
}

@(private)
has_taken :: proc(c: ^Connection, n: int) {
	c.taken = max(c.taken, c.taken + u32(n)) // it stays where it is before it gets too large
}

// flush sends what waits. What the client does not take now goes when it has taken some.
@(private)
flush :: proc(c: ^Connection) {
	if c.writing != nil || .Over in c.flags {
		return
	}
	o := &c.out
	if o.start < o.end {
		n, how := give_bytes(c, o.data[o.start:o.end])
		o.start += u32(n)
		has_taken(c, n)
		if how == .Broken {
			close(c)
			return
		}
		if how == .Later {
			if c.tls != nil {
				c.pong = 0 // OpenSSL has to be given the same bytes again
			}
			if .Reads_First in c.flags {
				return // whatever comes ends in `read`, and that in here
			}
			c.writing = nbio.poll_poly(c.socket, {.Send}, c, proc(_: ^nbio.Operation, c: ^Connection) {
				c.writing = nil
				flush(c)
				if .Full in c.flags && waiting(c) <= MOST_WAITING / 2 {
					c.flags -= {.Full}
					go_on_later(c)
				} else if .Sends_First in c.flags {
					wait(c)
				}
			})
			return
		}
		http.take_back(o.data)
		o^ = {}
	}
	if .Leaving in c.flags {
		finish(c)
	}
}

// finish ends the half of the server, when everything has gone and the close frame at last. If the socket was closed
// while the client still sends, the kernel would take back what the client has not read yet. So what still comes is
// thrown away, until the client has ended its half as well.
@(private)
finish :: proc(c: ^Connection) {
	if .Gone in c.flags {
		return
	}
	if c.tls != nil {
		c.tls.provider.vtable.end_now(c.tls)
	}
	if .Silent in c.flags || net.shutdown(c.socket, .Send) != nil {
		close(c)
		return
	}
	c.flags += {.Gone}
	c.heard = now()
	throw_away(c)
}

@(private)
LAST_WORDS :: time.Second // so long may the client take to end its half

@(private)
throw_away :: proc(c: ^Connection) {
	left := LAST_WORDS - time.Duration(now() - c.heard)
	if left <= 0 {
		close(c)
		return
	}
	nbio.remove(c.reading)
	c.reading = nbio.poll_poly(c.socket, {.Receive}, c, proc(op: ^nbio.Operation, c: ^Connection) {
		c.reading = nil
		if op.poll.result == .Ready {
			rubbish: [16 * mem.Kilobyte]u8 = ---
			n, err := net.recv_tcp(c.socket, rubbish[:])
			if n > 0 || err == .Would_Block || err == .Interrupted {
				throw_away(c)
				return
			}
		}
		close(c)
	}, timeout = left)
}
