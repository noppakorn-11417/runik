#+build !freestanding
package runik

// An operation that answers with a Live lets a client go on listening:
//
//	GET /teams/7/notes/live                   asks for a WebSocket. Without that wish it is a GET like any other
//	[{"id":3001,"team":7,"title":"eggs"}]     its answer is the first message
//	{"team":7,"note":{"id":3002,…}}           and everything that is told there comes behind it
//
// What is told in a turn goes out when all of it is saved. Whoever listens sits in a room of `live`, whose name is the
// operation and the parameters of its path. They sit down before the GET runs, so nothing is lost between its answer and the
// first thing that is told: it can only come twice, in the answer and behind it.
//
// Somebody who listens sends nothing, so nothing makes the app look at them again. It does so by itself: every five
// minutes, or as often as @every says, everything has to succeed again that has let them in.

import "base:runtime"
import "core:fmt"
import http "http"
import "core:math/rand"
import "core:nbio"
import "core:strings"
import "core:time"
import "live"
import "ws"

// Telling is something that a turn tells, once it is saved.
@(private)
Telling :: struct {
	at:   ^Route, // the operation at whose address it is heard
	room: string, // see room_of
	text: string, // JSON
}

// The codes of a close frame for whoever listens.
@(private = "file")
ONLY_LISTENS :: 1008 // a message came, where nobody hears one
@(private)
UNSURE :: 4503 // nobody can say whether they have missed something, or whether they may still listen

// All that one turn tells comes to somebody at once, and `live` keeps no more than 1 MB for them.
@(private = "file")
MOST_TOLD :: 1024 * 1024

// tell_when_saved is runik.tell. A run that starts again tells the same once more, as it asks the same questions, so what
// it says is kept once.
@(private)
tell_when_saved :: proc(t: ^Turn, type: typeid, what: rawptr) -> (goes_on: bool) {
	if t.stop != .No {
		return false // only a handler in this program gets this far
	}
	at: ^Route
	for grant in runs_now(t).grants {
		if grant.tells == type {
			at = grant.at_room
		}
	}
	is_new := t.told == len(t.tells)
	context.allocator = t.memory if is_new else context.allocator
	text, is_text := to_json({what, type})
	if !is_new {
		before := t.tells[t.told]
		t.told += 1
		if before.at == at && before.text == text {
			return true
		}
		fail(t, SOMETHING_ELSE)
		t.stop = .Over
		return false
	}
	size := t.told_size + len(text) + size_of(live.Telling)
	switch {
	case !is_text:
		fail(t, "what it tells holds " + UNWRITABLE)
	case t.asked + t.told >= MOST_QUESTIONS:
		fail_too_large(t, fmt.aprintf("it asks and tells more than %d times", MOST_QUESTIONS))
	case size > MOST_TOLD:
		fail_too_large(t, "it tells more than 1 MB")
	}
	if t.out.fault != "" {
		t.stop = .Over
		return false
	}
	append(&t.tells, Telling{at, room_of(at, what, is_told = true), text})
	t.told, t.told_size = t.told + 1, size
	return true
}

// tell_others is where everybody hears what a turn has told. With a code they have to leave instead, because nobody knows
// whether it was saved.
@(private)
tell_others :: proc(t: ^Turn, code: u16 = 0) {
	app := t.app
	if t.told == 0 || (app.hub == nil || !live.is_heard(app.hub)) && (app.adapter == nil || app.adapter.publish == nil) {
		return
	}
	context.allocator, context.temp_allocator = t.memory, t.memory
	tellings := live_messages(t)
	if code != 0 {
		for &telling in tellings {
			telling.text = ""
			telling.code = code
		}
	}
	if app.adapter == nil || app.adapter.publish == nil {
		if app.hub != nil && live.is_heard(app.hub) {
			local := make([]live.Telling, len(tellings))
			for telling, i in tellings {
				local[i] = {room = telling.room, text = telling.text, code = telling.code}
			}
			live.tell(app.hub, local)
		}
	}
	if app.adapter != nil && app.adapter.publish != nil && (!t.live_sent || code != 0) {
		app.adapter.publish(app, tellings)
	}
}

// receive_live passes a message from another process to this process's listeners.
receive_live :: proc(app: ^App, message: Live_Message) {
	if app.hub == nil {
		return
	}
	arena: runtime.Arena
	defer runtime.arena_destroy(&arena)
	previous, previous_temp := context.allocator, context.temp_allocator
	context.allocator = runtime.arena_allocator(&arena)
	context.temp_allocator = context.allocator
	defer {
		context.allocator, context.temp_allocator = previous, previous_temp
	}
	if message.room == "" && message.code != 0 {
		live.close_all(app.hub, message.code)
		return
	}
	live.tell(app.hub, []live.Telling{{room = message.room, text = message.text, code = message.code}})
}

