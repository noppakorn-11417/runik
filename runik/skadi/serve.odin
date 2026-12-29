package skadi

import "base:runtime"
import "core:net"
import "core:os"
import "core:simd"
import "core:sync"
import "core:thread"
import "core:time"
import blocks "blocks"
import core "core"
import crew "crew"
import engine "engine"
import head "head"
import loop "loop"
import tls "tls"

// Config says how the server runs. Everything but the handler can be left out.
Config :: struct {
	handler:     Handler,
	address:     string,            // "127.0.0.1" only hears this machine. Without one it hears everybody
	port:        int,               // 8080. With -1 the system chooses, and `port` of the server says what
	doors:       []Door,            // for more than one of these, or for TLS. Then the two above say nothing
	threads:     int,               // one for each processor
	connections: int,               // so many at once, in all: 4,096 for each thread
	head_max:    int,               // the first line and the fields of a request, 16 KB. That is also the most there can be
	body_max:    int,               // 1 MB
	loose:       bool,              // an address in a request may have what no browser sends as it is: `"`, `<`, `>` and a backslash
	holds:       proc(bytes: int) -> bool,        // hears of so many bytes more, or less, that a connection has, on its own thread. When it says no to more,
	                                              // there is no memory: such a client gets a 500 or is let go. Without it there is all that the machine has
	idle:        time.Duration,     // so long a connection may be silent between two requests: a minute
	request:     time.Duration,     // so long a request may take to come, from its first byte to its last: 30 seconds
	pace:        int,               // and a second more for so many bytes of its body: 500
	write:       time.Duration,     // so long a client may take nothing of its answer: 30 seconds
	handshake:   time.Duration,     // so long it may take until TLS is through, from the moment when somebody comes: 10 seconds
	stop:        time.Duration,     // after `stop` whoever still waits for an answer has so much time: 10 seconds
	engine:      Engine,
	// Some requests are for somebody else in this program, such as one that asks for a WebSocket. `takes` hears of each request when its head is there, and
	// before anybody reads a body. When it says no, `leaves` gets the whole connection, on the same thread: the socket, and all that was read and not
	// answered, beginning with this request. The two texts belong together, and are gone when it comes back. With io_uring the socket is one that waits.
	// This is not for a door with TLS: there the answer is 501.
	takes:       proc(q: ^Request) -> bool,
	leaves:      proc(l: ^Loop, socket: net.TCP_Socket, door: int, head, rest: []u8),
	// What the program does on each of the threads. A database that this thread talks to is opened in `begins` and closed in `ends`, and its
	// answers come through the loop: see rounds.odin.
	begins:      proc(l: ^Loop),    // before anybody comes in
	closes:      proc(l: ^Loop),    // the server has to stop. Whoever still has something to do on this thread says `hold`
	ends:        proc(l: ^Loop),    // the last thing. Everybody is gone, and nobody is called any more after it
}

// Door is one place where the server listens. The handler sees in `door` of the request through which one it came: 0 is the first.
Door :: struct {
	address:     string,            // as above
	port:        int,               // the same, but for 8443 with TLS
	socket:      int,               // one that listens already, such as 3 from systemd, or one with a name in the file system. It belongs to the server
	                                // from then on, and the two above say nothing
	tls:         ^tls.Side,         // who does TLS there: what `server` of tls13/ or of openssl/ has made. Without it everybody can read along
}

Engine :: enum {
	Best,      // io_uring on Linux 6.12 and newer where it is allowed. Docker forbids it by default. Otherwise epoll, and kqueue on macOS
	Ready,     // epoll, or kqueue
	Ring,      // io_uring, or an error
}

Error :: enum {
	None,
	Bad_Address,          // that is no address
	Cannot_Listen,        // the port is taken, or not allowed
	No_Ring,              // io_uring was wanted, and it is not there
	No_Handler,
	No_Memory,            // or no thread
}

// Server is one that was begun with `start`. It may not move.
Server :: struct {
	config:    Config,
	crew:      crew.Crew,
	threads:   []Thread,
	port:      int,                  // of the first door, also when the system chose it
	ports:     []int,                // and of all of them
	names:     head.Names,
	allocator: runtime.Allocator,
	up:        sync.Wait_Group,      // until every thread has begun
	go:        sync.One_Shot_Event,  // and then nobody comes in before all of them have
	good:      bool,
	stopping:  int,                  // so many are in `stop` now
	gone:      bool,                 // every thread has ended, and nobody has to be told any more
}

@(private)
Thread :: struct {
	server:  ^Server,
	member:  ^crew.Member,
	handle:  ^thread.Thread,
	cache:   blocks.Cache,          // the blocks that its connections give back, for the next ones
	scratch: core.Scratch,          // the temp_allocator of whoever is called by the loop
}

