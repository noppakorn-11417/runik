#+private
package live

import "base:runtime"
import "core:c"
import "core:fmt"
import "core:math/rand"
import "core:mem"
import "core:nbio"
import "core:net"
import "core:slice"
import "core:strings"
import "core:sync"
import "core:sys/posix"
import "core:testing"
import "core:thread"
import "core:time"

import http "../http"
import nbio_tls "../http/nbio_tls"
import "../ws"

// Trial is a server with one thread, and an address whose messages all come back.
Trial :: struct {
	server:  http.Server,
	line:    [1]http.Handler,
	tls:     nbio_tls.Provider, // for HTTPS, or nothing
	hub:     Hub,
	address: Address,
	memory:  int, // for the server
	runs:    ^thread.Thread,
	is_open: sync.Sema,
	port:    int,
	ended:   int, // atomic: how many connections are over
	code:    u16, // atomic: how the last one of them ended
	slow:    int, // atomic: and how many because they took too long
	came:    sync.Sema, // for a test that has to know that a message is there
	threads: int, // of the server, 1 when this is 0
	kept:    proc() -> int, // what the kernel says that it keeps
	confirmed: proc(socket: nbio.TCP_Socket) -> int, // and what a client has confirmed
	// For the tests of the rooms, whose connections have a Guest and not the Trial.
	lets_in: proc(trial: ^Trial, ctx: ^http.Ctx, wish: Wish) -> bool,
	leaves:  proc(c: ^Connection),
}

echo :: proc(c: ^Connection, opcode: ws.Opcode, payload: []u8) {
	send(c, opcode, payload)
	go_on(c)
}

start :: proc(trial: ^Trial) {
	usual := make_hub()
	trial.hub.most = trial.hub.most if trial.hub.most != 0 else usual.most
	trial.hub.period = trial.hub.period if trial.hub.period != 0 else usual.period
	trial.hub.patience = trial.hub.patience if trial.hub.patience != 0 else usual.patience
	trial.address.hub = &trial.hub
	if trial.address.on_message == nil {
		trial.address.on_message = echo
	}
	trial.address.on_end = proc(c: ^Connection) {
		trial := container_of(c.address, Trial, "address")
		if trial.leaves != nil {
			trial.leaves(c)
		}
		sync.atomic_store(&trial.code, c.code)
		if c.code == TOO_SLOW {
			sync.atomic_add(&trial.slow, 1)
		}
		sync.atomic_add(&trial.ended, 1)
	}
	trial.runs = thread.create_and_start_with_poly_data(trial, proc(trial: ^Trial) {
		trial.line = {http.handler(trial, answer)}
		trial.server = http.server_make({
			port                 = 0,
			thread_count         = max(trial.threads, 1),
			handlers             = trial.line[:],
			tls                  = certificate_of_tests() if OVER_TLS else {},
			memory               = trial.memory,
			kept_by_kernel       = trial.kept,
			confirmed_by_client  = trial.confirmed,

			let_go_of_the_heaviest = let_go_of_the_heaviest,
			thread_closing       = leave_all,
			thread_deinitializer = forget_all,
		}, runtime.heap_allocator())
		defer http.server_destroy(&trial.server)
		err := http.listen(&trial.server)
		fmt.assertf(err == nil, "%v", err)
		trial.port = trial.server.endpoint.port
		sync.post(&trial.is_open)
		serve_err := http.serve(&trial.server)
		fmt.assertf(serve_err == nil, "%v", serve_err)
	}, self_cleanup = false)
	sync.wait(&trial.is_open)
}

// stop ends the server, which has to have nothing left of all who were there.
stop :: proc(t: ^testing.T, trial: ^Trial, loc := #caller_location) {
	http.shutdown_async(&trial.server)
	thread.join(trial.runs)
	thread.destroy(trial.runs)
	testing.expect_value(t, sync.atomic_load(&trial.server._connections), 0, loc)
	testing.expect_value(t, sync.atomic_load(&trial.hub.open), 0, loc)
	testing.expect_value(t, sync.atomic_load(&trial.hub.listeners), 0, loc)
	testing.expect_value(t, len(trial.hub.rooms), 0, loc)
	close_hub(&trial.hub)
}

answer :: proc(data: rawptr, ctx: ^http.Ctx) {
	wish := wish_of(ctx)
	#partial switch wish.kind {
	case .Open:
		trial := (^Trial)(data)
		if !(trial.lets_in(trial, ctx, wish) if trial.lets_in != nil else open(ctx, wish, &trial.address, data)) {
			ctx.res.status = .Service_Unavailable
			http.respond(ctx)
		}
		return
	case .Wrong:         ctx.res.status = .Bad_Request
	case .Other_Version: ctx.res.status = .Upgrade_Required
	}
	http.respond_plain(ctx, wish.why)
}

// all_over waits until `n` connections are over.
all_over :: proc(t: ^testing.T, trial: ^Trial, n: int, loc := #caller_location) {
	for _ in 0 ..< 500 {
		if sync.atomic_load(&trial.ended) >= n {
			break
		}
		time.sleep(10 * time.Millisecond)
	}
	testing.expect_value(t, sync.atomic_load(&trial.ended), n, loc)
}

REQUEST :: "GET / HTTP/1.1\r\nHost: x\r\nConnection: Upgrade\r\nUpgrade: websocket\r\nSec-WebSocket-Version: 13\r\nSec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\n\r\n"

// Client is a WebSocket from the other side. It waits, and can do everything wrong.
Client :: struct {
	using line: Line,
	codec:      ws.Decoder,
	buf:        [dynamic]u8,
}

// connect asks for a WebSocket. `more` goes out in the same packet as the request.
connect :: proc(t: ^testing.T, trial: ^Trial, more: []u8 = nil, path := "/", loc := #caller_location) -> (c: Client) {
	c.line = dial(trial)
	c.codec.flags = {.Client}
	asks, _ := strings.replace(REQUEST, "/", path, 1, context.temp_allocator)
	request := slice.concatenate([][]u8{transmute([]u8)asks, more}, context.temp_allocator)
	_, went := write_to(c, request)
	testing.expect(t, went, loc = loc)
	head: strings.Builder
	strings.builder_init(&head, context.temp_allocator)
	for !strings.has_suffix(strings.to_string(head), "\r\n\r\n") {
		one: [1]u8
		n, _ := read_from(c, one[:])
		if n == 0 {
			break
		}
		strings.write_byte(&head, one[0])
	}
	testing.expectf(t, strings.has_prefix(strings.to_string(head), "HTTP/1.1 101"), "%q", strings.to_string(head), loc = loc)
	testing.expect(t, strings.contains(strings.to_string(head), "s3pPLMBiTxaQ9kYGzzhZRbK+xOo="), loc = loc)
	return
}

// set_buffers says how much the kernel keeps for a socket. net.set_option hands Linux an address in place of the number, and
// then a buffer gets as large as the kernel allows.
set_buffers :: proc(socket: net.TCP_Socket, received := 0, sent := 0) {
	set :: proc(socket: net.TCP_Socket, option: posix.Sock_Option, size: int) {
		size := c.int(size)
		if size > 0 {
			posix.setsockopt(posix.FD(socket), posix.SOL_SOCKET, option, &size, size_of(size))
		}
	}
	set(socket, .RCVBUF, received)
	set(socket, .SNDBUF, sent)
}

