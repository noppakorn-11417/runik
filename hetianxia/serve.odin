#+build !freestanding
package hetianxia

import "core:fmt"
import http "core:http/server"
import "core:mem"
import "core:nbio"
import "core:strings"
import "core:sync"
import "core:thread"

@(private)
Front :: struct {
	app:      ^App,
	lock:     sync.Mutex, // of the rest
	arrived:  sync.Cond,
	waiting:  [dynamic]^Job, // to be written
	is_over:  bool,
}

// Job is a request that has to wait for its turn to write.
@(private)
Job :: struct {
	asked:  Asked,
	ctx:    ^http.Ctx,
	loop:   ^nbio.Event_Loop, // of the thread that answers
	memory: Memory,
}

// serve puts HTTP in front of an app, until somebody shuts the server down. It calls `opened` when it can
// be reached.
@(private)
serve :: proc(app: ^App, port: int, opened: proc(server: ^http.Server)) -> (problem: string) {
	front := Front {
		app     = app,
		waiting = make([dynamic]^Job),
	}
	defer delete(front.waiting)
	server := http.server_make({
		port     = port,
		handlers = {http.body_parser, http.handler(&front, answer)},
	})
	if err := http.listen(&server); err != nil {
		return fmt.aprintf("cannot listen on port %d: %v", port, err)
	}
	defer http.server_destroy(&server)

	writer := thread.create_and_start_with_poly_data(&front, write_what_waits)
	defer thread.destroy(writer) // which waits for it to end
	defer {
		sync.guard(&front.lock)
		front.is_over = true
		sync.cond_signal(&front.arrived)
	}
	opened(&server)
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
	// The server leaves out the body of the answer to a HEAD itself.
	method := "GET" if ctx.req.line.method == .Head else http.method_string(ctx.req.line.method)
	asked, fits := read_request(front.app, method, ctx.req.line.target, string(body))
	if !fits || !asked.route.writes {
		if fits {
			read_turn(front.app, &asked)
			report(asked)
		}
		send(ctx, asked.out)
		return
	}

	// This thread also carries the connections of other clients, so it must not wait for its turn to write.
	job := http.context_add(ctx, Job{asked = asked, ctx = ctx, loop = nbio.current_thread_event_loop()})
	sync.guard(&front.lock)
	append(&front.waiting, job)
	sync.cond_signal(&front.arrived)
}

// write_what_waits is a thread of its own, because one turn writes at a time. While it saves, more requests
// arrive, and those are saved together the next time. A request that comes alone does not wait for others.
//
// A turn does not use the memory of its request. The server keeps that for the next request on the same
// thread, and this is another thread: what it added would never be used again, and pile up with every write.
@(private)
write_what_waits :: proc(front: ^Front) {
	// This list and front.waiting change places every time. Both are made up front, because a request adds to
	// them, and a list without an allocator would take the memory of that request.
	jobs := make([dynamic]^Job)
	asked := make([dynamic]^Asked)
	scratch: Memory
	defer delete(jobs)
	defer delete(asked)
	defer free_memory(&scratch)
	for {
		clear(&jobs)
		clear(&asked)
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
			job.asked.memory = allocator_of(&job.memory)
			append(&asked, &job.asked)
		}
		for answered := 0; answered < len(jobs); {
			done: int
			{
				context.allocator = allocator_of(&scratch)
				done = write_turns(front.app, asked[answered:])
				empty_memory(&scratch)
			}
			for job in jobs[answered:][:done] {
				report(job.asked)
				nbio.next_tick_poly(job, proc(_: ^nbio.Operation, job: ^Job) {
					context.temp_allocator = http.temp_allocator(job.ctx)
					// The copy is made here, on the thread of the server, for the same reason.
					out := Outcome {
						status   = job.asked.out.status,
						response = strings.clone(job.asked.out.response, context.temp_allocator),
					}
					free_memory(&job.memory)
					send(job.ctx, out)
				}, l = job.loop)
			}
			answered += done
		}
	}
}

@(private)
report :: proc(asked: Asked) {
	switch out := asked.out; {
	case out.fault != "":
		// The client only learns that the handler failed. Whoever runs the app gets the reason, and the
		// line of the journal with this time has the request.
		now, _ := time_text(out.now)
		fmt.eprintfln("hetianxia: %s %s: %s", now, asked.route.pattern, out.fault)
	case out.strain > 50 && !sync.atomic_exchange(&asked.route.strained, true):
		// Tests have little data, and tables grow. Somebody should know before it starts to fail.
		now, _ := time_text(out.now)
		fmt.eprintfln("hetianxia: %s %s: this request used %d%% of what a handler may use, and at 100%% it fails. It should ask for less at once", now, asked.route.pattern, out.strain)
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