// serve runs until somebody calls `stop`, or until the program gets SIGINT or SIGTERM. Then nobody new comes in, and everybody gets the
// answers that he waits for. A second signal ends the program at once.
serve :: proc(config: Config) -> Error {
	s := new(Server)
	defer free(s)
	start(s, config) or_return
	hear_signals(s)
	defer hear_no_signals()
	wait(s)
	return nil
}

// start begins, and comes back when the server listens.
//
// The server takes its memory from the context.allocator that is there now, and does so on several threads. So it has to be one that
// stands that, as the usual one of a program does. The logger and the user_ptr of this context are those of the handler as well.
start :: proc(s: ^Server, config: Config) -> Error {
	s^ = {config = config, allocator = context.allocator}
	c := &s.config
	if c.handler == nil || (c.takes != nil) != (c.leaves != nil) { return .No_Handler }
	usual :: proc(x: ^$T, other: T) { if x^ <= 0 { x^ = other } }
	usual(&c.threads, max(os.get_processor_core_count(), 1))
	usual(&c.connections, 4096 * c.threads)
	usual(&c.head_max, 16 << 10)
	usual(&c.body_max, 1 << 20)
	usual(&c.idle, time.Minute)
	usual(&c.request, 30 * time.Second)
	usual(&c.pace, 500)
	usual(&c.write, 30 * time.Second)
	usual(&c.handshake, 10 * time.Second)
	usual(&c.stop, 10 * time.Second)
	c.head_max = min(c.head_max, 16 << 10)

	best := engine.best()
	ring, dense := best.ring, best.dense
	switch c.engine {
	case .Best:  ring &&= dense          // it is younger than what it needs besides, and older kernels were not tried
	case .Ready: ring = false
	case .Ring:  if !ring { return .No_Ring }
	}
	if !ring { dense = true }            // with epoll and kqueue the program does it itself

	only := [1]Door{{address = c.address, port = c.port}}
	doors := c.doors if len(c.doors) > 0 else only[:]
	many := c.threads if SHARES_PORTS else 1
	for d in doors { if d.socket > 0 { many = 1 } }      // there is no second one like it
	listeners, sides := make([dynamic]i32, 0, len(doors) * many), make([]^tls.Side, len(doors))
	s.ports = make([]int, len(doors))
	is_open := false
	defer if !is_open {
		for x in listeners { net.close(net.TCP_Socket(x)) }
		delete(listeners); delete(sides); delete(s.ports)
	}
	for d, i in doors {
		socket := listen(d, ring) or_return
		append(&listeners, i32(socket))
		sides[i] = d.tls
		if bound, e := net.bound_endpoint(socket); e == nil { s.ports[i] = bound.port }
		if many == 1 { continue }
		// Another server that shares its port would share it with this one too, and nobody would hear that two of them run. So the first
		// socket has found out that the port is free, and now it makes room for those that share it.
		net.close(net.TCP_Socket(pop(&listeners)))
		for _ in 0 ..< many { append(&listeners, i32(listen({address = d.address, port = s.ports[i]}, ring, shares = true) or_return)) }
	}
	is_open = true
	s.port, c.doors = s.ports[0], nil        // the list belongs to whoever called us
	us :: proc(d: time.Duration) -> i64 { return i64(d) / 1000 }
	low, high := head.tables()
	s.names = head.names_make()
	s.crew = {
		core = {
			handler = c.handler, takes = c.takes, loose = c.loose, leaves = give_away if c.leaves != nil else nil, slots = max((c.connections + c.threads - 1) / c.threads, 1),
			buffers = 8 if dense else 1024, buffer_size = 32 << 10 if dense else 4096,
			sides = sides, head_max = c.head_max, body_max = c.body_max, memo = 32, extra_max = 16 << 10, in_max = 64 << 10, out_max = 64 << 10,
			idle_us = us(c.idle), request_us = us(c.request), pace = i64(c.pace), write_us = us(c.write), shake_us = us(c.handshake), linger_us = 1_000_000, knock_us = 100_000, stop_us = us(c.stop),
			tick = 16,
		},
		ring = ring, dense = dense, doors = listeners[:], sockets = many, wall = proc() -> i64 { return time.to_unix_seconds(time.now()) },
		begins = c.begins, closes = c.closes, ends = c.ends,
		names = &s.names, tables = {transmute(simd.u8x16)low, transmute(simd.u8x16)high},
		members = make([]crew.Member, c.threads),
	}
	s.threads = make([]Thread, c.threads)
	sync.wait_group_add(&s.up, len(s.threads))
	for &t, i in s.threads {
		m := &s.crew.members[i]
		m.crew, m.number = &s.crew, i
		t.server, t.member = s, m
		t.handle = thread.create_and_start_with_data(&t, run, init_context = context)
		if t.handle == nil { sync.wait_group_done(&s.up) }
	}
	sync.wait_group_wait(&s.up)
	s.good = true
	for &m in s.crew.members { s.good &= m.is_up }
	sync.one_shot_event_signal(&s.go)
	if !s.good { wait(s); return .No_Memory }
	return nil
}

