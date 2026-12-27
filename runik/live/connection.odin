// Package live keeps the WebSockets of an app: who is connected, what came from whom, and what waits to go out. What a
// message means it does not know, that is up to an `Address`.
//
//	upgrade.odin     a request asks for a WebSocket and gets it
//	connection.odin  its messages, one after the other, and how it ends
//	heartbeat.odin   who is still there
//	direct.odin      how the bytes travel: recv and send of the socket, while nbio only waits
//
// A connection stays on the thread that its request came to, and everything here is called on that thread.
package live

import "base:intrinsics"
import "base:runtime"
import "base:sanitizer"
import "core:mem"
import "core:nbio"
import "core:sync"
import "core:sys/posix"
import "core:time"

import http "../http"
import nbio_tls "../http/nbio_tls"
import "../ws"

// Hub is what the threads of one server share about their WebSockets. `make_hub` fills it.
Hub :: struct {
	open:      int,           // atomic: how many there are now
	most:      int,           // and how many there may be
	period:    time.Duration, // in which the heartbeat gets to everybody once
	patience:  time.Duration, // for a message that has begun. Each 500 bytes of it are worth a second more
	listeners: int,           // atomic: how many seats are taken, in all rooms
	lock:      sync.Mutex,    // of the rooms, and of what is in the inboxes
	rooms:     map[string]^Room,
}

// close_hub is for when the threads are gone.
close_hub :: proc(hub: ^Hub) {
	delete(hub.rooms)
}

// make_hub allows three quarters of the files that the program may open, so that requests still get in.
make_hub :: proc() -> Hub {
	files: posix.rlimit
	most := 768
	if posix.getrlimit(.NOFILE, &files) == .OK {
		most = int(min(u64(files.rlim_cur), 1 << 30)) / 4 * 3
	}
	return {most = most, period = 30 * time.Second, patience = 20 * time.Second, rooms = make(map[string]^Room, runtime.heap_allocator())}
}

// Address is one address of the app where WebSockets are. All of its connections share it.
Address :: struct {
	hub:        ^Hub,
	// Somebody is connected, and may be sent something. nil when that is nothing special.
	on_open:    proc(c: ^Connection),
	// A message came. `payload` is lent until this returns. The next message of this connection comes after `go_on`,
	// which is called in here, or later when the answer has to wait for something.
	on_message: proc(c: ^Connection, opcode: ws.Opcode, payload: []u8),
	// The connection is over, also one that never opened. Nobody may look at it any more when this has returned.
	on_end:     proc(c: ^Connection),
}

// A longer message ends the connection with 1009. Autobahn sends up to 16 MB, so it needs a build with another limit.
MOST_IN_MESSAGE :: #config(LIVE_MOST_IN_MESSAGE, mem.Megabyte)
MOST_WAITING    :: mem.Megabyte      // so much waits for a client that does not read, and then it is not read either
PONGS_WAITING   :: mem.Kilobyte      // while less waits, every ping has a pong of its own
IN_A_ROW        :: 16                // so many messages of one connection, and then the others have their turn
AT_ONCE         :: 64 * mem.Kilobyte // what waits goes out when it is so much, although more is on its way
BYTES_A_SECOND  :: 500               // so slowly may a message come at least, as the body of a request
TAKES_A_SECOND  :: 4 * mem.Kilobyte  // and so slowly may a client take what waits for it, as the answer to one

TOO_SLOW :: 4408 // the code for who takes too long
NO_ROOM  :: 4503 // and for who needs more memory than their thread has left. They can come back

Flag :: enum u8 {
	Used,       // somebody has this place
	Opening,    // its 101 is on its way, and the socket still belongs to the server
	Busy,       // its last message has no answer yet
	Must_Leave, // it leaves as soon as that answer is there
	Full,       // it does not take what it is sent, so nothing of it is read
	Slow,       // it took too little of that between two visits of the heartbeat
	Due,        // it stands in the line for the next round
	Came,       // and has to receive then, because something came
	Leaving,    // nothing of it is read any more: a close frame waits or has gone, or the client has ended its half
	Silent,     // the client has ended its half
	Gone,       // all that waited has gone, and what still comes is thrown away
	Asked,      // the heartbeat has asked whether anybody is there, and nothing came since
	Told,       // it stands in Worker.told
	Over,       // it ends in the next tick, or when its last message is answered
	Unread,     // these three are what TLS says, see direct.odin
	Sends_First,
	Reads_First,
}

