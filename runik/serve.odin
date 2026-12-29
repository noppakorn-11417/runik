#+build !freestanding
package runik

import "base:runtime"
import "core:fmt"
import http "http"
import "core:mem"
import "core:nbio"
import "core:net"
import "core:os"
@(require) import "core:strconv" // on Linux
import "core:strings"
import "core:sync"
import "core:sys/posix"
import "core:sys/info"
import "core:thread"
import "core:time"
import tls "https"
import "live"

// Https is a second port of `serve`, with the files of its certificate.
@(private)
Https :: struct {
	port:             Maybe(int),
	certificate, key: string,
}

// memory_of_machine is what this program could take: the memory of the machine, or less where its container or service
// has a limit. After that `stats` is the file in which the kernel says what the group with that limit has in use.
@(private)
memory_of_machine :: proc() -> int {
	@(static) once: sync.Once
	@(static) memory: int
	sync.once_do(&once, proc() {memory, stats = look_for_memory()}) // some tests open several servers at the same moment
	return memory
}

@(private = "file")
look_for_memory :: proc() -> (least: int, stats: string) {
	total, _, _, _, ok := info.ram_stats()
	least = int(total) if ok else mem.Gigabyte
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
				if most := limit("/sys/fs/cgroup", group, "/memory.max"); most < least {
					least = most
					stats = strings.concatenate({"/sys/fs/cgroup", group, "/memory.stat"}, context.temp_allocator)
				}
				if group == "" {
					break
				}
				group = group[:strings.last_index_byte(group, '/')]
			}
		}
	}
	return least, strings.clone(stats, runtime.heap_allocator())
}

@(private = "file")
stats: string

// kept_by_kernel is how much memory the kernel has in use for sockets: those of the group with the limit, or else all that
// use TCP on this machine.
@(private = "file")
kept_by_kernel :: proc() -> int {
	context.allocator = context.temp_allocator
	number_behind :: proc(path: string, words: ..string) -> (number: int, ok: bool) {
		text := os.read_entire_file(path, context.allocator) or_else nil
		rest := string(text)
		for word in words {
			at := strings.index(rest, word)
			if at < 0 {
				return
			}
			rest = rest[at + len(word):]
		}
		end := strings.index_byte(rest, '\n')
		return strconv.parse_int(rest[:end] if end >= 0 else rest)
	}
	if bytes, ok := number_behind(stats, "\nsock "); ok {
		return bytes
	}
	pages, _ := number_behind("/proc/net/sockstat", "\nTCP:", " mem ")
	return pages * int(posix.sysconf(._PAGESIZE))
}

