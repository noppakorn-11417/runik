// package skadi_core is an HTTP/1.1 server that never calls the kernel. `step` hears what has happened and what time it is, and leaves
// what it wants next in `ops`. So the same code runs on io_uring, on epoll, on kqueue, and in ../sim, which only pretends to be one of
// them. One server belongs to one thread.
//
// There is one rule for all of its states: `advance` looks at a connection and does what has to be done next, whatever it was that
// happened. So nothing depends on having noticed an event at the right moment.
package skadi_core

import "base:intrinsics"
import "base:runtime"
import "core:container/queue"
import "core:strconv"
import buf "../buf"
import due "../due"
import h1 "../h1"
import head "../head"
import io "../io"
import tls "../tls"

NEVER :: max(i64)
AGAIN :: 1000   // so long the server waits before it asks a second time to cancel something
SLACK :: head.SLACK

// The simulation in ../sim is built with -define:SKADI_SIM=true. It puts in one mistake after the other, and has to find each of them.
// Without that `planted` is always false, and nothing of this is in the program.
PLANTED :: #config(SKADI_SIM, false)
planted :: #force_inline proc "contextless" (s: ^Server, bug: Bug) -> bool { when PLANTED { return s.bug == bug } else { return false } }

// Each one that somebody could make. Many of them were in here once.
Bug :: enum {
	None,
	Short_Send_Taken_For_Whole,       // a send may take fewer bytes than it got
	Two_Sends,                        // two sends at once have no order
	Shutdown_Before_The_End,          // the last send has not finished when nothing more is to be sent
	Answer_Moved_While_Sending,       // the bytes of a send get another address while the kernel reads them
	Answer_Freed_While_Sending,       // the connection is dead, so its memory goes, but a send still has it
	Buffer_Kept_On_Error,             // data for a connection that ends: nobody gives the buffer back
	Buffer_Given_Twice,
	Buffer_Given_And_Used,            // what has not been looked at stays in the buffer of the kernel, and that goes back
	No_Receive_After_No_Buffers,      // the receive ended because there was no buffer
	Hungry_Forgotten,                 // the same, and whoever stands in the line for one is called only when something else happens
	No_Receive_After_Its_End,         // it ended together with data, without saying why
	No_Receive_After_A_Pause,         // too much was waiting, then it was not
	Two_Receives,                     // a canceled receive still has data, and another one is armed already
	Close_With_Receive,               // a descriptor is closed, but the receive still holds the socket
	Slot_Free_Too_Early,              // the slot goes to the next one while completions are still to come
	Answer_For_A_Stranger,            // an answer that comes later, for a connection that is gone
	Answer_For_The_Next_One,          // the same, for a request that has its answer. The next one gets it
	Generation_Of_One_Bit,            // the same, but only every second time
	Pipeline_Stops,                   // the next request came together with the one before, and nobody looks again
	Half_Close_Is_The_End,            // the client has said everything, and still wants its answers
	End_Not_Seen,                     // the client has said everything and has its answers, and nobody closes
	Lingering_Left_Out,               // closed with unread data: the kernel throws the last answer away
	Idle_Clock_Not_Stopped,           // an answer that takes long is taken for silence
	No_Limit_For_A_Slow_Reader,
	No_Limit_While_Lingering,
	Blamed_For_Our_Sleep,             // the thread slept, and the data is still in the socket
	Memory_Refused_Not_Noticed,       // an append that failed
	Second_Answer,                    // the time for a request is up while its answer is on the way
	Stop_Forgets_The_Idle,            // the server ends, and the connections that have nothing to do stay until their time is up
	Error_Without_Close,              // after a request that cannot be read, the next bytes mean nothing
	Armed_When_Full,                  // a receive for which there is no room
	Next_Request_Waits,               // it is there and could be answered, but nobody looks before the last send is done
	Stop_Ignores_The_Unheard,         // a request came before the stop, and it is still in the socket
	Shutdown_Not_Heard,               // the shutdown fails because the client is gone, and the server waits for it all the same
	The_Dead_Hold_Places,             // clients that are gone, and the kernel has not said so
	Close_Before_The_Shutdown,        // the kernel has not done the shutdown yet, and then it does it to whoever has the number
	Interrupted_Is_Dead,              // a request that was interrupted is taken for a connection that has failed
	Buffer_By_The_Result,             // a buffer that comes with nothing in it does not go back
	Memory_Kept_To_The_End,           // what a connection had read stays until the last completion has come
	Only_One_Way,                     // nothing more is sent, and somebody waits for a receive that will never end
	Long_Body_In_The_Same_Time,       // a client gets no more time for a long body than for a short one
	Body_For_Head,                    // only the head is wanted, and the body comes as well
	// About the time.
	Blamed_Without_A_Question,        // the kernel would have said if there was something. But it says only so much for one call
	Unread_Not_Waited_For,            // it has said how much is there, and nobody waits until that is read
	Asked_Before_The_Time,            // the answer is from before the time was up
	Every_Answer_Is_Progress,         // the kernel is asked how much a client has not taken, and nobody compares that with the time before
	Nothing_Left_To_Take,             // it has taken everything, twice in a row, and is blamed for that
	Looked_At_Once,                   // the time has moved away meanwhile, and nobody writes down the new one
	Only_Later_Times,                 // an answer has less time than a client that has nothing to say, and that is not written down
	Nobody_Told_Of_The_Stop,          // everybody goes when his time is up, as if nothing had happened
	Nobody_Told_That_Places_Are_Few,  // the same when three of four places are taken
	Stop_Without_A_Limit,             // the server ends, and somebody takes a byte now and then
	Stop_Waits_For_The_Dead,          // it ends, and a client is gone that the kernel has said nothing about
	Shut_Once,                        // a receive may miss that nothing more comes, and then it waits for ever
	Head_Behind_The_Body,             // a long body that stays goes out, and its head has not been sent yet
	Short_Body_Taken_For_Whole,       // the same send takes fewer bytes than it got
	// About TLS.
	Only_The_First_Record,            // the kernel has given several at once
	Why_Is_Not_Said,                  // something is wrong, and the client does not hear what
	Asked_And_Failed,                 // somebody waits for an answer, and by then nobody can be told anything any more
	Clock_Of_The_Record_Before,       // the time of a request begins with a record that was whole long ago
	Clock_Of_The_Request_Before,      // or with the request before it, which has waited here for long
	Goodbye_Left_Out,                 // the client cannot know that nobody has cut the line
	Goodbye_Too_Early,                // an answer is still to come, and nothing may follow a goodbye
	Handshake_Without_A_Limit,
	Handshake_Byte_By_Byte,           // it has one, and whoever takes a byte now and then has none
	Blamed_For_The_Kernel,            // its time is up, the client has taken all that there is, and our own kernel is slow to take the rest
	Body_In_Plain,                    // a body that stays goes out from where it lies, and nobody has sealed it
	Wrong_Door_Answers,               // whoever comes to a door with TLS and has none gets his answer all the same
	Certificate_Of_The_First_Door,    // each door has its own
	Session_Kept_To_The_End,          // what a connection had for TLS stays until the last completion has come
	Sealed_Kept_By_The_Idle,          // nothing is to be done, and the memory for what was sent stays
	// About connections that somebody else goes on with.
	Left_And_Still_Read,              // a receive is armed, and takes what is his
	Left_Before_The_Answers,          // the kernel is still sending the ones before
	Left_Without_The_Rest,            // what had come behind the head is lost
	Left_And_Closed,                  // the descriptor is his
	Left_As_Half_A_Request,           // the client has said everything, and that is taken for the end of a request that is not whole
	Only_Requests_Are_Paused,         // TLS answers whoever asks for new keys, and nobody looks whether he takes the answers
}

