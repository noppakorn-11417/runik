// package skadi_crew is the threads of one server, without the threads: ../serve.odin starts them, and ../sim lets one thread pretend to be
// all of them.
//
// Each member has a loop and a server of ../core, and nothing of what one has is looked at by another. The first one also has the doors. It
// lets everybody in, and gives each connection to the member that has the fewest: left to the kernel, some would have none. Whatever goes
// from one to the other goes as a call through `tell` of ../loop.
package skadi_crew

import "base:intrinsics"
import "base:runtime"
import "core:time"
import core "../core"
import door "../door"
import engine "../engine"
import h1 "../h1"
import head "../head"
import io "../io"
import loop "../loop"

NEVER :: max(i64)

// STOPS_SLOWLY is for a test: all threads have ended before whoever stops the server has told the last of them.
STOPS_SLOWLY :: #config(SKADI_STOPS_SLOWLY, false)
_ :: time

Bug :: enum {
	None,
	Newcomers_First,                  // somebody is sent away, and the next completion would have made room
	Newcomer_Forgotten,               // the member that was to get it has come to its end, and nobody closes the connection
	Everybody_To_The_Same,
	Sent_Away_And_Counted,            // a connection that was closed at once counts for ever
	Counted_Out_Too_Early,            // it is being closed and still has its place, and the next one is sent there
	Others_Make_No_Room,              // no descriptor was free, then another member closes one, and the first one waits for its pause to end
	One_Door_For_All,                 // somebody has come in at one door, and nobody thinks of the other one, which still waits for a descriptor
	Held_And_Ended,                   // somebody still needs this thread
	Held_For_Ever,
	Answer_In_The_Middle,             // a handler answers somebody else, and the server is not done with its own
	Answer_Lost,                      // there is no memory for the letter, and the client waits for ever
	Last_Wishes,                      // what is to be closed at the very end stays open
	Only_The_First_Is_Told,           // of the stop
	Clock_Stands_Still,               // the time of day is asked for once, and then no ticket ever gets old
}
PLANTED :: #config(SKADI_SIM, false)
planted :: #force_inline proc "contextless" (c: ^Crew, bug: Bug) -> bool { when PLANTED { return c.bug == bug } else { return false } }

// Hook is something that the program does on each of the threads.
Hook :: #type proc(l: ^loop.Loop)

Config :: struct {
	core:        core.Config,       // for each of them
	ring, dense: bool,              // io_uring, and whether buffers are filled bit by bit
	doors:       []i32,             // listening sockets
	wall:        proc() -> i64,     // the time of day in seconds. Without it the answers have no date
	wall_us:     i64,               // so often it is asked. 0: every 100 ms
	begins:      Hook,              // before anybody comes in: the program opens what this thread needs, such as its connections to a database
	closes:      Hook,              // the server has to stop, and nobody new comes. Whoever still needs the thread holds its loop
	ends:        Hook,              // the last thing. Nobody is called any more after it
	bug:         Bug,
	loop_bug:    loop.Bug,
	door_bug:    door.Bug,
}

Crew :: struct {
	using config: Config,
	members:  []Member,             // they may not move
	names:    ^head.Names,
	tables:   head.Tables,
	last:     int,                  // who got the last connection
	stopping: bool,
	full:     bool,                 // the first one wants to know when somebody closes a connection
}

Member :: struct {
	using _:    struct #align (64) {                // only this others look at:
		load:   int,                                // connections that it has, or will get
		others: int,                                // and that the program has there itself, see `have_besides` of ../rounds.odin
	},
	core:       core.Server,
	loop:       loop.Loop,
	crew:       ^Crew,
	number:     int,
	is_up:      bool,
	doors:      []door.Door,        // only the first one has any
	wishes:     [dynamic]io.Op,     // of the doors
	stopped_at: i64,
	date:       [h1.DATE]u8,
	again:      i64,                // when the time of day is asked again
}

// begin makes a member ready, on its own thread. Nobody may call `tick` of its loop before all of them are up. The memory is for the
// connections, and may belong to this thread alone.
begin :: proc(m: ^Member, memory: runtime.Allocator) -> bool {
	c := m.crew
	k := &m.core
	if !core.make_server(k, c.core, memory, c.names, c.tables) { return false }
	if !loop.start(&m.loop, !c.ring, c.dense, k.pool, k.buffer_size, k.buffer_size + core.SLACK) { return false }
	m.loop.guest = {m, wake, hand, next, hear}
	m.loop.bug = c.loop_bug
	m.wishes.allocator = context.allocator
	if m.number == 0 {
		m.doors = make([]door.Door, len(c.doors))
		for &d, i in m.doors { d = {listener = c.doors[i], number = u32(i), bug = c.door_bug} }
	}
	intrinsics.atomic_store_explicit(&m.is_up, true, .Seq_Cst)
	wake(m)
	if c.begins != nil { c.begins(&m.loop) }
	return true
}

