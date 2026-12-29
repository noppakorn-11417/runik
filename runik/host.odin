#+build !freestanding
package runik

// skadi is the server in front: it has the port and the threads, reads what comes, and writes what goes out. runik/http is its guest on
// the same threads, see runik/http/guest.odin. A request goes one of two ways:
//
//	a visit      skadi has read it, and the guest answers it with the same procedures as one that came to itself
//	handed over  its whole connection goes to the guest, with what was read of it, and stays there. So does whoever asks for a
//	             WebSocket, an operation with a stream, and a body that is long or that the client may not send at all
//
// HTTPS has its port in the guest. And so has everybody who waits for a database, a time or the hash of a password: that all happens in
// the event loop of nbio, which goes round inside of the one of skadi here.

import "base:runtime"
import "core:fmt"
import http "http"
import "core:log"
import "core:mem"
import "core:nbio"
import "core:net"
import "core:strings"
import "core:sync"
import "core:sys/posix"
import "core:time"
import tls "https"
import "live"
import "skadi"
import "skadi/crew"
import "waits"

// IN_FRONT says that skadi has the port. ./dev is without it, because it hands its port over to the next program.
//
// The event loop of nbio goes round inside of the one of skadi, and on Linux it has to be epoll for that. A ring of io_uring in there does
// not say everything that happens in it: on Linux 7.0 it falls silent, and its clients wait for ever. Only a flag of the build can say
// so, and ./release has it. A program that was built without it has the other server alone, and works as well.
@(private)
IN_FRONT :: !DEV && (ODIN_OS != .Linux || #config(ODIN_NBIO_BACKEND, "auto") == "epoll")

// Served is an app that can be reached, for whoever has to know where, and to end it.
@(private)
Served :: struct {
	endpoint:     http.Endpoint,
	tls_endpoint: http.Endpoint, // {} without HTTPS
	guest:        ^http.Server,
	host:         ^Host, // nil when runik/http has the port itself
	is_ending:    bool, // atomic
}

// end_serving lets it come to its end: nobody new comes in, and everybody gets the answers that he waits for. A signal may call it. The
// second time it says no.
@(private)
end_serving :: proc "contextless" (s: ^Served) -> bool {
	if sync.atomic_exchange(&s.is_ending, true) {
		return false
	}
	if s.host != nil {
		skadi.stop(&s.host.server)
		return true
	}
	return http.shutdown_async(s.guest)
}

@(private)
Host :: struct {
	server:      skadi.Server,
	guest:       ^http.Server,
	line:        []http.Handler, // what a visit goes through
	memory:      runtime.Allocator, // of everything here that is no visit
	certificate: ^tls.Certificate,
	keys:        ^Key_File,
	begun:       int, // atomic: so many threads
	failed:      bool, // atomic: one of them cannot go on
	why:         nbio.General_Error,
}

// A body up to this size is read before anybody looks who sends it. It is no longer than a head may be.
@(private = "file")
SHORT_BODY :: 16 * mem.Kilobyte

// A longer one than this goes to the guest, which gives a slow client more time for more bytes.
@(private = "file")
LONG_BODY :: 64 * mem.Kilobyte

// What a connection takes here and in the kernel while it does nothing. It is about half of that.
@(private = "file")
IDLE_CONNECTION :: 8 * mem.Kilobyte

@(private)
serve_with_host :: proc(app: ^App, guest: ^http.Server, address: net.Address, port: int, line: []http.Handler, certificate: ^tls.Certificate, keys: ^Key_File, opened: proc(s: ^Served)) -> (problem: string) {
	host := new(Host)
	defer free(host)
	host^ = {
		guest       = guest,
		line        = line,
		memory      = context.allocator,
		certificate = certificate,
		keys        = keys,
	}
	app.host = host
	defer app.host = nil
	guest.opts.let_go_of_the_heaviest = proc(share: int) {
		live.let_go_of_the_heaviest(share)
		let_go_of_host(share)
	}
	guest.opts.connections_of_host = proc() -> (count: int) {
		for &member in (^App)(context.user_ptr).host.server.crew.members {
			count += sync.atomic_load_explicit(&member.load, .Relaxed)
		}
		return
	}
	if err := http.guest_open(guest); err != nil {
		return fmt.aprintf("cannot listen on port %d: %v", guest.opts.tls_port, err)
	}
	defer http.server_destroy(guest)
	address := address
	if address == nil {
		address = http.DEFAULT_ADDRESS
	}
	config := skadi.Config {
		handler     = answer_visit,
		takes       = is_visit,
		leaves      = hand_over,
		address     = net.address_to_string(address, context.temp_allocator),
		port        = port if port > 0 else -1,
		threads     = len(guest.threads),
		connections = most_connections(guest),
		body_max    = http.DEFAULT_BODY_LIMITS.max_size,
		idle        = http.DEFAULT_HEADERS_LIMITS.min,
		request     = http.DEFAULT_BODY_LIMITS.min,
		pace        = http.DEFAULT_BODY_LIMITS.min_rate,
		write       = http.DEFAULT_SEND_LIMITS.min,
		loose       = true,
		holds       = may_hold,
		engine      = .Ready when #config(RUNIK_ON_EPOLL, false) else .Best, // the tests run with both
		stop        = 10_000 * time.Hour, // there is no limit for all of them, only those that each has
		begins      = thread_begins,
		closes      = thread_closes,
		ends        = thread_ends,
	}
	if err := skadi.start(&host.server, config); err != nil {
		return fmt.aprintf("cannot listen on port %d: %v", port, err)
	}
	served := Served {
		endpoint     = {address, host.server.port},
		tls_endpoint = guest.tls_endpoint,
		guest        = guest,
		host         = host,
	}
	if sync.atomic_load(&host.failed) {
		skadi.stop(&host.server)
	} else {
		opened(&served)
	}
	skadi.wait(&host.server)
	return fmt.aprintf("a thread of the server cannot go on: %v", host.why) if sync.atomic_load(&host.failed) else ""
}

// most_connections is how many places skadi makes: more than there may be connections. When three of four are taken it asks the kernel
// ten times a second about everybody who is silent, whether he is still there, and with a million of them it would do nothing else.
@(private = "file")
most_connections :: proc(guest: ^http.Server) -> int {
	files: posix.rlimit
	most := guest.opts.memory * len(guest.threads) / IDLE_CONNECTION
	if posix.getrlimit(.NOFILE, &files) == .OK {
		most = int(min(u64(most), u64(files.rlim_cur)))
	}
	return max(most, 64) * 4 / 3 + 1
}

// ---- a thread

// Here is what a thread of skadi has besides.
@(private = "file", thread_local)
here: struct {
	loop:     ^skadi.Loop,
	number:   int,
	wait:     skadi.Ref, // for what happens in nbio
	timer:    skadi.Ref,
	until:    i64, // when it is up, in nanoseconds on the clock of nbio. max(i64) when there is none
	idle:     int, // so many connections of skadi are counted
	besides:  int, // and so many of the guest skadi knows of
	is_due:   bool, // another round comes before this thread sleeps
	is_held:  bool, // the server has to stop, and the guest still has somebody
	said:     time.Tick, // when the last warning came that nobody can come in
	last:     ^http.Visit, // whose answer skadi copies when the handler has returned. By the next call it is done with that
	route:    ^Route, // of the request that is_visit has seen last,
	seen:     [^]u8, // which begins here. nil when others can come before it is answered
}

@(private = "file")
thread_begins :: proc(l: ^skadi.Loop) {
	host := (^App)(context.user_ptr).host
	context.allocator = host.memory
	here = {
		loop   = l,
		number = sync.atomic_add(&host.begun, 1),
		until  = max(i64),
	}
	if err := http.guest_begin(host.guest, here.number); err != nil {
		cannot_go_on(host, err)
		return
	}
	waits.use_loop(l, after_all)
	here.wait = skadi.watch(l, http.guest_descriptor(), .In, proc(_: skadi.Event) {
		round()
	})
	if here.number == 0 { // one of them looks after the files that can change
		if host.certificate.provider.vtable != nil {
			tls.watch(host.certificate)
		}
		if host.keys.app.token.type != nil {
			watch_keys(host.keys)
		}
	}
	look_after()
}

@(private = "file")
thread_closes :: proc(l: ^skadi.Loop) {
	host := (^App)(context.user_ptr).host
	context.allocator = host.memory
	if here.wait == {} {
		return // it has not begun
	}
	forget_last()
	http.guest_close()
	if !http.guest_is_over() {
		here.is_held = true
		skadi.hold(l)
	}
	look_after()
}

@(private = "file")
thread_ends :: proc(l: ^skadi.Loop) {
	host := (^App)(context.user_ptr).host
	context.allocator = host.memory
	if here.wait == {} {
		return
	}
	forget_last()
	if here.number == 0 {
		tls.stop_watching(host.certificate)
		stop_watching_keys(host.keys)
	}
	skadi.take_back(l, here.timer)
	skadi.take_back(l, here.wait)
	http.guest_end()
	waits.use_loop(nil)
	here = {}
}

@(private = "file")
cannot_go_on :: proc(host: ^Host, err: nbio.General_Error) {
	if !sync.atomic_exchange(&host.failed, true) {
		host.why = err
	}
	skadi.stop(&host.server)
}

// round goes once through what has happened in the event loop of nbio.
@(private = "file")
round :: proc() {
	host := (^App)(context.user_ptr).host
	context.allocator = host.memory
	if err := http.guest_round(); err != nil {
		cannot_go_on(host, err)
		return
	}
	if len(member_of(here.loop).doors) > 0 {
		say_who_waits_outside()
	}
	after_all()
}

// say_who_waits_outside warns when clients cannot come in. Once in ten seconds is enough: whoever leaves makes room for one more, and then
// it is full again.
@(private = "file")
say_who_waits_outside :: proc() {
	m := member_of(here.loop)
	is_full := false
	for d in m.doors {
		is_full ||= d.refused > 1 // once can be a client who had left before he was in
	}
	if is_full && !m.core.stopping && (here.said == {} || time.tick_since(here.said) > 10 * time.Second) {
		here.said = time.tick_now()
		log.warn("clients cannot come in: this process has no file handles left (`ulimit -n`), or the system has no memory. Each one who leaves makes room for another")
	}
}

// after_all comes after everything that this thread does in the loop of skadi but for a request.
@(private = "file")
after_all :: proc() {
	if here.is_held {
		forget_last()
		if http.guest_is_over() {
			here.is_held = false
			skadi.let_go(here.loop)
		}
	}
	look_after()
}

// come_again brings another round before this thread sleeps.
@(private = "file")
come_again :: proc() {
	if !here.is_due {
		here.is_due = true
		skadi.next(here.loop, proc() {
			here.is_due = false
			round()
		})
	}
}

// look_after comes after everything that may have asked nbio for something: this thread may not sleep on it.
@(private = "file")
look_after :: proc() {
	if http.guest_has_more() {
		come_again()
	}
	if n := member_of(here.loop).core.live; n != here.idle {
		http.hold((n - here.idle) * IDLE_CONNECTION)
		here.idle = n
	}
	if n := http.guest_connections(); n != here.besides {
		skadi.have_besides(here.loop, n)
		here.besides = n
	}
	// A timer that goes away makes the next one later. Then this thread comes once for nothing, which costs less than to set another each time.
	if at, is_set := http.guest_next_time(); is_set && at._nsec < here.until {
		skadi.take_back(here.loop, here.timer)
		here.until = at._nsec
		here.timer = skadi.after(here.loop, max(time.diff(time.now(), at), 0), proc() {
			here.until = max(i64)
			round()
		})
	}
}

@(private = "file")
member_of :: proc(l: ^skadi.Loop) -> ^crew.Member {
	return container_of(l, crew.Member, "loop")
}

// may_hold counts what the connections of skadi hold with what the requests of this thread do. There is none when that is all that they may.
@(private = "file")
may_hold :: proc(bytes: int) -> bool {
	if here.loop == nil {
		return true // the thread has no guest any more
	}
	if bytes > 0 && !http.has_room(0, bytes) {
		return false
	}
	http.hold(bytes)
	return true
}

// let_go_of_host is let_go_of_the_heaviest for the connections that skadi has on this thread.
@(private = "file")
let_go_of_host :: proc(share: int) {
	if here.loop == nil {
		return
	}
	for &c in member_of(here.loop).core.conns {
		if c.state == .Open && http.kept_by_kernel_for(net.TCP_Socket(c.fd)) > share {
			http.let_go(net.TCP_Socket(c.fd))
			posix.shutdown(posix.FD(c.fd), .RDWR)
		}
	}
}

// ---- a request

// is_visit hears of each request when its head is there. The connection of any other goes to the guest.
@(private = "file")
is_visit :: proc(q: ^skadi.Request) -> bool {
	app := (^App)(context.user_ptr)
	context.allocator = context.temp_allocator
	found: Found = ---
	r := find_route(app, method_name(q), target_of(q), &found)
	has_body := q.chunked || q.body_len > 0
	here.route, here.seen = r, q.text if !has_body else nil
	comes_first := has_body && (app.token.type != nil || len(app.origins) > 0) // somebody looks who it is before the body is read
	switch {
	case r == nil:
		return !comes_first
	case r.stream != .None || r.messages:
		return false
	case r.hears != nil && (has(q, "upgrade") || has(q, "sec-websocket-key")):
		return false
	case !has_body:
		return true
	case comes_first || r.max_size > 0:
		return !q.chunked && q.body_len <= min(SHORT_BODY, r.max_size if r.max_size > 0 else SHORT_BODY)
	}
	return q.body_len <= LONG_BODY

	has :: proc(q: ^skadi.Request, name: string) -> bool {
		_, is_there := skadi.header(q, name)
		return is_there
	}
}

@(private = "file")
hand_over :: proc(_: ^skadi.Loop, socket: net.TCP_Socket, _: int, head, rest: []u8) {
	context.allocator = (^App)(context.user_ptr).host.memory
	forget_last()
	http.take_over(socket, head, rest)
	look_after()
}

@(private = "file")
method_name :: proc(q: ^skadi.Request) -> string {
	method := skadi.method(q)
	return method if method != "HEAD" else "GET" // as method_of
}

// target_of is the path with the query behind it, as the client wrote it. They stand next to each other, but for a whole address without a path.
@(private = "file")
target_of :: proc(q: ^skadi.Request) -> string {
	if q.path.len == 0 {
		return strings.concatenate({"/?", skadi.query(q)}, context.temp_allocator) if q.query.at > 0 else "/"
	}
	end := int(q.query.at) + int(q.query.len) if q.query.at > 0 else int(q.path.at) + int(q.path.len)
	return string(q.text[q.path.at:end])
}

@(private = "file")
forget_last :: proc() {
	if here.last != nil {
		http.visit_end(here.last)
		here.last = nil
	}
}

@(private = "file")
answer_visit :: proc(q: ^skadi.Request, r: ^skadi.Response) {
	app := (^App)(context.user_ptr)
	forget_last()
	v := http.visit_begin() if http.has_room(0) else nil
	if v == nil {
		r.status = 503
		return
	}
	ctx := &v.c.ctx
	context.allocator = http.transaction_allocator(ctx)
	route := here.route
	if here.seen != q.text {
		found: Found = ---
		route = find_route(app, method_name(q), target_of(q), &found)
	}
	here.seen = nil
	ticket: ^skadi.Ticket
	if route != nil && may_wait(app, route) {
		ticket = new(skadi.Ticket)
		if ticket == nil || !stays(q) {
			http.visit_end(v)
			r.status = 503
			return
		}
	}
	method, is_known := http.method_parse(skadi.method(q))
	ctx.req.line = {
		method  = method,
		target  = target_of(q),
		version = {1, q.minor},
	}
	has_room := true
	for i in 0 ..< int(q.count) {
		name, value := skadi.field(q, i)
		has_room &&= http.headers_add(&ctx.req.headers, name, value) == nil
	}
	if q.other_host != "" {
		has_room &&= http.headers_set(&ctx.req.headers, .Host, q.other_host) == nil
	}
	v.body, v.data, v.over = q.body, r, goes_out
	switch {
	case !has_room:
		ctx.res.status = .Service_Unavailable
		http.respond(ctx)
	case !is_known:
		ctx.res.status = .Not_Implemented
		http.respond(ctx)
	case ctx.req.line.target == "*": // it asks what the server can do
		http.respond(ctx)
	case:
		http.visit(v, app.host.line)
	}
	if v.is_over {
		here.last = v
	} else {
		assert(ticket != nil, "a turn waits, and may_wait has said that it does not")
		ticket^ = skadi.later(r)
		v.data, v.over = ticket, goes_out_later
	}
	look_after()
}

// stays copies what a request says, because skadi has its own memory again when the handler has returned.
@(private = "file")
stays :: proc(q: ^skadi.Request) -> bool {
	size := q.body_at
	text := make([]u8, size + len(q.body))
	if text == nil {
		return false
	}
	copy(text, q.text[:size])
	copy(text[size:], q.body)
	if q.other_host != "" {
		at := uintptr(raw_data(q.other_host)) - uintptr(q.text)
		q.other_host = string(text[at:][:len(q.other_host)])
	}
	q.text, q.body = raw_data(text), text[size:]
	return true
}

@(private = "file")
goes_out :: proc(v: ^http.Visit, body: []byte) {
	write_answer(v, (^skadi.Response)(v.data), body)
}

@(private = "file")
goes_out_later :: proc(v: ^http.Visit, body: []byte) {
	r: skadi.Response
	r.extra.allocator = http.temp_allocator(&v.c.ctx)
	write_answer(v, &r, body)
	skadi.answer((^skadi.Ticket)(v.data)^, r)
	http.visit_end(v)
}

@(private = "file")
write_answer :: proc(v: ^http.Visit, r: ^skadi.Response, body: []byte) {
	res := &v.c.res
	type, _ := http.response_content_type(&v.c.ctx)
	for i := 0; name, value in http.headers_iter(&res.headers, &i) {
		if !strings.equal_fold(name, "Content-Type") {
			skadi.header(r, name, value)
		}
	}
	if res.body_stays {
		skadi.static(r, type, body, int(res.status))
	} else {
		skadi.bytes(r, type, body, int(res.status))
	}
}