// serve puts HTTP in front of an app, until `end_serving`. It calls `opened` when it can be reached. Every request is a turn
// on the thread that brought it, and nothing there waits for anything. Without an address it answers on 127.0.0.1. With
// `https` the same threads answer HTTPS on another port of the same address.
@(private)
serve :: proc(app: ^App, address: net.Address, port: int, opened: proc(s: ^Served), https := Https{}, token_keys := "") -> (problem: string) {
	front := Front {
		app     = app,
		waiting = make([dynamic]^Job),
		hub     = live.make_hub(),
	}
	defer delete(front.waiting)
	front.talks, front.listeners = address_of_talks(&front), address_of_listeners(&front)
	app.hub = &front.hub
	if app.looks == {} {
		app.looks = USUAL_LOOKS
	}
	defer {
		app.hub = nil
		live.close_hub(&front.hub)
	}
	key_file := Key_File {
		app  = app,
		path = token_keys,
	}
	if app.token.type != nil {
		if problem = open_keys(&key_file); problem != "" {
			return
		}
	}
	line := make([dynamic]http.Handler, 0, 4) // what a request goes through
	defer delete(line)
	if app.token.type != nil || len(app.origins) > 0 {
		append(&line, http.handler(&front, admit))
	}
	for r in app.routes {
		if r.stream != .None || r.max_size > 0 {
			append(&line, http.handler(&front, before_body))
			break
		}
	}
	append(&line, http.body_parser, http.handler(&front, answer))
	certificate: tls.Certificate
	defer tls.close(&certificate) // after the server is gone
	if _, ok := https.port.?; ok {
		if problem = tls.open(&certificate, https.certificate, https.key); problem != "" {
			return
		}
	}
	// The threads of the server start with this context, so what that warns about comes out.
	context.logger = {log_of_server, nil, .Debug, {}}
	context.user_ptr = app // for the end of each of them
	// A record has its lines in the order in which things happened, so one thread brings them.
	threads := 1 if app.tries else app.threads if app.threads > 0 else os.get_processor_core_count()
	server := http.server_make({
		address              = address,
		port                 = port,
		thread_count         = threads,
		memory               = memory_of_machine() / 2 / threads,
		kept_by_kernel       = kept_by_kernel when ODIN_OS == .Linux else nil,

		let_go_of_the_heaviest = live.let_go_of_the_heaviest,
		request_limits       = {max_size = 16 * mem.Kilobyte},
		handlers             = line[:],
		thread_initializer   = gather,
		thread_closing       = live.leave_all,
		thread_deinitializer = proc() {
			write_gathered()
			forget_encoders()
			leave_thread((^App)(context.user_ptr))
			live.forget_all() // after the last tick of this thread, which may still have found something that was told
		},
		tls                  = certificate.provider,
		tls_port             = https.port,
	})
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
	if IN_FRONT && !app.alone {
		// Its body is there when a visit comes, and before that `is_visit` has looked at it.
		visits := make([dynamic]http.Handler, 0, 2)
		defer delete(visits)
		if app.token.type != nil || len(app.origins) > 0 {
			append(&visits, http.handler(&front, admit))
		}
		append(&visits, http.handler(&front, answer))
		return serve_with_host(app, &server, address, port, visits[:], &certificate, &key_file, opened)
	}

	socket: nbio.TCP_Socket // of ./dev, which hands it over to the next program
	when DEV {
		if socket, problem = dev_listen(&server, address, port); problem != "" {
			return
		}
		// http.listen does this. The keys are watched on it.
		if err := nbio.acquire_thread_event_loop(); err != nil {
			return fmt.aprintf("this thread gets no event loop: %v", err)
		}
	} else {
		if err := http.listen(&server); err != nil {
			if https_port, ok := https.port.?; ok {
				return fmt.aprintf("cannot listen on port %d and %d: %v", port, https_port, err)
			}
			return fmt.aprintf("cannot listen on port %d: %v", port, err)
		}
	}
	defer if DEV {
		nbio.release_thread_event_loop()
	}
	defer http.server_destroy(&server)
	if certificate.provider.vtable != nil {
		tls.watch(&certificate)
	}
	defer tls.stop_watching(&certificate) // while the event loop of this thread is there
	if app.token.type != nil {
		watch_keys(&key_file)
	}
	defer stop_watching_keys(&key_file)
	when DEV {
		dev_watch(app, &server)
	}
	served := Served {
		endpoint     = server.endpoint,
		tls_endpoint = server.tls_endpoint,
		guest        = &server,
	}
	opened(&served)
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
	hub:     live.Hub, // of all WebSockets
	talks:   live.Address, // of those with @messages, see messages.odin
	listeners: live.Address, // of those who go on listening, see listen.odin
}

// Job is a turn whose handler runs in this program, on the thread of run_native.
@(private)
Job :: struct {
	turn:   Turn,
	loop:   ^nbio.Event_Loop, // of the thread that answers
	memory: Memory, // of the turn. `over` frees it
	over:   proc(job: ^Job), // is called on that thread
}