// stuff sends the same frame again and again to a server whose answers nobody reads, for a moment or until it takes no
// more. It says how many it took, and what is left of the last one. macOS always takes a little more: there the kernel
// lets the queues of a socket grow beyond every limit.
stuff :: proc(c: ^Client, one: []u8) -> (sent: int, rest: []u8) {
	set_buffers(c.socket, received = 32 * mem.Kilobyte)
	be_patient(c, 100 * time.Millisecond)
	for began := time.tick_now(); time.tick_since(began) < 300 * time.Millisecond; sent += 1 {
		if n, went := write_to(c, one); !went {
			rest = one[n:]
			break
		}
	}
	be_patient(c, 10 * time.Second)
	return
}

say :: proc(c: ^Client, bytes: []u8) -> bool {
	_, went := write_to(c, bytes)
	return went
}

hang_up :: proc(c: ^Client, reset := false) {
	if reset {
		linger := posix.linger{l_onoff = 1}
		posix.setsockopt(posix.FD(c.socket), posix.SOL_SOCKET, .LINGER, &linger, size_of(linger))
	}
	drop(c)
	delete(c.buf)
}

// hear waits for the next frame. `.More` is the end of the connection.
hear :: proc(c: ^Client) -> ws.Event {
	for {
		event := ws.next(&c.codec, 1 << 30)
		if event.kind != .More {
			return event
		}
		if .Closed in c.codec.flags {
			c.codec.head = c.codec.tail
		}
		size := int(ws.wanted(&c.codec)) + 64 * mem.Kilobyte
		bigger := make([dynamic]u8, size)
		ws.move_to(&c.codec, raw_data(bigger), u32(size))
		delete(c.buf)
		c.buf = bigger
		n, is_fine := read_from(c, c.buf[int(c.codec.tail):])
		if n == 0 {
			return {kind = .More, code = 0 if is_fine else 1}
		}
		c.codec.tail += u32(n)
	}
}

// frame is one frame of a client, with a mask.
frame :: proc(first: u8, payload: []u8, allocator := context.temp_allocator) -> []u8 {
	out := make([dynamic]u8, 0, len(payload) + 14, allocator)
	append(&out, first)
	n := len(payload)
	switch {
	case n < 126:     append(&out, 0x80 | u8(n))
	case n <= 0xFFFF: append(&out, 0xFE, u8(n >> 8), u8(n))
	case:
		append(&out, 0xFF)
		for i := 56; i >= 0; i -= 8 {
			append(&out, u8(n >> uint(i)))
		}
	}
	key := [4]u8{0x37, 0xfa, 0x21, 0x3d}
	append(&out, ..key[:])
	for b, i in payload {
		append(&out, b ~ key[i & 3])
	}
	return out[:]
}

TEXT   :: 0x81
BINARY :: 0x82
CLOSE  :: 0x88
PING   :: 0x89

goodbye :: proc() -> []u8 {
	return frame(CLOSE, {0x03, 0xE8})
}

expect_message :: proc(t: ^testing.T, c: ^Client, want: []u8, loc := #caller_location) -> bool {
	return is_message(t, hear(c), want, loc)
}

// expect_answer passes over the pings in front of it. Whoever was quiet for half a period gets one, and how much of that has
// passed depends on how fast the machine is.
expect_answer :: proc(t: ^testing.T, c: ^Client, want: []u8, loc := #caller_location) -> bool {
	event := hear(c)
	for event.kind == .Ping {
		event = hear(c)
	}
	return is_message(t, event, want, loc)
}

is_message :: proc(t: ^testing.T, event: ws.Event, want: []u8, loc: runtime.Source_Code_Location) -> bool {
	return testing.expectf(t, event.kind == .Message && slice.equal(event.payload, want), "got %v with %d bytes and code %d, and not the message of %d bytes", event.kind, len(event.payload), event.code, len(want), loc = loc)
}

expect_close :: proc(t: ^testing.T, c: ^Client, code: u16, loc := #caller_location) -> bool {
	event := hear(c)
	if !testing.expectf(t, event.kind == .Close && event.code == code, "got %v with code %d, and not a close with %d", event.kind, event.code, code, loc = loc) {
		return false
	}
	event = hear(c)
	return testing.expectf(t, event.kind == .More && event.code == 0, "behind the close frame came %v with %d bytes, code %d", event.kind, len(event.payload), event.code, loc = loc)
}

bytes_of :: proc(n: int, seed: u8 = 0) -> []u8 {
	out := make([]u8, n, context.temp_allocator)
	for &b, i in out {
		b = u8(i * 7) + seed
	}
	return out
}

@(test)
messages_come_back_whole_and_in_order :: proc(t: ^testing.T) {
	trial: Trial
	start(&trial)
	defer stop(t, &trial)
	c := connect(t, &trial)
	defer hang_up(&c)

	sizes := [?]int{0, 1, 125, 126, 127, 4000, 65535, 65536, 131072, 300_000, mem.Megabyte}
	for size in sizes {
		// In one piece, and in packets of every length.
		message := bytes_of(size)
		whole := frame(BINARY, message)
		for step in ([]int{len(whole), 1 + len(whole) / 7, 1 + len(whole) / 100}) {
			sender := thread.create_and_start_with_poly_data3(&c, whole, step, proc(c: ^Client, whole: []u8, step: int) {
				for rest := whole; len(rest) > 0; {
					n := min(step, len(rest))
					say(c, rest[:n])
					rest = rest[n:]
				}
			})
			is_right := expect_message(t, &c, message)
			thread.join(sender)
			thread.destroy(sender)
			if !is_right {
				return
			}
		}
		free_all(context.temp_allocator)
	}

	// Fragments, with a ping between them that is answered at once.
	say(&c, frame(0x01, transmute([]u8)string("one, ")))
	say(&c, frame(PING, transmute([]u8)string("still there?")))
	pong := hear(&c)
	testing.expectf(t, pong.kind == .Pong && string(pong.payload) == "still there?", "%v", pong)
	say(&c, frame(0x00, transmute([]u8)string("two, ")))
	say(&c, frame(0x80, transmute([]u8)string("ข้าว")))
	expect_message(t, &c, transmute([]u8)string("one, two, ข้าว"))

	say(&c, goodbye())
	expect_close(t, &c, 1000)
	all_over(t, &trial, 1)
}

