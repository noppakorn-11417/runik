#+vet explicit-allocators
// Altered: this folder is core:http/server of Odin, release dev-2026-12a (commit 0cb00f88), without its examples
// and main.odin, and with Odin's LICENSE. It has twelve changes, and goes once Odin has them or something like
// them: then runik imports core:http/server again.
//
//   - HTTPS: `Options.tls` and `Options.tls_port` serve a second port, or the first, through a provider of
//     core:nbio/tls. That package is pull request 8947 of Odin, and nbio_tls/ holds the part of it that is used.
//     In server.odin, scanner.odin and respond.odin.
//   - An idle keep-alive connection waits for its next request in 512 bytes of its own (`_idle_buf`), not in a
//     4 KiB arena block: 39% less memory for each connection that is held. In server.odin and scanner.odin.
//   - TCP_NODELAY is set once on each listener, and accepted connections inherit it, instead of once for each
//     connection. In server.odin.
//   - The port is opened by `listen_tcp` of server.odin, and options are b32: see there what core:net does with a
//     bool. Without that, one start of sixteen on Linux had no TCP_NODELAY, or found its port taken.
//   - A Host that cannot be the name of a host gets a 400, and the opening of HTTP/2 a 505 instead of a 501.
//     An absolute-form target (`http://` or `https://`) is turned into its origin-form and replaces `Host`. In
//     server.odin and http.odin.
//   - All requests of a thread together may hold `Options.memory`, see `_has_room` in server.odin and `Thread.held` in
//     arena.odin. What they do not need any more goes back to the system, but for 64 MB. A body takes about as much
//     memory as it has bytes, also when it comes in chunks of one byte. In handlers.odin.
//   - With thousands of busy connections on a thread, what it starts goes to the kernel before the ring of io_uring
//     is full, see `_submit_early` in system_linux.odin. And it takes in everybody when many wait at the door.
//   - A chunked body counts only its data against `body_limits.max_size`, with a separate 16 KiB limit on non-data
//     framing overhead (`_MAX_CHUNK_EXCESS`), so packet boundaries cannot change whether a body fits. In scanner.odin.
//   - On macOS a server went on only as long as no more than 128 sockets were closed at once that something still
//     waited for, see `_go_on` in system_kqueue.odin.
//   - A connection that `connection_detach` gave away goes on to count until `connection_over`, and hears from
//     `Options.thread_closing` that its thread wants to end. `lend` in arena.odin gives it memory.
//   - `is_not_modified` in respond.odin tells whether the client has an answer already, also for one that is no file.
//   - Another server can have the port and the threads, and give this one requests that it has read, or whole connections:
//     see guest.odin.
package http_server

import "base:intrinsics"
import "base:runtime"
import "base:sanitizer"

import "core:container/queue"
import "core:container/xar"
import "core:log"
import "core:mem"
import "core:nbio"
import nbio_tls "nbio_tls"
import "core:net"
import "core:os"
import "core:slice"
import "core:strconv"
import "core:strings"
import "core:sync"
import "core:sys/posix"
import "core:thread"
import "core:time"

/*
An asynchronous HTTP/1.1 server instance.

Create with `server_make` and run with `listen_and_serve` (or `listen`, then `serve`, with
`defer server_destroy`). Do not copy once `listen` or `serve` has been called. `endpoint` is populated
once listening starts.
*/
Server :: struct {
	allocator:       runtime.Allocator,
	opts:            Options,
	socket:          nbio.TCP_Socket,
	endpoint:        Endpoint,
	// The listener of `Options.tls_port`, when there is one.
	tls_socket:      nbio.TCP_Socket,
	_doors:          [2][dynamic]nbio.TCP_Socket, // more sockets on the port of `socket`, and on that of `tls_socket`: see `_doors_of`
	tls_endpoint:    Endpoint,
	threads:         []Thread,
	serve:           sync.One_Shot_Event,
	running_threads: sync.Wait_Group,
	shutting_down:   bool,
	shutdown_mutex:  sync.Mutex,
	_shutdown_op:    ^nbio.Operation,
	_ending:         int, // atomic: how many threads are in `shutdown_async`
	_has_event_loop: bool,
	_owns_socket:    bool,
	_serve_err:      Serve_Error,
	_connections:    int, // of all threads, atomic
	_looked:         i64, // atomic: when somebody asked `kept_by_kernel` the last time
	_kept:           int, // atomic: what it said
	_said_too_much:  bool, // atomic
}

Endpoint :: nbio.Endpoint

/* Configuration options for `server_make`. Zero-valued fields select sensible defaults. */
Options :: struct {
	// Bind IP address; nil defaults to `DEFAULT_ADDRESS` (`127.0.0.1`).
	address:              nbio.Address,
	// nil defaults to DEFAULT_PORT; use OS_ASSIGNED_PORT (0) for an ephemeral OS-assigned port.
	port:                 Maybe(int),
	// Listen backlog; values `<= 0` default to `DEFAULT_BACKLOG`.
	backlog:              int,
	// Number of event-loop server threads; values `<= 0` default to `os.get_processor_core_count()`.
	thread_count:         int,
	// Slice backing array must outlive `listen_and_serve` / `serve`.
	handlers:             []Handler,
	// Optional hooks invoked once per server thread when its event loop starts and shuts down.
	// Useful for thread local init/deinit.
	thread_initializer:   proc(),
	thread_deinitializer: proc(),
	// Invoked once per server thread when the server shuts down, before the thread waits for its connections to end.
	// Whoever has taken some over with `connection_detach` ends them here.
	thread_closing:       proc(),

	// Size/timeout limits for request headers, request bodies, and responses.
	// Zero-valued structs select `DEFAULT_HEADERS_LIMITS` / `DEFAULT_BODY_LIMITS` / `DEFAULT_SEND_LIMITS`;
	// pass `NO_LIMITS` to disable limits.
	request_limits:  Limits,
	body_limits:     Limits,
	response_limits: Limits,
	// Maximum number of request headers (and chunked trailers) accepted. Zero defaults to DEFAULT_MAX_HEADERS; negative disables the limit.
	max_headers: int,
	// How much memory all requests of one thread together may hold, in bytes. Zero defaults to DEFAULT_MEMORY.
	memory: int,
	// Says how much memory the kernel has in use for all sockets, in bytes. nil when nobody can say. See `_watch_kernel`.
	kept_by_kernel: proc() -> int,
	// Invoked on every server thread when that is too much. Whoever has taken connections over with `connection_detach` ends those
	// here for which `kept_by_kernel_for` is more than `share`, after `let_go`. So does a host with its own.
	let_go_of_the_heaviest: proc(share: int),
	// How many connections a host has on all of its threads, see guest.odin.
	connections_of_host: proc() -> int,
	// For a test: what `confirmed_by_client` says in place of the kernel.
	confirmed_by_client: proc(socket: nbio.TCP_Socket) -> int,

	// Serves HTTPS through this server-side provider: on `tls_port`, or without one on `port` instead of plain
	// HTTP. Every connection accepted there does a TLS handshake before its first request. The provider must
	// outlive `serve`.
	tls: nbio_tls.Provider,
	// A second port on the same address, served by the same threads and handlers, for HTTPS next to plain HTTP
	// on `port`. nil for none; OS_ASSIGNED_PORT (0) for an ephemeral one, on `Server.tls_endpoint`.
	tls_port: Maybe(int),
	// How long a TLS handshake may take before the connection is closed. Zero defaults to
	// DEFAULT_TLS_HANDSHAKE_TIMEOUT.
	tls_handshake_timeout: time.Duration,
}

IP4_Any      :: nbio.IP4_Any
IP6_Any      :: nbio.IP6_Any
IP4_Loopback :: nbio.IP4_Loopback
IP6_Loopback :: nbio.IP6_Loopback

DEFAULT_BACKLOG     :: 1000
DEFAULT_ADDRESS     :: IP4_Loopback
DEFAULT_PORT        :: 8080
OS_ASSIGNED_PORT    :: 0
DEFAULT_MAX_HEADERS :: 128
DEFAULT_MEMORY      :: 256 * mem.Megabyte
DEFAULT_TLS_HANDSHAKE_TIMEOUT :: 10 * time.Second

// Errors regarding general usage of the server/event loop.
// On Linux, `.Unsupported` typically means `io_uring` was forced via `ODIN_NBIO_BACKEND=io_uring`
// on a kernel or environment where it is unavailable.
General_Error :: nbio.General_Error

Listen_Error :: union #shared_nil {
	nbio.Create_Socket_Error,
	nbio.Bind_Error,
	nbio.Listen_Error,
}

Serve_Error :: union #shared_nil {
	General_Error,
	nbio.Accept_Error,
}

Error :: intrinsics.type_merge(
	Listen_Error,
	Serve_Error,
)

@(private="file")
_server_record_err :: proc(s: ^Server, err: Serve_Error) {
	if err == nil {
		return
	}
	sync.mutex_lock(&s.shutdown_mutex)
	if s._serve_err == nil {
		s._serve_err = err
	}
	sync.mutex_unlock(&s.shutdown_mutex)
}

// Applies default request, body, and response limits for unset Options fields.
// Size (`max_size == 0`) and timeouts (`min == 0 && max == 0`) default independently so partial
// configs like `{max_size = X}` keep timeouts active (use `-1` or `NO_LIMITS` to disable).
@(private="file")
_limits_apply_defaults :: proc(l: ^Limits, def: Limits) {
	if l.max_size == 0 {
		l.max_size = def.max_size
	}
	if l.min == 0 && l.max == 0 {
		l.min = def.min
		l.max = def.max
		if l.min_rate == 0 { l.min_rate = def.min_rate }
		if l.rate_add == 0 { l.rate_add = def.rate_add }
	}
}

@(private)
_options_apply_defaults :: proc(opts: ^Options) {
	_limits_apply_defaults(&opts.request_limits, DEFAULT_HEADERS_LIMITS)
	_limits_apply_defaults(&opts.body_limits, DEFAULT_BODY_LIMITS)
	_limits_apply_defaults(&opts.response_limits, DEFAULT_SEND_LIMITS)
	if opts.max_headers == 0 {
		opts.max_headers = DEFAULT_MAX_HEADERS
	}
	if opts.memory == 0 {
		opts.memory = DEFAULT_MEMORY
	}
	if opts.tls_handshake_timeout == 0 {
		opts.tls_handshake_timeout = DEFAULT_TLS_HANDSHAKE_TIMEOUT
	}
}

/*
Initializes a `Server` with `opts` and `allocator`, applying default limits (`DEFAULT_*_LIMITS`
and `DEFAULT_MAX_HEADERS`) for zero-valued options without binding a socket or spawning threads yet.
*/
@(require_results)
server_make :: proc(opts: Options, allocator := context.allocator) -> Server {
	s := Server{
		allocator = allocator,
		opts      = opts,
	}
	_options_apply_defaults(&s.opts)
	return s
}

