#+build !freestanding
package hetianxia

import "core:fmt"
import http "core:http/server"
import "core:mem"
import "core:nbio"
import "core:strings"
import "core:sync"
import "core:terminal"
import "core:thread"

@(private)
Front :: struct {
	app:    ^App,
	writer: thread.Pool, // one thread, because one turn writes at a time
}

@(private)
Job :: struct {
	front:          ^Front,
	ctx:            ^http.Ctx,
	loop:           ^nbio.Event_Loop,
	method, target: string,
	body:           string,
	out:            Outcome,
	memory:         Memory, // of a turn that writes, a turn that reads uses that of the request
}

// serve puts HTTP in front of `call`.
@(private)
serve :: proc(app: ^App, port: int) -> (problem: string) {
	front := Front {
		app = app,
	}
	thread.pool_init(&front.writer, context.allocator, 1)
	thread.pool_start(&front.writer)
	defer thread.pool_destroy(&front.writer)
	defer thread.pool_finish(&front.writer)

	server := http.server_make({
		port     = port,
		handlers = {http.body_parser, http.handler(&front, answer)},
	})
	terminal.set_termination_handler(proc "contextless" (server: rawptr) -> bool {
		return http.shutdown_async((^http.Server)(server))
	}, &server)
	if err := http.listen(&server); err != nil {
		return fmt.aprintf("cannot listen on port %d: %v", port, err)
	}
	defer http.server_destroy(&server)
	fmt.printfln("http://127.0.0.1:%d", port)
	if err := http.serve(&server); err != nil {
		return fmt.aprintf("%v", err)
	}
	return ""
}

@(private)
answer :: proc(data: rawptr, ctx: ^http.Ctx) {
	// The server frees this memory once the response is sent, which is exactly how long a turn lives.
	context.allocator = context.temp_allocator

	front := (^Front)(data)
	body, ok := http.body_parser_collect(ctx)
	if !ok {
		send(ctx, refuse(400, "invalid", "the body cannot be read"))
		return
	}
	job := Job {
		front  = front,
		ctx    = ctx,
		// The server leaves out the body of the answer to a HEAD itself.
		method = "GET" if ctx.req.line.method == .Head else http.method_string(ctx.req.line.method),
		target = ctx.req.line.target,
		body   = string(body),
	}

	path, _, _ := strings.partition(job.target, "?")
	r, _ := match(front.app.routes[:], job.method, path)
	if r == nil || !r.writes {
		run_job(&job)
		send(ctx, job.out)
		return
	}

	// This thread also carries the connections of other clients, so it must not wait for its turn to write.
	for _ in thread.pool_pop_done(&front.writer) {}
	job.loop = nbio.current_thread_event_loop()
	thread.pool_add_task(&front.writer, front.writer.allocator, write_turn, http.context_add(ctx, job))
}

// write_turn does not use the memory of the request. The server keeps that for the next request on the same
// thread, and this is another thread: what it added would never be used again, and pile up with every write.
@(private)
write_turn :: proc(task: thread.Task) {
	job := (^Job)(task.data)
	job.memory.arena.minimum_block_size = 16 * mem.Kilobyte
	context.allocator = allocator_of(&job.memory)
	run_job(job)
	nbio.next_tick_poly(job, proc(_: ^nbio.Operation, job: ^Job) {
		context.temp_allocator = http.temp_allocator(job.ctx)
		// The copy is made here, on the thread of the server, for the same reason.
		out := Outcome {
			status   = job.out.status,
			response = strings.clone(job.out.response, context.temp_allocator),
		}
		free_memory(&job.memory)
		send(job.ctx, out)
	}, l = job.loop)
}

@(private)
run_job :: proc(job: ^Job) {
	r: ^Route
	job.out, r = call(job.front.app, job.method, job.target, job.body)
	switch {
	case job.out.fault != "":
		// The client only learns that the handler failed. Whoever runs the app gets the reason, and the
		// line of the journal with this time has the request.
		now, _ := time_text(job.out.now)
		fmt.eprintfln("hetianxia: %s %s: %s", now, r.pattern, job.out.fault)
	case job.out.strain > 50 && !sync.atomic_exchange(&r.strained, true):
		// Tests have little data, and tables grow. Somebody should know before it starts to fail.
		now, _ := time_text(job.out.now)
		fmt.eprintfln("hetianxia: %s %s: this request used %d%% of what a handler may use, and at 100%% it fails. It should ask for less at once", now, r.pattern, job.out.strain)
	}
}

@(private)
send :: proc(ctx: ^http.Ctx, out: Outcome) {
	ctx.res.status = http.Status(out.status)
	if out.allow != "" {
		http.set_header(ctx, "Allow", out.allow)
	}
	if out.response == "" {
		http.respond(ctx)
		return
	}
	http.set_header(ctx, "Content-Type", "application/json")
	http.respond_bytes(ctx, transmute([]byte)out.response)
}
