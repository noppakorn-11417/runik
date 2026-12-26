package live

import "base:runtime"
import "core:mem"
import "core:nbio"
import "core:net"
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

@(private)
now :: #force_inline proc "contextless" () -> i64 {
	return time.tick_now()._nsec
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
		case:                            receive(c)
		}
	}, timeout = left)
}

@(private)
receive :: proc(c: ^Connection) {
	switch {
	case fill(c):
		read(c)
	case .Over in c.flags:
	case .Leaving in c.flags:
		put_away(c)
		flush(c)
	case:
		put_away(c)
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
		c.heard = now()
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
		d.buf, d.cap = w.shared, SHARED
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
	if old != worker.shared {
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
	} else if d.buf == worker.shared && !move_to_own(c, int(min(4 * u64(unread(d)), ws.wanted(d)))) {
		give_back(c)
		say_goodbye(c, NO_ROOM)
	}
}

@(private)
give_back :: proc(c: ^Connection) {
	d := &c.codec
	if d.buf != worker.shared {
		http.take_back(d.buf)
	}
	d.buf, d.cap = nil, 0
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
		c.taken += n
		if how == .Broken {
			close(c)
			return
		}
		if how == .Later {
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
