#+build !freestanding
package runik

import "core:fmt"
import http "core:http/server"
import "core:mem"
import "core:nbio"
import "core:net"
import "core:strings"
import "core:sync"
import "core:sys/posix"
import "core:thread"
import "core:time"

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
	// The threads of the server start with this context, so what core:http/server warns about comes out.
	context.logger = {log_of_server, nil, .Debug, {}}
	server := http.server_make({
		address              = address,
		port                 = port,
		// A record has its lines in the order in which things happened, so one thread brings them.
		thread_count         = 1 if app.tries else app.threads,
		handlers             = {http.body_parser, http.handler(&front, answer)},
		thread_initializer   = gather,
		thread_deinitializer = write_gathered,
	})
	socket: net.TCP_Socket
	when DEV {
		socket, problem = dev_listen(address, port) // ./dev hands it over to the next program
	} else {
		socket, problem = listen_on(address, port)
	}
	if problem != "" {
		return
	}
	when !DEV {
		defer net.close(socket)
	}
	server.endpoint, _ = net.bound_endpoint(socket)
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
	when DEV {
		dev_watch(app, &server)
	}
	opened(&server)
	gather()
	defer write_gathered()
	if err := http.serve(&server, socket); err != nil {
		return fmt.aprintf("%v", err)
	}
	return ""
}

// listen_on opens a port. What a server that was just stopped has left of its connections does not keep the next one
// from its port: that is Reuse_Address. It gets a b32, because core:net of dev-2026-12a takes a byte of a pointer for
// the value of a bool, and that is zero in one start of sixteen.
@(private)
listen_on :: proc(address: net.Address, port: int) -> (socket: net.TCP_Socket, problem: string) {
	open :: proc(endpoint: net.Endpoint) -> (socket: net.TCP_Socket, err: net.Network_Error) {
		created := net.create_socket(net.family_from_endpoint(endpoint), .TCP) or_return
		socket = created.(net.TCP_Socket)
		net.set_option(socket, .Reuse_Address, b32(true)) or_return
		net.bind(socket, endpoint) or_return
		if posix.listen(posix.FD(socket), 1000) != .OK {
			return socket, net.Listen_Error.Unknown
		}
		net.set_blocking(socket, false) or_return
		return
	}
	err: net.Network_Error
	if socket, err = open({address if address != nil else net.IP4_Loopback, port}); err != nil {
		if socket != {} {
			net.close(socket)
		}
		return {}, fmt.aprintf("cannot listen on port %d: %v", port, err)
	}
	return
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
	when DEV {
		if !dev_enter(front, ctx) {
			return // it is answered when the app has taken over a change
		}
	}
	since, now, id := time.tick_now(), time_now(), next_request()
	// The server leaves out the body of the answer to a HEAD itself.
	method := "GET" if ctx.req.line.method == .Head else http.method_string(ctx.req.line.method)
	body, ok := http.body_parser_collect(ctx)
	if !ok {
		refused(app, ctx, refuse(400, "invalid", "the body cannot be read"), now, id, method, nil, since)
		return
	}
	route, input, out, fits := read_request(app, method, ctx.req.line.target, string(body))
	if !fits {
		if out.status == 404 && answer_with_file(app, ctx) {
			when DEV {
				dev_leave()
			}
			if !app.quiet {
				request_line(now, id, method, nil, int(ctx.res.status), since, 0)
			}
			return
		}
		refused(app, ctx, out, now, id, method, route, since)
		return
	}
	turn := Turn {
		app    = app,
		route  = route,
		now    = now,
		id     = id,
		since  = since,
		input  = input,
		memory = context.allocator,
		ctx    = ctx,
		over = proc(t: ^Turn) {
			ctx := (^http.Ctx)(t.ctx)
			context.temp_allocator = http.temp_allocator(ctx)
			if !t.app.quiet {
				request_line(t.now, t.id, "", t.route, t.out.status, t.since, t.tries)
			}
			send(ctx, t.out, t.id) // after this the turn may be gone
		},
	}
	if app.sandbox.ready != nil || !route.stores || app.adapter == nil {
		start(http.context_add(ctx, turn))
		return
	}
	// This thread also carries the connections of other clients, so it must not wait inside a handler.
	turn.over = nil // run_native answers on this thread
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
					content  = job.turn.out.content,
				}
				free_memory(&job.memory)
				t := &job.turn
				if !t.app.quiet {
					request_line(t.now, t.id, "", t.route, t.out.status, t.since, t.tries)
				}
				send(job.ctx, out, t.id)
			}, l = job.loop)
		}
	}
}

// refused answers a request that reached no handler.
@(private = "file")
refused :: proc(app: ^App, ctx: ^http.Ctx, out: Outcome, now: Time, id: u64, method: string, r: ^Route, since: time.Tick) {
	send(ctx, out, id)
	if !app.quiet {
		request_line(now, id, method, r, out.status, since, 0)
	}
}

// send gives a 500 and a 503 the id of the request, so that whoever sees one can say which it was.
@(private)
send :: proc(ctx: ^http.Ctx, out: Outcome, id: u64) {
	when DEV {
		dev_leave()
	}
	ctx.res.status = http.Status(out.status)
	if out.status == 500 || out.status == 503 {
		http.set_header(ctx, "X-Request-Id", request_id(id))
	}
	if out.allow != "" {
		http.set_header(ctx, "Allow", out.allow)
	}
	if out.content != "" {
		http.set_header(ctx, "Content-Type", out.content)
		http.respond_bytes(ctx, transmute([]byte)out.page)
		return
	}
	if out.response == "" {
		http.respond(ctx)
		return
	}
	http.set_header(ctx, "Content-Type", "application/json")
	http.respond_bytes(ctx, transmute([]byte)out.response)
}