// Many clients at once send numbered messages of every size, cut into packets at random, and each gets its own back.
@(test)
many_clients_get_their_own :: proc(t: ^testing.T) {
	trial: Trial
	start(&trial)
	defer stop(t, &trial)
	CLIENTS :: 24
	One :: struct {
		t:     ^testing.T,
		trial: ^Trial,
		at:    int,
		right: int,
	}
	all: [CLIENTS]One
	threads: [CLIENTS]^thread.Thread
	for &one, i in all {
		one = {t = t, trial = &trial, at = i}
		threads[i] = thread.create_and_start_with_poly_data(&one, proc(one: ^One) {
			state := rand.create(u64(one.at) + 1)
			context.random_generator = runtime.default_random_generator(&state)
			messages: [40][]u8
			stream: [dynamic]u8
			defer delete(stream)
			for &m, i in messages {
				m = bytes_of(rand.int_max(200) if rand.int_max(4) > 0 else rand.int_max(90_000), u8(one.at * 31 + i))
				append(&stream, ..frame(BINARY, m))
			}
			append(&stream, ..goodbye())
			c := connect(one.t, one.trial)
			defer hang_up(&c)
			sender := thread.create_and_start_with_poly_data2(&c, stream[:], proc(c: ^Client, stream: []u8) {
				state := rand.create(u64(len(stream)))
				context.random_generator = runtime.default_random_generator(&state)
				for rest := stream; len(rest) > 0; {
					n := min(len(rest), 1 + rand.int_max(5 if rand.int_max(3) == 0 else 50_000))
					if !say(c, rest[:n]) {
						return
					}
					rest = rest[n:]
				}
			})
			for m in messages {
				one.right += int(expect_message(one.t, &c, m))
			}
			expect_close(one.t, &c, 1000)
			thread.join(sender)
			thread.destroy(sender)
			free_all(context.temp_allocator)
		})
	}
	for th in threads {
		thread.join(th)
		thread.destroy(th)
	}
	for one in all {
		testing.expect_value(t, one.right, 40)
	}
	all_over(t, &trial, CLIENTS)
}

@(test)
what_came_with_the_request_is_read_first :: proc(t: ^testing.T) {
	trial: Trial
	start(&trial)
	defer stop(t, &trial)
	big := bytes_of(9000)
	more := slice.concatenate([][]u8{frame(TEXT, transmute([]u8)string("early")), frame(BINARY, big), frame(TEXT, transmute([]u8)string("last"))[:5]}, context.temp_allocator)
	c := connect(t, &trial, more)
	defer hang_up(&c)
	expect_message(t, &c, transmute([]u8)string("early"))
	expect_message(t, &c, big)
	say(&c, frame(TEXT, transmute([]u8)string("last"))[5:])
	expect_message(t, &c, transmute([]u8)string("last"))

	// The close frame is there before the server has said that it agrees to a WebSocket.
	quick := connect(t, &trial, goodbye())
	defer hang_up(&quick)
	expect_close(t, &quick, 1000)
}

// All that was sent before the close frame is answered, and nothing comes behind the close frame of the server.
@(test)
a_close_frame_comes_last :: proc(t: ^testing.T) {
	trial: Trial
	start(&trial)
	defer stop(t, &trial)
	c := connect(t, &trial)
	defer hang_up(&c)
	all: [dynamic]u8
	defer delete(all)
	for i in 0 ..< 50 {
		append(&all, ..frame(TEXT, transmute([]u8)fmt.tprintf("message %d", i)))
	}
	append(&all, ..frame(CLOSE, {0x0F, 0xA1, 'b', 'y', 'e'}))
	append(&all, ..frame(TEXT, transmute([]u8)string("too late")))
	say(&c, all[:])
	for i in 0 ..< 50 {
		expect_message(t, &c, transmute([]u8)fmt.tprintf("message %d", i))
	}
	expect_close(t, &c, 4001)
	all_over(t, &trial, 1)
}

// Somebody breaks the protocol behind good messages, and goes on sending. They still hear all answers, and why it ends:
// a socket that is closed while bytes come in takes back what the client has not read yet.
@(test)
a_wrong_frame_takes_no_answer_away :: proc(t: ^testing.T) {
	trial: Trial
	start(&trial)
	defer stop(t, &trial)
	Case :: struct {
		bytes: []u8,
		code:  u16,
	}
	too_long := [14]u8{0x82, 0xFF, 0, 0, 0, 0, 0, 0x10, 0, 0x01, 1, 2, 3, 4} // 1 MB and one byte
	for wrong in ([]Case {
			{{0xC1, 0x80, 0, 0, 0, 0}, 1002},                   // a reserved bit
			{{0x81, 0x01, 'x'}, 1002},                          // without a mask
			{frame(TEXT, {0xFF}), 1007},                        // no UTF-8
			{too_long[:], 1009},
		}) {
		c := connect(t, &trial)
		big := bytes_of(100_000)
		// More than what fits on the way, so some of it still waits at the server when it finds the mistake.
		all: [dynamic]u8
		all.allocator = context.temp_allocator
		for _ in 0 ..< 8 {
			append(&all, ..frame(BINARY, big))
		}
		append(&all, ..wrong.bytes)
		sender := thread.create_and_start_with_poly_data2(&c, all[:], proc(c: ^Client, all: []u8) {
			say(c, all)
			say(c, make([]u8, 300_000, context.temp_allocator))
			free_all(context.temp_allocator)
		})
		time.sleep(50 * time.Millisecond) // it does not read at once
		for _ in 0 ..< 8 {
			expect_message(t, &c, big) or_break
		}
		event := hear(&c)
		testing.expectf(t, event.kind == .Close && event.code == wrong.code, "%v", event)
		thread.join(sender)
		thread.destroy(sender)
		hang_up(&c)
	}
	free_all(context.temp_allocator)
	all_over(t, &trial, 4)
}

@(test)
who_ends_their_half_still_gets_the_answers :: proc(t: ^testing.T) {
	trial: Trial
	start(&trial)
	defer stop(t, &trial)
	c := connect(t, &trial)
	defer hang_up(&c)
	big := bytes_of(200_000)
	sender := thread.create_and_start_with_poly_data2(&c, big, proc(c: ^Client, big: []u8) {
		for _ in 0 ..< 5 {
			say(c, frame(BINARY, big))
		}
		end_half(c)
		free_all(context.temp_allocator)
	})
	time.sleep(100 * time.Millisecond)
	for _ in 0 ..< 5 {
		expect_message(t, &c, big)
	}
	event := hear(&c)
	testing.expectf(t, event.kind == .More && event.code == 0, "%v", event)
	thread.join(sender)
	thread.destroy(sender)
	all_over(t, &trial, 1)
}

// A client that does not read is not read either, once so much waits for it. So it cannot make the server keep more.
// When it reads after all, everything is there.
@(test)
who_does_not_read_is_not_read :: proc(t: ^testing.T) {
	trial: Trial
	start(&trial)
	defer stop(t, &trial)
	c := connect(t, &trial)
	defer hang_up(&c)
	message := bytes_of(50_000)
	sent, rest := stuff(&c, frame(BINARY, message))
	held := sync.atomic_load(&trial.server.threads[0].held)
	testing.expectf(t, held < 4 * mem.Megabyte, "%M are kept for one client that reads nothing", held)
	sender := thread.create_and_start_with_poly_data2(&c, rest, proc(c: ^Client, rest: []u8) { say(c, rest) })
	for _ in 0 ..< sent + int(len(rest) > 0) {
		expect_message(t, &c, message) or_break
	}
	thread.join(sender)
	thread.destroy(sender)
}

// What a client says that it will send takes no memory before it is there.
@(test)
an_announcement_takes_no_memory :: proc(t: ^testing.T) {
	trial: Trial
	start(&trial)
	defer stop(t, &trial)
	clients: [20]Client
	before := 0
	for &c, i in clients {
		c = connect(t, &trial)
		say(&c, frame(BINARY, bytes_of(mem.Megabyte))[:100])
		if i == 0 {
			time.sleep(50 * time.Millisecond)
			before = sync.atomic_load(&trial.server.threads[0].held)
		}
	}
	time.sleep(50 * time.Millisecond)
	each := (sync.atomic_load(&trial.server.threads[0].held) - before) / (len(clients) - 1)
	most := 40 * mem.Kilobyte if OVER_TLS else 16 * mem.Kilobyte // the connection itself counts as 32 or 8 of them
	testing.expectf(t, each <= most, "%M are kept for each client that has sent 100 bytes", each)
	for &c in clients {
		hang_up(&c)
	}
	all_over(t, &trial, len(clients))
	free_all(context.temp_allocator)
}