// room_of is the name of the room at the address of an operation, for an input of it or for something that is told there.
// It comes from the values: /rooms/a%62 and /rooms/ab are one room.
@(private)
room_of :: proc(r: ^Route, value: rawptr, is_told := false) -> string {
	b := strings.builder_make(0, 32)
	strings.write_int(&b, r.number)
	for field in r.room {
		at := rawptr(uintptr(value) + (field.in_told if is_told else field.in_input))
		strings.write_byte(&b, '/')
		if text, is_string := text_in(at, field); is_string {
			strings.write_int(&b, len(text))
			strings.write_byte(&b, ':')
			strings.write_string(&b, text)
		} else {
			strings.write_bytes(&b, ([^]byte)(at)[:field.type.size])
		}
	}
	return strings.to_string(b)

	text_in :: proc(at: rawptr, field: Room_Field) -> (text: string, is_string: bool) {
		#partial switch _ in runtime.type_info_base(field.type).variant {
		case ^runtime.Type_Info_String:
			return (^string)(at)^, true
		}
		return
	}
}

// Listener is somebody who goes on listening, from the moment when their request is read.
@(private)
Listener :: struct {
	using talk: Talk,
	seat:       live.Seat,
	wish:       live.Wish,
	input:      rawptr, // of the operation. It lasts as long as this
	first:      string, // the message that they get before all others, until they have it
	timer:      ^nbio.Operation, // until they are looked at again
	unsure:     Time, // since when nobody could say whether they may still listen, or 0
}

@(private)
address_of_listeners :: proc(front: ^Front) -> live.Address {
	return {hub = &front.hub, on_open = on_open, on_message = on_no_message, on_end = on_end}
}

// begin_to_listen is for the request of somebody who wants to go on listening. They sit down now, and its turn runs as that
// of any other request. Then `gets_socket` gives them the WebSocket. When something is wrong with how they ask for it, this
// is the answer.
@(private)
begin_to_listen :: proc(front: ^Front, ctx: ^http.Ctx, who: Admitted, t: ^Turn) -> (out: Outcome, is_wrong: bool) {
	wish := live.wish_of(ctx)
	if out, is_wrong = wrong_wish(ctx, wish); is_wrong {
		return
	}
	l := new(Listener, store_allocator())
	begin_talk(&l.talk, front, ctx, who, t.id)
	l.wish = wish
	if t.route.input != nil {
		context.allocator = allocator_of(&l.own)
		l.input = copy_of(t.input, type_info_of(t.route.input))
	}
	if _, err := http.context_add(ctx, l); err != nil {
		forget(&l.talk)
		return no_room(), true
	}
	live.sit_down(&front.hub, &l.seat, room_of(t.route, t.input))
	return
}

// gets_socket gives a request its WebSocket when it wants one and its turn has succeeded. The answer is the first message
// then, and nothing else goes back: what a step has found out about the login stays with the connection.
@(private)
gets_socket :: proc(ctx: ^http.Ctx, t: ^Turn) -> bool {
	known := http.context_get(ctx, ^Listener)
	if known == nil {
		return false
	}
	l := known^
	if succeeded(t) {
		l.first = strings.clone(t.out.response, store_allocator()) // JSON, also where a GET has a bare text
		keep_what_was_found(&l.talk, t)
		if live.open(ctx, l.wish, &l.front.listeners, l) {
			when DEV {
				dev_leave()
			}
			if !t.app.quiet {
				request_line(t.now, t.id, "", t.route, 101, t.since, t.tries)
			}
			return true
		}
		delete(l.first, store_allocator())
		t.out = no_room()
	}
	live.stand_up(&l.seat)
	forget(&l.talk)
	return false
}

@(private = "file")
on_open :: proc(c: ^live.Connection) {
	l := (^Listener)(c.data)
	l.seat.c = c
	live.give(&l.seat, l.first)
	delete(l.first, store_allocator())
	l.first = ""
	look_later(l, l.who.made if has_look_up(l) else time_now())
}

@(private = "file")
on_no_message :: proc(c: ^live.Connection, _: ws.Opcode, _: []u8) {
	live.leave(c, ONLY_LISTENS)
	live.go_on(c)
}