// give_away is on the thread of a server, in the middle of a round.
@(private)
give_away :: proc(fd: i32, door: int, head, rest: []u8) {
	m := (^crew.Member)(uintptr(loop.here()) - offset_of(crew.Member, loop))
	s := (^Server)(uintptr(m.crew) - offset_of(Server, crew))
	s.config.leaves(&m.loop, net.TCP_Socket(fd), door, head, rest)
}

// listen opens a door.
@(private)
listen :: proc(d: Door, ring: bool, shares := false) -> (socket: net.TCP_Socket, err: Error) {
	listen_tcp := listen_shared if shares else proc(at: net.Endpoint) -> (net.TCP_Socket, net.Network_Error) { return net.listen_tcp(at, 1024) }
	if d.socket > 0 { socket = net.TCP_Socket(d.socket) } else {
		at := net.Endpoint{net.IP6_Any, d.port if d.port > 0 else 0 if d.port < 0 else 8080 if d.tls == nil else 8443}
		if d.address != "" {
			at.address = net.parse_address(d.address)
			if at.address == nil { return 0, .Bad_Address }
		}
		bad: net.Network_Error
		for _ in 0 ..< 20 {
			socket, bad = listen_tcp(at)
			if bad != nil && !taken(bad) && d.address == "" {
				// A system without IPv6.
				at.address = net.IP4_Any
				socket, bad = listen_tcp(at)
			}
			if !taken(bad) { break }
			// The port of a server that was killed stays taken for some milliseconds, because the kernel takes its ring down later.
			time.sleep(10 * time.Millisecond)
		}
		if bad != nil { return 0, .Cannot_Listen }
	}
	net.set_option(socket, .TCP_Nodelay, true)       // those who come in get it from the listener
	net.set_blocking(socket, ring)                   // io_uring waits by itself, and only for a socket that would
	return
}

@(private)
taken :: proc(err: net.Network_Error) -> bool { return err == net.Bind_Error.Address_In_Use || err == net.Listen_Error.Address_In_Use }

// stop ends a server in order. It may be called from any thread, also from a handler and from a signal.
stop :: proc "contextless" (s: ^Server) {
	// All threads can have ended before the last of them was told. As long as somebody is in here, `wait` takes nothing away.
	sync.atomic_add(&s.stopping, 1)
	if !sync.atomic_load(&s.gone) { crew.stop(&s.crew) }
	sync.atomic_sub(&s.stopping, 1)
}

// wait comes back when the server has come to its end after a `stop`, and gives back what it had.
wait :: proc(s: ^Server) {
	context.allocator = s.allocator
	for &t in s.threads { if t.handle != nil { thread.join(t.handle) } }
	// A signal or another thread may still call `stop`, or be in the middle of it.
	sync.atomic_store(&s.gone, true)
	for sync.atomic_load(&s.stopping) > 0 { thread.yield() }
	members := s.crew.members
	s.crew.members = nil
	for &t in s.threads {
		if t.handle == nil { continue }
		crew.destroy(t.member)
		blocks.destroy_cache(&t.cache)
		core.destroy_scratch(&t.scratch)
		thread.destroy(t.handle)
	}
	for x in s.crew.doors { net.close(net.TCP_Socket(x)) }
	delete(members)
	delete(s.threads)
	delete(s.crew.doors)
	delete(s.crew.core.sides)
	delete(s.ports)
	s.ports = nil
}

// answer is for a ticket that a handler took with `later`. It is for any thread, and nothing of the answer is needed afterwards. When the
// client has gone meanwhile, or when the ticket was used already, nothing happens. A ticket is good until `wait` or `serve` has come back.
answer :: proc(ticket: Ticket, r: Response) {
	m := (^crew.Member)(uintptr(ticket.server) - offset_of(crew.Member, core))
	crew.answer(ticket, r, (^Server)(uintptr(m.crew) - offset_of(Server, crew)).allocator)
}

@(private)
run :: proc(data: rawptr) {
	t := (^Thread)(data)
	s, m := t.server, t.member
	blocks.make_cache(&t.cache, s.allocator)
	t.cache.holds = s.config.holds
	// What a call takes from here is gone after the round.
	core.make_scratch(&t.scratch, 64 << 10, s.allocator)
	context.temp_allocator = core.scratch_allocator(&t.scratch)
	is_up := crew.begin(m, blocks.allocator(&t.cache))
	sync.wait_group_done(&s.up)
	sync.one_shot_event_wait(&s.go)
	if !is_up { return }
	for s.good && !crew.is_over(m) { loop.tick(&m.loop); free_all(context.temp_allocator) }
	crew.finish(m)
}
