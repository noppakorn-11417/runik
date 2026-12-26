#+private
package live

import "base:runtime"
import "core:fmt"
import "core:mem"
import "core:strconv"
import "core:strings"
import "core:sync"
import "core:testing"
import "core:thread"
import "core:time"

import http "../http"
import "../ws"

// Guest is somebody who listens in the room that the path of their request names. What they say is an order to the server:
//
//	tell /a hello         tells everybody in /a
//	many /a 17 1000000    tells them so many messages of this size, all from one turn of the thread
//	send /a 4503          sends everybody in /a away
//	give                  lets somebody at /late/... have what was kept for them
Guest :: struct {
	trial: ^Trial,
	seat:  Seat,
	room:  string,
}

start_with_rooms :: proc(trial: ^Trial, threads := 1) {
	trial.threads = threads
	trial.lets_in = proc(trial: ^Trial, ctx: ^http.Ctx, wish: Wish) -> bool {
		context.allocator = runtime.heap_allocator()
		guest := new_clone(Guest{trial = trial, room = strings.clone(ctx.req.line.target)})
		sit_down(&trial.hub, &guest.seat, guest.room)
		return open(ctx, wish, &trial.address, guest)
	}
	trial.address.on_open = proc(c: ^Connection) {
		guest := (^Guest)(c.data)
		guest.seat.c = c
		if !strings.has_prefix(guest.room, "/late/") {
			give(&guest.seat, "first")
		}
	}
	trial.address.on_message = proc(c: ^Connection, _: ws.Opcode, payload: []u8) {
		guest := (^Guest)(c.data)
		hub := &guest.trial.hub
		order, _, rest := strings.partition(string(payload), " ")
		room, _, text := strings.partition(rest, " ")
		switch order {
		case "tell":
			tell(hub, {{room = room, text = text}})
		case "many":
			times, _, size := strings.partition(text, " ")
			big := strings.repeat("a", strconv.parse_int(size) or_else 0, context.temp_allocator)
			count := strconv.parse_int(times) or_else 0
			for _ in 0 ..< count {
				tell(hub, {{room = room, text = big}})
			}
		case "send":
			tell(hub, {{room = room, code = u16(strconv.parse_int(text) or_else 0)}})
		case "give":
			give(&guest.seat, "first")
		}
		go_on(c)
		free_all(context.temp_allocator)
	}
	trial.leaves = proc(c: ^Connection) {
		guest := (^Guest)(c.data)
		stand_up(&guest.seat)
		delete(guest.room, runtime.heap_allocator())
		free(guest, runtime.heap_allocator())
	}
	start(trial)
}

order :: proc(c: ^Client, format: string, args: ..any) {
	say(c, frame(TEXT, transmute([]u8)fmt.tprintf(format, ..args)))
}

expect_text :: proc(t: ^testing.T, c: ^Client, want: string, loc := #caller_location) -> bool {
	return expect_message(t, c, transmute([]u8)want, loc)
}

// Clients on four threads tell a room something, all at the same time. Everybody there hears all of it in the same order,
// and what one client says stays in its order. Nobody else hears any of it.
@(test)
everybody_hears_the_same_in_one_order :: proc(t: ^testing.T) {
	trial: Trial
	start_with_rooms(&trial, threads = 4)
	defer stop(t, &trial)
	EACH :: 300
	listeners: [16]Client
	for &c in listeners {
		c = connect(t, &trial, path = "/a")
		expect_text(t, &c, "first")
	}
	other := connect(t, &trial, path = "/b")
	expect_text(t, &other, "first")

	Teller :: struct {
		trial:  ^Trial,
		number: int,
	}
	tellers: [8]Teller
	threads: [8]^thread.Thread
	for &teller, i in tellers {
		teller = {&trial, i}
		threads[i] = thread.create_and_start_with_poly_data(&teller, proc(teller: ^Teller) {
			t: testing.T
			c := connect(&t, teller.trial, path = "/tellers")
			for n in 0 ..< EACH {
				order(&c, "tell /a %d %d", teller.number, n)
				if n % 50 == 0 {
					free_all(context.temp_allocator)
				}
			}
			say(&c, goodbye())
			hear(&c)
			hear(&c)
			hang_up(&c)
			free_all(context.temp_allocator)
		})
	}
	heard := make([dynamic]string)
	defer {
		for text in heard {
			delete(text)
		}
		delete(heard)
	}
	next: [8]int
	for &c, i in listeners {
		for n in 0 ..< len(tellers) * EACH {
			event := hear(&c)
			if !testing.expectf(t, event.kind == .Message, "listener %d: message %d is a %v with code %d", i, n, event.kind, event.code) {
				break
			}
			if i == 0 {
				append(&heard, strings.clone(string(event.payload)))
				who, _, number := strings.partition(string(event.payload), " ")
				teller := strconv.parse_int(who) or_else 0
				testing.expect_value(t, strconv.parse_int(number) or_else -1, next[teller])
				next[teller] += 1
			} else if string(event.payload) != heard[n] {
				testing.expectf(t, false, "listener %d hears %q where the first one heard %q", i, string(event.payload), heard[n])
				break
			}
		}
	}
	for one in threads {
		thread.join(one)
		thread.destroy(one)
	}
	order(&other, "tell /b done")
	expect_text(t, &other, "done")
	for &c in listeners {
		hang_up(&c)
	}
	hang_up(&other)
	all_over(t, &trial, len(listeners) + 1 + len(tellers))
}