Request :: h1.Request
Handler :: #type proc(q: ^Request, r: ^Response)

// Fill writes a piece of a long body: `to` begins at the byte `at` of it.
Fill :: #type proc(from: rawptr, at: int, to: []u8)

// Response is what a handler says. Everything in it is copied when the handler returns, but for a body that is made while it is sent.
Response :: struct {
	status: int,            // 200, when nobody says anything else
	type:   string,         // what the body is, such as text/plain
	body:   []u8,
	extra:  [dynamic]u8,    // more fields, each with the end of its line. `header` writes them
	size:   int,            // of a body that `fill` makes
	fill:   Fill,
	from:   rawptr,
	late:   bool,           // nobody answers now, see `later`
	still:  bool,           // the body of `fill` lies at `from`, and stays there
	ticket: Ticket,
}

// Ticket is for an answer that comes later. It fits one request, and only once.
Ticket :: struct { server: ^Server, user: io.User, turn: u32 }

Config :: struct {
	handler:     Handler,
	takes:       proc(q: ^Request) -> bool,       // whether a request is answered here, as soon as its head is there. nil: each of them is. When this
	                      // says no, its connection leaves for good, with everything that was read and not looked at. That is not for a door with TLS
	loose:       bool,    // see ../h1
	leaves:      proc(fd: i32, door: int, head, rest: []u8),       // whoever goes on with it. The two texts belong together, and are gone after this
	slots:       int,     // connections at once
	buffers:     int,     // receive buffers, shared by all. A power of two
	calls:       int,     // so many who have got none may ask again in a round. 0: as many as may find 4 KB each
	buffer_size: int,
	head_max:    int,     // at most 16 KB
	body_max:    int,
	memo:        int,     // so many fields that come again and again are kept. A power of two, or 0
	extra_max:   int,     // so many bytes may be around the chunks of a body, besides 8 for each of its bytes
	in_max:      int,     // so much may wait before the receive is paused
	out_max:     int,     // so much of the answers may wait before the next request is looked at, and of what TLS says by itself
	sides:       []^tls.Side,       // for each door the one that does TLS there. Nothing where everybody can read along
	idle_us:     i64,
	request_us:  i64,     // from the first byte of a request to the last one
	pace:        i64,     // and a second more for so many bytes of its body. 0: no more, however long it is
	write_us:    i64,     // without any progress
	linger_us:   i64,     // after the last answer
	shake_us:    i64,     // from the moment when somebody came until TLS is through
	knock_us:    i64,     // when places are scarce, or when the server ends: after so much silence the kernel is asked whether a client is still there
	stop_us:     i64,     // so long after the stop everybody goes, whatever he waits for. 0: each has only his own limits
	direct_min:  int,     // a body that stays is sent from where it lies when it is at least this long. 0: 16 KB
	tick:        uint,    // every limit is good to 1 << tick microseconds
	bug:         Bug,
	h1_bug:      h1.Bug,  // see ../h1
}

State :: enum u8 { Free, Open, Lingering, Ending, Closing, Leaving }
Fly   :: enum u8 { Recv, Send, Shutdown, Cancel, Unread, Untaken }

Conn :: struct {
	gen:     u32,
	fd:      i32,
	state:   State,
	flying:  bit_set[Fly; u8],   // requests to the kernel whose last completion has not come
	eof:     bool,               // the client sends nothing more
	dead:    bool,               // nothing can be sent any more
	last:    bool,               // after the answers that are there, nothing more is read
	shut:    bool,               // both ways: whatever still waits will end
	paused:  bool,
	waiting: bool,               // the answer comes later
	going:   bool,               // the next request is for somebody else, and he gets the connection as soon as nothing is on its way
	hungry:  bool,               // no buffer was free, and it stands in the line for one
	called:  bool,               // it has stood there, and has just asked again
	stale:   bool,               // more was sent since the kernel was asked what is not taken, so its answer says nothing any more
	headless: bool,              // only the head of the answer is wanted
	still:   bool,               // the long body lies where it is, and is sent from there
	direct:  bool,               // the send that is on its way is from there
	door:    u16,                // the one it came through
	turn:    u32,                // so many answers have come later
	sent:    u32,                // so much of `out` the kernel has taken
	big:     struct { fill: Fill, from: rawptr, at, left: int },
	reader:  h1.Reader,          // a request that is not whole
	input:   buf.Buf,                // what nobody has looked at yet, because the answers before it are not done
	out:     buf.Buf,                // what the kernel sends. Nobody touches it meanwhile
	next:    buf.Buf,                // what comes after it
	tls:     ^tls.Session,       // nothing before the first byte is there
	began:   i64,                // when the request that is not whole began. Until TLS is through: when the client came
	moved:   i64,                // when the last bytes went out
	quiet:   i64,                // since when there is nothing to do
	armed:   i64,                // when the receive was armed last
	looked:  i64,                // when the kernel was asked how much is unread, and how much of that has not been heard yet
	unread:  int,
	checked: i64,                // when it was asked how much the client has not taken, and what it said
	untaken: int,
	again:   i64,                // from when on a cancel may be asked for
	using _: Planted,
}

