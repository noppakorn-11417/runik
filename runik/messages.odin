#+build !freestanding
package runik

// The address of an operation with @messages is a WebSocket, and every message is a turn of the operation:
//
//	GET /teams/7/notes/search    asks for the WebSocket. Its path, its query and its login hold for every message
//	{"title":"egg"}              is a message, and has the rest of the input
//	[{"id":3001,"team":7,…}]     is the answer to it
//
// A message is to its turn what the body is to the turn of a request. So it goes through read_turn with the target of the
// request, and gets the answer that a POST with this body would get. It has the same steps, limits and lines in the log.
// The next message is read when this one has its answer, so the answers come in the order of the messages.

import "base:runtime"
import http "http"
import "core:strings"
import "core:time"
import "core:unicode/utf8"
import "live"
import "ws"

// Talk is one such WebSocket.
@(private)
Talk :: struct {
	front:   ^Front,
	id:      u64, // of the request that opened it
	target:  string, // of that request: its path and its query
	headers: [][2]string, // of it, as far as a message has them in its input
	who:     Admitted, // sends the messages, as far as this is known by now
	own:     Memory, // of the target and the headers
	login:   Memory, // of who.caller, which can change
	turn:    http.Arena, // the memory of a turn that has to wait. Between two messages there is none
	memory:  ^http.Arena, // of this turn: `turn`, or that of the thread when it is over before the thread goes on
	message: string, // that has no answer yet
	is_text: bool, // and what it came as
}

// The codes of a close frame that say what became of the login, or of a message: 4000 and the status that a request would
// have got.
@(private)
LOGIN_IS_OVER :: 4401
@(private)
FAILED :: 4000
@(private)
NO_BINARY :: 1003 // is of the protocol: this kind of message is not taken here

@(private)
address_of_talks :: proc(front: ^Front) -> live.Address {
	return {hub = &front.hub, on_message = on_message, on_end = on_end}
}

// connect gives a request the WebSocket that it asks for, after admit has let it in. The status is a 101 then, and that
// is on its way already. Otherwise this is an answer like any other.
@(private)
connect :: proc(front: ^Front, ctx: ^http.Ctx, who: Admitted, id: u64) -> Outcome {
	wish := live.wish_of(ctx)
	if wish.kind == .None {
		http.set_header(ctx, .Upgrade, "websocket")
		http.set_header(ctx, .Connection, "Upgrade")
		return no_websocket()
	}
	if out, is_wrong := wrong_wish(ctx, wish); is_wrong {
		return out
	}
	if problem := wrong_address(front.app, who.route, ctx.req.line.target, &ctx.req.headers); problem != "" {
		return refuse(400, "invalid", problem)
	}
	talk := new(Talk, store_allocator())
	begin_talk(talk, front, ctx, who, id)
	if !live.open(ctx, wish, &front.talks, talk) {
		forget(talk)
		return no_room()
	}
	return {status = 101}
}

// wrong_wish is the answer to somebody who asks for a WebSocket and does it wrong.
@(private)
wrong_wish :: proc(ctx: ^http.Ctx, wish: live.Wish) -> (out: Outcome, is_wrong: bool) {
	switch wish.kind {
	case .None, .Open:
		return {}, false
	case .Other_Version:
		http.set_header(ctx, .Sec_WebSocket_Version, "13")
		return refuse(426, "upgrade_required", wish.why), true
	case .Wrong:
		return refuse(400, "invalid", wish.why), true
	}
	unreachable()
}

@(private)
no_room :: proc() -> Outcome {
	return refuse(503, "unavailable", "there is no room for another WebSocket")
}

// begin_talk keeps what is needed of a request. Its own memory is gone when it has its answer.
@(private)
begin_talk :: proc(talk: ^Talk, front: ^Front, ctx: ^http.Ctx, who: Admitted, id: u64) {
	talk.front, talk.id, talk.who = front, id, who
	talk.turn = http.arena_make()
	talk.own.arena.minimum_block_size = SMALL
	{
		context.allocator = allocator_of(&talk.own)
		talk.target = strings.clone(ctx.req.line.target)
		if who.route.messages && who.route.reads {
			talk.headers = keep_headers(who.route, &ctx.req.headers)
		}
	}
	if who.caller != nil {
		keep_login(front.app, &talk.who, &talk.login, who.caller)
	}
}

// end_talk is for when its connection is over.
@(private)
end_talk :: proc(talk: ^Talk, c: ^live.Connection) {
	if !talk.front.app.quiet {
		talk_line(time_now(), talk.id, talk.who.route, c.code, live.open_for(c), c.received, c.sent)
	}
	forget(talk)
}

// keep_what_was_found takes over what the step with @every has found out in a turn: who is calling by now.
@(private)
keep_what_was_found :: proc(talk: ^Talk, t: ^Turn) {
	if t.renewed != nil {
		keep_login(t.app, &talk.who, &talk.login, t.renewed)
		talk.who.made, talk.who.is_old = t.now, false
	}
}

// no_websocket is for a request that does not ask for one, where there is nothing else.
@(private)
no_websocket :: proc() -> Outcome {
	return refuse(426, "upgrade_required", "this address is a WebSocket")
}

@(private = "file")
SMALL :: 256