@(private)
answer :: proc(data: rawptr, ctx: ^http.Ctx) {
	// The server frees this memory once the response is sent, which is exactly how long a turn lives.
	context.allocator = context.temp_allocator

	front := (^Front)(data)
	app := front.app
	when DEV {
		if !dev_enter(front, ctx, proc(front: ^Front, ctx: rawptr) {
			context.temp_allocator = http.temp_allocator((^http.Ctx)(ctx))
			answer(front, (^http.Ctx)(ctx))
		}) {
			return // it is answered when the app has taken over a change
		}
	}
	since, now, id := tick_now(), time_now(), next_request()
	if app.compress {
		http.context_add(ctx, accepted(ctx))
	}
	method := method_of(ctx)
	admitted: Admitted
	known := http.context_get(ctx, Admitted)
	if known != nil {
		admitted = known^
	}
	body: []byte
	if known == nil || admitted.route != nil { // otherwise nobody has read it, see admit
		ok: bool
		if body, ok = http.body_parser_collect(ctx); !ok {
			refused(app, ctx, refuse(400, "invalid", "the body cannot be read"), now, id, method, nil, since)
			return
		}
	}
	if admitted.caller != nil && len(body) > 0 {
		// It may have taken hours to come, and the login can be over since then.
		holds: bool
		if admitted.is_old, holds = still_holds(app, &admitted, now); !holds {
			refused(app, ctx, {status = 303} if is_sent_to_login(ctx, admitted.route, admitted.by) else unauthenticated(), now, id, method, admitted.route, since)
			return
		}
	}
	if admitted.route != nil && admitted.route.messages {
		if out := connect(front, ctx, admitted, id); out.status != 101 {
			refused(app, ctx, out, now, id, method, admitted.route, since)
			return
		}
		when DEV {
			dev_leave() // the app can change while a WebSocket is open, but not while a message of it is answered
		}
		if !app.quiet {
			request_line(now, id, method, admitted.route, 101, since, 0)
		}
		return
	}
	turn := Turn {
		app    = app,
		now    = now,
		id     = id,
		since  = since,
		memory = context.allocator,
		ctx    = ctx,
		over   = answered,
	}
	fits := read_turn(&turn, admitted, method, ctx.req.line.target, &ctx.req.headers, string(body))
	if known == nil && turn.route != nil && (turn.route.messages || turn.route.hears != nil && live.is_wanted(ctx)) {
		// Nobody stands in front of an app without logins. Who wants a WebSocket goes there now, and comes back.
		when DEV {
			dev_leave()
		}
		back := [1]http.Handler{http.handler(front, answer)}
		admit(front, ctx, back[:])
		return
	}
	assert(turn.route == nil || turn.route.stream == .None, "a stream has its answer before its body is read")
	if turn.route != nil && turn.route.varies != "" {
		http.headers_add(&ctx.res.headers, .Vary, turn.route.varies) // whatever the answer is
	}
	seconds: int
	if fits {
		seconds, fits = count_turn(&turn)
	}
	if fits && turn.route.hears != nil && live.is_wanted(ctx) {
		is_wrong: bool
		turn.out, is_wrong = begin_to_listen(front, ctx, admitted, &turn)
		fits = !is_wrong
	}
	if !fits {
		if turn.out.status == 404 && answer_with_file(app, ctx) {
			when DEV {
				dev_leave()
			}
			if !app.quiet {
				request_line(now, id, method, nil, int(ctx.res.status), since, 0)
			}
			return
		}
		if seconds > 0 {
			http.set_header(ctx, .Retry_After, fmt.tprint(seconds))
		}
		refused(app, ctx, turn.out, now, id, method, turn.route, since)
		return
	}
	if runs_here(&turn) {
		start(http.context_add(ctx, turn))
	} else {
		run_elsewhere(front, http.context_add(ctx, Job{turn = turn, over = proc(job: ^Job) {
			t := &job.turn
			ctx := (^http.Ctx)(t.ctx)
			context.allocator, context.temp_allocator = http.temp_allocator(ctx), http.temp_allocator(ctx)
			if t.route.hears != nil && gets_socket(ctx, t) {
				free_memory(&job.memory)
				return
			}
			for &header in t.out.headers {
				header[1] = strings.clone(header[1]) // for the same reason as below
			}
			if t.out.is_file {
				t.out.content = strings.clone(t.out.content)
			}
			set_headers(ctx, t)
			// The copy is made here, on the thread of the server. It keeps the memory of a request for the next one on its
			// own thread, and what another thread added there would never be used again.
			t.out.response = strings.clone(t.out.response)
			t.out.page = strings.clone(t.out.page)
			free_memory(&job.memory)
			send_answer(ctx, t)
		}}))
	}

	answered :: proc(t: ^Turn) {
		ctx := (^http.Ctx)(t.ctx)
		context.temp_allocator = http.temp_allocator(ctx)
		if t.route.hears != nil && gets_socket(ctx, t) {
			return
		}
		set_headers(ctx, t)
		send_answer(ctx, t)
	}

	// After this the turn may be gone.
	send_answer :: proc(ctx: ^http.Ctx, t: ^Turn) {
		if !t.app.quiet {
			request_line(t.now, t.id, "", t.route, t.out.status, t.since, t.tries)
		}
		send(ctx, t.out, t.id)
	}
}

// read_turn gives a turn what a request says: its operation, its input and who sends it. A message is the body of the same
// request again and again. When this is no turn, it has its answer already.
@(private)
read_turn :: proc(t: ^Turn, who: Admitted, method, target: string, sent: Request_Headers, body: string) -> (fits: bool) {
	t.caller, t.is_old, t.by, t.ends = who.caller, who.is_old, who.by, who.ends
	t.route, t.input, fits = read_request(t.app, method, target, sent, body, who, &t.out)
	return
}

