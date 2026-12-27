#+build !freestanding
package runik

// The end of a stream where its client is. What comes is cut into lines here and goes to one turn after the other, and what
// a turn has made goes out. See stream.odin for what a turn does with its piece.

import "base:runtime"
import "core:fmt"
import http "http"
import "core:mem"
import "core:os"
import "core:strings"

// Pipe is a Flow with a client at its end.
@(private = "file")
Pipe :: struct {
	using flow: Flow,
	front:      ^Front,
	ctx:        ^http.Ctx,
	who:        Admitted, // sends the request, as far as this is known by now
	login:      Memory, // of who.caller, once it was looked up again
	is_renewed: bool, // it was, and the client has not heard of that
	own:        http.Arena, // the memory of one turn
	piece:      http.Arena, // and of the lines that it gets
	counted:    int, // so much is not in these two, and the thread of the server counts it with them
	is_open:    bool, // the head of the answer is on its way
	is_over:    bool, // the client has its answer, or never gets the rest of it
	is_inside:  bool, // go_on starts a turn, which may be over at once
	done:       ^Turn, // that is over, and nobody has looked at it yet
	job:        ^Job, // of that turn, when it ran on another thread
	sent:       ^Sent_By_Now, // where go_on wants to know what became of the piece that it sends
}

@(private = "file")
Sent_By_Now :: enum u8 {
	Not_Yet,
	Yes,
	Never,
}

// before_body stands in front of the reader of bodies, in an app where an operation has a stream, or says how large a body
// may be.
@(private)
before_body :: proc(data: rawptr, ctx: ^http.Ctx, next: []http.Handler) {
	context.allocator = context.temp_allocator // the memory of the request
	front := (^Front)(data)
	app := front.app
	method := method_of(ctx)
	who: Admitted
	if known := http.context_get(ctx, Admitted); known != nil {
		who = known^
	} else {
		found: Found = ---
		who.route = find_route(app, method, ctx.req.line.target, &found)
	}
	r := who.route
	if r != nil && r.max_size > 0 {
		limits := http.context_add(ctx, http.DEFAULT_BODY_LIMITS)
		limits.max_size = r.max_size
		http.request_set_limits(&ctx.req, limits)
	}
	if r == nil || r.stream == .None {
		http.handle(next, ctx)
		return
	}

	turn := Turn { // of the request as such: it says what all of its turns get
		app    = app,
		now    = time_now(),
		id     = next_request(),
		since  = tick_now(),
		memory = context.allocator,
	}
	fits := read_turn(&turn, who, method, ctx.req.line.target, &ctx.req.headers, "")
	if r.varies != "" {
		http.headers_add(&ctx.res.headers, .Vary, r.varies)
	}
	if fits {
		seconds: int
		if seconds, fits = count_turn(&turn); seconds > 0 {
			http.set_header(ctx, .Retry_After, fmt.tprint(seconds))
		}
	}
	if !fits {
		if !app.quiet {
			request_line(turn.now, turn.id, "", r, turn.out.status, turn.since, 0)
		}
		respond(ctx, turn.out, turn.id)
		return
	}
	p := http.context_add(ctx, Pipe {
		front = front,
		ctx   = ctx,
		who   = who,
		own   = http.arena_make(),
		piece = http.arena_make(),
		flow  = {
			app   = app,
			route = r,
			input = turn.input,
			id    = turn.id,
			now   = turn.now,
			since = turn.since,
		},
	})
	open_flow(p)
	http.response_defer(ctx, p, end_pipe)
	if r.stream == .Out {
		go_on(p)
		return
	}
	http.body(ctx, proc(ctx: ^http.Ctx, piece: []byte, is_partial: bool) {
		p := http.context_get(ctx, Pipe)
		if !p.is_over {
			http.body_pause(ctx) // nothing more is read before all of this is saved
			p.text, p.is_end = piece, !is_partial
			go_on(p)
		}
	})
}