when PLANTED {
	Planted :: struct {
		pair: int,               // for the mistake Two_Sends
		lent: []u8,              // for the mistake Buffer_Given_And_Used
	}
} else { Planted :: struct {} }

Server :: struct {
	using config: Config,
	conns:        []Conn,
	soon:         due.Table,     // when each of them has to be looked at, or earlier
	free:         [dynamic]u32,
	pool:         []u8,
	hungry:       [2]queue.Queue(Hungry), // the line, and in front of it those who were called and still got nothing
	ops:          [dynamic]io.Op,
	now:          i64,
	date:         string,        // for the answers, when somebody keeps it up to date
	clock:        i64,           // the same in seconds, for TLS
	heres:        []rawptr,      // what this thread has of each of the `sides`
	stopping:     bool,
	stopped_at:   i64,
	busy:         bool,          // a connection is being looked at, or a handler runs. Then nobody may come with something else
	live:         int,
	gone:         int,           // so many have left since the beginning
	scarce:       bool,          // three of four places are taken
	memory:       runtime.Allocator,   // for what connections need. It may refuse
	scratch:      Scratch,             // the temp_allocator of the handler
	http:         h1.Common,
	request:      Request,       // the one that is being answered. All connections share it
}

// Hungry is a connection that has got no buffer.
@(private)
Hungry :: struct { slot, gen: u32 }

// What we speak behind TLS, the best one first.
@(private, rodata) PROTOCOLS := []string{"http/1.1"}

// make_server says false when TLS cannot begin, and then there is only `destroy_server`.
make_server :: proc(s: ^Server, config: Config, memory: runtime.Allocator, names: ^head.Names, tables: head.Tables) -> bool {
	s^ = {config = config, memory = memory}
	if s.direct_min <= 0 { s.direct_min = 16 << 10 }       // a send costs more than copying a short body
	make_scratch(&s.scratch, 64 << 10, context.allocator)
	h1.make_common(&s.http, names, tables, make([]h1.Memo, s.memo), s.head_max, s.body_max, s.extra_max)
	s.http.bug, s.http.takes, s.http.loose = s.h1_bug, s.takes, s.loose
	s.conns = make([]Conn, s.slots)
	due.make_table(&s.soon, s.slots, s.tick)
	s.free = make([dynamic]u32, 0, s.slots)
	for i := s.slots - 1; i >= 0; i -= 1 { append(&s.free, u32(i)) }
	s.pool = make([]u8, s.buffers * (s.buffer_size + SLACK))
	s.ops = make([dynamic]io.Op, 0, 256)
	for &line in s.hungry { queue.init(&line, 64) }
	for i in 0 ..< s.buffers { append(&s.ops, io.Op{kind = .Give, buffer = u16(i)}) }
	s.heres = make([]rawptr, len(s.sides))
	for side, i in s.sides { if side != nil { s.heres[i] = side.begin(side, PROTOCOLS, context.allocator) or_return } }
	return true
}

destroy_server :: proc(s: ^Server) {
	for &c in s.conns { c.flying = {}; forget(s, &c, true) }
	for here, i in s.heres { if here != nil { s.sides[i].end(s.sides[i], here) } }
	delete(s.heres)
	due.destroy_table(&s.soon)
	delete(s.http.memo)
	h1.destroy_common(&s.http)
	destroy_scratch(&s.scratch)
	delete(s.conns); delete(s.free); delete(s.pool); delete(s.ops)
	for &line in s.hungry { queue.destroy(&line) }
}

// look lets TLS take what is new since the last time: certificates, and keys for tickets. Whoever knows the time calls it now and then.
look :: proc(s: ^Server) {
	if tls.planted(.Nobody_Looks_Without_Clients) { return }
	for side, i in s.sides { if side != nil && s.heres[i] != nil { side.look(side, s.heres[i], s.clock) } }
}

buffer_of :: proc(s: ^Server, id: u16) -> []u8 { return s.pool[int(id) * (s.buffer_size + SLACK):][:s.buffer_size] }

// step takes what the kernel has done since the last time, and then looks at the clock. What is not for a connection it leaves alone.
step :: proc(s: ^Server, now: i64, done: []io.Completion) {
	s.now, s.busy = now, true
	defer s.busy = false
	if s.stopping && s.stopped_at == 0 {
		// Whoever has nothing to do goes now, and not when its time is up.
		s.stopped_at = now
		if !planted(s, .Nobody_Told_Of_The_Stop) { due.all_now(&s.soon, now, true) }
	}
	for c in done {
		if int(c.user.slot) >= len(s.conns) || c.user.kind == .Stray { continue }
		conn := &s.conns[c.user.slot]
		if gen_of(s, conn) != c.user.gen {
			// Hardly anything can come this late. A buffer may not get lost, whatever comes.
			if .Buffer in c.flags { give(s, c.buffer) }
			continue
		}
		completed(s, conn, c)
	}
	call_the_hungry(s)
	times(s)
}