// Connection is one WebSocket, or a free place for one. Its first two fields say which.
Connection :: struct #align (64) {
	next:     ^Connection, // of the free places
	flags:    bit_set[Flag; u32],
	taken:    u32,             // bytes that the client took since the last visit of the heartbeat
	code:     u16,             // of its close frame, once that is known. When it is over: 1005 for one without a code, 1006 for none
	pong:     u8,              // the size of the last frame that waits, when that is a pong
	received: u32,             // messages
	sent:     u32,
	socket:   nbio.TCP_Socket,
	tls:      ^nbio_tls.Connection, // nil without HTTPS
	address:  ^Address,
	data:     rawptr,          // of whoever opened it
	reading:  ^nbio.Operation, // waits until something came
	writing:  ^nbio.Operation, // waits until the client took something
	codec:    ws.Decoder,      // what came and was not read. Without a buffer when that is nothing
	out:      Out,             // what waits to go out
	heard:    i64,             // when something came the last time
	began:    i64,             // when the message began whose end is not there yet, or 0
	opened:   i64,
	confirmed: int,            // what the client had confirmed at the last visit of the heartbeat, 0 when nothing waited then
}
#assert(size_of(Connection) <= 192)

Out :: struct {
	data:       [^]u8,
	cap:        u32,
	start, end: u32,
}

@(private)
Worker :: struct {
	places:       [dynamic][]Connection,
	free:         ^Connection,
	open:         int,
	shared:       [^]u8,                // what all connections receive into
	used:         u32,                  // so much of it is taken in this round
	line, passed: [dynamic]^Connection, // those that have their turn in the next round, and in this one
	at:           int,                  // of `passed`, when a round was too long and goes on in the next tick
	each:         i64,                  // so many nanoseconds one of a round took the last time
	is_due:       bool,                 // that round was asked for
	now:          i64,                  // the time of what is received
	tick:         time.Time,            // in which something came the last time
	came, before: int,                  // for so many in that tick, and in the one before
	is_closing:   bool,                 // nobody new gets in
	last_call:    ^nbio.Operation,
	current:      ^Connection,          // whose messages are read at the moment
	beat:         ^nbio.Operation,
	period:       time.Duration,
	slice:        int,                  // of this round of the heartbeat
	visited:      int,                  // places in this round
	inbox:        ^Inbox,               // for the rooms, see rooms.odin. nil before somebody listens
	told:         [dynamic]^Connection, // those that were given something from it, and not sent it yet
}

@(private, thread_local)
worker: Worker

@(private)
PLACES :: 256 // so many more when there is none

@(private)
take_place :: proc(address: ^Address, data: rawptr) -> ^Connection {
	w := &worker
	hub := address.hub
	if sync.atomic_add(&hub.open, 1) >= hub.most {
		sync.atomic_sub(&hub.open, 1)
		return nil
	}
	if w.free == nil {
		places, err := mem.make_aligned([]Connection, PLACES, align_of(Connection), runtime.heap_allocator())
		if err != nil {
			sync.atomic_sub(&hub.open, 1)
			return nil
		}
		w.places.allocator = runtime.heap_allocator()
		append(&w.places, places)
		#reverse for &c in places {
			give_place(&c)
		}
	}
	c := w.free
	w.free = c.next
	sanitizer.address_unpoison(rawptr(c), size_of(Connection))
	c^ = {
		flags   = {.Used, .Opening},
		address = address,
		data    = data,
	}
	w.open += 1
	return c
}

// give_place makes a place free for somebody else. With AddressSanitizer whoever still looks at it is caught.
@(private)
give_place :: proc(c: ^Connection) {
	c.flags = {}
	c.next = worker.free
	worker.free = c
	behind := offset_of(Connection, code)
	sanitizer.address_poison(rawptr(uintptr(c) + behind), size_of(Connection) - int(behind))
}

// read goes through the messages that came, gives each of them to the address, and sends what that answered.
@(private)
read :: proc(c: ^Connection) {
	answer_all(c)
	flush(c)
	wait(c)
}