// However a client leaves, its place is free again.
@(test)
every_way_to_leave_is_noticed :: proc(t: ^testing.T) {
	trial: Trial
	when ODIN_OS == .Darwin {
		// When somebody resets a connection while much of what they sent is on its way, this kernel may take no notice, and has
		// them as connected for good. Then only the heartbeat finds out.
		trial.hub.period = 400 * time.Millisecond
	}
	start(&trial)
	defer stop(t, &trial)
	n := 0
	for data in 0 ..< 4 {
		for how in 0 ..< 3 {
			for pause in ([]time.Duration{0, 2 * time.Millisecond}) {
				for _ in 0 ..< 5 {
					c := connect(t, &trial)
					switch data {
					case 1: say(&c, frame(BINARY, bytes_of(1000))[:500])
					case 2: say(&c, frame(BINARY, bytes_of(1000)))
					case 3: say(&c, frame(BINARY, bytes_of(400_000))[:200_000])
					}
					time.sleep(pause)
					if how == 2 {
						end_half(c)
					}
					hang_up(&c, reset = how == 1)
					n += 1
				}
			}
			free_all(context.temp_allocator)
		}
	}
	all_over(t, &trial, n)
	testing.expect_value(t, sync.atomic_load(&trial.server.threads[0].held), 0)
}

// The code says how a connection has ended, also when nobody said goodbye.
@(test)
the_code_says_how_it_ended :: proc(t: ^testing.T) {
	trial: Trial
	start(&trial)
	defer stop(t, &trial)
	for end, i in ([]struct {
		says:   []u8,
		resets: bool,
		code:   u16,
	}{
		{says = goodbye(), code = 1000},
		{says = frame(CLOSE, {0x0F, 0xA1}), code = 4001},
		{says = frame(CLOSE, nil), code = 1005},
		{says = {0xF1, 0x80}, code = 1002},
		{code = 1006},
		{code = 1006, resets = true},
	}) {
		c := connect(t, &trial)
		say(&c, end.says)
		if end.says != nil {
			hear(&c)
		}
		hang_up(&c, end.resets)
		all_over(t, &trial, i + 1)
		testing.expect_value(t, sync.atomic_load(&trial.code), end.code)
	}
}

// An answer that needs a while: the next message waits for it, and nothing is lost when the client leaves meanwhile.
@(test)
an_answer_can_come_later :: proc(t: ^testing.T) {
	Later :: struct {
		c:      ^Connection,
		opcode: ws.Opcode,
		text:   string,
	}
	trial := Trial{address = {on_message = proc(c: ^Connection, opcode: ws.Opcode, payload: []u8) {
		later := new_clone(Later{c, opcode, strings.clone(string(payload))})
		nbio.timeout_poly(3 * time.Millisecond, later, proc(_: ^nbio.Operation, later: ^Later) {
			send(later.c, later.opcode, transmute([]u8)later.text)
			go_on(later.c)
			delete(later.text)
			free(later)
		})
	}}}
	start(&trial)
	defer stop(t, &trial)
	c := connect(t, &trial)
	all: [dynamic]u8
	defer delete(all)
	for i in 0 ..< 20 {
		append(&all, ..frame(TEXT, transmute([]u8)fmt.tprintf("%d", i)))
	}
	append(&all, ..goodbye())
	say(&c, all[:])
	for i in 0 ..< 20 {
		expect_message(t, &c, transmute([]u8)fmt.tprintf("%d", i))
	}
	expect_close(t, &c, 1000)
	hang_up(&c)
	for i in 0 ..< 20 {
		gone := connect(t, &trial)
		say(&gone, all[:])
		hang_up(&gone, reset = i % 2 == 0)
	}
	all_over(t, &trial, 21)
}

// One client sends a thousand messages in one packet. Whatever else the thread has to do does not wait for all of them.
@(test)
nobody_waits_for_a_thousand_messages :: proc(t: ^testing.T) {
	Seen :: struct {
		using trial: Trial,
		all_there:   sync.Sema, // the thread of the server waits here until all of them have come
		count:       int,
		before:      int, // so many of them came before the first turn of somebody else
	}
	seen := Seen{address = {on_message = proc(c: ^Connection, opcode: ws.Opcode, payload: []u8) {
		seen := (^Seen)(c.data)
		if string(payload) == "wait" {
			sync.wait(&seen.all_there)
		} else {
			if seen.count == 0 {
				nbio.next_tick_poly(seen, proc(_: ^nbio.Operation, seen: ^Seen) { seen.before = seen.count })
			}
			seen.count += 1
		}
		echo(c, opcode, payload)
	}}}
	start(&seen)
	defer stop(t, &seen)
	c := connect(t, &seen)
	defer hang_up(&c)
	say(&c, frame(TEXT, transmute([]u8)string("wait")))
	time.sleep(20 * time.Millisecond)
	all: [dynamic]u8
	defer delete(all)
	for _ in 0 ..< 1000 {
		append(&all, ..frame(TEXT, transmute([]u8)string("one of many")))
	}
	say(&c, all[:])
	time.sleep(20 * time.Millisecond)
	sync.post(&seen.all_there)
	expect_message(t, &c, transmute([]u8)string("wait"))
	for _ in 0 ..< 1000 {
		expect_message(t, &c, transmute([]u8)string("one of many")) or_break
	}
	testing.expectf(t, seen.before > 0 && seen.before <= 32, "%d of the messages came before the first turn of somebody else", seen.before)
}

// When the app ends everybody hears it, also who has an answer to come. Who takes nothing does not keep it from ending.
@(test)
everybody_hears_that_the_app_ends :: proc(t: ^testing.T) {
	trial := Trial{address = {on_message = proc(c: ^Connection, opcode: ws.Opcode, payload: []u8) {
		if string(payload) == "slow" {
			sync.post(&(^Trial)(c.data).came)
			nbio.timeout_poly(300 * time.Millisecond, c, proc(_: ^nbio.Operation, c: ^Connection) {
				send(c, .Text, transmute([]u8)string("done"))
				go_on(c)
			})
			return
		}
		echo(c, opcode, payload)
	}}}
	start(&trial)
	clients: [30]Client
	for &c in clients {
		c = connect(t, &trial)
	}
	deaf := &clients[1]
	stuff(deaf, frame(BINARY, bytes_of(100_000)))
	say(&clients[0], frame(TEXT, transmute([]u8)string("slow"))) // its answer needs 300 ms, and the end comes before it
	sync.wait(&trial.came)

	began := time.tick_now()
	stopper := thread.create_and_start_with_poly_data2(t, &trial, proc(t: ^testing.T, trial: ^Trial) { stop(t, trial) })
	expect_message(t, &clients[0], transmute([]u8)string("done"))
	for &c, i in clients {
		if i != 1 {
			expect_close(t, &c, 1001)
			hang_up(&c)
		}
	}
	thread.join(stopper)
	thread.destroy(stopper)
	testing.expectf(t, time.tick_since(began) < 4 * time.Second, "it took %v", time.tick_since(began))
	hang_up(deaf)
	testing.expect_value(t, trial.ended, len(clients))
}