@(private="file")
_acquire_event_loop :: proc(s: ^Server) -> General_Error {
	return nbio.acquire_thread_event_loop()
}

@(private="file")
_listen :: proc(s: ^Server) -> Listen_Error {
	s.socket, s.endpoint = _listen_on(s, 0, s.opts.port.? or_else DEFAULT_PORT) or_return
	s._owns_socket = true
	if port, ok := s.opts.tls_port.?; ok {
		assert(s.opts.tls.vtable != nil, "tls_port needs a tls provider")
		s.tls_socket, s.tls_endpoint = _listen_on(s, 1, port) or_return
	}
	return nil
}

// So many threads take in clients at one socket. The kernel lets one of them in at a time, and the others sleep until it is
// their turn. With 64 at one socket a client waited three milliseconds for that, and half of the processors had nothing to do.
// More sockets share a port, and the kernel throws dice for each client. So a thread with a socket of its own has twice as
// many clients as another one, and clients wait for it while it does something long. A few together even that out.
@(private="file")
THREADS_AT_A_DOOR :: #config(THREADS_AT_A_DOOR, 8)

// _doors_of says how many sockets listen on each port. macOS gives everybody to one of them.
@(private="file")
_doors_of :: proc(s: ^Server) -> int {
	when ODIN_OS == .Linux {
		return (_thread_count(s) + THREADS_AT_A_DOOR - 1) / THREADS_AT_A_DOOR
	} else {
		return 1
	}
}

@(private="file")
_thread_count :: proc(s: ^Server) -> int {
	return max(1, s.opts.thread_count > 0 ? s.opts.thread_count : os.get_processor_core_count())
}

@(private)
_listen_on :: proc(s: ^Server, l: int, port: int) -> (socket: nbio.TCP_Socket, endpoint: Endpoint, err: Listen_Error) {
	endpoint = {
		s.opts.address != nil ? s.opts.address : DEFAULT_ADDRESS,
		port,
	}
	backlog := s.opts.backlog > 0 ? s.opts.backlog : DEFAULT_BACKLOG
	doors := _doors_of(s)
	if doors > 1 && port != OS_ASSIGNED_PORT {
		// Another server that shares its port in the same way would share it with this one as well, and nobody would hear that
		// two of them run. A socket that does not share finds out.
		net.close(_one_door(endpoint, backlog, false) or_return)
	}
	socket = _one_door(endpoint, backlog, doors > 1) or_return
	if bound_ep, ep_err := nbio.bound_endpoint(socket); ep_err == nil {
		endpoint = bound_ep
	}
	s._doors[l].allocator = s.allocator.procedure != nil ? s.allocator : context.allocator
	for _ in 1 ..< doors {
		append(&s._doors[l], _one_door(endpoint, backlog, true) or_return)
	}
	return
}

@(private="file")
_one_door :: proc(endpoint: Endpoint, backlog: int, shares: bool) -> (socket: nbio.TCP_Socket, err: Listen_Error) {
	net_err: nbio.Network_Error
	socket, net_err = listen_tcp(endpoint, backlog, shares)
	#partial switch e in net_err {
	case nbio.Create_Socket_Error: return {}, e
	case nbio.Bind_Error:          return {}, e
	case nbio.Listen_Error:        return {}, e
	case nil:
	case:
		panic("unexpected listen_tcp error")
	}
	return
}

/*
Listens on `endpoint` with a socket that does not block, as `nbio.listen_tcp` does, and sets `.Reuse_Address`: what a
server that was just stopped has left of its connections does not keep the next one from its port. It needs no event loop.
Sockets that share all listen on one port, and the kernel spreads the clients over them.

An option gets a `b32` in this file. `net.set_option` of dev-2026-12a takes a byte of a pointer for the value of a `bool`:
in its `case bool, b8:` the value is still an `any`. That byte is zero in one start of sixteen on Linux.
*/
@(require_results)
listen_tcp :: proc(endpoint: Endpoint, backlog := DEFAULT_BACKLOG, shares := false) -> (socket: nbio.TCP_Socket, err: nbio.Network_Error) {
	when ODIN_OS == .Windows {
		return nbio.listen_tcp(endpoint, backlog)
	} else {
		created := net.create_socket(net.family_from_endpoint(endpoint), .TCP) or_return
		socket = created.(net.TCP_Socket)
		defer if err != nil {
			net.close(socket)
			socket = {}
		}
		_ = net.set_option(socket, .Reuse_Address, b32(true))
		if shares {
			_share_port(socket)
		}
		net.bind(socket, endpoint) or_return
		if posix.listen(posix.FD(socket), i32(backlog)) != .OK {
			return socket, net.Listen_Error.Unknown
		}
		_ = net.set_blocking(socket, false)
		return
	}
}

@(private="file")
MAX_ACCEPTS :: 32

Thread :: struct {
	s:           ^Server,
	thread:      ^thread.Thread,
	event_loop:  ^nbio.Event_Loop,
	doors:       [2]nbio.TCP_Socket, // where this thread takes in clients, for `socket` and for `tls_socket`
	accepts:     [2][MAX_ACCEPTS]^nbio.Operation, // on the two of them
	curr_date:   ^nbio.Operation,
	curr_look:   ^nbio.Operation, // at what the kernel keeps
	id:          int,
	connections:        xar.Freelist_Array(Connection, 7), // 128 in the first chunk, about as many bytes as 256 before _idle_buf
	active_connections: int,
	detached:           int, // connections that `connection_detach` gave away, and that are not over yet
	date:               [DATE_LENGTH]byte,
	free_arenas:        [BUCKETS]_Arena_Bucket,
	brief:              Arena, // see `arena_of_thread`
	arena_trim_ticks:   u8,
	held:               int, // bytes in the blocks of all arenas in use, and what its connections take besides
	pooled:             int, // bytes in free_arenas
	freed:              int, // bytes of blocks that malloc has again, since the last `_give_memory_back`
	is_full:            bool, // it said that there is no room
	visits:             ^Visit, // one that nobody has, see guest.odin
	visiting:           int, // so many that somebody has
}

// What a connection takes besides the memory of its request: here, in the kernel and in OpenSSL. 5 KB and 32 KB on Linux.
@(private="file")
CONNECTION_HOLDS     :: 8 * mem.Kilobyte
@(private="file")
TLS_CONNECTION_HOLDS :: 32 * mem.Kilobyte

@(private="file")
_holds :: proc(is_tls: bool) -> int {
	return is_tls ? TLS_CONNECTION_HOLDS : CONNECTION_HOLDS
}

// _has_room says whether the request of `c` may go on. All requests of a thread together may hold `Options.memory`.
// Without that, clients that send a lot, and never the end of it, take all the memory of the machine.
//
// A request that holds more than two of the smallest blocks has to leave half of that to the small ones, so they are
// answered meanwhile. What it holds itself does not count against it: one large request always fits.
@(private)
_has_room :: proc(c: ^Connection) -> bool {
	return has_room(arena_size(&c.transaction_arena))
}

/*
Says whether somebody who holds `own` bytes of this server thread may take `more` with `lend`. It is the same for a connection
that was taken over as for a request. One that `has_begun` to answer, or to save what it gets, may go on for longer than a new one
may come in. Otherwise each new one would end one of these.
*/
has_room :: proc(own: int, more := 0, has_begun := false) -> bool {
	most := _td.s.opts.memory
	if own + more > 2 * ARENA_SIZE {
		most = most / 4 * 3 if has_begun else most / 2
	}
	others := _td.held - own
	if others <= most {
		_td.is_full &&= others > most / 2
		return true
	}
	_say_full()
	return false
}

@(private="file")
_say_full :: proc() {
	if !_td.is_full {
		_td.is_full = true
		log.warnf("the requests and WebSockets of a thread hold %M, which is all that they may. Those that need more get a 503 until there is room again", _td.held)
	}
}

// The kernel takes what a client sends before anybody reads it, and keeps what a client does not take. That can be 6 MB for each
// connection, and nothing of it is in `Thread.held`. So clients that send and never read could fill the memory with it, and
// then the kernel ends the whole program.
//
// So once there are enough connections for that, every thread looks ten times a second. As long as the kernel has less for all of
// them together than half of what their requests may hold, one of them may have any amount. After that everybody has an equal
// share, and who has more is let go. Who is read, and who reads, has next to nothing there and stays.

@(private="file")
MOST_FOR_ONE :: 6 * mem.Megabyte // tcp_rmem of Linux

@(private="file")
LOOKS_AGAIN :: 100 * time.Millisecond

@(private="file")
_most_in_kernel :: proc(s: ^Server) -> int {
	return s.opts.memory * len(s.threads) / 2
}

@(private="file")
_connections_in_all :: proc(s: ^Server) -> int {
	return sync.atomic_load_explicit(&s._connections, .Relaxed) + (s.opts.connections_of_host() if s.opts.connections_of_host != nil else 0)
}

// _watch_kernel has this thread look at the kernel from now on, when there are enough connections.
@(private="file")
_watch_kernel :: proc() {
	s := _td.s
	if _td.curr_look != nil || s.opts.kept_by_kernel == nil {
		return
	}
	if _connections_in_all(s) > _most_in_kernel(s) / MOST_FOR_ONE {
		_td.curr_look = nbio.timeout(LOOKS_AGAIN, _look_at_kernel)
	}
}

@(private="file")
_look_at_kernel :: proc(_: ^nbio.Operation) {
	_td.curr_look = nil
	s := _td.s
	now := time.tick_now()._nsec
	if last := sync.atomic_load(&s._looked); now - last >= i64(LOOKS_AGAIN) / 2 {
		if _, is_mine := sync.atomic_compare_exchange_strong(&s._looked, last, now); is_mine {
			sync.atomic_store(&s._kept, s.opts.kept_by_kernel())
		}
	}
	most, kept := _most_in_kernel(s), sync.atomic_load(&s._kept)
	if kept > most {
		if !sync.atomic_exchange(&s._said_too_much, true) {
			log.warnf("the kernel has %M in use for what clients have sent too fast or do not take, and may have %M. Those with the most of it lose their connection", kept, most)
		}
		_let_go_of_the_heaviest(most / max(_connections_in_all(s), 1))
	} else if kept <= most / 2 {
		sync.atomic_store(&s._said_too_much, false)
	}
	_watch_kernel()
}

// _let_go_of_the_heaviest ends the connections of this thread for which the kernel has more than their share. A handler may
// still be at work for one, so only its socket ends here, and the connection does with the next thing that it tries.
@(private="file")
_let_go_of_the_heaviest :: proc(share: int) {
	if _td.active_connections > 0 {
		iter := xar.freelist_iterator(&_td.connections)
		for c, _ in xar.freelist_iterate_by_ptr(&iter) {
			if c.socket != {} && kept_by_kernel_for(c.socket) > share {
				let_go(c.socket)
				posix.shutdown(posix.FD(c.socket), .RDWR)
			}
		}
	}
	if _td.s.opts.let_go_of_the_heaviest != nil {
		_td.s.opts.let_go_of_the_heaviest(share)
	}
}