// call_the_hungry lets those ask again who have got no buffer. By now all buffers are free. But so are the hands of everybody who waits for
// one, and when thousands ask at the same time all but a few ask in vain, round after round. So they stand in a line, and only so many come
// as may find something: with 4 KB for each.
@(private)
call_the_hungry :: proc(s: ^Server) {
	for left := s.calls if s.calls > 0 else max(s.buffers * s.buffer_size / 4096, s.buffers); left > 0; {
		x, some := queue.pop_front_safe(&s.hungry[1])
		if !some { x = queue.pop_front_safe(&s.hungry[0]) or_break }
		c := &s.conns[x.slot]
		if !c.hungry || gen_of(s, c) != x.gen { continue }
		c.hungry, c.called = false, true
		reading(s, c)
		left -= 1
	}
}

// answer is for a request whose handler has said that the answer comes later. When its client has gone meanwhile, or it was answered
// already, nothing happens.
//
// This may not be called while the server is busy: a handler that answers somebody else has to wait until it is done.
answer :: proc(s: ^Server, now: i64, t: Ticket, r: ^Response) {
	assert(!s.busy, "an answer in the middle of something else")
	s.now, s.busy = now, true
	defer s.busy = false
	c := &s.conns[t.user.slot]
	if gen_of(s, c) != t.user.gen && !planted(s, .Answer_For_A_Stranger) || c.state == .Free || !c.waiting { return }
	if c.turn != t.turn && !planted(s, .Answer_For_The_Next_One) && !planted(s, .Answer_For_A_Stranger) && !planted(s, .Generation_Of_One_Bit) { return }
	c.waiting = false
	if c.state == .Open && !c.dead { say(s, c, r) }
	advance(s, c)
}

// stop ends the server in order: nobody new, idle connections go, the others get the answers that they wait for.
// The next step sees to it, after what has come until now.
stop :: proc(s: ^Server) { s.stopping = true }

is_over :: proc(s: ^Server) -> bool { return s.stopping && s.live == 0 }

// next_time is when the server has to be asked again, even if nothing happens.
next_time :: proc(s: ^Server) -> i64 { return due.next(&s.soon) if hungry_ones(s) == 0 || planted(s, .Hungry_Forgotten) else 0 }

hungry_ones :: proc(s: ^Server) -> int { return queue.len(s.hungry[0]) + queue.len(s.hungry[1]) }

@(private)
gen_of :: proc(s: ^Server, c: ^Conn) -> u32 { return c.gen & (1 if planted(s, .Generation_Of_One_Bit) else 0xffffff) }

@(private)
user :: proc(s: ^Server, c: ^Conn, kind: io.Kind) -> io.User {
	return {kind = kind, gen = gen_of(s, c), slot = u32((uintptr(c) - uintptr(raw_data(s.conns))) / size_of(Conn))}
}

@(private)
give :: proc(s: ^Server, id: u16) { append(&s.ops, io.Op{kind = .Give, buffer = id}) }

// newcomer is a connection that this server gets. When there is no place for it, or the server ends, it is closed.
newcomer :: proc(s: ^Server, now: i64, fd: i32, door := 0) {
	assert(!s.busy, "somebody comes in the middle of something else")
	s.now, s.busy = now, true
	defer s.busy = false
	if len(s.free) == 0 || s.stopping {
		append(&s.ops, io.Op{kind = .Close, fd = fd, user = {kind = .Stray}})
		return
	}
	c := &s.conns[pop(&s.free)]
	gen := c.gen
	c^ = {gen = gen, fd = fd, state = .Open, door = u16(door), quiet = s.now, began = s.now}
	s.live += 1
	if !s.scarce && 4 * s.live >= 3 * s.slots {
		// From now on those who say nothing are looked at earlier.
		s.scarce = true
		if !planted(s, .Nobody_Told_That_Places_Are_Few) { due.all_now(&s.soon, s.now, true) }
	}
	advance(s, c)
}

@(private)
completed :: proc(s: ^Server, c: ^Conn, done: io.Completion) {
	#partial switch done.user.kind {
	case .Recv:
		if .More not_in done.flags {
			c.flying -= {.Recv}
			c.again = 0        // the cancel has helped, and the next one is for another request
			if planted(s, .No_Receive_After_Its_End) && done.res > 0 { c.flying += {.Recv} }
			if planted(s, .No_Receive_After_No_Buffers) && done.res == io.NO_BUFFERS { c.flying += {.Recv} }
		}
		wanted := c.state == .Open && !c.last
		switch {
		case done.res > 0:
			c.unread -= int(done.res)
			if wanted { arrive(s, c, buffer_of(s, done.buffer)[done.at:][:done.res]) }
		case done.res == 0: c.eof = true
		case done.res == io.NO_BUFFERS:
			c.hungry = true
			queue.push_back(&s.hungry[1 if c.called else 0], Hungry{done.user.slot, done.user.gen})
		case done.res == io.CANCELED:
		case done.res == io.INTERRUPTED: if planted(s, .Interrupted_Is_Dead) { c.dead = true }
		case: c.dead = true
		}
		c.called = false
		// The flag says whether there is a buffer, and not the result.
		if .Buffer in done.flags {
			if !(planted(s, .Buffer_Kept_On_Error) && !wanted || planted(s, .Buffer_By_The_Result) && done.res <= 0) { give(s, done.buffer) }
			if planted(s, .Buffer_Given_Twice) && c.last { give(s, done.buffer) }
		}
	case .Send:
		when PLANTED { if c.pair > 0 { c.pair -= 1 } else { c.flying -= {.Send} } } else { c.flying -= {.Send} }
		if c.direct {
			c.direct = false
			if done.res > 0 {
				n := int(done.res) if !planted(s, .Short_Body_Taken_For_Whole) else c.big.left
				c.big.at += n
				c.big.left -= n
				c.moved, c.quiet = s.now, s.now
			} else if done.res != io.INTERRUPTED || planted(s, .Interrupted_Is_Dead) { c.dead = true }
			break
		}
		if done.res > 0 {
			c.sent += u32(done.res) if !planted(s, .Short_Send_Taken_For_Whole) else c.out.len - c.sent
			c.moved, c.quiet = s.now, s.now
		} else if done.res != io.INTERRUPTED || planted(s, .Interrupted_Is_Dead) { c.dead = true }
	case .Shutdown:
		c.flying -= {.Shutdown}
		// "Not connected" is the kernel saying that the client is gone.
		if done.res < 0 && !planted(s, .Shutdown_Not_Heard) { c.dead = true }
	case .Cancel:   c.flying -= {.Cancel}
	case .Unread:
		c.flying -= {.Unread}
		c.unread = int(done.res)
		if done.res < 0 && done.res != io.INTERRUPTED && done.res != io.CANCELED { c.dead = true }
	case .Untaken:
		c.flying -= {.Untaken}
		stale := c.stale
		c.stale = false
		// A handshake has its time, and a byte now and then does not make that longer.
		up := shaking(s, c) && c.checked >= c.began + s.shake_us && !planted(s, .Handshake_Byte_By_Byte)
		if c.state != .Open || stale && !up || .Send not_in c.flying { break }
		// Something has been taken since the last answer. Or all of it: then the kernel has room and has not said so yet, and nobody
		// can blame the client. An old kernel that does not know the question leaves it to the clock.
		n := int(done.res)
		switch {
		case up && (n != 0 || planted(s, .Blamed_For_The_Kernel)): end(s, c)
		case n > 0 && n < c.untaken || n == 0 && !planted(s, .Nothing_Left_To_Take) || planted(s, .Every_Answer_Is_Progress): c.moved = c.checked
		case c.checked >= c.moved + s.write_us: end(s, c)
		}
		if n >= 0 { c.untaken = n if n > 0 else max(int) }
	case .Close:
		release(s, c)
		return
	case .Leave:
		rest := buf.bytes(c.input) if !planted(s, .Left_Without_The_Rest) else nil
		s.leaves(c.fd, int(c.door), c.reader.part.text[:] if c.reader.part != nil else nil, rest)
		if planted(s, .Left_And_Closed) { append(&s.ops, io.Op{kind = .Close, fd = c.fd, user = {kind = .Stray}}) }
		release(s, c)
		return
	}
	advance(s, c)
}