// answer_all is the part of `read` before anything is sent.
@(private)
answer_all :: proc(c: ^Connection) {
	worker.current = c
	messages: for count := 0; c.flags & {.Busy, .Leaving, .Over} == {}; {
		if .Must_Leave in c.flags {
			say_goodbye(c, c.code)
			break
		}
		if waiting(c) >= AT_ONCE {
			flush(c)
			if waiting(c) >= MOST_WAITING {
				c.flags += {.Full}
				break
			}
		}
		if count >= IN_A_ROW {
			go_on_later(c)
			break
		}
		event := ws.next(&c.codec, MOST_IN_MESSAGE)
		switch event.kind {
		case .More:
			// This counts as well: a client may send nothing but pongs, and faster than they are read.
			count += 1
			if .Unread not_in c.flags || !fill(c) {
				break messages
			}
		case .Message:
			count += 1
			c.began = 0
			c.received += 1
			c.flags += {.Busy}
			c.address.on_message(c, event.opcode, event.payload)
		case .Ping:
			// When much waits already, this pong takes the place of the last one, because only the last ping needs an answer
			// (RFC 6455, 5.5.3). Otherwise a client that sends pings and reads nothing fills the memory.
			if waiting(c) >= PONGS_WAITING {
				c.out.end -= u32(c.pong)
			}
			put(c, .Pong, event.payload)
			c.pong = u8(ws.header_size(len(event.payload)) + len(event.payload))
		case .Pong:
		case .Close, .Failed:
			say_goodbye(c, event.code)
		}
	}
	worker.current = nil
	put_away(c)
}

// hold keeps the next message back until `go_on`, as while a message has no answer.
hold :: proc(c: ^Connection) {
	c.flags += {.Busy}
}

// go_on says that the last message is done with, so the next one may come.
go_on :: proc(c: ^Connection) {
	assert(.Busy in c.flags)
	c.flags -= {.Busy}
	if worker.current != c {
		// Whoever calls this has something else to finish, such as the turns that the database has answered with this one.
		go_on_later(c)
	}
}

// go_on_later brings a connection back in the next round.
@(private)
go_on_later :: proc(c: ^Connection) {
	w := &worker
	if .Due in c.flags {
		return
	}
	c.flags += {.Due}
	w.line.allocator = runtime.heap_allocator()
	append(&w.line, c)
	ask_for_round()
}

@(private)
ask_for_round :: proc() {
	if !worker.is_due {
		worker.is_due = true
		nbio.next_tick(proc(_: ^nbio.Operation) { round() })
	}
}

// send sends a message. When the connection is about to end, nobody hears it.
send :: proc(c: ^Connection, opcode: ws.Opcode, payload: []u8) {
	if c.flags & {.Leaving, .Over} != {} {
		return
	}
	if len(payload) >= LARGE && can_send_now(c) {
		header: [ws.MAX_HEADER]u8 = ---
		size := ws.put_header(raw_data(header[:]), opcode, len(payload))
		send_now(c, {{raw_data(header[:]), uint(size)}, {raw_data(payload), len(payload)}})
	} else {
		put(c, opcode, payload)
	}
	c.sent += 1
	if worker.current != c {
		flush(c)
	}
}

@(private)
can_send_now :: proc(c: ^Connection) -> bool {
	return c.tls == nil && c.writing == nil && waiting(c) == 0 && c.flags & {.Must_Leave, .Leaving, .Over} == {}
}

// waiting is what the client has not taken yet, in bytes.
@(private)
waiting :: proc(c: ^Connection) -> int {
	return int(c.out.end - c.out.start)
}

// put writes a frame behind what waits.
@(private)
put :: proc(c: ^Connection, opcode: ws.Opcode, payload: []u8) {
	header := ws.header_size(len(payload))
	space, ok := make_room_to_send(c, header + len(payload))
	if !ok {
		if opcode != .Close {
			say_goodbye(c, NO_ROOM)
		} else if !went_from_here(c, opcode, payload) {
			close(c)
		}
		return
	}
	ws.put_header(space, opcode, len(payload))
	intrinsics.mem_copy(space[header:], raw_data(payload), len(payload))
	c.out.end += u32(header + len(payload))
}

// went_from_here sends the last frame of a connection for which there is no memory. So its client hears why it has to go.
@(private)
went_from_here :: proc(c: ^Connection, opcode: ws.Opcode, payload: []u8) -> bool {
	if waiting(c) > 0 || c.writing != nil {
		return false
	}
	frame: [ws.MAX_HEADER + 2]u8
	header := ws.put_header(raw_data(frame[:]), opcode, len(payload))
	copy(frame[header:], payload)
	_, how := give_bytes(c, frame[:header + len(payload)])
	return how == .Done
}