is_over :: proc(m: ^Member) -> bool {
	if !core.is_over(&m.core) { return false }
	for &d in m.doors { if !door.is_closed(&d) { return false } }
	if m.loop.holds == 0 || planted(m.crew, .Held_And_Ended) { return true }
	return m.crew.core.stop_us > 0 && m.loop.now >= m.stopped_at + m.crew.core.stop_us && !planted(m.crew, .Held_For_Ever)
}

// finish is the last thing on its thread. The loop and the server stay until `destroy`: somebody may still want to tell them something.
finish :: proc(m: ^Member) {
	// Whoever has told this thread something until now is heard, and from here on nobody can. Then the program closes what it has.
	loop.close(&m.loop)
	if m.crew.ends != nil { m.crew.ends(&m.loop) }
	loop.leave(&m.loop)
	// A connection that came too late still has to be closed.
	if !planted(m.crew, .Last_Wishes) { hand(m) }
	done: [64]io.Completion = ---
	engine.take(&m.loop.engine, done[:], 0)
	m.core.date = ""
}

// destroy gives back what a member had. All of them have finished by then.
destroy :: proc(m: ^Member) {
	// The kernel lets go of the buffers before their memory goes.
	if m.is_up { loop.destroy(&m.loop) }
	core.destroy_server(&m.core)
	delete(m.doors)
	delete(m.wishes)
}

// stop tells all of them to come to their end. It may be called from any thread, also from a handler and from a signal.
stop :: proc "contextless" (c: ^Crew) {
	intrinsics.atomic_store_explicit(&c.stopping, true, .Seq_Cst)
	for &m in c.members {
		if intrinsics.atomic_load_explicit(&m.is_up, .Seq_Cst) { loop.ring(&m.loop) }
		when STOPS_SLOWLY { time.sleep(time.Millisecond) }
		if planted(c, .Only_The_First_Is_Told) { break }
	}
}

// answer is for a ticket that a handler took with `later`. It is for any thread, and nothing of the answer is needed afterwards. When the
// client has gone meanwhile, or when the ticket was used already, nothing happens.
answer :: proc(ticket: core.Ticket, r: core.Response, memory: runtime.Allocator) {
	m := (^Member)(uintptr(ticket.server) - offset_of(Member, core))
	l := &m.loop
	at_home := loop.here() == l
	if at_home && (!m.core.busy || planted(m.crew, .Answer_In_The_Middle)) {
		r := r
		core.answer(&m.core, l.now, ticket, &r)
		return
	}
	// A handler answers somebody else while the server is still busy with its own request. After this round it is not.
	x := write_letter(ticket, r, memory)
	if x == nil {
		// There is no memory for it. The client may not wait for ever, and to say so takes none.
		lost := Lost{ticket.user, ticket.turn}
		if planted(m.crew, .Answer_Lost) { return }
		if at_home { loop.next(l, lost, say_lost) } else { loop.tell(l, lost, say_lost) }
		return
	}
	taken := loop.next(l, x, deliver) != {} if at_home else loop.tell(l, x, deliver)
	if !taken { free(x, memory) }
}

// Letter is an answer on its way to another thread. Whatever belongs to it lies behind it, in the same piece of memory.
@(private)
Letter :: struct { ticket: core.Ticket, r: core.Response, memory: runtime.Allocator }
@(private)
Lost :: struct { user: io.User, turn: u32 }

@(private)
write_letter :: proc(ticket: core.Ticket, r: core.Response, memory: runtime.Allocator) -> ^Letter {
	block, err := runtime.mem_alloc_non_zeroed(size_of(Letter) + len(r.body) + len(r.type) + len(r.extra), align_of(Letter), memory)
	if err != nil { return nil }
	x := (^Letter)(raw_data(block))
	x^ = {ticket = ticket, r = r, memory = memory}
	rest := block[size_of(Letter):]
	put :: proc(rest: ^[]u8, from: []u8) -> (to: []u8) { to = rest[:copy(rest^, from)]; rest^ = rest[len(to):]; return }
	x.r.body = put(&rest, r.body)
	x.r.type = string(put(&rest, transmute([]u8)r.type))
	extra := put(&rest, r.extra[:])
	x.r.extra = transmute([dynamic]u8)runtime.Raw_Dynamic_Array{raw_data(extra), len(extra), len(extra), runtime.nil_allocator()}
	return x
}

@(private)
deliver :: proc(x: ^Letter) {
	m := (^Member)(uintptr(x.ticket.server) - offset_of(Member, core))
	core.answer(&m.core, m.loop.now, x.ticket, &x.r)
	free(x, x.memory)
}
@(private)
say_lost :: proc(x: Lost) {
	m := (^Member)(uintptr(loop.here()) - offset_of(Member, loop))
	r := core.Response{status = 500}
	core.answer(&m.core, m.loop.now, {&m.core, x.user, x.turn}, &r)
}

// ---- The guest of the loop ----