// side_of is who does TLS for a connection, or nobody.
@(private)
side_of :: #force_inline proc(s: ^Server, c: ^Conn) -> ^tls.Side {
	door := int(c.door) if !planted(s, .Certificate_Of_The_First_Door) else 0
	return s.sides[door] if door < len(s.sides) else nil
}

// shaking: somebody has come to a door with TLS, and that is not through yet.
@(private)
shaking :: #force_inline proc(s: ^Server, c: ^Conn) -> bool { return (c.tls == nil || !c.tls.open) && side_of(s, c) != nil }

// arrive takes what came from the network. With TLS each record is opened where it lies, and one that is not whole has to wait. Until the first
// byte is there nobody has taken any memory.
@(private)
arrive :: proc(s: ^Server, c: ^Conn, data: []u8) {
	side := side_of(s, c)
	if side == nil { take(s, c, data); return }
	if c.tls == nil {
		// TLS begins with 22 and never with a letter. So this is somebody who speaks HTTP and has forgotten the s, and he may know why it fails.
		if data[0] >= 'A' && data[0] <= 'Z' {
			if planted(s, .Wrong_Door_Answers) { take(s, c, data); return }
			c.last, c.headless = true, false
			say(s, c, &{status = 400, type = "text/plain; charset=utf-8", body = transmute([]u8)string("only https is spoken here\n")})
			return
		}
		c.tls = side.accept(side, s.heres[0 if planted(s, .Certificate_Of_The_First_Door) else c.door], s.memory, s.clock)
		if c.tls == nil { c.dead = true; return }
	}
	was, whole := c.tls.partial, false
	loop: for rest := data; !c.last && !c.dead; whole = true {
		used, event, text := side.step(c.tls, rest)
		rest = rest[used:]
		switch event {
		case .More: break loop
		case .Next:
		case .Data:
			take(s, c, text)
			if planted(s, .Only_The_First_Record) { break loop }
		case .Closed: c.eof = true
		case .Failed:
			// Nothing counts any more, only that the other side hears why.
			c.last, c.big.left, c.next.len = true, 0, 0
			if !planted(s, .Asked_And_Failed) { c.waiting = false }
			if planted(s, .Why_Is_Not_Said) { c.dead = true }
		}
	}
	// A request begins with the first byte of its record. The one before it has nothing to do with that.
	if c.tls.open && c.tls.partial && (whole && !planted(s, .Clock_Of_The_Record_Before) || !was) && !h1.begun(&c.reader) { c.began = s.now }
}

// take answers the requests that are whole where they are, in the buffer of the kernel, and keeps the rest.
@(private)
take :: proc(s: ^Server, c: ^Conn, data: []u8) {
	used := 0
	when PLANTED { if len(c.lent) > 0 { put(s, c, &c.input, c.lent); c.lent = nil } }
	if c.input.len == 0 { used = requests(s, c, data) }
	if used < len(data) && !c.last {
		when PLANTED { if s.bug == .Buffer_Given_And_Used && c.input.len == 0 { c.lent = data[used:]; return } }
		put(s, c, &c.input, data[used:])
	}
}

// room makes room for so many bytes at the end, with more after them that the parser may read. When the memory is refused, the
// connection ends.
@(private)
room :: proc(s: ^Server, c: ^Conn, to: ^buf.Buf, size: int) -> bool {
	need := int(to.len) + size + SLACK
	if need > int(to.cap) && buf.reserve(to, max(need, 2 * int(to.cap)), s.memory) != nil && !planted(s, .Memory_Refused_Not_Noticed) { c.dead = true; return false }
	return int(to.len) + size <= int(to.cap)
}

@(private)
put :: proc(s: ^Server, c: ^Conn, to: ^buf.Buf, data: []u8) { if room(s, c, to, len(data)) { buf.append(to, data) } }

