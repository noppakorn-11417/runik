#+vet explicit-allocators
package http_server

// A server on threads that belong to somebody else: to another server that has the port, reads the requests, and has an event loop of
// its own. That one is the host, and this one its guest. The host gives it two things:
//
//	visit       a request that it has read. The answer goes back through the host
//	take_over   a connection from which it has read something. From then on it belongs to this server, as if that had let it in
//
// Each thread of the host calls guest_begin, and guest_round each time that something has happened in the event loop of nbio. When no
// new ones come it calls guest_close, and when guest_is_over says yes, guest_end. The guest has a port of its own only for HTTPS.

import "base:runtime"

import "core:nbio"
import "core:net"
import "core:sync"
import "core:time"

/*
Makes everything that the threads need, and opens the port for HTTPS when there is one. `thread_count` of the options says how many
threads the host has. `server_destroy` gives it back, when all of them have ended.
*/
@(require_results)
guest_open :: proc(s: ^Server) -> (err: Error) {
	if s.allocator.procedure == nil {
		s.allocator = context.allocator
	}
	_options_apply_defaults(&s.opts)
	_validate_handlers(s.opts.handlers, "HTTP server does not have a request handler set")
	if port, ok := s.opts.tls_port.?; ok {
		listen_err: Listen_Error
		s.tls_socket, s.tls_endpoint, listen_err = _listen_on(s, 1, port)
		if listen_err != nil {
			server_destroy(s)
			switch e in listen_err {
			case nbio.Listen_Error:        return e
			case nbio.Create_Socket_Error: return e
			case nbio.Bind_Error:          return e
			}
		}
		_doors_without_delay(s)
	}
	if _make_threads(s) != nil {
		server_destroy(s)
		return General_Error.Allocation_Failed
	}
	sync.one_shot_event_signal(&s.serve) // it has its threads
	return nil
}

/* The first thing on each thread of the host. `number` counts from 0. */
@(require_results)
guest_begin :: proc(s: ^Server, number: int) -> General_Error {
	nbio.acquire_thread_event_loop() or_return
	thread := &s.threads[number]
	_td = thread
	if s.opts.thread_initializer != nil {
		s.opts.thread_initializer()
	}
	thread.event_loop = nbio.current_thread_event_loop()
	_arm_accepts(thread)
	_date_update(nil)
	return nil
}

/*
Goes once through what has happened in the event loop, without waiting for anything. The host calls it when `guest_descriptor` can be
read, when the time of `guest_next_time` has come, and when `guest_has_more` says yes.
*/
guest_round :: proc() -> nbio.General_Error {
	return _tick(0)
}

/* When something has to be done that nobody says, on the clock of `time.now`. */
guest_next_time :: proc() -> (at: time.Time, is_set: bool) {
	entries := nbio.current_thread_event_loop().timers.entries[:]
	return {entries[0].expires} if len(entries) > 0 else {}, len(entries) > 0
}

/* The server ends: whoever has nothing to do goes, and the others get what they wait for. */
guest_close :: proc() {
	sync.atomic_store(&_td.s.shutting_down, true)
	_thread_closes(_td)
}

/* So many connections this thread has here: those that the host gave it, and those that came through its own port. */
guest_connections :: proc() -> int {
	return _connections_of(_td)
}

/* Whether nobody is left on this thread. */
guest_is_over :: proc() -> bool {
	return _connections_of(_td) == 0 && _td.visiting == 0
}

/* The last thing on a thread of the host. Whoever is still there loses the connection. */
guest_end :: proc() {
	thread := _td
	_let_go_of_all(thread)
	_ = _tick(0) // what they leave behind in the event loop
	if thread.s.opts.thread_deinitializer != nil {
		thread.s.opts.thread_deinitializer()
	}
	if thread.visits != nil {
		_visit_forgets(thread.visits)
		thread.visits = nil
	}
	thread.event_loop = nil
	nbio.release_thread_event_loop()
	_td = nil
}