// go_on runs one turn after the other, until somebody has to be waited for: the database, or the client. A turn that waits for
// nothing is over before `start` comes back, so this is a loop. After it the pipe may be gone.
@(private = "file")
go_on :: proc(p: ^Pipe) {
	context.allocator = http.arena_allocator(&p.own)
	context.temp_allocator = context.allocator
	for {
		if p.done != nil && !after_turn(p) {
			return
		}
		if p.route.stream == .In && p.at == p.come.len && !read_more(p) {
			return
		}
		if !next_piece(p) {
			return
		}
	}
}

// read_more finds the next piece in what has come of the body. It says no when the client has to send more first, or has got its
// answer because a line is wrong. At the end there is nothing, and that is the last turn.
@(private = "file")
read_more :: proc(p: ^Pipe) -> (goes_on: bool) {
	http.arena_start_again(&p.piece)
	problem: string
	{
		context.allocator = http.arena_allocator(&p.piece)
		context.temp_allocator = context.allocator
		problem = read_on(p)
	}
	switch {
	case problem != "":
		answer_alone(p, refuse(400, "invalid", problem))
		return false
	case !has_room(p):
		answer_alone(p, no_room(p))
		return false
	case p.come.len == 0 && !p.is_end:
		http.body_resume(p.ctx) // this may find what is there already, and come back here
		return false
	}
	return true
}

// next_piece starts the next turn, and says whether it is over already.
@(private = "file")
next_piece :: proc(p: ^Pipe) -> (is_over: bool) {
	when DEV {
		if !dev_enter(p.front, p, proc(_: ^Front, p: rawptr) {go_on((^Pipe)(p))}) {
			return false
		}
	}
	who := &p.who
	if who.caller != nil {
		holds: bool
		if who.is_old, holds = still_holds(p.app, who, time_now()); !holds {
			when DEV {
				dev_leave()
			}
			if !p.is_open {
				is_sent_to_login(p.ctx, p.route, who.by) // which only adds what a 401 says about tokens, because this is no page
			}
			answer_alone(p, unauthenticated())
			return false
		}
	}
	t := next_turn(p)
	t.caller = who.caller if p.route.caller != nil else nil
	t.is_old, t.by, t.ends = who.is_old, who.by, who.ends
	t.ctx, t.over = p, turn_is_over
	if !runs_here(t) {
		run_elsewhere(p.front, new_clone(Job{turn = t^, over = proc(job: ^Job) {
			(^Pipe)(job.turn.ctx).job = job
			turn_is_over(&job.turn)
		}}))
		return false
	}
	p.is_inside = true
	start(t)
	p.is_inside = false
	return p.done != nil

	turn_is_over :: proc(t: ^Turn) {
		when DEV {
			dev_leave()
		}
		p := (^Pipe)(t.ctx)
		p.done = t
		if !p.is_inside {
			go_on(p)
		}
	}
}

// after_turn does what comes behind a turn. It says no when that was the last one, or when the client has to take what it has
// made first.
@(private = "file")
after_turn :: proc(p: ^Pipe) -> (goes_on: bool) {
	t := p.done
	p.done = nil
	if t.renewed != nil {
		keep_login(p.app, &p.who, &p.login, t.renewed)
		p.who.made, p.who.is_old, p.is_renewed = time_now(), false, true
	}
	is_out := p.route.stream == .Out
	switch settle(p, t) {
	case .Again:
	case .Goes_On:
		if is_out {
			page := strings.clone(t.out.page, allocator_of(&p.kept[p.which])) // next to the state that belongs to it
			if !has_room(p) {
				answer_alone(p, no_room(p))
				return false
			}
			open_answer(p, t)
			forget_turn(p)
			http.arena_free_all(&p.own)
			return send_piece(p, transmute([]byte)page)
		}
	case .Over:
		if is_out {
			open_answer(p, t)
			end_answer(p, t)
		} else {
			answer_with_turn(p, t)
		}
		return false
	case .Failed:
		if p.is_open {
			break_off(p, t.out.status)
		} else {
			answer_with_turn(p, t)
		}
		return false
	}
	forget_turn(p)
	return true
}