/*
Says how many bytes the client has confirmed since it connected, or -1 where nobody can say. A client that is slow confirms
something all the time, also while the kernel has no room for more.
*/
confirmed_by_client :: proc(socket: nbio.TCP_Socket) -> int {
	if ask := _td.s.opts.confirmed_by_client; ask != nil {
		return ask(socket)
	}
	return _confirmed_by(socket)
}

/* Says how much memory the kernel has in use for one socket. Zero where nobody can say. */
kept_by_kernel_for :: proc(socket: nbio.TCP_Socket) -> int {
	return _kept_for(socket)
}

/*
Has this thread of the server count so many bytes more, or less, for whoever keeps something for a client that is in no arena. It
counts like what the requests hold.
*/
hold :: proc(bytes: int) {
	_td.held += bytes
}

/*
Has a socket lose everything that is on its way when it is closed. Otherwise the kernel keeps what the client has not taken, and
tries for minutes to deliver it.
*/
let_go :: proc(socket: nbio.TCP_Socket) {
	linger := posix.linger{l_onoff = 1}
	posix.setsockopt(posix.FD(socket), posix.SOL_SOCKET, .LINGER, &linger, size_of(linger))
}

/*
Tracks whether a `Connection` is destroyed or detached while a user callback is on the call stack.

Callbacks (`Scan_Cb`, `Body_Cb`, `Send_Callback`) may synchronously release `c` back to the thread's
connection freelist (via `connection_detach` or an OOM path calling `_connection_destroy`). Because `c`
itself is freed/reusable once released, callers that touch `c` after invoking a callback link a
stack-allocated `_Destroy_Flag` onto `c._destroy_flag` before the call. If `_connection_release` runs
at any nesting depth, it walks `c._destroy_flag` and marks every active stack frame's `destroyed = true`
so outer frames can abort immediately on unwind without dereferencing `c`.
*/
@(private)
_Destroy_Flag :: struct {
	destroyed: bool,
	prev:      ^_Destroy_Flag,
}

@(private)
_destroy_flag_push :: #force_inline proc(c: ^Connection, flag: ^_Destroy_Flag) {
	flag^ = {prev = c._destroy_flag}
	c._destroy_flag = flag
}

@(private)
_destroy_flag_pop :: #force_inline proc(c: ^Connection, flag: ^_Destroy_Flag) -> (destroyed: bool) {
	if flag.destroyed {
		return true
	}
	c._destroy_flag = flag.prev
	return false
}

Connection :: struct {
	socket:            nbio.TCP_Socket,
	remote:            nbio.Endpoint,
	scanner:           Scanner,
	curr_recv:         ^nbio.Operation,
	_destroy_flag:     ^_Destroy_Flag,
	_graceful_close:   bool,
	_breaks_off:       bool, // see connection_break_off
	_visit:            ^Visit, // when somebody else has read the request and sends the answer, see guest.odin
	_early:            _Early, // what a host had received of it, see guest.odin
	_tls:              ^_Tls, // nil on a plain connection
	holds:             int, // see CONNECTION_HOLDS
	transaction_arena: Arena,
	temp_arena:        Arena,
	using ctx:         Ctx,
	// Where an idle keep-alive connection receives its next request line, so that waiting holds no arena block.
	_idle_buf:         [_IDLE_BUF_SIZE]byte,
}

// The TLS side of a connection, which owns its socket.
@(private)
_Tls :: struct {
	conn:      nbio_tls.Connection,
	receiving: bool,          // a recv is in flight
	on_sent:   Send_Callback, // of the send in flight
	sending:   int,           // its bytes
}

// Whether a recv is in flight on `c`, over TLS or not.
@(private)
_receiving :: #force_inline proc(c: ^Connection) -> bool {
	return c.curr_recv != nil || (c._tls != nil && c._tls.receiving)
}

_transaction_allocator_destroy :: proc(c: ^Connection) {
	arena_destroy(&c.transaction_arena)
}

_temp_allocator_destroy :: proc(c: ^Connection) {
	arena_destroy(&c.temp_arena)
}

@(require_results)
transaction_allocator_from_connection :: proc(c: ^Connection) -> runtime.Allocator {
	return _arena_allocator(&c.transaction_arena, false)
}

@(require_results)
transaction_allocator_from_ctx :: proc(ctx: ^Ctx) -> runtime.Allocator {
	return transaction_allocator_from_connection(_connection_of_context(ctx))
}

/*
Returns the transaction-scoped arena allocator for the current request/response.

Memory allocated here stays valid until the response finishes (reclaimed before the next keep-alive
request or on connection close). Supports tail-only `free`; does not support `free_all` from user code.
*/
transaction_allocator :: proc {
	transaction_allocator_from_connection,
	transaction_allocator_from_ctx,
}

@(require_results)
temp_allocator_from_connection :: proc(c: ^Connection) -> runtime.Allocator {
	return arena_allocator(&c.temp_arena)
}

@(require_results)
temp_allocator_from_ctx :: proc(ctx: ^Ctx) -> runtime.Allocator {
	return temp_allocator_from_connection(_connection_of_context(ctx))
}

/*
Returns the request-scoped temporary arena allocator (bound automatically to `context.temp_allocator`
inside handlers, `Body_Cb`, `Send_Callback`, `Scan_Cb`, and `response_defer` callbacks).

Supports `free_all` at any point.

When registering raw `core:nbio` callbacks directly,
rebind `context.temp_allocator = temp_allocator(ctx)` inside the callback before
allocating response data on `context.temp_allocator`.
*/
temp_allocator :: proc {
	temp_allocator_from_connection,
	temp_allocator_from_ctx,
}

/*
Per-request context passed to HTTP handlers and middleware.

Read request metadata from `req` and configure `res.status` / `res.headers` before sending starts.
All slices owned by `req` and `res` are transaction-scoped and invalidated once the response finishes.
*/
Ctx :: struct {
	req:   Request,
	res:   Response,
	_vars: [dynamic]_Context_Var,
}

@(private="file")
_Context_Var :: struct {
	id:  typeid,
	val: rawptr,
}

/*
Clones `var` onto `transaction_allocator(ctx)` and attaches it to `ctx` under type `T` for the
duration of the current request (retrieved via `context_get(ctx, T)`).
*/
context_add :: proc(ctx: ^Ctx, var: $T) -> (val: ^T, err: runtime.Allocator_Error) #optional_allocator_error {
	val = new_clone(var, transaction_allocator(ctx)) or_return
	_, err = append(&ctx._vars, _Context_Var{
		id  = T,
		val = val,
	})
	if err != nil {
		return nil, err
	}
	return val, nil
}

/* Returns the most recently added value of type `T` attached via `context_add`, or `nil` if absent. */
@(require_results)
context_get :: proc(ctx: ^Ctx, $T: typeid) -> ^T {
	#reverse for var in ctx._vars {
		if var.id == T {
			return (^T)(var.val)
		}
	}

	return nil
}

/* Parsed HTTP/1.1 request state for the current transaction. `headers` is read-only inside handlers. */
Request :: struct {
	budget:            Budget,
	line:              Request_Line,
	has_consumed_body: bool,
	headers:           Headers,
}

@(private)
_Deferred :: struct {
	trampoline: proc(ctx: ^Ctx, cb: rawptr, data: rawptr),
	cb:         rawptr,
	data:       rawptr,
}

/*
Outgoing HTTP/1.1 response state for the current transaction.

Set `status` and `headers` (via `set_header`) before calling `send`, `send_heading`, `send_file`,
`send_chunk`, or any `respond_*` procedure; `headers` becomes read-only once the heading is written.
`respond_plain`, `respond_html`, `respond_json`, `respond_file*`, and `set_content_length_header`
store default `Content-Type` / `Content-Length` in fast-path fields rather than `headers`, so
use `response_content_type` and `response_content_length` (instead of `headers_get`) to inspect them.
*/
Response :: struct {
	budget:   Budget,
	status:   Status,
	headers:  Headers,
	sent:     int,

	_buf:            [dynamic]byte,
	_deferred:       [dynamic]_Deferred,
	_last_send:      time.Time,
	_confirmed:      int, // what the client had confirmed at the last look, 0 before the first. See `_count_confirmed`
	_content_length: int, // 0 = unset, otherwise length + 1
	_sends:          i32,
	_state:          enum u8 {
		None,
		Handling,
		Sending,  // send or send_file is called at least once (and heading is sent).
		Sent,     // respond was called.
		Error,
	},
	_content_type:   u8, // 0 = unset, otherwise u8(Mime_Type) + 1
	_close_announced: bool, // `Connection: close` was written in the heading, so the connection must be closed.
	body_stays:      bool, // the body lies where it is for as long as the server runs, so a host does not have to copy it
}

#assert(len(Mime_Type) < 255)
when size_of(int) == 8 {
	#assert(size_of(Response) == 216)
}

// Overrides the limits applied to receiving the remaining request headers/body.
// The given pointer must live as long as the transaction.
request_set_limits :: proc(req: ^Request, limits: ^Limits) {
	budget_set_limits(&req.budget, limits)
}

// Overrides the limits applied to sending the response.
// The given pointer must live as long as the transaction.
response_set_limits :: proc(res: ^Response, limits: ^Limits) {
	budget_set_limits(&res.budget, limits)
}

/*
Registers a callback to run in LIFO order once all response sends finish (or when the connection
is closed/detached), before the transaction arenas are destroyed.

Use this to close file handles passed to `respond_file` / `respond_handle`, log completed
requests, or release non-arena resources. Do not close, destroy, or detach the connection
(`connection_close`, `connection_detach`) from inside a deferred callback.
*/
response_defer :: proc {
	response_defer_proc,
	response_defer_with_data,
}

response_defer_proc :: proc(ctx: ^Ctx, deferred: proc(ctx: ^Ctx)) -> runtime.Allocator_Error {
	assert(deferred != nil, "nil response_defer proc")
	trampoline :: proc(ctx: ^Ctx, cb: rawptr, _: rawptr) {
		(proc(ctx: ^Ctx))(cb)(ctx)
	}
	_, err := append(&ctx.res._deferred, _Deferred{
		trampoline = trampoline,
		cb         = rawptr(deferred),
	})
	return err
}

