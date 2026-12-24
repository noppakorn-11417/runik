#+build !freestanding
package runik

import "core:fmt"
import http "core:http/server"
import "core:mem"
import "core:nbio"
import "core:net"
import "core:strings"
import "core:sync"
import "core:thread"

// serve puts HTTP in front of an app, until somebody shuts the server down. It calls `opened` when it can
// be reached. Every request is a turn on the thread that brought it, and nothing there waits for anything.
// Without an address it answers on 127.0.0.1.
@(private)
serve :: proc(app: ^App, address: net.Address, port: int, opened: proc(server: ^http.Server)) -> (problem: string) {
	front := Front {
		app     = app,
		waiting = make([dynamic]^Job),
	}
	defer delete(front.waiting)
	server := http.server_make({
		address      = address,
		port         = port,
		// A record has its lines in the order in which things happened, so one thread brings them.
		thread_count = 1 if app.tries else app.threads,
		handlers     = {http.body_parser, http.handler(&front, answer)},
	})
	if err := http.listen(&server); err != nil {
		return fmt.aprintf("cannot listen on port %d: %v", port, err)
	}
	defer http.server_destroy(&server)

	native: ^thread.Thread
	if app.sandbox.ready == nil && app.adapter != nil {
		native = thread.create_and_start_with_poly_data(&front, run_native)
	}
	defer if native != nil {
		{
			sync.guard(&front.lock)
			front.is_over = true
			sync.cond_signal(&front.arrived)
		}
		thread.destroy(native) // which waits for it to end
	}
	opened(&server)
	if err := http.serve(&server); err != nil {
		return fmt.aprintf("%v", err)
	}
	return ""
}

@(private)
Front :: struct {
	app:     ^App,
	lock:    sync.Mutex, // of the rest
	arrived: sync.Cond,
	waiting: [dynamic]^Job, // for run_native
	is_over: bool,
}

// Job is a turn whose handler runs in this program, on the thread of run_native.
@(private)
Job :: struct {
	turn:   Turn,
	ctx:    ^http.Ctx,
	loop:   ^nbio.Event_Loop, // of the thread that answers
	memory: Memory,
}

@(private)
answer :: proc(data: rawptr, ctx: ^http.Ctx) {
	// The server frees this memory once the response is sent, which is exactly how long a turn lives.
	context.allocator = context.temp_allocator

	front := (^Front)(data)
	app := front.app
	body, ok := http.body_parser_collect(ctx)
	if !ok {
		send(ctx, refuse(400, "invalid", "the body cannot be read"))
		return
	}
	// The server leaves out the body of the answer to a HEAD itself.
	method := "GET" if ctx.req.line.method == .Head else http.method_string(ctx.req.line.method)
	route, input, out, fits := read_request(app, method, ctx.req.line.target, string(body))
	if !fits {
		send(ctx, out)
		return
	}
	turn := Turn {
		app    = app,
		route  = route,
		now    = time_now(),
		input  = input,
		memory = context.allocator,
		ctx    = ctx,
		over = proc(t: ^Turn) {
			ctx := (^http.Ctx)(t.ctx)
			context.temp_allocator = http.temp_allocator(ctx)
			send(ctx, t.out)
		},
	}
	if app.sandbox.ready != nil || !route.stores || app.adapter == nil {
		start(http.context_add(ctx, turn))
		return
	}
	// This thread also carries the connections of other clients, so it must not wait inside a handler.
	job := http.context_add(ctx, Job{turn = turn, ctx = ctx, loop = nbio.current_thread_event_loop()})
	sync.guard(&front.lock)
	append(&front.waiting, job)
	sync.cond_signal(&front.arrived)
}

// run_native is a thread of its own for handlers that run in this program. Such a handler waits for each
// answer inside its question, and the thread of the server has other clients to look after meanwhile. The
// turns go one after the other: this is for finding mistakes, not for speed.
//
// A turn does not use the memory of its request. The server keeps that for the next request on its own
// thread, and what this thread added would never be used again.
@(private)
run_native :: proc(front: ^Front) {
	if err := nbio.acquire_thread_event_loop(); err != nil {
		fmt.eprintln("runik: the thread for handlers in this program gets no event loop:", err)
		return
	}
	defer nbio.release_thread_event_loop()
	jobs := make([dynamic]^Job)
	defer delete(jobs)
	for {
		clear(&jobs)
		{
			sync.guard(&front.lock)
			for len(front.waiting) == 0 {
				if front.is_over {
					return
				}
				sync.cond_wait(&front.arrived, &front.lock)
			}
			jobs, front.waiting = front.waiting, jobs
		}
		for job in jobs {
			job.memory.arena.minimum_block_size = 16 * mem.Kilobyte
			job.turn.memory = allocator_of(&job.memory)
			play(&job.turn)
			nbio.next_tick_poly(job, proc(_: ^nbio.Operation, job: ^Job) {
				context.temp_allocator = http.temp_allocator(job.ctx)
				// The copy is made here, on the thread of the server, for the same reason.
				out := Outcome {
					status   = job.turn.out.status,
					response = strings.clone(job.turn.out.response, context.temp_allocator),
					page     = strings.clone(job.turn.out.page, context.temp_allocator),
				}
				free_memory(&job.memory)
				send(job.ctx, out)
			}, l = job.loop)
		}
	}
}

@(private)
report :: proc(t: ^Turn) {
	switch out := t.out; {
	case out.fault != "":
		// The client only learns that the handler failed. Whoever runs the app gets the reason, and a record
		// has the request.
		if t.at == "" {
			now, _ := time_text(t.now)
			fmt.eprintfln("runik: %s %s: %s", now, t.route.pattern, out.fault)
		}
	case out.strain > 50 && !sync.atomic_exchange(&t.route.strained, true):
		// Tests have little data, and tables grow. Somebody should know before it starts to fail.
		now, _ := time_text(t.now)
		fmt.eprintfln("runik: %s %s: this request used %d%% of what a handler may use, and at 100%% it fails. It should read fewer rows, or ask fewer questions one after the other", now, t.route.pattern, out.strain)
	}
}

@(private)
send :: proc(ctx: ^http.Ctx, out: Outcome) {
	ctx.res.status = http.Status(out.status)
	if out.allow != "" {
		http.set_header(ctx, "Allow", out.allow)
	}
	body := out.page if out.page != "" else out.response
	if body == "" {
		http.respond(ctx)
		return
	}
	http.set_header(ctx, "Content-Type", "text/html; charset=utf-8" if out.page != "" else "application/json")
	http.respond_bytes(ctx, transmute([]byte)body)
}