// keep_login makes this the caller from now on, for whoever stays longer than one turn. `login` is where that lies.
@(private)
keep_login :: proc(app: ^App, who: ^Admitted, login: ^Memory, caller: rawptr) {
	fresh: Memory
	fresh.arena.minimum_block_size = SMALL
	{
		context.allocator = allocator_of(&fresh)
		who.caller = copy_of(caller, type_info_of(app.token.type))
	}
	free_memory(login)
	login^ = fresh
}

@(private)
forget :: proc(talk: ^Talk) {
	http.arena_destroy(&talk.turn)
	free_memory(&talk.login)
	free_memory(&talk.own)
	free(talk, store_allocator())
}

@(private = "file")
on_message :: proc(c: ^live.Connection, opcode: ws.Opcode, payload: []u8) {
	talk := (^Talk)(c.data)
	talk.is_text = opcode == .Text
	if !talk.is_text && !takes_bytes(talk.who.route) {
		live.leave(c, NO_BINARY)
		live.go_on(c)
		return
	}
	// The buffer is for the next connection as soon as this returns, and a turn that has to wait comes back later.
	comes_back := DEV || may_wait(talk.front.app, talk.who.route)
	talk.message = string(payload)
	talk.memory = http.arena_of_thread()
	if comes_back {
		talk.memory = &talk.turn
		talk.message = strings.clone(talk.message, http.arena_allocator(talk.memory))
	}
	answer_message(c)
	assert(comes_back || .Busy not_in c.flags, "a turn waits that should not, and its message is no longer there")

	takes_bytes :: proc(r: ^Route) -> bool {
		if r.whole < 0 {
			return false
		}
		fields := runtime.type_info_base(type_info_of(r.input)).variant.(^runtime.Type_Info_Struct)
		return body_kind(fields.types[r.whole]) == .Bytes
	}
}

@(private = "file")
answer_message :: proc(c: ^live.Connection) {
	talk := (^Talk)(c.data)
	front, who := talk.front, talk.who
	when DEV {
		if !dev_enter(front, c, proc(_: ^Front, c: rawptr) {
			answer_message((^live.Connection)(c))
		}) {
			return
		}
	}
	now, id := time_now() if DEV else time_it_came(), next_request()
	since: time.Tick // which is for the log, and for @atMost
	if !front.app.quiet || who.route.limit.times > 0 {
		since = tick_now()
	}
	context.allocator = http.arena_allocator(talk.memory)
	context.temp_allocator = context.allocator
	if who.caller != nil {
		holds: bool
		if who.is_old, holds = still_holds(front.app, &who, now); !holds {
			live.leave(c, LOGIN_IS_OVER)
			done(c)
			return
		}
	}
	turn := new(Turn)
	turn.app, turn.now, turn.id, turn.since = front.app, now, id, since
	turn.memory, turn.ctx, turn.over = context.allocator, c, answered
	fits := read_turn(turn, who, "GET", talk.target, talk.headers, talk.message)
	if fits {
		_, fits = count_turn(turn)
	}
	if !fits {
		answer_with(turn, c)
		return
	}
	if runs_here(turn) {
		start(turn)
		return
	}
	run_elsewhere(front, new_clone(Job{turn = turn^, over = proc(job: ^Job) {
		memory := job.memory // the job is gone after this
		context.allocator = allocator_of(&memory)
		answered(&job.turn)
		free_memory(&memory)
	}}))

	answered :: proc(t: ^Turn) {
		c := (^live.Connection)(t.ctx)
		keep_what_was_found((^Talk)(c.data), t)
		answer_with(t, c)
	}
}

// time_it_came is the time of the messages that are read at the moment. Those that came together have the same one, so nobody
// looks at the clock for each of them. How far the two clocks are apart is looked at once in a millisecond, because somebody
// can set the one on the wall.
@(private = "file")
time_it_came :: proc() -> Time {
	@(thread_local)
	apart, looked: i64
	came := live.came_at()
	if came - looked > i64(time.Millisecond) {
		apart = i64(time_now()) - live.now() / 1000
		looked = came
	}
	return Time(came / 1000 + apart)
}

// answer_with sends what became of a message. An answer that is a text or bytes has no place for a failure, so that one ends the
// connection. After this the turn is gone, and the next message can be here.
@(private = "file")
answer_with :: proc(t: ^Turn, c: ^live.Connection) {
	out := &t.out
	if !t.app.quiet {
		request_line(t.now, t.id, "", t.route, out.status, t.since, t.tries)
	}
	kind := Body.Json
	if t.route.data != nil {
		kind = body_kind(type_info_of(t.route.data))
	}
	switch {
	case login_is_over(t):
		live.leave(c, LOGIN_IS_OVER)
	case kind == .Json || out.status == 204:
		live.send(c, .Text, transmute([]u8)out.response)
	case out.status != 200:
		live.leave(c, u16(FAILED + out.status))
	case kind == .Text || (^Talk)(c.data).is_text && utf8.valid_string(out.page):
		live.send(c, .Text, transmute([]u8)out.page)
	case:
		live.send(c, .Binary, transmute([]u8)out.page)
	}
	done(c)
}

// done is where a message is over.
@(private = "file")
done :: proc(c: ^live.Connection) {
	when DEV {
		dev_leave()
	}
	talk := (^Talk)(c.data)
	if talk.memory == &talk.turn {
		http.arena_free_all(talk.memory)
	} else {
		http.arena_start_again(talk.memory)
	}
	live.go_on(c)
}

@(private = "file")
on_end :: proc(c: ^live.Connection) {
	end_talk((^Talk)(c.data), c)
}