response_defer_with_data :: proc(ctx: ^Ctx, data: $T, deferred: proc(ctx: ^Ctx, data: T)) -> runtime.Allocator_Error {
	assert(deferred != nil, "nil response_defer proc")
	when size_of(T) <= size_of(rawptr) {
		packed: rawptr
		when size_of(T) > 0 {
			data := data
			intrinsics.mem_copy(&packed, &data, size_of(T))
		}
		trampoline :: proc(ctx: ^Ctx, cb: rawptr, data: rawptr) {
			val: T
			when size_of(T) > 0 {
				data := data
				intrinsics.mem_copy(&val, &data, size_of(T))
			}
			(proc(ctx: ^Ctx, data: T))(cb)(ctx, val)
		}
		_, err := append(&ctx.res._deferred, _Deferred{
			trampoline = trampoline,
			cb         = rawptr(deferred),
			data       = packed,
		})
		return err
	} else {
		copy_ptr := new_clone(data, transaction_allocator(ctx)) or_return
		trampoline :: proc(ctx: ^Ctx, cb: rawptr, data: rawptr) {
			(proc(ctx: ^Ctx, data: T))(cb)(ctx, (^T)(data)^)
		}
		_, err := append(&ctx.res._deferred, _Deferred{
			trampoline = trampoline,
			cb         = rawptr(deferred),
			data       = copy_ptr,
		})
		return err
	}
}

@(thread_local)
_td: ^Thread

// _make_threads makes what each thread has, and no thread.
@(private)
_make_threads :: proc(s: ^Server) -> runtime.Allocator_Error {
	s.threads = make([]Thread, _thread_count(s), s.allocator) or_return

	for &server_thread, i in s.threads {
		server_thread.s, server_thread.id = s, i + 1
		xar.init(&server_thread.connections, s.allocator)
		server_thread.doors = {s.socket, s.tls_socket}
		for doors, l in s._doors {
			if door := i % (len(doors) + 1); door > 0 {
				server_thread.doors[l] = doors[door - 1]
			}
		}
	}
	return nil
}

@(private="file")
_setup_threads :: proc(s: ^Server) -> runtime.Allocator_Error {
	_make_threads(s) or_return
	for &server_thread in s.threads[1:] {
		sync.wait_group_add(&s.running_threads, 1)
		server_thread.thread = thread.create_and_start_with_poly_data2(s, &server_thread, _server_thread, context)
		if server_thread.thread == nil {
			sync.wait_group_done(&s.running_threads)
			return .Out_Of_Memory
		}
	}
	_td = &s.threads[0]
	return nil
}

@(private="file")
_server_thread :: proc(s: ^Server, thread: ^Thread) {
	defer sync.wait_group_done(&s.running_threads)
	defer if context.temp_allocator.procedure == runtime.default_temp_allocator_proc {
		runtime.default_temp_allocator_destroy(auto_cast context.temp_allocator.data)
	}

	_td = thread
	defer _td = nil

	if err := nbio.acquire_thread_event_loop(); err != nil {
		// Should not happen AFAIK, the main thread has already successfully
		// done this, so .Unsupported is handled, could fail to allocate so lets
		// just record it and exit the thread.
		_server_record_err(s, err)
		shutdown(s)
		return
	}
	defer nbio.release_thread_event_loop()

	_server_thread_serve(thread)
}

@(private)
_tick :: proc(timeout: time.Duration = nbio.NO_TIMEOUT) -> nbio.General_Error {
	err := nbio.tick(timeout)
	when ODIN_OS != .Linux && ODIN_OS != .Windows {
		if err != nil && _go_on(nbio.current_thread_event_loop()) {
			return nil
		}
	}
	return err
}

@(private="file")
_server_thread_serve :: proc(thread: ^Thread) {
	if thread.s.opts.thread_initializer != nil {
		thread.s.opts.thread_initializer()
	}

	sync.one_shot_event_wait(&thread.s.serve)

	sync.mutex_lock(&thread.s.shutdown_mutex)
	thread.event_loop = nbio.current_thread_event_loop()
	sync.mutex_unlock(&thread.s.shutdown_mutex)

	if sync.atomic_load(&thread.s.shutting_down) {
		_server_thread_shutdown(thread)
		return
	}

	_arm_accepts(thread)

	_date_update(nil)

	for {
		if sync.atomic_load(&thread.s.shutting_down) {
			_server_thread_shutdown(thread)
			break
		}

		err := _tick()
		free_all(context.temp_allocator)
		if err != nil {
			_server_record_err(thread.s, err)
			shutdown(thread.s)
			_server_thread_shutdown(thread)
			break
		}
	}
}

@(private)
_is_scanning_request_line :: proc(c: ^Connection) -> bool {
	return c.res._state == .None && c.req.line.version == {}
}

@(private)
_connection_is_idle :: proc(c: ^Connection) -> bool {
	return _is_scanning_request_line(c) && c.scanner.read_head == c.scanner.write_head && c.res._sends == 0
}

// _thread_closes takes in nobody new, and lets go of everybody who has nothing to do.
@(private)
_thread_closes :: proc(thread: ^Thread) {
	for &ops in thread.accepts {
		for &op in ops {
			nbio.remove(op)
			op = nil
		}
	}

	nbio.remove(thread.curr_date)
	nbio.remove(thread.curr_look)
	thread.curr_date, thread.curr_look = nil, nil

	if thread.active_connections > 0 {
		iter := xar.freelist_iterator(&thread.connections)
		for c, _ in xar.freelist_iterate_by_ptr(&iter) {
			if _connection_is_idle(c) {
				_connection_destroy(c)
			}
		}
	}

	if thread.s.opts.thread_closing != nil {
		thread.s.opts.thread_closing()
	}
}

// _let_go_of_all closes the connections that are still there, whatever they are doing.
@(private)
_let_go_of_all :: proc(thread: ^Thread) {
	if thread.active_connections == 0 {
		return
	}
	iter := xar.freelist_iterator(&thread.connections)
	for c, _ in xar.freelist_iterate_by_ptr(&iter) {
		sock, t := c.socket, c._tls
		_connection_release(c)
		if t != nil {
			_close_socket(sock, t)
		} else if sock != {} {
			net.close(sock)
		}
	}
}

@(private="file")
_server_thread_shutdown :: proc(thread: ^Thread) {
	_thread_closes(thread)

	drain_err := false
	for _connections_of(thread) > 0 {
		err := _tick()
		free_all(context.temp_allocator)
		if err != nil {
			_server_record_err(thread.s, err)
			drain_err = true
			break
		}
	}

	if drain_err {
		_let_go_of_all(thread)
	} else {
		if err := _tick(timeout = 0); err != nil {
			_server_record_err(thread.s, err)
		}
		free_all(context.temp_allocator)
	}

	if thread.s.opts.thread_deinitializer != nil {
		thread.s.opts.thread_deinitializer()
	}

	sync.mutex_lock(&thread.s.shutdown_mutex)
	thread.event_loop = nil
	sync.mutex_unlock(&thread.s.shutdown_mutex)
}

/*
Initiates a graceful shutdown of `s`: stops accepting new connections, closes idle keep-alive
connections immediately, drains in-flight requests, and runs each server thread's
`thread_deinitializer` before `serve` / `listen_and_serve` returns.

Safe to call from any normal thread, including a request handler or worker thread.
Not safe to call directly from a POSIX signal handler because it acquires `s.shutdown_mutex`;
use `shutdown_async` from signal handlers instead.
*/
shutdown :: proc(s: ^Server) {
	sync.mutex_lock(&s.shutdown_mutex)
	defer sync.mutex_unlock(&s.shutdown_mutex)

	sync.atomic_store(&s.shutting_down, true)
	for &thread in s.threads {
		if thread.event_loop != nil {
			nbio.wake_up(thread.event_loop)
		}
	}
}

/*
Contextless, async-signal-safe version of `shutdown`.

Enqueues a graceful shutdown onto the server's main event loop via `nbio.exec_urgent` without
locking mutexes or allocating, making it signal safe.

Returns `true` if shutdown was triggered by this call, or `false` if the server is not currently
listening/serving, shutdown was already requested (e.g. a second Ctrl-C), or the event loop queue
is full.

Example:
	import "core:terminal"

	server := http.server_make({handlers = {http.handler_404}})

	terminal.set_termination_handler(proc "contextless" (server: rawptr) -> bool {
		return http.shutdown_async((^http.Server)(server))
	}, rawptr(&server))
	defer terminal.set_termination_handler(nil, nil)
*/
shutdown_async :: proc "contextless" (s: ^Server) -> bool {
	// nbio puts the operation into the queue of the event loop, and wakes the loop after that. The server can have ended by
	// then, so `serve` waits for whoever is still in here.
	sync.atomic_add(&s._ending, 1)
	defer sync.atomic_sub(&s._ending, 1)
	if sync.atomic_load(&s.shutting_down) {
		return false
	}
	if op := sync.atomic_exchange(&s._shutdown_op, nil); op != nil {
		if nbio.exec_urgent(op) {
			return true
		}
		sync.atomic_compare_exchange_strong(&s._shutdown_op, nil, op)
	}
	return false
}

@(private="file")
ACCEPT_RETRY_DELAY :: 50 * time.Millisecond

// An accept gives one connection per tick, so with long ticks a single one leaves connections waiting.
// Threads with no more connections than the average keep several in flight, the others one, which also
// keeps the connections spread evenly over the threads.
@(private)
_arm_accepts :: proc(thread: ^Thread) {
	n := 1
	average := _average_connections(thread.s)
	if _connections_of(thread) <= average {
		n = min(1 + average / 8, MAX_ACCEPTS)
	}
	for socket, l in thread.doors {
		if socket == {} {
			continue
		}
		for &op, i in thread.accepts[l][:n] {
			if op == nil {
				op = nbio.accept_poly3(socket, thread, l, i, _on_accept)
			}
		}
	}
}

// `l` is the listener: 0 for `socket`, 1 for `tls_socket`.
_on_accept :: proc(op: ^nbio.Operation, thread: ^Thread, l: int, i: int) {
	_submit_early(op.l)
	thread.accepts[l][i] = nil

	if sync.atomic_load(&thread.s.shutting_down) {
		if op.accept.err == nil && op.accept.client != {} {
			nbio.close(op.accept.client)
		}
		return
	}

	if op.accept.err != nil {
		switch op.accept.err {
		case .None:
			unreachable()
		case .Aborted, .Interrupted, .Would_Block, .Timeout:
			_arm_accepts(thread)
		case .Insufficient_Resources, .Network_Unreachable, .Unknown:
			if i > 0 {
				return // The first one, which is always armed, backs off for all.
			}
			log.warnf("http[t=%v]: msg=\"accept error, backing off\", err=%v, retry_in=%v", thread.id, op.accept.err, ACCEPT_RETRY_DELAY)
			thread.accepts[l][0] = nbio.timeout_poly2(ACCEPT_RETRY_DELAY, thread, l, proc(_: ^nbio.Operation, thread: ^Thread, l: int) {
				thread.accepts[l][0] = nil
				if sync.atomic_load(&thread.s.shutting_down) {
					return
				}
				_arm_accepts(thread)
			})
		case .Invalid_Argument, .Unsupported_Socket, .Not_Listening:
			log.errorf("http[t=%v]: msg=\"fatal accept error, stopping accept loop\", err=%v", thread.id, op.accept.err)
			_server_record_err(thread.s, op.accept.err)
			shutdown(thread.s)
		}
		return
	}

	_arm_accepts(thread)
	_take(thread, l, op.accept.client, op.accept.client_endpoint)

	// With many connections a tick is long, and an accept gives only one client for each. When the line at the door is
	// full, the kernel drops who comes then, and TCP tries again after 1, 2 and 4 seconds. So a busy thread takes in
	// everybody when that line is long. Not so with HTTPS: a handshake takes about a millisecond, and hundreds of them at
	// once would keep everybody else waiting.
	if _connections_of(thread) < BUSY || _is_tls(thread.s, l) {
		return
	}
	waiting := _waiting_at_door(thread.doors[0])
	if waiting < LONG_LINE {
		return
	}
	for _ in 0 ..< waiting {
		if _connections_of(thread) > _average_connections(thread.s) {
			break
		}
		client, remote := _accept_now(thread.doors[0]) or_break
		_take(thread, l, client, remote)
	}
}