@(private)
make_room_to_send :: proc(c: ^Connection, n: int) -> (space: [^]u8, ok: bool) {
	c.pong = 0 // what comes now lies behind it
	o := &c.out
	used := waiting(c)
	if int(o.cap - o.end) >= n {
		return o.data[int(o.end):], true
	}
	if used + n <= int(o.cap) && used <= int(o.start) {
		intrinsics.mem_copy_non_overlapping(o.data, o.data[int(o.start):], used)
	} else {
		size := max(used + n, min(2 * int(o.cap), MOST_WAITING))
		if size > int(max(i32)) || !http.has_room(held_by(c), size) {
			return
		}
		memory, err := http.lend(size)
		if err != nil {
			return
		}
		intrinsics.mem_copy_non_overlapping(raw_data(memory), o.data[int(o.start):], used)
		http.take_back(o.data)
		o.data = raw_data(memory)
		o.cap = u32(len(memory))
	}
	o.start, o.end = 0, u32(used)
	return o.data[used:], true
}

// held_by is what a connection has of the memory of its thread.
@(private)
held_by :: proc(c: ^Connection) -> int {
	return int(c.out.cap) + (int(c.codec.cap) if !is_shared(c.codec.buf) else 0)
}

// leave ends a connection in good order: the close frame goes out behind everything that waits. When a message has no
// answer yet, that comes first.
leave :: proc(c: ^Connection, code: u16) {
	if c.flags & {.Must_Leave, .Leaving, .Over} != {} {
		return
	}
	if c.flags & {.Busy, .Opening} != {} || worker.current == c {
		c.code = code
		c.flags += {.Must_Leave}
		return
	}
	say_goodbye(c, code)
	put_away(c)
	flush(c)
}

@(private)
say_goodbye :: proc(c: ^Connection, code: u16) {
	payload := [2]u8{u8(code >> 8), u8(code)}
	put(c, .Close, payload[:] if code != 0 else nil)
	c.code = code if code != 0 else NO_CODE
	c.flags += {.Leaving}
	c.flags -= {.Must_Leave}
}

@(private)
NO_CODE :: 1005
@(private)
NO_CLOSE :: 1006

// came_at is when the messages came that this thread reads at the moment, on the clock of `now`.
came_at :: proc() -> i64 {
	return worker.now
}

// open_for is how long a connection has been open, which is nothing for one that never was.
open_for :: proc(c: ^Connection) -> time.Duration {
	return time.Duration(now() - c.opened) if c.opened != 0 else 0
}

// close ends a connection at once. Whoever called this may still look at it, so its place is free in the next tick at
// the earliest, and not before its last message is answered.
close :: proc(c: ^Connection) {
	if .Over in c.flags {
		return
	}
	c.flags += {.Over}
	nbio.remove(c.reading)
	nbio.remove(c.writing)
	c.reading, c.writing = nil, nil
	go_on_later(c)
}

@(private)
give_up_place :: proc(c: ^Connection) {
	sync.atomic_sub(&c.address.hub.open, 1)
	worker.open -= 1
	give_place(c)
}

@(private)
end :: proc(c: ^Connection) {
	give_back(c)
	http.take_back(c.out.data)
	if .Opening not_in c.flags {
		http.connection_over(c.socket, c.tls)
	}
	if c.code == 0 {
		c.code = NO_CLOSE
	}
	if c.address.on_end != nil {
		c.address.on_end(c)
	}
	give_up_place(c)
}

// leave_all ends every connection of this thread, and nobody gets a new one: the app ends. Who does not take what
// waits has a moment for it.
leave_all :: proc() {
	w := &worker
	w.is_closing = true
	each(proc(c: ^Connection) { leave(c, ws.GOING_AWAY) })
	if w.open > 0 {
		w.last_call = nbio.timeout(LAST_CALL, proc(_: ^nbio.Operation) {
			worker.last_call = nil
			each(proc(c: ^Connection) { if .Opening not_in c.flags { close(c) } })
		})
	}
}

@(private)
LAST_CALL :: 2 * time.Second

@(private)
each :: proc(do_it: proc(c: ^Connection)) {
	for places in worker.places {
		for &c in places {
			if .Used in c.flags {
				do_it(&c)
			}
		}
	}
}

// forget_all gives back what this thread has for its connections. It comes last, when they are all over or when the
// event loop has failed.
forget_all :: proc() {
	w := &worker
	each(end)
	close_inbox()
	nbio.remove(w.last_call)
	nbio.remove(w.beat)
	for places in w.places {
		sanitizer.address_unpoison(raw_data(places), len(places) * size_of(Connection))
		delete(places, runtime.heap_allocator())
	}
	delete(w.places)
	delete(w.line)
	delete(w.passed)
	mem.free(w.shared, runtime.heap_allocator())
	w^ = {}
}