/*
Goes on with a connection of the host. `read` is what the host has read of it and not answered, from the first byte of a request
on. It is gone when this comes back. When there is no room for one more, the connection is closed.
*/
take_over :: proc(socket: nbio.TCP_Socket, read: ..[]byte) {
	if !_take_from_host(socket) {
		net.close(socket)
		return
	}
	c := _take_in(_td, 0, socket, {})
	if c == nil {
		return
	}
	size := 0
	for piece in read {
		size += len(piece)
	}
	early, err := make([]byte, size, _td.s.allocator)
	if err != nil {
		_connection_destroy(c)
		return
	}
	size = 0
	for piece in read {
		size += copy(early[size:], piece)
	}
	hold(size)
	c._early = {
		whole = early,
		rest  = early,
	}
	_serve_connection(c)
}

// _Early is what a host had received of a connection that came to this server later. It comes to the scanner in pieces, like what comes
// from the socket behind it, and goes when the last of them is taken.
@(private)
_Early :: struct {
	whole: []byte,
	rest:  []byte,
}

@(private)
_early_into :: proc(c: ^Connection, dst: []byte) -> (n: int) {
	n = copy(dst, c._early.rest)
	c._early.rest = c._early.rest[n:]
	if len(c._early.rest) == 0 {
		_forget_early(c)
	}
	return
}

@(private)
_forget_early :: proc(c: ^Connection) {
	if c._early.whole != nil {
		hold(-len(c._early.whole))
		delete(c._early.whole, _td.s.allocator)
		c._early = {}
	}
}

/*
A request that the host has read. `visit_begin` gives an empty one, whoever has it fills `c.req` and `body`, and `visit` answers it.
`over` is called with the answer: its status, its headers and its type are in `c.res`. That can be before `visit` comes back, or
later on the same thread. After that somebody calls `visit_end`.
*/
Visit :: struct {
	c:       Connection, // without a socket
	body:    []byte,
	over:    proc(v: ^Visit, body: []byte),
	data:    rawptr, // of whoever has it
	is_over: bool,
}

@(require_results)
visit_begin :: proc() -> (v: ^Visit) {
	v = _td.visits
	if v != nil {
		_td.visits = nil
	} else {
		err: runtime.Allocator_Error
		v, err = new(Visit, _td.s.allocator)
		if err != nil {
			return nil
		}
		backing := _arena_backing_allocator(_td.s)
		v.c.temp_arena.c, v.c.temp_arena.backing = &v.c, backing
		v.c.transaction_arena.c, v.c.transaction_arena.backing = &v.c, backing
		v.c._visit = v
	}
	_td.visiting += 1
	c := &v.c
	c.ctx = {}
	allocator := transaction_allocator(c)
	c.req.headers.allocator   = allocator
	c.res.headers.allocator   = allocator
	c._vars.allocator         = allocator
	c.res._buf.allocator      = allocator
	c.res._deferred.allocator = allocator
	c.req.has_consumed_body   = true
	c.res._state              = .Handling
	c.res.status              = .OK
	return
}

visit :: proc(v: ^Visit, handlers: []Handler) {
	_headers_set_readonly(&v.c.req.headers)
	context.temp_allocator = temp_allocator(&v.c)
	handle(handlers, &v.c.ctx)
}

visit_end :: proc(v: ^Visit) {
	_connection_run_deferred(&v.c)
	_td.visiting -= 1
	if _td.visits != nil {
		_visit_forgets(v) // the next one has a warm one already
		return
	}
	v.body, v.over, v.data, v.is_over = nil, nil, nil, false
	arena_start_again(&v.c.temp_arena)
	arena_start_again(&v.c.transaction_arena)
	_td.visits = v
}

/* The visit that a request is, or nil when it came to this server itself. */
visit_of :: proc(ctx: ^Ctx) -> ^Visit {
	return _connection_of_context(ctx)._visit
}

@(private)
_visit_over :: proc(v: ^Visit, body: []byte) {
	assert(!v.is_over, "response has been sent already")
	v.is_over = true
	v.c.res._state = .Sent
	v.over(v, body)
}

@(private="file")
_visit_forgets :: proc(v: ^Visit) {
	_temp_allocator_destroy(&v.c)
	_transaction_allocator_destroy(&v.c)
	free(v, _td.s.allocator)
}
