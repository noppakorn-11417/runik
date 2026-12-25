#+build !freestanding
package runik

import "core:fmt"
import http "http"
import "core:mem"
import "core:nbio"
import "core:net"
import "core:os"
@(require) import "core:strconv" // on Linux
import "core:strings"
import "core:sync"
import "core:sys/info"
import "core:thread"
import "core:time"
import tls "https"

@(private = "file")
no_h2_notice: sync.Once

// Https is one or more HTTPS ports of `serve`, with the files of its certificate.
@(private)
Https :: struct {
	port:             Maybe(int),
	certificate, key: string,
	extra_ports:      []int,
}

// memory_of_machine is what this program could take: the memory of the machine, or less where its container or service
// has a limit.
@(private)
memory_of_machine :: proc() -> int {
	total, _, _, _, ok := info.ram_stats()
	least := int(total) if ok else mem.Gigabyte
	when ODIN_OS == .Linux {
		limit :: proc(path: ..string) -> int {
			text, _ := os.read_entire_file(strings.concatenate(path, context.temp_allocator), context.temp_allocator)
			bytes, is_number := strconv.parse_int(strings.trim_space(string(text))) // "max" is none
			return bytes if is_number else max(int)
		}
		least = min(least, limit("/sys/fs/cgroup/memory/memory.limit_in_bytes")) // of cgroup v1
		groups, _ := os.read_entire_file("/proc/self/cgroup", context.temp_allocator)
		rest := string(groups)
		for line in strings.split_lines_iterator(&rest) {
			// In cgroup v2 a limit holds for every group below it, so all of them on the way up count.
			group := strings.trim_prefix(line, "0::")
			for len(group) < len(line) {
				least = min(least, limit("/sys/fs/cgroup", group, "/memory.max"))
				if group == "" {
					break
				}
				group = group[:strings.last_index_byte(group, '/')]
			}
		}
	}
	return least
}

// serve puts HTTP in front of an app, until somebody shuts the server down. It calls `opened` when it can
// be reached. Every request is a turn on the thread that brought it, and nothing there waits for anything.
// Without an address it answers on 127.0.0.1. With `https` the same threads answer HTTPS on another port of
// the same address.
@(private)
serve :: proc(app: ^App, address: net.Address, port: int, opened: proc(server: ^http.Server), https := Https{}, extra_ports: []int = nil) -> (problem: string) {
	front := Front {
		app     = app,
		waiting = make([dynamic]^Job),
	}
	defer delete(front.waiting)
	has_h2 := http.h2_load()
	if !has_h2 {
		sync.once_do(&no_h2_notice, proc() {
			fmt.eprintln("runik: libnghttp2 not found; serving HTTP/1.1 only")
		})
	}
	certificate: tls.Certificate
	defer tls.close(&certificate) // after the server is gone
	if _, ok := https.port.?; ok {
		if problem = tls.open(&certificate, https.certificate, https.key, h2 = has_h2); problem != "" {
			return
		}
	}
	// The threads of the server start with this context, so what core:http/server warns about comes out.
	context.logger = {log_of_server, nil, .Debug, {}}
	// A record has its lines in the order in which things happened, so one thread brings them.
	threads := 1 if app.tries else app.threads if app.threads > 0 else os.get_processor_core_count()
	server := http.server_make({
		address              = address,
		port                 = port,
		extra_ports          = extra_ports,
		thread_count         = threads,
		memory               = memory_of_machine() / 2 / threads,
		request_limits       = {max_size = 16 * mem.Kilobyte},
		handlers             = {http.body_parser, http.handler(&front, answer)},
		thread_initializer   = gather,
		thread_deinitializer = proc() {
			write_gathered()
			forget_encoders()
		},
		tls                  = certificate.provider,
		tls_port             = https.port,
		extra_tls_ports      = https.extra_ports,
	})
	socket: nbio.TCP_Socket // of ./dev, which hands it over to the next program
	when DEV {
		if socket, problem = dev_listen(&server, address, port); problem != "" {
			return
		}
	} else {
		if err := http.listen(&server); err != nil {
			if https_port, ok := https.port.?; ok {
				return fmt.aprintf("cannot listen on port %d and %d: %v", port, https_port, err)
			}
			return fmt.aprintf("cannot listen on port %d: %v", port, err)
		}
	}
	defer http.server_destroy(&server)
	if certificate.provider.vtable != nil {
		tls.watch(&certificate)
	}
	defer tls.stop_watching(&certificate) // while the event loop of this thread is there

	native: ^thread.Thread
	if app.sandbox.ready == nil {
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
	since, now, id := tick_now(), time_now(), next_request()
	if app.compress {
		http.context_add(ctx, accepted(ctx))
	}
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
	if app.sandbox.ready != nil || !(route.waits || route.stores && app.adapter != nil) {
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
	body, content := out.page, out.content
	if content == "" {
		if out.response == "" {
			http.respond(ctx)
			return
		}
		body, content = out.response, "application/json"
	}
	http.set_header(ctx, "Content-Type", content)
	http.respond_bytes(ctx, compress(ctx, transmute([]byte)body))
}