// Every size arrives whole.
@(test)
what_is_told_arrives_whole :: proc(t: ^testing.T) {
	trial: Trial
	start_with_rooms(&trial, threads = 2)
	defer stop(t, &trial)
	clients: [4]Client
	for &c in clients {
		c = connect(t, &trial, path = "/a")
		expect_text(t, &c, "first")
	}
	for size in ([]int{0, 1, 125, 126, 127, 4096, 65535, 65536, 100_000, 1_000_000}) {
		order(&clients[0], "many /a 1 %d", size)
		for &c in clients {
			event := hear(&c)
			testing.expectf(t, event.kind == .Message && len(event.payload) == size && strings.count(string(event.payload), "a") == size, "%v with %d bytes instead of %d", event.kind, len(event.payload), size)
		}
	}
	for &c in clients {
		hang_up(&c)
	}
}

// Who has sat down and has no first message yet misses nothing: it is kept for them, up to 1 MB.
@(test)
what_is_told_is_kept_for_who_waits :: proc(t: ^testing.T) {
	trial: Trial
	start_with_rooms(&trial)
	defer stop(t, &trial)
	late, much, teller := connect(t, &trial, path = "/late/a"), connect(t, &trial, path = "/late/b"), connect(t, &trial, path = "/c")
	expect_text(t, &teller, "first")
	for n in 0 ..< 100 {
		order(&teller, "tell /late/a %d", n)
	}
	order(&teller, "many /late/b 11 100000")
	order(&teller, "tell /c done")
	expect_text(t, &teller, "done")

	order(&late, "give")
	order(&late, "tell /late/a and more")
	expect_text(t, &late, "first")
	for n in 0 ..< 100 {
		expect_text(t, &late, fmt.tprint(n))
	}
	expect_text(t, &late, "and more")

	order(&much, "give")
	expect_close(t, &much, 4408)
	for c in ([]^Client{&late, &much, &teller}) {
		hang_up(c)
	}
}

// A thread that is told more than it may keep, before it can pass anything on, sends everybody away who listens there.
// Those who come back hear everything again.
@(test)
a_thread_that_is_told_too_much_sends_everybody_away :: proc(t: ^testing.T) {
	trial: Trial
	start_with_rooms(&trial)
	defer stop(t, &trial)
	in_room, elsewhere, teller := connect(t, &trial, path = "/a"), connect(t, &trial, path = "/b"), connect(t, &trial, path = "/c")
	for c in ([]^Client{&in_room, &elsewhere, &teller}) {
		expect_text(t, c, "first")
	}
	order(&teller, "many /a 17 1000000")
	testing.expect_value(t, hear(&elsewhere).code, 4408)
	hang_up(&in_room)
	hang_up(&elsewhere)
	hang_up(&teller)
	all_over(t, &trial, 3)
	in_room, teller = connect(t, &trial, path = "/a"), connect(t, &trial, path = "/a")
	expect_text(t, &in_room, "first")
	order(&teller, "tell /a hello")
	expect_text(t, &in_room, "hello")
	hang_up(&in_room)
	hang_up(&teller)
}

// Who takes nothing is sent away, and the others do not notice. On macOS the kernel takes everything, see stuff.
@(test)
who_takes_nothing_keeps_nobody :: proc(t: ^testing.T) {
	if ODIN_OS != .Linux {
		return
	}
	trial: Trial
	start_with_rooms(&trial)
	defer stop(t, &trial)
	deaf, reads := connect(t, &trial, path = "/a"), connect(t, &trial, path = "/a")
	expect_text(t, &reads, "first")
	for _ in 0 ..< 100 {
		order(&reads, "many /a 1 100000")
		event := hear(&reads)
		testing.expectf(t, event.kind == .Message && len(event.payload) == 100_000, "%v with %d bytes, code %d", event.kind, len(event.payload), event.code)
	}
	hang_up(&deaf)
	all_over(t, &trial, 1)
	testing.expect_value(t, sync.atomic_load(&trial.code), 4408)
	hang_up(&reads)
}

