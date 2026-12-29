package skadi_core

import due "../due"
import h1 "../h1"
import io "../io"

@(private)
Why :: enum { None, Idle, Request, Write, Linger, Question, Check, Again, Stop }

// deadline is not something that is set and cleared: it follows from what the connection is doing.
//
// A client is blamed only for its own time. When this thread was away for long, or has too much to do, what the client has sent
// in time may still lie in the socket, and the kernel does not say so: Linux 6.13 hands over 20 things for one call, and only one
// right after it has waited. So when the time is up, the server asks how much is unread. That much it still hears, and then it is
// over: who sends a byte now and then gains nothing.
//
// It is the same with one that does not read. The kernel says when a third of its buffer is free, and that can take a slow client
// very long. So now and then the server asks how much is not taken yet. Only when that stays the same for the whole time the
// client has to go.
//
// Linux before 6.12.115, 6.18.60 and 7.4 does not tell an armed receive of a reset that comes right behind some data. Such a client
// holds its place until its time is up. When three of four places are taken, the server therefore asks earlier: the answer also
// says when somebody is gone.
@(private)
deadline :: proc(s: ^Server, c: ^Conn) -> (at: i64, why: Why) {
	at, why = own_deadline(s, c)
	// When the server ends, there is a limit for all of them together. Whoever takes a little now and then has none of his own, and
	// a client that is gone without a word holds its place until its time is up.
	if last := s.stopped_at + s.stop_us; s.stopped_at > 0 && s.stop_us > 0 && last < at && (c.state == .Open || c.state == .Lingering) && !planted(s, .Stop_Without_A_Limit) { at, why = last, .Stop }
	return
}

@(private)
own_deadline :: proc(s: ^Server, c: ^Conn) -> (at: i64, why: Why) {
	at, why = time_of(s, c)
	#partial switch why {
	case .Idle, .Request: at, why = heard_first(s, c, at, why)
	case .Write:
		if planted(s, .Blamed_For_Our_Sleep) || planted(s, .Blamed_Without_A_Question) { break }
		if .Untaken in c.flying || planted(s, .No_Limit_For_A_Slow_Reader) { return NEVER, .None }
		at, why = c.checked + s.write_us / 4, .Check
		// When the time of a handshake is up, and something of ours is still on its way, that is looked at soon.
		if shaking(s, c) && !planted(s, .Handshake_Byte_By_Byte) { at = min(at, max(c.began + s.shake_us, c.checked + AGAIN)) }
	}
	// For one who waits for an answer the kernel is asked as well, whether he is still there.
	if why == .None && c.state == .Open && looks_around(s) && .Unread not_in c.flying && c.waiting { at, why = max(c.armed, c.looked) + s.knock_us, .Question }
	// A cancel that has not helped is asked for once more.
	if .Cancel not_in c.flying && c.state == .Open && c.paused && .Recv in c.flying && c.again < at { at, why = c.again, .Again }
	return
}

// looks_around: nobody waits long for a client that is gone when places are scarce, or when the server ends. The kernel does not always say so by
// itself.
@(private)
looks_around :: proc(s: ^Server) -> bool { return s.scarce && !planted(s, .The_Dead_Hold_Places) || s.stopping && !planted(s, .Stop_Waits_For_The_Dead) }

// heard_first: nobody is blamed before the kernel was asked how much of what he has said is still unread.
@(private)
heard_first :: proc(s: ^Server, c: ^Conn, at: i64, why: Why) -> (i64, Why) {
	at, why := at, why
	if !planted(s, .Blamed_For_Our_Sleep) && !planted(s, .Blamed_Without_A_Question) && !(planted(s, .Stop_Ignores_The_Unheard) && s.stopping) {
		switch {
		case .Unread in c.flying: return NEVER, .None
		case c.looked < at && !(planted(s, .Asked_Before_The_Time) && c.looked > 0): why = .Question
		case c.unread > 0 && !planted(s, .Unread_Not_Waited_For): return NEVER, .None
		}
	}
	if looks_around(s) {
		if knock := max(c.armed, c.looked) + s.knock_us; knock < at { at, why = knock, .Question }
	}
	return at, why
}