// A line at the door from which on a busy thread takes in everybody. It is full with DEFAULT_BACKLOG.
@(private="file")
LONG_LINE :: 128

// With so many connections a thread is busy: it looks at the line at the door, and ends with a client at once.
@(private="file")
BUSY :: 512

@(private)
_connections_of :: #force_inline proc(thread: ^Thread) -> int {
	return thread.active_connections + thread.detached
}

@(private="file")
_average_connections :: proc(s: ^Server) -> int {
	return sync.atomic_load_explicit(&s._connections, .Relaxed) / max(1, len(s.threads))
}

@(private="file")
_is_tls :: proc(s: ^Server, l: int) -> bool {
	return s.opts.tls.vtable != nil && (l == 1 || s.opts.tls_port == nil)
}

// _take_in counts a connection from now on, unless there is no room for one more: then it is closed, and this gives nil.
@(private)
_take_in :: proc(thread: ^Thread, l: int, client: nbio.TCP_Socket, remote: Endpoint) -> ^Connection {
	if thread.held > thread.s.opts.memory {
		_say_full()
		nbio.close(client)
		return nil
	}
	_watch_kernel()
	is_tls := _is_tls(thread.s, l)
	c, err := xar.push(&thread.connections, Connection{
		socket = client,
		remote = remote,
		holds  = _holds(is_tls),
	})
	if err != nil {
		log.errorf("http[t=%v][c=%v]: msg=\"failed to push connection\", err=%v", thread.id, client, err)
		nbio.close(client)
		return nil
	}
	thread.active_connections += 1
	thread.held += c.holds
	sync.atomic_add_explicit(&thread.s._connections, 1, .Relaxed)

	// Elsewhere the connection has it from the listener (`serve`).
	when ODIN_OS == .Windows {
		_ = net.set_option(c.socket, .TCP_Nodelay, b32(true))
	}
	return c
}

@(private="file")
_take :: proc(thread: ^Thread, l: int, client: nbio.TCP_Socket, remote: Endpoint) {
	c := _take_in(thread, l, client, remote)
	switch {
	case c == nil:
	case _is_tls(thread.s, l):
		_tls_accept(c)
	case:
		_serve_connection(c)
	}
}

@(private="file")
_tls_accept :: proc(c: ^Connection) {
	t, err := new(_Tls, _td.s.allocator)
	if err != nil {
		_connection_destroy(c)
		return
	}
	if nbio_tls.connection_init(&t.conn, _td.s.opts.tls, c.socket, "", _td.s.allocator) != nil {
		free(t, _td.s.allocator)
		_connection_destroy(c)
		return
	}
	c._tls = t
	nbio_tls.handshake(&t.conn, proc(_: ^nbio_tls.Connection, err: nbio_tls.Error, c: rawptr) {
		c := (^Connection)(c)
		if err != nil {
			_connection_destroy(c)
			return
		}
		_serve_connection(c)
	}, c, _td.s.opts.tls_handshake_timeout)
}

// Closes the socket of `c`, through TLS when it has it, after `c` was released.
@(private="file")
_close_socket :: proc(sock: nbio.TCP_Socket, t: ^_Tls) {
	if t != nil {
		nbio_tls.connection_destroy(&t.conn)
		free(t, _td.s.allocator)
	} else if sock != {} {
		nbio.close(sock)
	}
}

// How long to wait before actually closing a connection.
// This is to make sure the client can fully receive the response.
@(private="file")
CONN_CLOSE_DELAY :: time.Millisecond * 500

// Sends a FIN, receives for at most CONN_CLOSE_DELAY (making sure the client gets our close / waiting for it to close too).
// Ultimately destroying the connection.
connection_close :: proc {
	connection_close_connection,
	connection_close_ctx,
}

connection_close_ctx :: proc(ctx: ^Ctx) {
	connection_close_connection(_connection_of_context(ctx))
}

/*
Ends a connection in the middle of an answer, so that the client notices. In HTTP/1.1 the last chunk is missing. In HTTP/1.0 an
answer has no other end than that of its connection, so the client gets a reset there, and over TLS no goodbye.
*/
connection_break_off :: proc(ctx: ^Ctx) {
	c := _connection_of_context(ctx)
	if c.req.line.version == {1, 0} && c.socket != {} {
		let_go(c.socket)
		c._breaks_off = true
	}
	connection_close(c)
}

connection_close_connection :: proc(c: ^Connection) {
	c.res._state   = .Error
	c.scanner.scan = {}
	if _cancel_curr_recv(c, graceful = true) {
		return
	}
	if c.res._sends > 0 {
		return
	}
	if c.socket == {} {
		_connection_destroy(c)
		return
	}

	if c._breaks_off {
		_connection_destroy(c)
		return
	}

	// The provider sends close_notify, and waits as long for the client as below.
	if c._tls != nil {
		nbio_tls.close(&c._tls.conn, proc(_: ^nbio_tls.Connection, _: nbio_tls.Error, c: rawptr) {
			_connection_destroy((^Connection)(c))
		}, c, CONN_CLOSE_DELAY)
		return
	}

	// What a client still sends is thrown away, or it might not get to read why it was refused. With many clients there is
	// neither time nor memory for that: the faster it is read, the more of it the kernel lets them send.
	if _td.active_connections >= BUSY {
		_connection_destroy(c)
		return
	}

	nbio.shutdown(c.socket, .Send)

	@(thread_local) junk: [64 * mem.Kilobyte]byte
	c.req.budget.timeout = CONN_CLOSE_DELAY
	c.scanner.last_recv_start = _now()
	c.curr_recv = nbio.recv_poly(c.socket, {junk[:]}, c, on_recv, all=true, timeout=c.req.budget.timeout)

	on_recv :: proc(op: ^nbio.Operation, c: ^Connection) {
		_submit_early(op.l)
		context.temp_allocator = temp_allocator(c)
		c.curr_recv = nil
		if !op.canceled && op.recv.err == nil && op.recv.received > 0 {
			c.req.budget.timeout -= _since(c.scanner.last_recv_start)
			if c.req.budget.timeout > 0 {
				c.scanner.last_recv_start = _now()
				c.curr_recv = nbio.recv_poly(c.socket, {junk[:]}, c, on_recv, all=true, timeout=c.req.budget.timeout)
				return
			}
		}

		_connection_destroy(c)
	}
}

// Stops `c.curr_recv` before tearing down `c`.
// If a `.Recv` is in flight, cancels it asynchronously and returns `true` so the caller yields
// teardown to the recv callback; otherwise removes any non-recv op synchronously and returns `false`.
@(private="file")
_cancel_curr_recv :: proc(c: ^Connection, graceful := false) -> (pending: bool) {
	if c._tls != nil && c._tls.receiving {
		c._graceful_close = graceful
		c.res._state      = .Error
		c.scanner.scan    = {}
		// Cancels a send in flight as well: it completes with an error, after the recv.
		nbio_tls.cancel(&c._tls.conn)
		return true
	}
	if c.curr_recv != nil {
		if c.curr_recv.type == .Recv {
			c._graceful_close = graceful
			c.res._state      = .Error
			c.scanner.scan    = {}
			nbio.cancel(c.curr_recv)
			return true
		}
		nbio.remove(c.curr_recv)
		c.curr_recv = nil
	}
	c._graceful_close = false
	return false
}

@(private)
_connection_on_recv_canceled :: proc(c: ^Connection) {
	if c.res._sends == 0 {
		if c._graceful_close {
			connection_close(c)
		} else {
			_connection_destroy(c)
		}
	}
}

@(private)
_connection_run_deferred :: proc(c: ^Connection) {
	if len(c.res._deferred) == 0 {
		return
	}

	prev_temp := context.temp_allocator
	context.temp_allocator = temp_allocator(c)
	defer context.temp_allocator = prev_temp

	destroy_flag: _Destroy_Flag
	_destroy_flag_push(c, &destroy_flag)

	for len(c.res._deferred) > 0 {
		deferred := pop(&c.res._deferred)
		deferred.trampoline(&c.ctx, deferred.cb, deferred.data)
		assert(!destroy_flag.destroyed, "cannot destroy or detach connection inside response_defer")
	}

	_destroy_flag_pop(c, &destroy_flag)
}

@(private="file")
_connection_release :: proc(c: ^Connection) {
	if c.curr_recv != nil && c.curr_recv.type != .Recv {
		nbio.remove(c.curr_recv)
	}
	c.curr_recv = nil
	c.scanner.scan = {}
	_forget_early(c)
	for flag := c._destroy_flag; flag != nil; flag = flag.prev {
		flag.destroyed = true
	}
	c._destroy_flag = nil

	_connection_run_deferred(c)

	_temp_allocator_destroy(c)
	_transaction_allocator_destroy(c)
	_td.held -= c.holds

	// `xar.linear_search` checks chunk pointer ranges (O(log N)), not individual connections.
	idx, ok := xar.linear_search(&_td.connections, c)
	assert(ok)
	xar.release(&_td.connections, idx)
	_td.active_connections -= 1
	assert(_td.active_connections >= 0)
	sync.atomic_sub_explicit(&_td.s._connections, 1, .Relaxed)
}

@(private)
_connection_abort :: proc(c: ^Connection, skip_graceful := true) {
	if c._visit != nil {
		c.res.status = .Internal_Server_Error
		_visit_over(c._visit, nil)
		return
	}
	c.scanner.scan = {}
	c.res._state   = .Error
	_check_send_done(c, skip_graceful = skip_graceful)
}

@(private)
_connection_destroy_deferred :: proc(c: ^Connection) {
	if _cancel_curr_recv(c) {
		return
	}
	if c.socket == {} {
		_connection_destroy(c)
		return
	}
	c.curr_recv = nbio.next_tick_poly(c, proc(_: ^nbio.Operation, c: ^Connection) {
		c.curr_recv = nil
		if c.res._sends > 0 { return }
		_connection_destroy(c)
	})
}