@(test)
everybody_can_be_sent_away :: proc(t: ^testing.T) {
	trial: Trial
	start_with_rooms(&trial, threads = 2)
	defer stop(t, &trial)
	clients: [6]Client
	for &c in clients {
		c = connect(t, &trial, path = "/a")
		expect_text(t, &c, "first")
	}
	late, stays := connect(t, &trial, path = "/late/a"), connect(t, &trial, path = "/b")
	expect_text(t, &stays, "first")
	order(&stays, "tell /a before")
	order(&stays, "send /a 4503")
	order(&stays, "send /late/a 4503")
	for &c in clients {
		expect_text(t, &c, "before")
		expect_close(t, &c, 4503)
		hang_up(&c)
	}
	expect_close(t, &late, 4503) // what was kept for them helps nobody any more
	order(&stays, "tell /b still here")
	expect_text(t, &stays, "still here")
	hang_up(&late)
	hang_up(&stays)
}

// While a room is told something all the time, its guests leave in every way and others come. Nothing comes behind a close
// frame, and every room and every place is empty in the end.
@(test)
guests_come_and_go_while_others_tell :: proc(t: ^testing.T) {
	trial: Trial
	start_with_rooms(&trial, threads = 3)
	defer stop(t, &trial)
	is_over: bool
	Outside :: struct {
		trial:   ^Trial,
		is_over: ^bool,
	}
	outside := Outside{&trial, &is_over}
	// Not every thread that tells something is one of the server.
	teller := thread.create_and_start_with_poly_data(&outside, proc(o: ^Outside) {
		text := strings.repeat("a", 500, context.temp_allocator)
		scratch: mem.Arena
		room := make([]u8, 64 * mem.Kilobyte, context.temp_allocator)
		mem.arena_init(&scratch, room)
		context.temp_allocator = mem.arena_allocator(&scratch)
		for !sync.atomic_load(o.is_over) {
			tell(&o.trial.hub, {{room = "/a", text = text}, {room = "/b", text = text}})
			free_all(context.temp_allocator)
			time.sleep(20 * time.Microsecond)
		}
	})
	n := 0
	for i in 0 ..< 120 {
		c := connect(t, &trial, path = "/a" if i % 3 > 0 else "/b")
		n += 1
		expect_text(t, &c, "first")
		event := hear(&c)
		testing.expectf(t, event.kind == .Message && len(event.payload) == 500, "%v with %d bytes, code %d", event.kind, len(event.payload), event.code)
		switch i % 4 {
		case 0:
			say(&c, goodbye())
			for event = hear(&c); event.kind == .Message; {
				event = hear(&c)
			}
			testing.expectf(t, event.kind == .Close && event.code == 1000, "%v", event)
			event = hear(&c)
			testing.expectf(t, event.kind == .More && event.code == 0, "behind the close frame came %v", event)
			hang_up(&c)
		case 1:
			hang_up(&c)
		case 2:
			hang_up(&c, reset = true)
		case 3:
			say(&c, {0xF1, 0x80})
			hang_up(&c)
		}
		free_all(context.temp_allocator)
	}
	all_over(t, &trial, n)
	sync.atomic_store(&is_over, true)
	thread.join(teller)
	thread.destroy(teller)
}

// The server ends while others tell something.
@(test)
the_end_comes_while_others_tell :: proc(t: ^testing.T) {
	for _ in 0 ..< 5 {
		trial: Trial
		start_with_rooms(&trial, threads = 2)
		clients: [6]Client
		for &c in clients {
			c = connect(t, &trial, path = "/a")
			expect_text(t, &c, "first")
		}
		for i in 0 ..< 50 {
			order(&clients[i % len(clients)], "many /a 5 1000")
		}
		stop(t, &trial)
		for &c in clients {
			event := hear(&c)
			for event.kind == .Message {
				event = hear(&c)
			}
			testing.expectf(t, event.kind == .Close && event.code == 1001 || event.kind == .More, "%v with %d", event.kind, event.code)
			hang_up(&c)
		}
		free_all(context.temp_allocator)
	}
}