// count_turn counts it where the contract has @atMost. When it is one too many it has its answer, and `seconds` says when to
// come back.
@(private)
count_turn :: proc(t: ^Turn) -> (seconds: int, fits: bool) {
	if t.route.limit.times == 0 {
		return 0, true
	}
	is_over: bool
	if seconds, is_over = one_too_many(&t.route.limit, t.input, time.tick_diff(t.app.opened, t.since)); is_over {
		t.out = refuse(429, "too_many", "too many requests like this one, try again later")
	}
	return seconds, !is_over
}

// runs_here says whether the thread of the server can start this turn itself. It also carries the connections of other
// clients, so it must not wait inside a handler that runs in this program.
@(private)
runs_here :: proc(t: ^Turn) -> bool {
	return t.app.sandbox.ready != nil || !(t.route.waits || hashes(t.route) || stores(t) && t.app.adapter != nil)
}

// may_wait says whether a turn of this operation can still be under way when `start` comes back.
@(private)
may_wait :: proc(app: ^App, r: ^Route) -> bool {
	if app.sandbox.ready == nil {
		return true // it runs on a thread of its own
	}
	for part in r.when_old {
		if part.route.waits || part.route.hashes || part.route.stores && app.adapter != nil {
			return true
		}
	}
	return false
}

// run_elsewhere gives a turn to the thread of run_native. It stays where it is until `over`.
@(private)
run_elsewhere :: proc(front: ^Front, job: ^Job) {
	job.turn.over = nil // run_native calls the one of the job, on this thread
	job.loop = nbio.current_thread_event_loop()
	sync.guard(&front.lock)
	append(&front.waiting, job)
	sync.cond_signal(&front.arrived)
}

// method_of takes a HEAD for a GET. The server leaves out the body of its answer itself.
@(private)
method_of :: proc(ctx: ^http.Ctx) -> string {
	return "GET" if ctx.req.line.method == .Head else http.method_string(ctx.req.line.method)
}

// run_native is a thread of its own for handlers that run in this program. Such a handler waits for each
// answer inside its question, and the thread of the server has other clients to look after meanwhile. The
// turns go one after the other: this is for finding mistakes, not for speed.
//
// A turn has memory of its own here, and does not use that of its request.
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
			call_there(job.loop, job, proc(_: ^nbio.Operation, job: ^Job) {
				job.over(job)
			})
		}
	}
}

// set_headers is for what an answer says besides its body: what became of the login of the caller, with a page the headers
// of --header, and those that the contract has and the handler has returned.
@(private)
set_headers :: proc(ctx: ^http.Ctx, t: ^Turn) {
	if t.app.token.type != nil {
		finish_login(ctx, t)
	}
	if !succeeded(t) {
		return
	}
	if t.route.page != nil {
		add_headers(t.app, ctx)
	}
	if len(t.route.says) > 0 || len(t.out.headers) > 0 || t.route.content != "" || t.out.is_file {
		set_answer_headers(ctx, t)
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

// send answers a request that came through dev_enter.
@(private)
send :: proc(ctx: ^http.Ctx, out: Outcome, id: u64) {
	when DEV {
		dev_leave()
	}
	respond(ctx, out, id)
}

// respond gives a 500 and a 503 the id of the request, so that whoever sees one can say which it was.
@(private)
respond :: proc(ctx: ^http.Ctx, out: Outcome, id: u64) {
	ctx.res.status = http.Status(out.status)
	if out.status == 500 || out.status == 503 {
		http.set_header(ctx, "X-Request-Id", request_id(id))
	}
	if out.allow != "" {
		http.set_header(ctx, "Allow", out.allow)
	}
	body, content := what_goes_out(out)
	if content == "" {
		http.respond(ctx)
		return
	}
	http.set_header(ctx, "Content-Type", content)
	if out.is_secret {
		http.set_header(ctx, .Cache_Control, "no-store")
		http.respond_bytes(ctx, transmute([]byte)body)
		return
	}
	if out.is_file {
		// It goes out as it is, so that a part of it is a part of the same bytes.
		http.respond_file_content(ctx, "", transmute([]byte)body)
		return
	}
	http.respond_bytes(ctx, compress(ctx, transmute([]byte)body))
}

// what_goes_out is the body of an answer and its type, which is "" for one without a body.
@(private)
what_goes_out :: proc(out: Outcome) -> (body, content: string) {
	switch {
	case out.content != "":
		return out.page, out.content
	case out.response == "" || out.is_empty:
		return "", ""
	}
	return out.response, "application/json"
}