// waiting_out is how much of the answers has not been taken by the kernel.
@(private)
waiting_out :: proc(c: ^Conn) -> int { return int(c.out.len - c.sent) + int(c.next.len) + (int(c.tls.out.len) if c.tls != nil else 0) }

// ready says whether the next request may be looked at. Its answer has to come after all the others.
@(private)
ready :: proc(s: ^Server, c: ^Conn) -> bool { return c.state == .Open && !c.last && !c.dead && !c.waiting && !c.going && c.big.left == 0 && waiting_out(c) < s.out_max }

// requests reads as many as may be answered now. The time for one that is not whole begins with its first byte.
@(private)
requests :: proc(s: ^Server, c: ^Conn, data: []u8) -> (used: int) {
	q := &s.request
	q.door, q.tls = int(c.door), c.tls != nil
	for used < len(data) && ready(s, c) {
		fresh := !h1.begun(&c.reader)
		n, event := h1.step(&s.http, &c.reader, q, data[used:], s.memory)
		used += n
		switch event {
		case .More: if fresh { c.began = s.now }
		case .Continue:
			if fresh { c.began = s.now }
			put(s, c, answers(s, c), transmute([]u8)string("HTTP/1.1 100 Continue\r\n\r\n"))
		case .Failed:
			// Where the next request would begin, nobody knows.
			if !planted(s, .Error_Without_Close) { c.last = true }
			complain(s, c, q.status)
			return len(data)
		case .Request:
			if q.close { c.last = true }
			handle(s, c, q)
			h1.done(&c.reader)
			if planted(s, .Pipeline_Stops) { return }
		case .Away:
			if c.tls == nil { c.going = true; return }
			// Nobody else has the keys.
			c.last = true
			complain(s, c, 501)
			return len(data)
		}
	}
	return
}

@(private)
handle :: proc(s: ^Server, c: ^Conn, q: ^Request) {
	r := Response{status = 200, ticket = {s, user(s, c, .None), c.turn + 1}}
	c.headless = h1.method(q) == "HEAD"
	{
		// What the handler takes from here is gone after its answer.
		context.temp_allocator = scratch_allocator(&s.scratch)
		r.extra.allocator = context.temp_allocator
		s.handler(q, &r)
	}
	if r.late { c.waiting, c.turn = true, c.turn + 1 } else { say(s, c, &r) }
	reset_scratch(&s.scratch)
}

// later says that nobody answers now. Whoever has the ticket does it, once.
later :: proc(r: ^Response) -> Ticket { r.late = true; return r.ticket }

// header adds a field. A name that is no name, or a text with the end of a line in it, would say something else to the client than
// was meant, so there is no such field and the answer is false. The server writes the length, the type, the date and `connection` itself.
header :: proc(r: ^Response, name, value: string) -> bool {
	if len(name) == 0 { return false }
	for b in transmute([]u8)name { if b <= ' ' || b >= 0x7f || b == ':' { return false } }
	if !one_line(value) { return false }
	append(&r.extra, name)
	append(&r.extra, ": ")
	append(&r.extra, value)
	append(&r.extra, "\r\n")
	return true
}

@(private)
one_line :: proc(value: string) -> bool {
	for b in transmute([]u8)value { if b < ' ' && b != '\t' || b == 0x7f { return false } }
	return true
}

// complain answers for the server itself, when there is no request that a handler could look at.
@(private)
complain :: proc(s: ^Server, c: ^Conn, status: int) {
	c.headless = false
	r := Response{status = status}
	say(s, c, &r)
}

// answers is where the next bytes go: behind what the kernel is sending, and never into it.
@(private)
answers :: proc(s: ^Server, c: ^Conn) -> ^buf.Buf {
	if planted(s, .Answer_Moved_While_Sending) && c.next.len == 0 { return &c.out }
	return &c.next
}

// say writes an answer.
@(private)
say :: proc(s: ^Server, c: ^Conn, r: ^Response) {
	if s.stopping { c.last = true }
	// Half a record of the next request may be here already, and its time begins now, as when the server reads the first byte of one without TLS.
	if !planted(s, .Clock_Of_The_Request_Before) { c.began = s.now }
	// Whatever begins with 1 is no answer yet, and a status has three digits. A handler that wants something else has a mistake.
	if r.status < 200 || r.status > 999 { r.status, r.body, r.fill = 500, nil, nil }
	size := r.size if r.fill != nil else len(r.body)
	none := r.status == 204 || r.status == 304     // these never have a body, and do not say how long it would be
	if r.status == 205 { size, r.body, r.fill = 0, nil, nil }
	to := answers(s, c)
	small := r.fill == nil && !none && !c.headless       // its body goes behind the head, into the same memory
	if !room(s, c, to, 200 + len(r.type) + len(r.extra) + len(s.date) + (size if small else 0)) { return }
	// There is room for all of it, so it is written where it belongs, and the length is set once at the end.
	at := int(to.len)
	p := to.data
	text :: #force_inline proc "contextless" (p: [^]u8, at: ^int, x: string) {
		intrinsics.mem_copy_non_overlapping(&p[at^], raw_data(x), len(x))
		at^ += len(x)
	}
	if r.status == 200 { text(p, &at, "HTTP/1.1 200 OK\r\n") } else {
		text(p, &at, "HTTP/1.1 ")
		at += len(strconv.write_uint(p[at:][:20], u64(r.status), 10))
		text(p, &at, " ")
		text(p, &at, h1.reason(r.status))
		text(p, &at, "\r\n")
	}
	if !none {
		text(p, &at, "content-length: ")
		at += len(strconv.write_uint(p[at:][:20], u64(size), 10))
		text(p, &at, "\r\n")
		if len(r.type) > 0 && one_line(r.type) { text(p, &at, "content-type: "); text(p, &at, r.type); text(p, &at, "\r\n") }
	}
	if len(s.date) > 0 { text(p, &at, "date: "); text(p, &at, s.date); text(p, &at, "\r\n") }
	if len(r.extra) > 0 { text(p, &at, string(r.extra[:])) }
	text(p, &at, "connection: close\r\n\r\n" if c.last else "\r\n")
	if small && size > 0 { text(p, &at, string(r.body)) }
	to.len = u32(at)
	if none || c.headless && !planted(s, .Body_For_Head) { return }
	if r.fill != nil { c.big, c.still = {r.fill, r.from, 0, size}, r.still && size >= s.direct_min } else if !small { put(s, c, to, r.body) }
}