_connection_destroy :: proc(c: ^Connection) {
	assert(c.res._sends == 0, "cannot destroy connection while sends are in flight")
	if _cancel_curr_recv(c) {
		return
	}
	sock, t := c.socket, c._tls
	_connection_release(c)
	_close_socket(sock, t)
}

@(require_results)
remote_endpoint :: proc(ctx: ^Ctx) -> nbio.Endpoint {
	c := _connection_of_context(ctx)
	if c.remote == {} && c._visit == nil { // it came from a host. A visit has no connection that could be asked
		c.remote = net.peer_endpoint(c.socket) or_else {}
	}
	return c.remote
}

/*
Removes the connection from the server pool without closing the socket, returning the underlying
`socket` and a copy of any unread bytes still buffered in `c.scanner`. Over TLS, `tls` is what has to read and write the
socket, through its provider, and it may have read more than it has given to the server.

Requires no in-flight sends (`res._sends == 0`), and `allocator` must not be the connection's
`transaction_allocator` or `temp_allocator` (both are destroyed on detach). Runs any registered
`response_defer` callbacks; on success, the caller takes ownership of `socket`, which `connection_over` closes, and of
`buffered`. On allocation error, the connection is closed and destroyed so it cannot be orphaned;
in either case `ctx` must not be touched afterwards.

The connection still belongs to its thread. Until `connection_over` it counts when new ones are spread over the
threads, what it takes counts with the memory of the requests, and the thread does not end before it.
*/
@(require_results)
connection_detach :: proc(ctx: ^Ctx, allocator := context.allocator) -> (socket: nbio.TCP_Socket, tls: ^nbio_tls.Connection, buffered: []byte, err: runtime.Allocator_Error) {
	c := _connection_of_context(ctx)
	assert(c.res._sends == 0, "cannot detach connection while sends are in flight")
	assert(c.curr_recv == nil || c.curr_recv.type != .Recv, "cannot detach connection while a recv is in flight")
	assert(c._tls == nil || !c._tls.receiving, "cannot detach connection while a recv is in flight")
	assert(allocator.data != &c.temp_arena && allocator.data != &c.transaction_arena, "cannot allocate detached buffer from connection's arena")

	unread := c.scanner.buf[c.scanner.read_head:c.scanner.write_head]
	if len(unread) + len(c._early.rest) > 0 {
		buffered, err = make([]byte, len(unread) + len(c._early.rest), allocator)
		if err != nil {
			_connection_destroy(c)
			return
		}
		copy(buffered, unread)
		copy(buffered[len(unread):], c._early.rest)
	}

	socket = c.socket
	if c._tls != nil {
		tls = &c._tls.conn
	}
	_connection_release(c)
	_td.detached += 1
	_td.held += _holds(tls != nil)
	sync.atomic_add_explicit(&_td.s._connections, 1, .Relaxed)
	return
}

/* Closes a connection that `connection_detach` gave away. Call it on the thread of that connection. */
connection_over :: proc(socket: nbio.TCP_Socket, tls: ^nbio_tls.Connection) {
	assert(_td.detached > 0, "connection_over without a connection that was detached on this thread")
	_td.detached -= 1
	_td.held -= _holds(tls != nil)
	sync.atomic_sub_explicit(&_td.s._connections, 1, .Relaxed)
	_close_socket(socket, container_of(tls, _Tls, "conn") if tls != nil else nil)
}

/* Whether the request came over TLS. */
@(require_results)
is_https :: proc(ctx: ^Ctx) -> bool {
	return _connection_of_context(ctx)._tls != nil
}

_invalid_request :: proc(c: ^Connection, status: Status) {
	c.scanner.scan = {}
	if c.res._state != .None && c.res._state != .Handling {
		c.res._state = .Error
		_check_send_done(c)
		return
	}
	// Force `_response_must_close` so `Connection: close` is emitted without allocating a header table.
	c.req.has_consumed_body = false
	c.res._content_length   = 0
	c.res._content_type     = 0
	c.res.headers           = {allocator = transaction_allocator(c)}
	c.res.status            = status
	respond(&c.ctx)
}

_serve_connection :: proc(c: ^Connection) {
	backing := _arena_backing_allocator(_td.s)
	c.temp_arena.c              = c
	c.temp_arena.backing        = backing
	c.transaction_arena.c       = c
	c.transaction_arena.backing = backing

	if err := _scanner_reset(&c.scanner, c); err != nil {
		log.errorf("http[t=%v][c=%v]: msg=\"scanner_reset allocation error\", err=%v", _td.id, c.socket, err)
		_connection_destroy(c)
		return
	}
	_temp_allocator_destroy(c)

	c.ctx = {}

	allocator := transaction_allocator(c)

	budget_init(&c.req.budget, &_td.s.opts.request_limits)
	if c.scanner.write_head > 0 {
		budget_update(&c.req.budget, c.scanner.write_head, 0)
	}
	budget_init(&c.res.budget, &_td.s.opts.response_limits)

	c.req.headers.allocator  = allocator
	c.res.headers.allocator  = allocator
	c._vars.allocator         = allocator
	c.res._buf.allocator      = allocator
	c.res._deferred.allocator = allocator

	scan_line(&c.scanner, _on_rline1)
}

_on_rline1 :: proc(c: ^Connection, line: []byte) {
	if len(line) == 0 {
		scan_line(&c.scanner, _on_rline)
		return
	}

	_on_rline(c, line)
}

@(private="file")
_on_rline :: proc(c: ^Connection, line: []byte) {
	line, err := request_line_parse(string(line))
	if err != nil {
		#partial switch err {
		case .Method_Not_Implemented: _invalid_request(c, .Not_Implemented)
		case:                         _invalid_request(c, .Bad_Request)
		}
		return
	}

	if line.version.major != 1 {
		_invalid_request(c, .HTTP_Version_Not_Supported)
		return
	}

	c.req.line = line

	_consume_buffered_headers(c)
}

@(private="file")
_parse_and_add_header :: proc(c: ^Connection, line: []byte) -> bool {
	key, value, ok := header_parse(string(line))
	if !ok {
		_invalid_request(c, .Bad_Request)
		return false
	}
	return _request_add_header(c, key, value)
}

@(private="file")
_consume_buffered_headers :: proc(c: ^Connection) {
	s := &c.scanner
	if s.allocator != &c.transaction_arena || s.buf_reusable {
		scan_line(s, _on_header)
		return
	}

	for {
		avail := s.buf[s.read_head:s.write_head]
		idx := _find_crlf(avail)
		if idx < 0 {
			scan_line(s, _on_header)
			return
		}

		line := avail[:idx]
		s.read_head += idx + 2

		if len(line) == 0 {
			_on_headers(c)
			return
		}

		if !_parse_and_add_header(c, line) {
			return
		}
	}
}

@(private="file")
_on_header :: proc(c: ^Connection, line: []byte) {
	if len(line) == 0 {
		_on_headers(c)
		return
	}

	if !_parse_and_add_header(c, line) {
		return
	}

	_consume_buffered_headers(c)
}

// Enforces max_headers and appends a parsed header/trailer to c.req.headers.
@(private)
_request_add_header :: proc(c: ^Connection, key, val: string) -> bool {
	if _td.s.opts.max_headers > 0 && headers_len(c.req.headers) >= _td.s.opts.max_headers {
		_invalid_request(c, .Request_Header_Fields_Too_Large)
		return false
	}

	if alloc_err := headers_add(&c.req.headers, key, val); alloc_err != nil {
		_invalid_request(c, .Internal_Server_Error)
		return false
	}

	return true
}

@(private="file")
_on_headers :: proc(c: ^Connection) {
	if !_validate_headers(c) {
		_invalid_request(c, .Bad_Request)
		return
	}
	if !_normalize_absolute_target(c) {
		return
	}

	c.res._state = .Handling
	budget_reset(&c.req.budget, &_td.s.opts.body_limits)
	_headers_set_readonly(&c.req.headers)

	// An options request with the "*" is a no-op/ping request to
	// check for server capabilities and should not be sent to handlers.
	if c.req.line.method == .Options && c.req.line.target == "*" {
		c.res.status = .OK
		respond(&c.ctx)
	} else {
		context.temp_allocator = temp_allocator(c)
		c.ctx._vars.allocator   = transaction_allocator(c)
		c.res.status = .OK
		assert(len(_td.s.opts.handlers) > 0, "HTTP server does not have a request handler set")
		handle(_td.s.opts.handlers, &c.ctx)
	}
}

_validate_headers :: proc(c: ^Connection) -> bool {
	// RFC 9112 6.1 / 6.3: Inspect all Transfer-Encoding headers; accept only a single "chunked" coding on HTTP/1.1.
	te_n := 0
	{
		iter := headers_get_all_iterator(&c.req.headers, .Transfer_Encoding)
		for enc_header in headers_get_all_iter(&iter) {
			te_n += 1
			if te_n > 1 {
				return false
			}

			if !_headers_eq(enc_header, "chunked") {
				return false
			}
		}
	}

	if te_n > 0 && c.req.line.version == {1, 0} {
		return false
	}

	// RFC 9112 6.3: Reject requests containing both Transfer-Encoding and Content-Length,
	// multiple Content-Length headers, or an invalid Content-Length value.
	clen := 0
	{
		content_length_n := 0
		iter := headers_get_all_iterator(&c.req.headers, .Content_Length)
		for cl_val in headers_get_all_iter(&iter) {
			if te_n > 0 {
				return false
			}

			content_length_n += 1
			if content_length_n > 1 {
				return false
			}

			parsed_cl, ok := parse_int(cl_val)
			if !ok {
				return false
			}
			clen = parsed_cl
		}
	}

	// RFC 7230 5.4: Server MUST respond with 400 to any request
	// with multiple "Host" header fields.
	{
		host_n := 0
		iter := headers_get_all_iterator(&c.req.headers, .Host)
		for host in headers_get_all_iter(&iter) {
			host_n += 1
			if host_n > 1 || !_host_is_valid(host) {
				return false
			}
		}

		// RFC 9112 §3.2: A server MUST respond with a 400 (Bad Request) status code to any
		// HTTP/1.1 request message that lacks a Host header field, or any request with multiple Host headers.
		if host_n > 1 || (c.req.line.version != {1, 0} && host_n != 1) {
			return false
		}
	}

	c.req.has_consumed_body = te_n == 0 && clen == 0
	return true
}