// wake is what a member does first in each round.
@(private)
wake :: proc(data: rawptr) {
	m := (^Member)(data)
	c, now := m.crew, m.loop.now
	if c.wall != nil && now >= m.again {
		m.again, m.core.clock = now + (c.wall_us if c.wall_us > 0 else 100_000), c.wall()
		if planted(c, .Clock_Stands_Still) { m.again = NEVER }
		h1.date(m.date[:], m.core.clock)
		m.core.date = string(m.date[:])
		// Nobody sleeps longer than a minute, see `LONGEST` of ../loop, so nothing that is old stays for longer than that.
		core.look(&m.core)
	}
	if !m.core.stopping && intrinsics.atomic_load_explicit(&c.stopping, .Seq_Cst) {
		m.stopped_at = now
		core.stop(&m.core)
		for &d in m.doors { door.stop(&d) }
		if c.closes != nil { c.closes(&m.loop) }
	}
}

// next is when a member has to be asked again, also if nothing happens.
@(private)
next :: proc(data: rawptr) -> i64 {
	m := (^Member)(data)
	if !m.core.stopping && intrinsics.atomic_load_explicit(&m.crew.stopping, .Seq_Cst) { return 0 }
	t := core.next_time(&m.core)
	for &d in m.doors { t = min(t, door.next_time(&d)) }
	if m.loop.holds > 0 && m.crew.core.stop_us > 0 && core.is_over(&m.core) { t = min(t, m.stopped_at + m.crew.core.stop_us) }
	return t
}

// hand gives the kernel what the server and the doors want.
@(private)
hand :: proc(data: rawptr) {
	m := (^Member)(data)
	for op in m.core.ops {
		// Whoever is sent away never had a place. Those who had one count until it is free, see `hear`.
		if op.kind == .Close && (op.user.kind == .Stray && !planted(m.crew, .Sent_Away_And_Counted) || planted(m.crew, .Counted_Out_Too_Early) && op.user.kind != .Stray) { intrinsics.atomic_sub_explicit(&m.load, 1, .Relaxed) }
		engine.ask(&m.loop.engine, op)
	}
	clear(&m.core.ops)
	for &d in m.doors { door.want(&d, m.loop.now, &m.wishes) }
	for op in m.wishes { engine.ask(&m.loop.engine, op) }
	clear(&m.wishes)
}

// hear gives each completion to whom it belongs.
@(private)
hear :: proc(data: rawptr, done: []io.Completion) {
	m := (^Member)(data)
	if planted(m.crew, .Newcomers_First) { come_in(m, done) }
	before, gone := m.core.gone, false
	for x in done { gone |= x.user.kind == .Stray }
	core.step(&m.core, m.loop.now, done)
	if n := int(m.core.gone - before); n > 0 { gone = true; if !planted(m.crew, .Counted_Out_Too_Early) { intrinsics.atomic_sub_explicit(&m.load, n, .Relaxed) } }
	if gone {
		// There is a descriptor again.
		for &d in m.doors { door.left(&d, m.loop.now) }
		if m.number > 0 && intrinsics.atomic_load_explicit(&m.crew.full, .Relaxed) && !planted(m.crew, .Others_Make_No_Room) {
			first := &m.crew.members[0]
			loop.tell(&first.loop, first, proc(m: ^Member) { for &d in m.doors { door.left(&d, m.loop.now) } })
		}
	}
	// Those who leave make room for those who come.
	if !planted(m.crew, .Newcomers_First) { come_in(m, done) }
}

@(private)
come_in :: proc(m: ^Member, done: []io.Completion) {
	if len(m.doors) == 0 { return }
	for x in done {
		if !door.is_for_a_door(x.user) { continue }
		d := &m.doors[door.door_of(x.user)]
		fd := door.heard(d, m.loop.now, x)
		full := d.refused > 0
		if !full && m.crew.full && !planted(m.crew, .One_Door_For_All) { for other in m.doors { full ||= other.refused > 0 } }
		if full != m.crew.full { intrinsics.atomic_store_explicit(&m.crew.full, full, .Relaxed) }
		if fd >= 0 { place(m, {fd, i32(d.number)}) }
	}
}

@(private)
Newcomer :: struct { fd, door: i32 }

@(private)
place :: proc(m: ^Member, x: Newcomer) {
	c := m.crew
	best, least := 0, max(int)
	for i in 1 ..= len(c.members) {
		which := (c.last + i) % len(c.members)
		one := &c.members[which]
		load := intrinsics.atomic_load_explicit(&one.load, .Relaxed) + intrinsics.atomic_load_explicit(&one.others, .Relaxed)
		if load < least { best, least = which, load }
		if planted(c, .Everybody_To_The_Same) { best = 0; break }
	}
	c.last = best
	other := &c.members[best]
	intrinsics.atomic_add_explicit(&other.load, 1, .Relaxed)
	if other == m { receive(m, x); return }
	if loop.tell(&other.loop, other, x, receive) { return }
	// That one has come to its end already.
	intrinsics.atomic_sub_explicit(&other.load, 1, .Relaxed)
	if !planted(c, .Newcomer_Forgotten) { engine.ask(&m.loop.engine, io.Op{kind = .Close, fd = x.fd, user = {kind = .Stray}}) }
}

@(private)
receive :: proc(m: ^Member, x: Newcomer) { core.newcomer(&m.core, m.loop.now, x.fd, int(x.door)) }
