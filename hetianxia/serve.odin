package hetianxia

import "core:fmt"
import http "core:http/server"
import "core:nbio"
import "core:strings"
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
	fmt.printfln("http://127.0.0.1:%d", port)
	if err := http.listen_and_serve(&server); err != nil {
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
	job := Job{front, ctx, nil, http.method_string(ctx.req.line.method), ctx.req.line.target, string(body), {}}

	path, _, _ := strings.partition(job.target, "?")
	r, _ := match(front.app.routes[:], job.method, path)
	if r == nil || !r.writes || front.app.database.url == "" {
		job.out, _ = call(front.app, job.method, job.target, job.body)
		send(ctx, job.out)
		return
	}

	// This thread also carries the connections of other clients, so it must not wait for Postgres.
	for _ in thread.pool_pop_done(&front.writer) {}
	job.loop = nbio.current_thread_event_loop()
	thread.pool_add_task(&front.writer, front.writer.allocator, write_turn, http.context_add(ctx, job))
}

@(private)
write_turn :: proc(task: thread.Task) {
	job := (^Job)(task.data)
	context.allocator = http.temp_allocator(job.ctx)
	job.out, _ = call(job.front.app, job.method, job.target, job.body)
	nbio.next_tick_poly(job, proc(_: ^nbio.Operation, job: ^Job) {
		context.temp_allocator = http.temp_allocator(job.ctx)
		send(job.ctx, job.out)
	}, l = job.loop)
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