// _normalize_absolute_target turns an absolute-form target (`http://host/path`) into its origin-form (`/path`,
// or `/` when empty) and replaces the Host header with its authority (RFC 9112 §3.2.2).
@(private="file")
_normalize_absolute_target :: proc(c: ^Connection) -> bool {
	target := c.req.line.target
	rest: string
	switch {
	case len(target) >= 7 && _headers_eq(target[:7], "http://"):
		rest = target[7:]
	case len(target) >= 8 && _headers_eq(target[:8], "https://"):
		rest = target[8:]
	case:
		return true
	}

	end := len(rest)
	for b, i in transmute([]byte)rest {
		if b == '/' || b == '?' {
			end = i
			break
		}
	}
	authority, tail := rest[:end], rest[end:]
	if len(authority) == 0 || !_host_is_valid(authority) {
		_invalid_request(c, .Bad_Request)
		return false
	}
	if alloc_err := headers_set(&c.req.headers, .Host, authority); alloc_err != nil {
		_invalid_request(c, .Internal_Server_Error)
		return false
	}
	switch {
	case len(tail) == 0:
		c.req.line.target = "/"
	case tail[0] == '?':
		buf, alloc_err := make([]byte, 1 + len(tail), transaction_allocator(c))
		if alloc_err != nil {
			_invalid_request(c, .Internal_Server_Error)
			return false
		}
		buf[0] = '/'
		copy(buf[1:], tail)
		c.req.line.target = string(buf)
	case:
		c.req.line.target = tail
	}
	return true
}

// _host_is_valid says whether a Host could be a name or an address, with or without a port (RFC 9112 §3.2). An empty one
// is right where a request has no authority. A comma is not: it is how several Host headers are joined.
@(private="file")
_host_is_valid :: proc(host: string) -> bool {
	if len(host) == 0 {
		return true
	}
	if host[0] == '[' {
		close := strings.index_byte(host, ']')
		if close <= 1 {
			return false
		}
		for c in transmute([]byte)host[1:close] {
			switch c {
			case '0'..='9', 'a'..='f', 'A'..='F', ':', '.':
			case:
				return false
			}
		}
		rest := host[close + 1:]
		if len(rest) == 0 {
			return true
		}
		return rest[0] == ':' && _port_is_valid(rest[1:])
	}

	name, has_colon, port := strings.partition(host, ":")
	if len(name) == 0 {
		return false
	}
	for c in transmute([]byte)name {
		switch c {
		case 'a'..='z', 'A'..='Z', '0'..='9', '-', '.', '_', '~', '%', '!', '$', '&', '\'', '(', ')', '*', '+', ';', '=':
		case:
			return false
		}
	}
	return len(has_colon) == 0 || _port_is_valid(port)
}

@(private="file")
_port_is_valid :: proc(port: string) -> bool {
	n := 0
	for c in transmute([]byte)port {
		if c < '0' || c > '9' {
			return false
		}
		n = n * 10 + int(c - '0')
		if n > 65535 {
			return false
		}
	}
	return true
}

@(private="file")
_prep_shutdown_op :: proc(s: ^Server) {
	shutdown_op := nbio.prep_next_tick(proc(op: ^nbio.Operation) {
		shutdown((^Server)(op.user_data[0]))
	})
	shutdown_op.user_data[0] = s
	sync.atomic_store(&s._shutdown_op, shutdown_op)
}

/*
Acquires the calling thread's `nbio` event loop, binds and starts listening on the configured
endpoint (populating `s.endpoint`, and `s.tls_endpoint` for `Options.tls_port`), and prepares `shutdown_async` without spawning worker threads
yet.

Use together with `serve` and `server_destroy` when you need to run code between binding the socket and
starting the accept loop — for example to inspect an `OS_ASSIGNED_PORT` on `s.endpoint`, drop OS
privileges while still single-threaded, or signal readiness. `listen`, `serve`, and `server_destroy` must
be called on the same thread.
*/
@(require_results)
listen :: proc(s: ^Server) -> (err: Error) {
	if s.allocator.procedure == nil {
		s.allocator = context.allocator
	}
	_options_apply_defaults(&s.opts)
	s._serve_err = nil

	_acquire_event_loop(s) or_return
	s._has_event_loop = true
	defer if err != nil {
		server_destroy(s)
	}

	if listen_err := _listen(s); listen_err != nil {
		switch lerr in listen_err {
		case nbio.Listen_Error:        return lerr
		case nbio.Create_Socket_Error: return lerr
		case nbio.Bind_Error:          return lerr
		}
	}

	_prep_shutdown_op(s)
	return nil
}

/*
Spawns the server's worker threads and serves requests on `s` until `shutdown` or `shutdown_async`
is called (or a fatal event-loop error occurs).

Call after `listen`, or pass a pre-bound listening `socket` (must already be associated with the
calling thread's event loop on Windows). When passing a custom `socket`, the caller retains
ownership and is responsible for closing it (`server_destroy` only closes sockets opened by `listen`).
Always defer `server_destroy(&s)` to clean up worker threads, arenas, and event-loop references.
Must be called on the same thread as `listen` (if called) and `server_destroy`. Calls
`free_all(context.temp_allocator)` on the calling thread every event-loop tick, so do not retain
temp-allocated data across `serve`.
*/
@(require_results)
serve :: proc(s: ^Server, socket: nbio.TCP_Socket = {}) -> (err: Serve_Error) {
	if socket != {} {
		assert(s.socket == {}, "server is already listening on a socket")
		s.socket = socket
		s._owns_socket = false
		if bound_ep, ep_err := nbio.bound_endpoint(socket); ep_err == nil {
			s.endpoint = bound_ep
		}
	}
	assert(s.socket != {}, "server is not listening; call listen first or pass a pre-bound socket")
	assert(s.opts.tls_port == nil || s.tls_socket != {}, "tls_port is listened on by listen")
	_validate_handlers(s.opts.handlers, "HTTP server does not have a request handler set")

	if s.allocator.procedure == nil {
		s.allocator = context.allocator
	}
	_options_apply_defaults(&s.opts)

	if !s._has_event_loop {
		_acquire_event_loop(s) or_return
		s._has_event_loop = true
	}

	if sync.atomic_load(&s._shutdown_op) == nil && !sync.atomic_load(&s.shutting_down) {
		_prep_shutdown_op(s)
	}

	_doors_without_delay(s)

	if thread_err := _setup_threads(s); thread_err != nil {
		return General_Error.Allocation_Failed
	}

	sync.one_shot_event_signal(&s.serve)
	_server_thread_serve(_td)
	if op := sync.atomic_exchange(&s._shutdown_op, nil); op != nil {
		nbio.reattach(op)
	}
	sync.wait(&s.running_threads)
	for sync.atomic_load(&s._ending) > 0 {
		thread.yield()
	}
	return s._serve_err
}

// _doors_without_delay sets TCP_NODELAY where clients come in. Their connections inherit it, which saves a system call for each one.
// Not on Windows.
@(private)
_doors_without_delay :: proc(s: ^Server) {
	when ODIN_OS != .Windows {
		for socket in ([2]nbio.TCP_Socket{s.socket, s.tls_socket}) {
			if socket != {} {
				_ = net.set_option(socket, .TCP_Nodelay, b32(true))
			}
		}
		for doors in s._doors {
			for door in doors {
				_ = net.set_option(door, .TCP_Nodelay, b32(true))
			}
		}
	}
}

/*
Cleans up all resources owned by `s` (worker threads, connection pools, arenas, listener socket
created by `listen`, and event-loop reference).

Safe and idempotent to defer immediately after `server_make` (even if `listen` fails or `serve`
is not called). Must be called on the same thread as `listen` and `serve`.
*/
server_destroy :: proc(s: ^Server) {
	if s.threads != nil {
		sync.atomic_store(&s.shutting_down, true)
		sync.one_shot_event_signal(&s.serve)
		for &t in s.threads[1:] {
			if t.thread != nil {
				thread.destroy(t.thread)
				t.thread = nil
			}
		}
	}

	if op := sync.atomic_exchange(&s._shutdown_op, nil); op != nil {
		nbio.reattach(op)
	}

	if s.socket != {} {
		if s._owns_socket {
			net.close(s.socket)
		}
		s.socket = {}
		s._owns_socket = false
	}
	for &doors in s._doors {
		for door in doors {
			net.close(door)
		}
		delete(doors)
		doors = {}
	}
	if s.tls_socket != {} {
		net.close(s.tls_socket)
		s.tls_socket = {}
	}

	if s._has_event_loop {
		nbio.release_thread_event_loop()
		s._has_event_loop = false
	}

	if s.threads != nil {
		for &t in s.threads {
			xar.freelist_destroy(&t.connections)
			_server_thread_free_arenas_destroy(&t)
		}
		if len(s.threads) > 0 && _td == &s.threads[0] {
			_td = nil
		}
		delete(s.threads, s.allocator)
		s.threads = nil
	}

	s.endpoint        = {}
	s.tls_endpoint    = {}
	s.serve           = {}
	s.running_threads = {}
	s._serve_err      = nil
	sync.atomic_store(&s.shutting_down, false)
}

/*
Binds `s`, starts worker threads, and blocks serving requests until `shutdown` or `shutdown_async`
is called (or a fatal event-loop error occurs), cleaning up all resources before returning.

Calls `free_all(context.temp_allocator)` on the calling thread every event-loop tick, so do not
retain temp-allocated data across `listen_and_serve`.
*/
@(require_results)
listen_and_serve :: proc(s: ^Server) -> Error {
	listen(s) or_return
	defer server_destroy(s)
	if err := serve(s); err != nil {
		switch serr in err {
		case General_Error:     return serr
		case nbio.Accept_Error: return serr
		}
	}
	return nil
}

// Validates HTTP field-value / chunk-line bytes, rejecting CTLs (< 0x20 except HTAB) and DEL (0x7F).
@(private)
_valid_field_bytes :: proc(data: []byte) -> bool {
	for b in data {
		if (b < 0x20 && b != '\t') || b == 0x7f {
			return false
		}
	}
	return true
}

// Parses a header line into a validated token key and trimmed field value.
@(require_results)
header_parse :: proc(line: string) -> (key, value: string, ok: bool) #no_bounds_check {
	colon := strings.index_byte(line, ':')
	(colon > 0) or_return

	key = line[:colon]
	headers_valid_key(key) or_return

	value = strings.trim(line[colon + 1:], " \t")
	_valid_field_bytes(transmute([]byte)value) or_return
	ok = true
	return
}

// PERF: we could read the next request after "consume body" is done already, while response is still being sent