// Who answers a ping stays, however long nothing else happens. Who does not is gone after two rounds at the latest, also
// when the server waits for them to take something, or to take their close frame. On macOS nobody takes nothing, see stuff.
@(test)
who_gives_no_sign_of_life_is_closed :: proc(t: ^testing.T) {
	trial := Trial{hub = {period = 400 * time.Millisecond}}
	start(&trial)
	defer stop(t, &trial)
	silent, stuck, leaves := connect(t, &trial), connect(t, &trial), connect(t, &trial)
	stays: Client
	defer {
		hang_up(&stays)
		hang_up(&silent)
		hang_up(&stuck)
		hang_up(&leaves)
	}
	// `stuck` sends until the server takes nothing more, and `leaves` a little less, so its close frame is read. Neither
	// of them reads anything.
	if ODIN_OS == .Linux {
		stuff(&stuck, frame(BINARY, bytes_of(100_000)))
	}
	set_buffers(leaves.socket, received = 32 * mem.Kilobyte)
	for _ in 0 ..< 9 {
		say(&leaves, frame(BINARY, bytes_of(100_000)))
	}
	say(&leaves, goodbye())
	free_all(context.temp_allocator)
	stays = connect(t, &trial)
	pings := 0
	for began := time.tick_now(); time.tick_since(began) < 1600 * time.Millisecond; {
		event := hear(&stays)
		if !testing.expectf(t, event.kind == .Ping, "%v came to somebody who answers every ping", event.kind) {
			break
		}
		pings += 1
		say(&stays, frame(0x8A, event.payload))
	}
	testing.expectf(t, pings >= 3 && pings <= 5, "%d pings in four rounds", pings)
	// The others are over by now, and this one is not. One of them has said goodbye.
	testing.expect_value(t, sync.atomic_load(&trial.ended), 3)
	testing.expect_value(t, sync.atomic_load(&trial.slow), 2)
	say(&stays, frame(TEXT, transmute([]u8)string("still here")))
	expect_answer(t, &stays, transmute([]u8)string("still here"))
}

// Something waited for somebody at one visit of the heartbeat, and they have taken it by the next. They are asked then, before
// anybody closes them: who only listens says nothing by themselves.
@(test)
who_has_caught_up_is_asked_first :: proc(t: ^testing.T) {
	@(static) quiet: ^Connection
	quiet = nil
	trial := Trial{hub = {period = time.Hour}} // the only visits are those below
	trial.address.on_open = proc(c: ^Connection) {
		quiet = c if quiet == nil else quiet
	}
	trial.address.on_message = proc(c: ^Connection, opcode: ws.Opcode, payload: []u8) {
		waits := string(payload) == "something waits"
		if waits {
			quiet.writing = nbio.timeout(time.Hour, proc(_: ^nbio.Operation) {})
		}
		quiet.heard = now() - i64(time.Hour)
		visit(quiet)
		if waits {
			nbio.remove(quiet.writing)
			quiet.writing = nil
		}
		echo(c, opcode, payload)
	}
	start(&trial)
	defer stop(t, &trial)
	listens, talks := connect(t, &trial), connect(t, &trial)
	defer hang_up(&listens)
	defer hang_up(&talks)
	look :: proc(t: ^testing.T, talks: ^Client, how: string) {
		say(talks, frame(TEXT, transmute([]u8)how))
		expect_message(t, talks, transmute([]u8)how)
	}
	look(t, &talks, "something waits")
	look(t, &talks, "nothing waits")
	testing.expect_value(t, hear(&listens).kind, ws.Event_Kind.Ping)
	testing.expect_value(t, sync.atomic_load(&trial.ended), 0)
	look(t, &talks, "nothing came back")
	all_over(t, &trial, 1)
}

// On a slow line the kernel has no room for a long time, and the client takes what it has all the while. So it counts what they
// have confirmed. Who confirms nothing from one visit of the heartbeat to the next is closed.
@(test)
who_takes_slowly_is_not_closed :: proc(t: ^testing.T) {
	@(static) quiet: ^Connection
	@(static) confirmed: int
	quiet, confirmed = nil, 1000
	trial := Trial{hub = {period = time.Hour}, confirmed = proc(_: nbio.TCP_Socket) -> int {return confirmed}} // the only visits are those below
	trial.address.on_open = proc(c: ^Connection) {
		quiet = c if quiet == nil else quiet
	}
	trial.address.on_message = proc(c: ^Connection, opcode: ws.Opcode, payload: []u8) {
		if string(payload) == "it takes some" {
			confirmed += int(time.Hour / time.Second) * TAKES_A_SECOND
		}
		if .Used in quiet.flags { // or it is closed already
			quiet.writing = nbio.timeout(time.Hour, proc(_: ^nbio.Operation) {})
			visit(quiet)
			nbio.remove(quiet.writing)
			quiet.writing = nil
		}
		echo(c, opcode, payload)
	}
	start(&trial)
	defer stop(t, &trial)
	listens, talks := connect(t, &trial), connect(t, &trial)
	defer hang_up(&listens)
	defer hang_up(&talks)
	look :: proc(t: ^testing.T, talks: ^Client, how: string) {
		say(talks, frame(TEXT, transmute([]u8)how))
		expect_message(t, talks, transmute([]u8)how)
	}
	for _ in 0 ..< 5 {
		look(t, &talks, "it takes some")
	}
	testing.expect_value(t, sync.atomic_load(&trial.ended), 0)
	look(t, &talks, "it takes nothing")
	testing.expect_value(t, sync.atomic_load(&trial.ended), 0)
	look(t, &talks, "it takes nothing")
	all_over(t, &trial, 1)
	testing.expect_value(t, sync.atomic_load(&trial.slow), 1)
}