// time_of is how long a connection may go on like this.
@(private)
time_of :: proc(s: ^Server, c: ^Conn) -> (at: i64, why: Why) {
	#partial switch c.state {
	case .Open:
		if planted(s, .Idle_Clock_Not_Stopped) { return c.quiet + s.idle_us, .Idle }
		if .Send in c.flying { return c.moved + s.write_us, .Write }
		if planted(s, .Second_Answer) && c.input.len == 0 && c.waiting { return c.quiet + s.request_us, .Request }
		if c.waiting || c.going { return NEVER, .None }
		// When the server ends, a handshake that has begun still goes on: most clients send their request together with the end of it.
		if shaking(s, c) && !planted(s, .Handshake_Without_A_Limit) { return (max(c.began, s.stopped_at) if s.stopping && c.tls == nil else c.began + s.shake_us), .Idle }
		if h1.begun(&c.reader) || c.tls != nil && c.tls.partial {
			more := i64(h1.has_come(&c.reader)) * 1_000_000 / s.pace if s.pace > 0 && !planted(s, .Long_Body_In_The_Same_Time) else 0
			return c.began + s.request_us + more, .Request
		}
		// When the server ends, who has nothing to do goes at once. But what he may have sent is heard first.
		return (max(c.quiet, s.stopped_at) if s.stopping && !planted(s, .Stop_Forgets_The_Idle) else c.quiet + s.idle_us), .Idle
	case .Lingering:
		return (c.quiet + s.linger_us if !planted(s, .No_Limit_While_Lingering) else NEVER), .Linger
	case .Ending:
		if c.shut && .Shutdown not_in c.flying && !planted(s, .Shut_Once) { return c.again, .Again }
	}
	return NEVER, .None
}

// times looks at everybody whose time may be up. It does not have to be: a time that moves away is not written down before
// somebody looks.
@(private)
times :: proc(s: ^Server) {
	batch: [256]u32 = ---
	for slot in due.take(&s.soon, s.now, batch[:]) {
		if int(slot) >= len(s.conns) { continue }
		c := &s.conns[slot]
		if c.state == .Free { continue }
		at, why := deadline(s, c)
		if s.now < at {
			if !planted(s, .Looked_At_Once) { due.put(&s.soon, slot, at, s.now) }
			continue
		}
		switch why {
		case .None:
		case .Again: if c.state == .Ending { c.shut = false }
		case .Idle: c.last = true
		case .Request:
			c.last = true
			status := h1.stopped(&s.http, &c.reader, &s.request)
			complain(s, c, status if status != 0 else 408)
		case .Write, .Linger, .Stop: end(s, c)
		case .Check:
			append(&s.ops, io.Op{kind = .Untaken, fd = c.fd, user = user(s, c, .Untaken)})
			c.flying += {.Untaken}
			c.checked = s.now
		case .Question:
			append(&s.ops, io.Op{kind = .Unread, fd = c.fd, user = user(s, c, .Unread)})
			c.flying += {.Unread}
			c.looked = s.now
		}
		advance(s, c)
	}
}

// nothing_left is for the simulation: whoever looks at a connection twice does nothing the second time. Unless a time has come
// since then, and the table sees to that.
nothing_left :: proc(s: ^Server) -> bool {
	before := len(s.ops)
	for &c in s.conns {
		if c.state == .Free { continue }
		if at, _ := deadline(s, &c); at <= s.now { continue }
		advance(s, &c)
	}
	return len(s.ops) == before
}

// nobody_looks is for the simulation: a connection whose time comes before anybody looks at it, or -1.
nobody_looks :: proc(s: ^Server) -> int {
	for &c, i in s.conns {
		if c.state == .Free { continue }
		if at, _ := deadline(s, &c); at != NEVER && due.looked_at(&s.soon, u32(i), s.now) > max(at, s.now) + (1 if u16(max(at, s.now) >> s.tick) < 0xfffe else 2) << s.tick { return i }
	}
	return -1
}