// advance does what a connection needs next. It may be called at any time.
advance :: proc(s: ^Server, c: ^Conn) {
	if c.state == .Open && !c.dead {
		// Behind the last answer nothing is read any more.
		if c.last { c.input.len = 0 }
		// Writing can make room for the next request, and its answer is the next thing to write.
		for !planted(s, .Pipeline_Stops) {
			if !planted(s, .Next_Request_Waits) { write(s, c) }
			if c.input.len == 0 || !ready(s, c) { break }
			used := requests(s, c, buf.bytes(c.input))
			if c.last { c.input.len = 0 } else if used > 0 { buf.drop(&c.input, used) }
			if used == 0 { break }
		}
		if planted(s, .Pipeline_Stops) && c.input.len > 0 && .Send not_in c.flying && c.quiet != s.now && ready(s, c) {
			used := requests(s, c, buf.bytes(c.input))
			buf.drop(&c.input, used)
		}
		write(s, c)
		if c.eof && !c.last && c.input.len == 0 && h1.begun(&c.reader) && (!c.going || planted(s, .Left_As_Half_A_Request)) {
			// Nothing more comes, and half a request is there. When it is wrong already, the client hears that.
			c.last = true
			if status := h1.stopped(&s.http, &c.reader, &s.request); status != 0 { complain(s, c, status) }
			write(s, c)
		}
		done := .Send not_in c.flying && waiting_out(c) == 0 && c.big.left == 0 && !c.waiting && !c.dead
		if planted(s, .Shutdown_Before_The_End) && c.last && c.big.left == 0 && !c.waiting && c.next.len == 0 { done = true }
		if planted(s, .Half_Close_Is_The_End) && c.eof { end(s, c) }
		if planted(s, .Left_Before_The_Answers) && c.going { done = true }
		switch {
		case !done:
		case c.last: finish(s, c)
		case c.going: leave(s, c)
		case c.eof: if !planted(s, .End_Not_Seen) { end(s, c) }
		case c.input.len == 0: forget(s, c, false)      // nothing to do, but perhaps for a request that is not whole
		}
	}
	if c.dead && (c.state == .Open || c.state == .Lingering) { end(s, c) }
	if c.state == .Lingering && c.eof && .Shutdown not_in c.flying { end(s, c) }
	reading(s, c)
	if c.state == .Ending { ending(s, c) }
	if at, _ := deadline(s, c); at != NEVER && !planted(s, .Only_Later_Times) { due.put(&s.soon, user(s, c, .None).slot, at, s.now) }
}

// forget gives the memory back: a connection that waits for its client holds none, and one that has come to its end only what the
// kernel is still sending.
@(private)
forget :: proc(s: ^Server, c: ^Conn, at_the_end: bool) {
	buf.delete(&c.input, s.memory); buf.delete(&c.next, s.memory)
	if at_the_end { h1.done(&c.reader) }
	switch {
	case c.tls == nil:
	case at_the_end: if !planted(s, .Session_Kept_To_The_End) || c.flying == {} { c.tls.side.destroy(c.tls); c.tls = nil }
	case !planted(s, .Sealed_Kept_By_The_Idle): buf.delete(&c.tls.out, s.memory)
	}
	if .Send in c.flying && !planted(s, .Answer_Freed_While_Sending) { return }
	buf.delete(&c.out, s.memory)
	c.sent = 0
}

@(private)
write :: proc(s: ^Server, c: ^Conn) {
	if .Send in c.flying { return }
	if c.sent >= c.out.len {
		c.out.len = 0
		c.sent = 0
		// A body that stays is not copied: it goes out from where it lies, behind its head.
		if c.still && c.big.left > 0 && (c.next.len == 0 || planted(s, .Head_Behind_The_Body)) && !c.dead && (c.tls == nil || planted(s, .Body_In_Plain)) {
			data := ([^]u8)(c.big.from)[c.big.at:][:min(c.big.left, s.out_max)]
			append(&s.ops, io.Op{kind = .Send, fd = c.fd, user = user(s, c, .Send), data = data})
			c.flying += {.Send}
			c.direct = true
			c.moved, c.checked, c.untaken, c.stale = s.now, s.now, max(int), .Untaken in c.flying
			return
		}
		if n := min(c.big.left, s.out_max - int(c.next.len)); !c.still && n > 0 && !c.dead && room(s, c, &c.next, n) {
			at := int(c.next.len)
			c.next.len = u32(at + n)
			c.big.fill(c.big.from, c.big.at, buf.bytes(c.next)[at:])
			c.big.at += n
			c.big.left -= n
		}
		if c.tls == nil { c.out, c.next = c.next, c.out } else { seal(s, c) }
		if c.out.len > 0 { c.moved = s.now }
	}
	if c.sent < c.out.len && !c.dead {
		data := buf.bytes(c.out)[c.sent:]
		when PLANTED {
			if s.bug == .Two_Sends && len(data) > 1 {
				append(&s.ops, io.Op{kind = .Send, fd = c.fd, user = user(s, c, .Send), data = data[:len(data) / 2]})
				data = data[len(data) / 2:]
				c.pair = 1
			}
		}
		append(&s.ops, io.Op{kind = .Send, fd = c.fd, user = user(s, c, .Send), data = data})
		c.flying += {.Send}
		c.stale = .Untaken in c.flying
		// When the kernel takes our part of a handshake in many pieces, that is one thing and not many.
		if c.sent == 0 || !shaking(s, c) || planted(s, .Handshake_Byte_By_Byte) { c.checked, c.untaken = s.now, max(int) }
	}
}