_write_response_heading :: proc(ctx: ^Ctx, extra_cap := 0) -> (err: runtime.Allocator_Error) {
	append_str :: #force_inline proc(buf: ^[dynamic]byte, s: string) -> runtime.Allocator_Error {
		_, aerr := append(buf, s)
		return aerr
	}

	res := &ctx.res
	assert(len(res._buf) == 0)
	defer if err != nil {
		clear(&res._buf)
	}

	c := _connection_of_context(ctx)

	// PERF: to avoid resizes and reallocs of the buffer.
	// We could keep a list of buffers instead.

	MIN             :: len("HTTP/1.1 200 \r\ndate: \r\ncontent-length: 1000\r\n") + DATE_LENGTH
	AVG_HEADER_SIZE :: 20
	reserve_size    := MIN + (AVG_HEADER_SIZE * headers_len(res.headers)) + (res._content_type != 0 ? 40 : 0) + extra_cap
	_ = reserve(&res._buf, reserve_size)

	append_str(&res._buf, "HTTP/1.1 ") or_return

	status := status_string(res.status)
	if status == "" {
		buf: [20]byte
		append_str(&res._buf, strconv.write_int(buf[:], i64(res.status), 10)) or_return
		append_str(&res._buf, " \r\n") or_return
	} else {
		append_str(&res._buf, status) or_return
		append_str(&res._buf, "\r\n") or_return
	}

	// Per RFC 9910 6.6.1 a Date header must be added in 2xx, 3xx, 4xx responses.
	if !headers_has(res.headers, .Date) {
		append_str(&res._buf, "Date: ") or_return
		if _, aerr := append(&res._buf, .._td.date[:]); aerr != nil {
			return aerr
		}
		append_str(&res._buf, "\r\n") or_return
	}

	if _response_allows_body(c) && res._content_length > 0 && !headers_has(res.headers, .Content_Length) && !headers_has(res.headers, .Transfer_Encoding) {
		append_str(&res._buf, "Content-Length: ") or_return
		buf: [20]byte
		append_str(&res._buf, strconv.write_int(buf[:], i64(res._content_length - 1), 10)) or_return
		append_str(&res._buf, "\r\n") or_return
	}

	if res._content_type != 0 && !headers_has(res.headers, .Content_Type) {
		append_str(&res._buf, "Content-Type: ") or_return
		append_str(&res._buf, mime_to_content_type(Mime_Type(res._content_type - 1))) or_return
		append_str(&res._buf, "\r\n") or_return
	}

	if _response_must_close(c) && !headers_has_token(&res.headers, .Connection, "close") {
		append_str(&res._buf, "Connection: close\r\n") or_return
		res._close_announced = true
	}

	for i := 0; header, value in headers_iter(&res.headers, &i) {
		headers_valid_key(header) or_continue
		append_str(&res._buf, header) or_return
		append_str(&res._buf, ": ") or_return

		for value := value; part in header_value_iterator(&value) {
			append_str(&res._buf, part) or_return
		}

		append_str(&res._buf, "\r\n") or_return
	}

	append_str(&res._buf, "\r\n") or_return

	_headers_set_readonly(&res.headers)
	return nil
}

Send_Error :: nbio.Send_File_Error

/*
Callback invoked on the owning server thread when a `send`, `send_chunk`, `send_file`, or
`send_heading` operation completes.

May be invoked synchronously (e.g. on `HEAD`, empty post-heading sends, or immediate send
errors / already-errored connections); stop sending when `err != nil`.
*/
Send_Callback :: proc(ctx: ^Ctx, err: Send_Error)

@(private)
_send_error_skip_graceful_close :: proc(err: Send_Error) -> bool {
	tcp_err, is_tcp := err.(nbio.TCP_Send_Error)
	if !is_tcp {
		return false
	}

	#partial switch tcp_err {
	case .Connection_Closed, .Not_Connected, .Network_Unreachable, .Host_Unreachable, .Timeout, .Invalid_Argument:
		return true
	}
	return false
}

_on_send :: proc(op: ^nbio.Operation, c: ^Connection, on_sent: Send_Callback) {
	_submit_early(op.l)
	#partial switch op.type {
	case .Send:
		err: Send_Error
		if op.send.err != nil {
			err = op.send.err.(nbio.TCP_Send_Error)
		}

		// Make sure the buffers given to the send are still not poisoned.
		// Hard to catch without it because there is no direct use after the `send` call.
		total := 0
		for buf in op.send.bufs {
			assert(sanitizer.address_region_is_poisoned(buf) == nil)
			total += len(buf)
		}
		_on_sent(c, on_sent, op.send.sent, total, err, op.send.bufs)

	case .Send_File:
		_on_sent(c, on_sent, op.sendfile.sent, op.sendfile.nbytes, op.sendfile.err, nil)

	case:
		unimplemented("_on_send type")
	}
}

// A TLS send gives everything or an error.
@(private)
_on_tls_send :: proc(_: ^nbio_tls.Connection, n: int, err: nbio_tls.Error, c: rawptr) {
	c := (^Connection)(c)
	serr: Send_Error
	switch e in err {
	case nbio_tls.TLS_Error:
		#partial switch e {
		case .None:
		case .Timeout: serr = nbio.TCP_Send_Error.Timeout
		case:          serr = nbio.TCP_Send_Error.Connection_Closed
		}
	case nbio.TCP_Send_Error:     serr = e
	case nbio.TCP_Recv_Error:     serr = nbio.TCP_Send_Error.Connection_Closed
	case runtime.Allocator_Error: serr = nbio.TCP_Send_Error.Insufficient_Resources
	}
	if e, is_tcp := serr.(nbio.TCP_Send_Error); is_tcp && e == .Timeout && _goes_on_over_tls(c) {
		return
	}
	_on_sent(c, c._tls.on_sent, n, c._tls.sending, serr, nil)
}

@(private="file")
_on_sent :: proc(c: ^Connection, on_sent: Send_Callback, sent, total: int, err: Send_Error, bufs: [][]byte) {
	context.temp_allocator = temp_allocator(c)
	err := err

	if sent > 0 {
		budget_update(&c.res.budget, sent, _since(c.res._last_send))
		c.res.sent += sent
	}

	// A send that has waited until a look goes on, unless the time of the client is up. Over TLS that is decided already.
	is_looked_at := false
	if e, is_tcp := err.(nbio.TCP_Send_Error); is_tcp && e == .Timeout && c._tls == nil && c.res._state != .Error {
		if sent == 0 {
			_count_confirmed(c)
		}
		if is_looked_at = c.res.budget.timeout != 0; is_looked_at {
			err = nil
		}
	}

	if err == nil && sent == 0 && total > 0 && !is_looked_at {
		err = nbio.TCP_Send_Error.Connection_Closed
	}

	if err == nil && c.res._state != .Error {
		if q := context_get(&c.ctx, _Send_Queue); q != nil && queue.len(q^) == int(c.res._sends) {
			front := queue.front_ptr(q)
			if sent == 0 && is_looked_at || sent > 0 && _advance_pending(front, sent) {
				derr, ok := _dispatch_front(c, front)
				if ok {
					return
				}
				err = derr
				if err == nil {
					_finish_send(c, on_sent, nbio.TCP_Send_Error.Connection_Closed, skip_graceful_override = false)
					return
				}
			}
		} else if bufs != nil && sent < total {
			derr, ok := _dispatch_bufs(c, slice.advance_slices(bufs, sent), on_sent, allow_chunk = false)
			if ok {
				return
			}
			err = derr
		}
	}

	_finish_send(c, on_sent, err)
}

@(private)
_finish_send :: proc(c: ^Connection, on_sent: Send_Callback, err: Send_Error, skip_graceful_override: Maybe(bool) = nil) {
	err := err
	if err != nil {
		c.res._state = .Error
	}
	skip_graceful := skip_graceful_override.? or_else _send_error_skip_graceful_close(err)

	cb := on_sent
	cb_err := err
	if cb_err == nil && c.res._state == .Error {
		cb_err = nbio.TCP_Send_Error.Connection_Closed
	}
	for {
		if q := context_get(&c.ctx, _Send_Queue); q != nil && queue.len(q^) == int(c.res._sends) {
			_ = queue.pop_front(q)
		}
		c.res._sends -= 1
		had_queued := c.res._sends > 0

		if cb != nil {
			destroy_flag: _Destroy_Flag
			_destroy_flag_push(c, &destroy_flag)

			cb(&c.ctx, cb_err)
			if _destroy_flag_pop(c, &destroy_flag) {
				return
			}
		}

		if !had_queued {
			break
		}
		q := context_get(&c.ctx, _Send_Queue)
		if q == nil || queue.len(q^) == 0 {
			break
		}
		front := queue.front_ptr(q)

		if c.res._state != .Error {
			derr, ok := _dispatch_front(c, front)
			if ok {
				return
			}
			if derr != nil {
				err = derr
				if _send_error_skip_graceful_close(derr) {
					skip_graceful = true
				}
			}
		}
		cb = front.on_sent
		cb_err = err if err != nil else nbio.TCP_Send_Error.Connection_Closed
	}

	_check_send_done(c, skip_graceful)
}

_check_send_done :: proc(c: ^Connection, skip_graceful := false) {
	assert(c.res._sends >= 0)
	if (c.res._state != .Sent && c.res._state != .Error) || c.res._sends > 0 {
		return
	}

	if c.res._state == .Error && skip_graceful {
		_connection_destroy(c)
		return
	}

	if c.res._state == .Error {
		connection_close(c)
		return
	}

	must_close := c.res.status == .Switching_Protocols || _response_must_close(c) || _response_has_close(&c.res)
	_connection_run_deferred(c)
	if must_close {
		// The client may take a while to close, and others need the memory of its request meanwhile.
		c.scanner.buf, c.scanner.allocator = {}, nil
		c.scanner.read_head, c.scanner.write_head = 0, 0
		c.ctx = {}
		_temp_allocator_destroy(c)
		_transaction_allocator_destroy(c)
		connection_close(c)
		return
	}

	_serve_connection(c)
}

@(private="file")
_response_has_close :: proc(res: ^Response) -> bool {
	return res._close_announced || headers_has_token(&res.headers, .Connection, "close")
}

// Determines if the connection needs to be closed after sending the response.
_response_must_close :: proc(c: ^Connection) -> bool {
	if sync.atomic_load(&_td.s.shutting_down) {
		return true
	}

	// If the request we are responding to indicates it is closing the connection, close our side too.
	if headers_has_token(&c.req.headers, .Connection, "close") {
		return true
	}

	// HTTP 1.0 does not have persistent connections.
	line := c.req.line
	if line.version == {1, 0} {
		return true
	}

	// A body-allowing response with neither Content-Length nor Transfer-Encoding is close-delimited (RFC 9112 §6.3).
	if _response_allows_body(c) && !_response_has_framing(&c.res) {
		return true
	}

	// If the request had a body that was not fully consumed, close the connection
	// so leftover body bytes on the wire are not misparsed as the next request.
	if !c.req.has_consumed_body {
		return true
	}

	return false
}

@(private)
_date_update :: proc(_: ^nbio.Operation) {
	_td.curr_date = nbio.timeout(time.Second, _date_update)
	date_write(_td.date[:], nbio.now())
	_td.arena_trim_ticks += 1
	if _td.arena_trim_ticks >= ARENA_TRIM_INTERVAL {
		_td.arena_trim_ticks = 0
		_server_thread_free_arenas_trim(_td)
	}
	if _td.freed >= _most_pooled() {
		_td.freed = 0
		_give_memory_back()
	}
	_watch_kernel()
}

@(private)
_now :: #force_inline proc() -> time.Time {
	return nbio.now()
}

@(private)
_since :: proc(t: time.Time) -> time.Duration {
	return max(0, time.diff(t, _now()))
}