@(private = "file")
no_room :: proc(p: ^Pipe) -> Outcome {
	is_later := p.route.stream == .In && p.turns > 0
	return refuse(503, "unavailable", "there is no memory for this piece at the moment, so it is not saved. Those before it are" if is_later else "there is no memory for this at the moment")
}

// has_room has the thread count what this stream keeps for later besides its arenas: a line without its end, what the next turn
// gets, and the piece that is on its way. It says whether there is still room for that, as for a request.
@(private = "file")
has_room :: proc(p: ^Pipe) -> bool {
	keeps := cap(p.rest) + size_of_memory(&p.kept[0]) + size_of_memory(&p.kept[1])
	http.hold(keeps - p.counted)
	p.counted = keeps
	return http.has_room(keeps + http.arena_size(&p.own) + http.arena_size(&p.piece), has_begun = p.is_open || p.route.stream == .In && p.turns > 0)
}

@(private = "file")
forget_turn :: proc(p: ^Pipe) {
	if p.job != nil {
		memory := p.job.memory
		p.job = nil
		free_memory(&memory)
	}
	http.arena_start_again(&p.own)
}

// ---- what goes out

// open_answer begins an answer with the first turn, once that has succeeded.
@(private = "file")
open_answer :: proc(p: ^Pipe, t: ^Turn) {
	if p.is_open {
		return
	}
	context.allocator = http.temp_allocator(p.ctx)
	context.temp_allocator = context.allocator
	p.is_open = true
	set_headers(p.ctx, t)
	http.set_header(p.ctx, "Content-Type", content_of(p.route))
	p.ctx.res.status = http.Status(t.out.status)
}

@(private = "file")
send_piece :: proc(p: ^Pipe, piece: []byte) -> (goes_on: bool) {
	if !http.wants_body(p.ctx) {
		http.send_chunk(p.ctx, nil) // a HEAD hears what a GET would, and not that it is empty
		end_answer(p, nil)
		return false
	}
	sent := Sent_By_Now.Not_Yet
	p.sent = &sent
	http.send_chunk(p.ctx, {piece}, proc(ctx: ^http.Ctx, err: http.Send_Error) {
		p := http.context_get(ctx, Pipe)
		if p.sent != nil {
			p.sent^ = .Yes if err == nil else .Never
			p.sent = nil
		} else if err == nil {
			go_on(p)
		}
	})
	if sent == .Not_Yet {
		p.sent = nil // it is on its way, so the request is still there
	}
	return sent == .Yes
}

@(private = "file")
end_answer :: proc(p: ^Pipe, t: ^Turn) {
	p.is_over = true
	if p.app.record != nil {
		record_stream(p, t)
	}
	say(p, int(p.ctx.res.status))
	http.respond(p.ctx)
}

// break_off is for when the client has a part of the answer already. It never gets the end of it, and so it notices.
@(private = "file")
break_off :: proc(p: ^Pipe, status: int) {
	p.is_over = true
	if p.app.record != nil {
		record_stream(p, nil)
	}
	say(p, int(p.ctx.res.status), fmt.tprintf("it broke off with a %d", status))
	give_back(p)
	http.connection_break_off(p.ctx)
}

// give_back frees what a stream has when nothing of it is needed any more, but for its request. Its connection takes a while to
// end, and until then all of this would count for everybody who looks for room. When there is none, every stream would end, where
// one of them is enough.
@(private = "file")
give_back :: proc(p: ^Pipe) {
	forget_turn(p) // it lies in p.own
	free_memory(&p.kept[0])
	free_memory(&p.kept[1])
	delete(p.rest)
	p.rest = nil
	http.hold(-p.counted)
	p.counted = 0
	http.arena_free_all(&p.own)
	http.arena_free_all(&p.piece)
}