// seal makes records of what comes next. A body that stays is not copied before that.
@(private)
seal :: proc(s: ^Server, c: ^Conn) {
	x := c.tls
	if c.next.len > 0 {
		if !x.side.seal(x, buf.bytes(c.next)) { c.dead = true }
		c.next.len = 0
	}
	if n := min(c.big.left, s.out_max - int(x.out.len)); c.still && n > 0 && !c.dead {
		if !x.side.seal(x, ([^]u8)(c.big.from)[c.big.at:][:n]) { c.dead = true }
		c.big.at += n
		c.big.left -= n
	}
	// Who hears no goodbye cannot know whether somebody has cut the line. It goes out together with the last answer.
	over := c.last || c.eof && c.input.len == 0 && !h1.begun(&c.reader)
	if over && (!c.waiting && c.big.left == 0 || planted(s, .Goodbye_Too_Early)) && !planted(s, .Goodbye_Left_Out) { x.side.close(x) }
	c.out, x.out = x.out, c.out
}

// reading arms the receive when it has ended, and pauses it when too much is waiting.
@(private)
reading :: proc(s: ^Server, c: ^Conn) {
	#partial switch c.state {
	case .Open:
		full := int(c.input.len) > s.in_max && !ready(s, c) && !c.last || c.going
		// A client can ask TLS for new keys again and again, and each time there is something to say. When it takes nothing of that, it is not heard.
		if c.tls != nil && int(c.tls.out.len) > s.out_max && !c.last && !planted(s, .Only_Requests_Are_Paused) { full = true }
		c.paused = full || c.paused && planted(s, .No_Receive_After_A_Pause)
		// As long as it is armed and nobody is about to end it. A cancel can come too late, and then it needs another one.
		if full && .Recv in c.flying && .Cancel not_in c.flying && s.now >= c.again {
			cancel(s, c, user(s, c, .Recv))
			if planted(s, .Two_Receives) { c.flying -= {.Recv} }
		}
	case .Lingering: c.paused = false
	case: return
	}
	if .Recv not_in c.flying && !c.hungry && !c.eof && !c.dead && (!c.paused || planted(s, .Armed_When_Full) && .Cancel not_in c.flying) {
		append(&s.ops, io.Op{kind = .Recv, fd = c.fd, user = user(s, c, .Recv)})
		c.flying += {.Recv}
		c.armed = s.now
	}
}

// finish says that nothing more will come, and still listens: whoever closes with unread data makes the kernel throw away
// what the client has not got yet.
@(private)
finish :: proc(s: ^Server, c: ^Conn) {
	append(&s.ops, io.Op{kind = .Shutdown, fd = c.fd, user = user(s, c, .Shutdown)})
	if !planted(s, .Close_Before_The_Shutdown) { c.flying += {.Shutdown} }
	c.state = .Lingering
	c.quiet = s.now
	if !planted(s, .Memory_Kept_To_The_End) { forget(s, c, true) }
	if planted(s, .Lingering_Left_Out) { end(s, c) }
}

// leave gives the connection to somebody else, when the kernel has let go of everything: a receive that is armed would take what is his.
@(private)
leave :: proc(s: ^Server, c: ^Conn) {
	left := c.flying
	if planted(s, .Left_And_Still_Read) { left -= {.Recv, .Cancel} }
	if planted(s, .Left_Before_The_Answers) { left -= {.Send} }
	if left != {} { return }
	append(&s.ops, io.Op{kind = .Leave, fd = c.fd, user = user(s, c, .Leave)})
	c.state = .Leaving
}

@(private)
end :: proc(s: ^Server, c: ^Conn) {
	c.state = .Ending
	if !planted(s, .Memory_Kept_To_The_End) { forget(s, c, true) }
}

// cancel asks the kernel to stop one request. It can come too late, and also too early for
// what has not begun. So it is repeated for as long as it takes, but not at once: that would go round and round.
@(private)
cancel :: proc(s: ^Server, c: ^Conn, target: io.User) {
	append(&s.ops, io.Op{kind = .Cancel, fd = c.fd, user = user(s, c, .Cancel), target = target})
	c.flying += {.Cancel}
	c.again = s.now + AGAIN
}

// ending waits until the kernel has let go of everything. Only then the descriptor is closed and the slot is free: until a
// shutdown is done, it goes to whoever has the number. What still waits is not canceled, because then the kernel would have to
// look for it among all others. It ends by itself when nothing can be sent or received any more. Mostly: when the last data and the
// shutdown come together, Linux before 6.12.115, 6.18.60 and 7.4 only tells of the data, and waits for ever. So it is said again until
// it has ended.
@(private)
ending :: proc(s: ^Server, c: ^Conn) {
	left := c.flying - {.Cancel}
	if planted(s, .Close_With_Receive) { left -= {.Recv} }
	switch {
	case left & {.Recv, .Send} != {} && .Shutdown not_in c.flying && !c.shut:
		append(&s.ops, io.Op{kind = .Shutdown, fd = c.fd, user = user(s, c, .Shutdown), both = !planted(s, .Only_One_Way)})
		c.flying += {.Shutdown}
		c.shut, c.again = true, s.now + AGAIN
		if planted(s, .Slot_Free_Too_Early) {
			append(&s.ops, io.Op{kind = .Close, fd = c.fd, user = {kind = .Stray}})
			gen := c.gen
			release(s, c)
			c.gen = gen
		}
	case left != {}:
	case .Cancel in c.flying:
	case:
		append(&s.ops, io.Op{kind = .Close, fd = c.fd, user = user(s, c, .Close)})
		c.state = .Closing
	}
}

@(private)
release :: proc(s: ^Server, c: ^Conn) {
	c.flying = {}
	forget(s, c, true)
	gen := c.gen
	c^ = {gen = gen + 1}
	s.live -= 1
	s.gone += 1
	if 8 * s.live < 5 * s.slots { s.scarce = false }
	append(&s.free, user(s, c, .None).slot)
}