// Whoever goes on after an answer stands in one round with others for whom something came. More of its own may be there
// already, and with TLS nothing tells of that. The next message has to find a place in the round. And when that is only half
// a message, who was told to leave meanwhile does not wait for the rest of it.
@(test)
who_goes_on_in_a_round_misses_nothing :: proc(t: ^testing.T) {
	@(static) late, other: ^Connection // late: atomic
	@(static) is_sent, leaves: bool // is_sent: atomic
	late, other, is_sent, leaves = nil, nil, false, false
	trial: Trial
	trial.address.on_message = proc(c: ^Connection, opcode: ws.Opcode, payload: []u8) {
		switch what := string(payload); what {
		case "answer me later":
			sync.atomic_store(&late, c)
			return
		case "I am the other one":
			other = c
		case "hold", "both go on":
			sync.post(&container_of(c.address, Trial, "address").came)
			for !sync.atomic_load(&is_sent) {
				time.sleep(time.Millisecond)
			}
			sync.atomic_store(&is_sent, false)
			if what == "hold" {
				break
			}
			send(late, .Text, transmute([]u8)string("the answer"))
			if leaves {
				leave(late, 1001)
			}
			go_on(late)
			nbio.remove(other.reading)
			other.reading = nil
			other.flags += {.Came}
			go_on_later(other)
		}
		echo(c, opcode, payload)
	}
	start(&trial)
	defer stop(t, &trial)
	boss, first, second := connect(t, &trial), connect(t, &trial), connect(t, &trial)
	defer hang_up(&boss)
	defer hang_up(&first)
	defer hang_up(&second)
	text :: proc(s: string) -> []u8 {return frame(TEXT, transmute([]u8)s)}
	expect_text :: proc(t: ^testing.T, c: ^Client, s: string, loc := #caller_location) {expect_message(t, c, transmute([]u8)s, loc)}
	// is_there is said when all that was sent is there, and lets the thread of the server go on.
	is_there :: proc() {
		time.sleep(10 * time.Millisecond)
		sync.atomic_store(&is_sent, true)
	}
	say(&second, text("I am the other one"))
	expect_text(t, &second, "I am the other one")
	for is_half in ([2]bool{false, true}) {
		leaves = is_half
		sync.atomic_store(&late, nil)
		say(&boss, text("hold"))
		sync.wait(&trial.came)
		say(&first, text("answer me later"))
		next := sealed(&first, text("next"))
		net.send_tcp(first.socket, next[:len(next) / 2] if is_half else next)
		is_there()
		expect_text(t, &boss, "hold")
		for sync.atomic_load(&late) == nil {
			time.sleep(time.Millisecond)
		}
		say(&boss, text("both go on"))
		sync.wait(&trial.came)
		for number in ([]string{"one", "two", "three"}) {
			say(&second, text(number))
		}
		is_there()
		expect_text(t, &boss, "both go on")
		expect_text(t, &first, "the answer")
		if is_half {
			expect_close(t, &first, 1001)
		} else {
			expect_text(t, &first, "next")
		}
		for number in ([]string{"one", "two", "three"}) {
			expect_text(t, &second, number)
		}
	}
}

// When something comes from many at once, all of it is read before anything is answered, and answered before anything is
// sent. But nobody waits for the slow answers of all the others.
@(test)
a_slow_answer_keeps_no_other_waiting :: proc(t: ^testing.T) {
	OTHERS :: 9
	Paced :: struct {
		using trial: Trial,
		others:      [OTHERS]^Connection, // with `count`, only for the thread of the server
		count:       int,
		begun:       int,
		heard:       int, // atomic: so many slow answers have come
		stuck:       int, // atomic: so many times somebody waited in vain for one that was given long before
		all_said:    sync.Sema,
	}
	paced: Paced
	paced.address.on_message = proc(c: ^Connection, opcode: ws.Opcode, payload: []u8) {
		paced := (^Paced)(container_of(c.address, Trial, "address"))
		switch string(payload) {
		case "here":
			paced.others[paced.count] = c
			paced.count += 1
		case "all at once":
			sync.wait_with_timeout(&paced.all_said, 10 * time.Second)
			for other in paced.others {
				nbio.remove(other.reading)
				other.reading = nil
				other.flags += {.Came}
				go_on_later(other)
			}
		case "slow":
			before := paced.begun - 1 // the one right before it may still be on its way
			paced.begun += 1
			time.sleep(time.Millisecond) // longer than an answer waits for the next ones
			for since := time.tick_now(); sync.atomic_load(&paced.heard) < before; {
				if time.tick_since(since) > 2 * time.Second {
					sync.atomic_add(&paced.stuck, 1)
					break
				}
				time.sleep(100 * time.Microsecond)
			}
		}
		echo(c, opcode, payload)
	}
	start(&paced)
	defer stop(t, &paced)
	boss := connect(t, &paced)
	defer hang_up(&boss)
	clients: [OTHERS]Client
	for &c in clients {
		c = connect(t, &paced)
		say(&c, frame(TEXT, transmute([]u8)string("here")))
		expect_message(t, &c, transmute([]u8)string("here"))
	}
	defer for &c in clients {
		hang_up(&c)
	}
	// Each of them listens by itself, because nobody knows who is answered first.
	Listener :: struct {
		c:     ^Client,
		heard: ^int,
	}
	listeners: [OTHERS]^thread.Thread
	for &c, i in clients {
		listeners[i] = thread.create_and_start_with_poly_data(Listener{&c, &paced.heard}, proc(l: Listener) {
			if hear(l.c).kind == .Message {
				sync.atomic_add(l.heard, 1)
			}
		})
	}
	say(&boss, frame(TEXT, transmute([]u8)string("all at once")))
	time.sleep(10 * time.Millisecond)
	for &c in clients {
		say(&c, frame(TEXT, transmute([]u8)string("slow")))
	}
	time.sleep(10 * time.Millisecond)
	sync.post(&paced.all_said)
	expect_message(t, &boss, transmute([]u8)string("all at once"))
	for listener in listeners {
		thread.join(listener)
		thread.destroy(listener)
	}
	testing.expect_value(t, sync.atomic_load(&paced.heard), OTHERS)
	testing.expectf(t, sync.atomic_load(&paced.stuck) == 0, "%d answers were given long before they left", paced.stuck)
}

// The pings of many go out one after the other over the round, and not all at once.
@(test)
the_heartbeat_takes_its_time :: proc(t: ^testing.T) {
	trial := Trial{hub = {period = time.Second}}
	start(&trial)
	defer stop(t, &trial)
	clients: [128]Client
	for &c in clients {
		c = connect(t, &trial)
	}
	first, last: time.Tick
	for &c, i in clients {
		event := hear(&c)
		if !testing.expectf(t, event.kind == .Ping, "%v", event) {
			break
		}
		if i == 0 {
			first = time.tick_now()
		}
		last = time.tick_now()
	}
	testing.expectf(t, time.tick_diff(first, last) > 200 * time.Millisecond, "128 clients got their ping within %v", time.tick_diff(first, last))
	for &c in clients {
		hang_up(&c)
	}
	all_over(t, &trial, len(clients))
}

@(test)
a_message_that_has_begun_has_to_end :: proc(t: ^testing.T) {
	trial := Trial{hub = {patience = 150 * time.Millisecond}}
	start(&trial)
	defer stop(t, &trial)
	message := bytes_of(4000)
	whole := frame(BINARY, message)
	// Part of a frame, one fragment without the next, and a header that is not whole.
	for part in ([][]u8{whole[:100], frame(0x02, {1, 2, 3}), whole[:1]}) {
		c := connect(t, &trial)
		began := time.tick_now()
		say(&c, part)
		expect_close(t, &c, TOO_SLOW) or_break
		testing.expectf(t, time.tick_since(began) < 2 * time.Second, "it took %v", time.tick_since(began))
		hang_up(&c)
	}
	// Who has sent a lot at once has saved up nothing with it.
	fast := connect(t, &trial)
	began := time.tick_now()
	say(&fast, frame(BINARY, bytes_of(500_000))[:400_000])
	expect_close(t, &fast, TOO_SLOW)
	testing.expectf(t, time.tick_since(began) < 2 * time.Second, "it took %v", time.tick_since(began))
	hang_up(&fast)
	// Each 500 bytes give it a second more, and nothing that has not begun has a limit.
	c := connect(t, &trial)
	defer hang_up(&c)
	time.sleep(250 * time.Millisecond)
	for i in 0 ..< 4 {
		say(&c, whole[1000 * i:][:1000])
		time.sleep(100 * time.Millisecond)
	}
	say(&c, whole[4000:])
	expect_message(t, &c, message)
	time.sleep(250 * time.Millisecond)
	say(&c, whole)
	expect_message(t, &c, message)
	// A ping in two pieces is over when it is there, and does not count for the next message.
	ping := frame(0x89, transmute([]u8)string("hello"))
	say(&c, ping[:3])
	time.sleep(20 * time.Millisecond)
	say(&c, ping[3:])
	testing.expect_value(t, hear(&c).kind, ws.Event_Kind.Pong)
	time.sleep(250 * time.Millisecond)
	say(&c, whole[:10])
	time.sleep(20 * time.Millisecond)
	say(&c, whole[10:])
	expect_message(t, &c, message)
}

// answer_to is the status that somebody gets who asks for a WebSocket, on a connection of their own or on `line`.
answer_to :: proc(trial: ^Trial, line := Line{}) -> string {
	line, is_own := line, line == {}
	if is_own {
		line = dial(trial)
	}
	write_to(line, transmute([]u8)string(REQUEST))
	buf: [1024]u8
	n, _ := read_from(line, buf[:])
	if is_own {
		drop(line)
	}
	return strings.clone(string(buf[9:12]) if n > 12 else "", context.temp_allocator)
}

// So many may be open at once, and the next one hears that there is no room. Requests still get in.
@(test)
there_is_room_for_so_many :: proc(t: ^testing.T) {
	trial := Trial{hub = {most = 3}}
	start(&trial)
	defer stop(t, &trial)
	clients: [3]Client
	for &c in clients {
		c = connect(t, &trial)
	}
	testing.expect_value(t, answer_to(&trial), "503")
	hang_up(&clients[1])
	all_over(t, &trial, 1)
	clients[1] = connect(t, &trial)
	testing.expect_value(t, answer_to(&trial), "503")
	for &c in clients {
		hang_up(&c)
	}
	free_all(context.temp_allocator)
}

// What the connections of a thread hold counts with its requests. Who needs more than there is left has to go and can come
// back. Half of it is for those who need little, so they notice nothing.
@(test)
a_thread_gives_no_more_than_it_has :: proc(t: ^testing.T) {
	trial := Trial{memory = 2 * mem.Megabyte}
	start(&trial)
	defer stop(t, &trial)
	small := connect(t, &trial)
	defer hang_up(&small)
	message := bytes_of(900_000)
	whole := frame(BINARY, message)
	greedy: [8]Client
	most := 0
	for &c in greedy {
		c = connect(t, &trial)
		say(&c, whole[:800_000])
		say(&small, frame(TEXT, transmute([]u8)string("a word")))
		expect_message(t, &small, transmute([]u8)string("a word")) or_break
		most = max(most, sync.atomic_load(&trial.server.threads[0].held))
	}
	testing.expectf(t, most <= 3 * mem.Megabyte, "a thread that may hold 2 MB holds %M", most)
	stay := 0
	for &c in greedy {
		say(&c, whole[800_000:])
		if event := hear(&c); event.kind == .Message {
			stay += 1
			testing.expect(t, slice.equal(event.payload, message))
		} else {
			testing.expectf(t, event.kind == .Close && event.code == NO_ROOM, "%v with code %d", event.kind, event.code)
		}
		hang_up(&c)
	}
	testing.expectf(t, stay > 0 && stay < len(greedy), "%d of %d got their large message through", stay, len(greedy))
	all_over(t, &trial, len(greedy))
	again := connect(t, &trial)
	say(&again, whole)
	expect_message(t, &again, message)
	hang_up(&again)
	free_all(context.temp_allocator)
}

// Every ping has its pong, in their order, also when some came at once. When they are many, only the last one is sure of it: a
// client that sends pings and never reads would fill the memory with pongs otherwise.
@(test)
many_pings_have_few_pongs :: proc(t: ^testing.T) {
	trial: Trial
	start(&trial)
	defer stop(t, &trial)
	c := connect(t, &trial)
	defer hang_up(&c)
	all: [dynamic]u8
	defer delete(all)
	for i in 1 ..= 10 {
		append(&all, ..frame(PING, transmute([]u8)fmt.tprintf("payload-%d", i)))
	}
	say(&c, all[:])
	for i in 1 ..= 10 {
		event := hear(&c)
		testing.expectf(t, event.kind == .Pong && string(event.payload) == fmt.tprintf("payload-%d", i), "ping %d of ten has %v with %q", i, event.kind, event.payload)
	}
	MANY_PINGS :: 1000
	clear(&all)
	for i in 1 ..= MANY_PINGS {
		append(&all, ..frame(PING, transmute([]u8)fmt.tprintf("%40d", i)))
	}
	append(&all, ..frame(TEXT, transmute([]u8)string("a word")))
	say(&c, all[:])
	pongs, last := 0, ""
	for {
		event := hear(&c)
		if event.kind != .Pong {
			testing.expect(t, event.kind == .Message && string(event.payload) == "a word")
			break
		}
		pongs += 1
		last = strings.clone(string(event.payload), context.temp_allocator)
	}
	testing.expectf(t, pongs < MANY_PINGS / 2, "%d pings have %d answers", MANY_PINGS, pongs)
	testing.expect_value(t, last, fmt.tprintf("%40d", MANY_PINGS))
	// One that comes alone has its own.
	for word in ([]string{"one", "two", ""}) {
		say(&c, frame(PING, transmute([]u8)word))
		event := hear(&c)
		testing.expectf(t, event.kind == .Pong && string(event.payload) == word, "%v with %q", event.kind, event.payload)
	}
}

// A pong takes the place of another one, and of nothing else: what a client has not read yet of a message is all there.
@(test)
a_pong_takes_no_place_but_its_own :: proc(t: ^testing.T) {
	Watched :: struct {
		using trial: Trial,
		left:        int, // atomic: what waited for the client when its last message came
	}
	watched: Watched
	watched.address.on_message = proc(c: ^Connection, opcode: ws.Opcode, payload: []u8) {
		watched := (^Watched)(container_of(c.address, Trial, "address"))
		sync.atomic_store(&watched.left, waiting(c))
		echo(c, opcode, payload)
		sync.post(&watched.came)
	}
	start(&watched)
	defer stop(t, &watched)
	c := connect(t, &watched)
	defer hang_up(&c)
	set_buffers(c.socket, received = 32 * mem.Kilobyte)
	message, sent := bytes_of(50_000), 0
	for sync.atomic_load(&watched.left) == 0 && sent < 2000 {
		say(&c, frame(BINARY, message))
		sync.wait_with_timeout(&watched.came, 10 * time.Second)
		sent += 1
	}
	// Something waits by now that the client has not read, so all of this goes behind it.
	between := transmute([]u8)string("between two pings")
	say(&c, slice.concatenate([][]u8{frame(PING, transmute([]u8)string("1")), frame(TEXT, between), frame(PING, transmute([]u8)string("2"))}, context.temp_allocator))
	for i in 0 ..< sent {
		event := hear(&c)
		testing.expectf(t, event.kind == .Message && slice.equal(event.payload, message), "message %d of %d is %v with %d bytes, code %d", i, sent, event.kind, len(event.payload), event.code) or_break
	}
	for expected in ([][]u8{transmute([]u8)string("1"), between, transmute([]u8)string("2")}) {
		event := hear(&c)
		testing.expectf(t, slice.equal(event.payload, expected), "message %q is %v with %q, code %d", expected, event.kind, event.payload, event.code)
	}
}

// Whoever has to go because there is no memory hears that, although there is none for the frame that says so.
@(test)
who_has_no_room_hears_it :: proc(t: ^testing.T) {
	trial: Trial
	start(&trial)
	defer stop(t, &trial)
	c := connect(t, &trial)
	defer hang_up(&c)
	say(&c, frame(TEXT, transmute([]u8)string("a word")))
	expect_message(t, &c, transmute([]u8)string("a word"))
	time.sleep(20 * time.Millisecond) // until the thread has nothing to do
	sync.atomic_add(&trial.server.threads[0].held, 1 << 40) // as if the others had all that there is
	say(&c, frame(TEXT, transmute([]u8)string("a word")))
	expect_close(t, &c, NO_ROOM)
	time.sleep(20 * time.Millisecond)
	sync.atomic_sub(&trial.server.threads[0].held, 1 << 40)
}

// A round in which many have a message lets the requests of its thread in between. It would hold them up until all of it is
// over, and with thousands who send all the time that is seconds.
@(test)
a_long_round_lets_requests_in :: proc(t: ^testing.T) {
	Counted :: struct {
		using trial: Trial,
		read:        int, // atomic
	}
	counted: Counted
	counted.address.on_message = proc(c: ^Connection, opcode: ws.Opcode, payload: []u8) {
		counted := (^Counted)(container_of(c.address, Trial, "address"))
		// The first one takes so long that the others are all there after it.
		time.sleep(100 * time.Millisecond if sync.atomic_add(&counted.read, 1) == 0 else time.Millisecond)
		go_on(c)
	}
	start(&counted)
	defer stop(t, &counted)
	clients: [300]Client
	for &c in clients {
		c = connect(t, &counted)
	}
	for &c in clients {
		say(&c, frame(TEXT, transmute([]u8)string("a word")))
	}
	request := dial(&counted)
	defer drop(request)
	write_to(request, transmute([]u8)string("GET / HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n"))
	one: [1]u8
	n, _ := read_from(request, one[:])
	read := sync.atomic_load(&counted.read)
	testing.expect_value(t, n, 1)
	testing.expectf(t, read < len(clients) / 2, "a request got its answer after %d of %d messages", read, len(clients))
	for &c in clients {
		hang_up(&c)
	}
	all_over(t, &counted, len(clients))
}

// What the kernel keeps for somebody who sends and is not read counts as well. When it is too much for all together, the one
// with the most has to go, and nobody else.
@(test)
who_fills_the_kernel_has_to_go :: proc(t: ^testing.T) {
	when ODIN_OS == .Linux { // nowhere else the kernel says how much it keeps
		@(static) kept: int
		trial := Trial {
			memory = 256 * mem.Kilobyte,
			hub    = {period = 2 * time.Second},
			kept   = proc() -> int { return sync.atomic_load(&kept) },
		}
		trial.address.on_message = proc(c: ^Connection, opcode: ws.Opcode, payload: []u8) {
			if string(payload) != "wait" {
				echo(c, opcode, payload)
				return
			}
			// Nothing more of this client is read until it has its answer.
			nbio.timeout_poly(2 * time.Second, c, proc(_: ^nbio.Operation, c: ^Connection) {
				echo(c, .Text, transmute([]u8)string("waited"))
			})
		}
		start(&trial)
		defer stop(t, &trial)
		quiet, loud := connect(t, &trial), connect(t, &trial)
		defer hang_up(&quiet)
		defer hang_up(&loud)
		say(&loud, frame(TEXT, transmute([]u8)string("wait")))
		stuff(&loud, frame(BINARY, bytes_of(50_000)))
		testing.expect_value(t, sync.atomic_load(&trial.ended), 0)
		sync.atomic_store(&kept, mem.Gigabyte)
		one: [1]u8
		n, _ := read_from(loud, one[:])
		testing.expect(t, n == 0, "whoever has the most in the kernel is still there")
		sync.atomic_store(&kept, 0)
		say(&quiet, frame(TEXT, transmute([]u8)string("a word")))
		expect_answer(t, &quiet, transmute([]u8)string("a word"))
	}
}

// A thousand clients do not keep the app from ending, and each of them hears of it.
@(test)
a_thousand_hear_of_the_end :: proc(t: ^testing.T) {
	files: posix.rlimit
	posix.getrlimit(.NOFILE, &files)
	if files.rlim_cur < 8192 {
		files.rlim_cur = min(8192, files.rlim_max)
		posix.setrlimit(.NOFILE, &files)
	}
	trial := Trial{hub = {most = 1000}}
	start(&trial)
	clients := make([]Client, 1000)
	defer delete(clients)
	for &c in clients {
		c = connect(t, &trial)
		free_all(context.temp_allocator)
	}
	began := time.tick_now()
	stopper := thread.create_and_start_with_poly_data2(t, &trial, proc(t: ^testing.T, trial: ^Trial) { stop(t, trial) })
	for &c in clients {
		expect_close(t, &c, 1001) or_break
	}
	for &c in clients {
		hang_up(&c)
	}
	thread.join(stopper)
	thread.destroy(stopper)
	testing.expectf(t, time.tick_since(began) < 900 * time.Millisecond, "it took %v", time.tick_since(began))
}

@(test)
a_wrong_request_gets_no_websocket :: proc(t: ^testing.T) {
	trial: Trial
	start(&trial)
	defer stop(t, &trial)
	replace :: proc(what, by: string) -> string {
		out, _ := strings.replace_all(REQUEST, what, by, context.temp_allocator)
		fmt.assertf(out != REQUEST, "%q is not in the request", what)
		return out
	}
	KEY :: "Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\n"
	for c in ([][2]string {
			{REQUEST, "101"},
			{replace("Upgrade: websocket", "upgrade: WEBSOCKET"), "101"},
			{replace("Connection: Upgrade", "Connection: keep-alive, UPGRADE"), "101"},
			{replace("\r\n\r\n", "\r\nSec-WebSocket-Extensions: permessage-deflate\r\nSec-WebSocket-Protocol: chat\r\n\r\n"), "101"},
			{replace("HTTP/1.1", "HTTP/1.0"), "400"},
			{replace("GET", "POST"), "400"},
			{replace(KEY, ""), "400"},
			{replace("dGhlIHNhbXBsZSBub25jZQ==", "!!!!!!!!!!!!!!!!!!!!!!=="), "400"},
			{replace("dGhlIHNhbXBsZSBub25jZQ==", "dGhlIHNhbXBsZQ=="), "400"},
			{replace(KEY, KEY + KEY), "400"},
			{replace("Upgrade: websocket\r\n", ""), "400"},
			{replace("Connection: Upgrade\r\n", ""), "400"},
			{replace("Version: 13", "Version: 8"), "426"},
			{replace("Sec-WebSocket-Version: 13\r\n", ""), "426"},
			{replace("\r\n\r\n", "\r\nContent-Length: 5\r\n\r\nhello"), "400"},
			{replace("\r\n\r\n", "\r\nTransfer-Encoding: chunked\r\n\r\n0\r\n\r\n"), "400"},
			{"GET / HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n", "200"},
		}) {
		line := dial(&trial)
		write_to(line, transmute([]u8)c[0])
		buf: [1024]u8
		n, _ := read_from(line, buf[:])
		testing.expectf(t, n > 12 && string(buf[9:12]) == c[1], "%q got %q and not %s", c[0], buf[:n], c[1])
		drop(line)
	}
	free_all(context.temp_allocator)
}