// answer_with_turn is for an answer like any other: that of the last turn, or of one that has failed.
@(private = "file")
answer_with_turn :: proc(p: ^Pipe, t: ^Turn) {
	context.allocator = http.temp_allocator(p.ctx)
	context.temp_allocator = context.allocator
	p.is_over = true
	if p.app.record != nil {
		record_stream(p, t)
	}
	if t.renewed == nil && p.is_renewed {
		t.renewed = p.who.caller
	}
	set_headers(p.ctx, t)
	say(p, t.out.status)
	respond(p.ctx, t.out, p.id)
}

// answer_alone answers without a turn, or breaks off what the client has already.
@(private = "file")
answer_alone :: proc(p: ^Pipe, out: Outcome) {
	if p.is_open {
		break_off(p, out.status)
		return
	}
	p.is_over = true
	if p.app.record != nil {
		record_stream(p, nil)
	}
	say(p, out.status)
	out := out
	out.response = strings.clone(out.response, http.temp_allocator(p.ctx)) // it lies in what goes back now
	give_back(p)
	respond(p.ctx, out, p.id)
}

// end_pipe is for when the request is over, whatever became of it.
@(private = "file")
end_pipe :: proc(ctx: ^http.Ctx, p: ^Pipe) {
	context.allocator = http.temp_allocator(ctx)
	context.temp_allocator = context.allocator
	if !p.is_over {
		// Without its body the server has answered by itself, or not at all.
		status := int(ctx.res.status)
		if status == 200 && !p.is_open {
			status = 0
		}
		if p.app.record != nil {
			record_stream(p, nil)
		}
		say(p, status, "the client went away" if status == 0 || status == 200 else "")
	}
	if p.has_store {
		p.has_store = false
		if next := next_in_line(p.app); next != nil {
			begin_later(next)
		}
	}
	if p.job != nil {
		free_memory(&p.job.memory) // the answer that was sent lay in there
	}
	http.arena_destroy(&p.own)
	http.arena_destroy(&p.piece)
	http.hold(-p.counted)
	close_flow(p)
	free_memory(&p.login)
}

// say writes the line of the request for the log. What became of its last piece stands behind it.
@(private = "file")
say :: proc(p: ^Pipe, status: int, how := "") {
	if p.app.quiet {
		return
	}
	behind := fmt.tprintf(", pieces: %d", p.turns)
	if how != "" {
		behind = fmt.tprintf("%s, and then %s", behind, how)
	}
	request_line(p.now, p.id, "", p.route, status, p.since, 0, behind)
}

// record_stream writes one line for all of the turns. A stream that did not come to its end is no line, because it depends on
// the network which of its pieces are saved. Then only its rows stand there, as rows that nobody has asked for.
@(private = "file")
record_stream :: proc(p: ^Pipe, t: ^Turn) {
	context.allocator = http.temp_allocator(p.ctx)
	context.temp_allocator = context.allocator
	line: string
	if t != nil && succeeded(t) {
		as_one_turn(p, t)
		input := new_value(request_type(p.route))
		mem.copy(input, p.input, request_type(p.route).size)
		if p.route.stream == .In {
			(^runtime.Raw_Slice)(uintptr(input) + p.route.stream_at)^ = p.body
		}
		text, _ := to_json({input, request_type(p.route).id})
		line = fmt.aprintf("%s\n", line_of(t, p.route, text))
	} else if len(p.writes) > 0 {
		now, _ := time_text(p.now)
		line = fmt.aprintf("# %s did not come to its end\n%s\t-\t-\t-\t-\t-\t%s\n", p.route.pattern, now, write_writes(p.writes[:]))
	}
	if line == "" {
		return
	}
	if _, err := os.write(p.app.record, transmute([]byte)line); err != nil {
		fmt.eprintln("runik: the record cannot be written:", err)
	}
}