@(private = "file")
on_end :: proc(c: ^live.Connection) {
	l := (^Listener)(c.data)
	nbio.remove(l.timer)
	live.stand_up(&l.seat)
	delete(l.first, store_allocator()) // when it never opened
	end_talk(&l.talk, c)
}

@(private = "file")
has_look_up :: proc(l: ^Listener) -> bool {
	return l.who.caller != nil && l.front.app.token.look_up != nil
}

// Looks says when somebody who listens is looked at again.
@(private)
Looks :: struct {
	usually:  Time, // when no @every says it
	at_least: Time, // for @every("0s")
	soon:     Time, // after nobody could say whether they may
	patience: Time, // with that
}

@(private)
USUAL_LOOKS :: Looks{5 * MINUTE, SECOND, MINUTE / 2, 5 * MINUTE}

// look_later sets the timer for the next look, counted from when they were last known to be allowed. When an app starts
// again, all of its clients come in the same second. So each of them has a time of its own, up to a fifth shorter.
@(private = "file")
look_later :: proc(l: ^Listener, since: Time) {
	r := l.who.route
	if l.who.caller == nil && len(r.before) == 0 {
		return // everybody may listen here, and that does not change
	}
	looks := &l.front.app.looks
	every := max(l.front.app.token.every, looks.at_least) if has_look_up(l) else looks.usually
	at := since + every - Time(rand.int63_max(i64(every) / 5))
	if l.who.caller != nil {
		at = min(at, l.who.ends)
	}
	set_timer(l, at - time_now())
}

@(private = "file")
set_timer :: proc(l: ^Listener, after: Time) {
	l.timer = nbio.timeout_poly(max(time.Duration(after) * time.Microsecond, 0), l, proc(_: ^nbio.Operation, l: ^Listener) {
		l.timer = nil
		live.hold(l.seat.c) // it does not end before the turn is over
		look(l)
	})
}

// look runs the turn again that has let somebody in: the step that looks up a login, the steps before the handler, and the
// handler. Nothing of it is saved, and nobody gets its answer. What is told meanwhile waits, and when it takes too long to
// find out, they get nothing more.
@(private = "file")
look :: proc(l: ^Listener) {
	when DEV {
		if !dev_enter(l.front, l, proc(_: ^Front, l: rawptr) {
			look((^Listener)(l))
		}) {
			return
		}
	}
	c, app := l.seat.c, l.front.app
	since, now := tick_now(), time_now()
	context.allocator = http.arena_allocator(&l.turn)
	context.temp_allocator = context.allocator
	if l.who.caller != nil {
		if _, holds := still_holds(app, &l.who, now); !holds {
			live.leave(c, LOGIN_IS_OVER)
			looked(l)
			return
		}
	}
	l.seat.waits = true
	turn := Turn {
		app    = app,
		route  = l.who.route,
		now    = now,
		id     = next_request(),
		since  = since,
		input  = copy_of(l.input, type_info_of(l.who.route.input)) if l.input != nil else l.input,
		caller = l.who.caller,
		is_old = has_look_up(l),
		by     = l.who.by,
		ends   = l.who.ends,
		stays  = true,
		memory = context.allocator,
		ctx    = l,
		over   = found_out,
	}
	if runs_here(&turn) {
		start(new_clone(turn))
		return
	}
	run_elsewhere(l.front, new_clone(Job{turn = turn, over = proc(job: ^Job) {
		memory := job.memory // the job is gone after this
		found_out(&job.turn)
		free_memory(&memory)
	}}))

	found_out :: proc(t: ^Turn) {
		l := (^Listener)(t.ctx)
		c := l.seat.c
		switch {
		case login_is_over(t):
			live.leave(c, LOGIN_IS_OVER)
		case succeeded(t):
			l.unsure = 0
			keep_what_was_found(&l.talk, t)
			live.give(&l.seat)
			look_later(l, t.now)
		case t.out.status < 500:
			live.leave(c, u16(FAILED + t.out.status))
		case:
			// This says nothing about them.
			if l.unsure == 0 {
				l.unsure = t.now
			}
			if t.now - l.unsure >= t.app.looks.patience {
				live.leave(c, UNSURE)
			} else {
				set_timer(l, t.app.looks.soon)
			}
		}
		looked(l)
	}

	looked :: proc(l: ^Listener) {
		when DEV {
			dev_leave()
		}
		http.arena_free_all(&l.turn)
		live.go_on(l.seat.c)
	}
}
