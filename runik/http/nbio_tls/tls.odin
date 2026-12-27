#+vet explicit-allocators
#+build !js
// Altered: this is core/nbio/tls/tls.odin of pull request 8947 of Odin (https://github.com/odin-lang/Odin/pull/8947,
// commit d9368ce), with only what core:http/server and a provider call. The rest is left out. Added are `recv_now`,
// `send_now` and `end_now` of a provider, for WebSockets, and `send_on` for clients behind a slow line. Once Odin has
// core:nbio/tls with something like them, the import of this folder becomes `core:nbio/tls` and the folder goes.
package nbio_tls

import "base:runtime"

import "core:log"
import "core:nbio"
import "core:net"
import "core:strings"
import "core:time"

TLS_DEBUG :: #config(TLS_DEBUG, false)

@(disabled=!TLS_DEBUG)
_debugf :: proc(format: string, args: ..any, location := #caller_location) {
	log.debugf(format, ..args, location = location)
}

DEFAULT_CLOSE_TIMEOUT :: 100 * time.Millisecond

TLS_Error :: enum {
	None,
	No_Provider,
	Invalid_Hostname,
	Handshake_Failed,
	Handshake_Timeout,
	Certificate_Invalid,
	Certificate_Expired,
	Certificate_Unknown_CA,
	Certificate_Hostname_Mismatch,
	Protocol_Version,
	Alert_Fatal,
	Close_Notify,
	Timeout,
	Closed,
	Canceled,
	Unsupported,
	Backend_Error,
}

Error :: union #shared_nil {
	TLS_Error,
	net.TCP_Send_Error,
	net.TCP_Recv_Error,
	runtime.Allocator_Error,
}

Callback    :: #type proc(conn: ^Connection, err: Error, user_data: rawptr)
IO_Callback :: #type proc(conn: ^Connection, n: int, err: Error, user_data: rawptr)

Provider_VTable :: struct {
	provider_destroy:   proc(ctx: rawptr),

	connection_init:    proc(conn: ^Connection, hostname: string) -> Error,
	connection_destroy: proc(conn: ^Connection),
	handshake:          proc(conn: ^Connection, cb: Callback, user_data: rawptr, timeout: time.Duration),
	send:               proc(conn: ^Connection, bufs: [][]byte, cb: IO_Callback, user_data: rawptr, timeout: time.Duration),
	recv:               proc(conn: ^Connection, buf: []byte, cb: IO_Callback, user_data: rawptr, timeout: time.Duration),
	close:              proc(conn: ^Connection, cb: Callback, user_data: rawptr, timeout: time.Duration),

	// Goes on with a send that ended with `TLS_Error.Timeout`, from where it was, and only from its callback. Without this the
	// connection cannot send any more, because a record may be half written.
	send_on:            proc(conn: ^Connection, cb: IO_Callback, user_data: rawptr, timeout: time.Duration),

	// Optional (nil is a no-op): cancels all in-flight async operations on `conn`,
	// completing their callbacks with `TLS_Error.Canceled`.
	cancel:             proc(conn: ^Connection),

	// Optional (nil if unsupported): zero-copy file TX when backend has kernel TLS (KTLS) active.
	// `nbytes` may be `nbio.SEND_ENTIRE_FILE` (-1). Loops until all requested bytes are sent
	// (or EOF / error / timeout / cancel).
	// Returns `TLS_Error.Unsupported` when KTLS TX offload is not active on `conn`.
	sendfile:           proc(conn: ^Connection, file: nbio.Handle, offset: int, nbytes: int, cb: IO_Callback, user_data: rawptr, timeout: time.Duration),

	// Optional (nil if unsupported): returns the ALPN protocol negotiated during handshake
	// (e.g. `"h2"`, `"http/1.1"`), or `""` if none was negotiated. The returned string is
	// valid until `conn` is destroyed.
	alpn_protocol:      proc(conn: ^Connection) -> string,

	// For somebody who waits for the socket themselves (nil if unsupported). These three wait for nothing and call nobody,
	// and none of the operations above may be in flight on `conn`. When nothing came or not everything went, `wants` is
	// what the socket has to be ready for before another try makes sense. That is not always what one would think: TLS may
	// have to send something before it can read on, and to read before it can send.
	//
	// `more` says that there may be more to read, although the socket knows of nothing. What is sent again after `wants`
	// has to begin with the same bytes.
	recv_now:           proc(conn: ^Connection, buf: []byte) -> (n: int, more: bool, wants: nbio.Poll_Events, err: Error),
	send_now:           proc(conn: ^Connection, buf: []byte) -> (n: int, wants: nbio.Poll_Events, err: Error),
	// Says close_notify, if the socket takes it now. The socket stays open.
	end_now:            proc(conn: ^Connection),
}

// Handle to a configured TLS backend. Safe to share across threads and connections;
// must outlive all `Connection` instances created from it. Destroy with `destroy(&p)`.
Provider :: struct {
	ctx:    rawptr,
	vtable: ^Provider_VTable,
}

// Per-socket TLS connection state bound to a single `nbio.Event_Loop`.
// May only be moved/copied by value while idle (no in-flight operations).
Connection :: struct {
	provider:  Provider,
	handle:    rawptr,
	socket:    nbio.TCP_Socket,
	allocator: runtime.Allocator,
}

destroy :: proc {
	provider_destroy,
	connection_destroy,
}

send :: proc {
	send_bytes,
	send_bufs,
}

// Releases resources associated with `p` and zeroes it.
provider_destroy :: proc(p: ^Provider) {
	if p == nil { return }
	if p.vtable != nil && p.vtable.provider_destroy != nil {
		p.vtable.provider_destroy(p.ctx)
	}
	p^ = {}
}

// Initializes `conn` for TLS over `socket` using `provider`.
// On success, `conn` takes exclusive ownership of `socket` (closed on `close` or `destroy`).
// `hostname` is the peer hostname or IP literal for client SNI / certificate verification
// (may be empty for server-side providers).
@(require_results)
connection_init :: proc(
	conn:      ^Connection,
	provider:  Provider,
	socket:    nbio.TCP_Socket,
	hostname:  string = "",
	allocator := context.allocator,
) -> Error {
	if conn == nil {
		return TLS_Error.Closed
	}
	if provider.vtable == nil || provider.vtable.connection_init == nil {
		conn^ = {}
		return TLS_Error.No_Provider
	}
	// Only reject embedded NUL here; empty hostnames are allowed for server-side
	// providers, while client providers enforce stricter rules via `_validate_client_hostname`.
	if strings.index_byte(hostname, 0) >= 0 {
		conn^ = {}
		return TLS_Error.Invalid_Hostname
	}
	conn^ = Connection{
		provider  = provider,
		socket    = socket,
		allocator = allocator,
	}
	if err := provider.vtable.connection_init(conn, hostname); err != nil {
		_debugf("[nbio/tls] connection_init(%q) failed: %v", hostname, err)
		conn^ = {}
		return err
	}
	_debugf("[nbio/tls] connection_init(%q) ok", hostname)
	return nil
}

// Releases resources associated with `conn`, closes `conn.socket` if still open, and zeroes `conn`.
connection_destroy :: proc(conn: ^Connection) {
	if conn == nil { return }
	if conn.provider.vtable != nil && conn.provider.vtable.connection_destroy != nil {
		conn.provider.vtable.connection_destroy(conn)
	}
	conn^ = {}
}

// Performs the TLS handshake asynchronously and invokes `cb` upon completion.
handshake :: proc(
	conn:      ^Connection,
	cb:        Callback,
	user_data: rawptr = nil,
	timeout:   time.Duration = nbio.NO_TIMEOUT,
) {
	assert(conn != nil && conn.provider.vtable != nil && conn.provider.vtable.handshake != nil)
	conn.provider.vtable.handshake(conn, cb, user_data, timeout)
}

// Encrypts and sends `buf` asynchronously. `buf` must remain valid until `cb` fires.
// A timeout or cancel mid-record marks the TX stream unusable (`TLS_Error.Closed` on subsequent sends).
send_bytes :: proc(
	conn:      ^Connection,
	buf:       []byte,
	cb:        IO_Callback,
	user_data: rawptr = nil,
	timeout:   time.Duration = nbio.NO_TIMEOUT,
) {
	bufs := [1][]byte{buf}
	send_bufs(conn, bufs[:], cb, user_data, timeout)
}

// Encrypts and sends scatter/gather `bufs` asynchronously.
// The outer `[][]byte` slice descriptor is copied internally, so callers may pass stack-allocated
// slice literals; the underlying byte buffers must remain valid until `cb` fires.
// A timeout or cancel mid-record marks the TX stream unusable (`TLS_Error.Closed` on subsequent sends).
send_bufs :: proc(
	conn:      ^Connection,
	bufs:      [][]byte,
	cb:        IO_Callback,
	user_data: rawptr = nil,
	timeout:   time.Duration = nbio.NO_TIMEOUT,
) {
	assert(conn != nil && conn.provider.vtable != nil && conn.provider.vtable.send != nil)
	conn.provider.vtable.send(conn, bufs, cb, user_data, timeout)
}

// Goes on with a send that has just ended with `TLS_Error.Timeout`, see `Provider_VTable`. The buffers are still those of that send,
// and `n` in the callback is of all of it.
send_on :: proc(conn: ^Connection, cb: IO_Callback, user_data: rawptr, timeout: time.Duration) {
	conn.provider.vtable.send_on(conn, cb, user_data, timeout)
}

// Receives and decrypts plaintext into `buf` asynchronously. `buf` must remain valid until `cb` fires.
// Distinguishes an authenticated TLS `close_notify` (`TLS_Error.Close_Notify`) from an
// unauthenticated TCP EOF / truncation (`TLS_Error.Closed`). A `recv` timeout is non-fatal
// when no ciphertext was lost.
recv :: proc(
	conn:      ^Connection,
	buf:       []byte,
	cb:        IO_Callback,
	user_data: rawptr = nil,
	timeout:   time.Duration = nbio.NO_TIMEOUT,
) {
	assert(conn != nil && conn.provider.vtable != nil && conn.provider.vtable.recv != nil)
	conn.provider.vtable.recv(conn, buf, cb, user_data, timeout)
}

// Initiates a graceful TLS shutdown (`close_notify`), closes `conn.socket`, and invokes `cb` if non-nil.
close :: proc(
	conn:      ^Connection,
	cb:        Callback = nil,
	user_data: rawptr = nil,
	timeout:   time.Duration = DEFAULT_CLOSE_TIMEOUT,
) {
	assert(conn != nil && conn.provider.vtable != nil && conn.provider.vtable.close != nil)
	conn.provider.vtable.close(conn, cb, user_data, timeout)
}

// Cancels all in-flight operations on `conn`, completing their callbacks with `TLS_Error.Canceled`.
cancel :: proc(conn: ^Connection) {
	if conn == nil || conn.provider.vtable == nil || conn.provider.vtable.cancel == nil {
		return
	}
	conn.provider.vtable.cancel(conn)
}

// --- Shared internal helpers for providers ---
// Reusable state-machine, scatter/gather, timeout, and error-mapping primitives shared
// by non-blocking `Provider_VTable` implementations (both built-in and external).

_Op_State :: enum u8 {
	Idle,
	Active,
	Done,
}

_Callback_Slot :: struct {
	state:    _Op_State,
	deadline: time.Time,
	cb:       Callback,
	ud:       rawptr,
	err:      Error,
}

_IO_Slot :: struct {
	state:    _Op_State,
	deadline: time.Time,
	cb:       IO_Callback,
	ud:       rawptr,
	n:        int,
	err:      Error,
}

// Inline scatter/gather descriptor copy (3 inline slots, matching `core:nbio`'s `Bufs(3)`).
_BUF_LIST_INLINE :: 3

_Buf_List :: struct {
	inline_bufs: [_BUF_LIST_INLINE][]byte,
	heap_bufs:   [^][]byte,
	count:       int,
}

_buf_list_init :: proc(dst: ^_Buf_List, bufs: [][]byte, allocator: runtime.Allocator) -> runtime.Allocator_Error {
	dst^ = {}
	if len(bufs) == 0 {
		return nil
	}
	if len(bufs) <= _BUF_LIST_INLINE {
		copy(dst.inline_bufs[:], bufs)
		dst.count = len(bufs)
		return nil
	}
	cloned, err := make([][]byte, len(bufs), allocator)
	if err != nil {
		return err
	}
	copy(cloned, bufs)
	dst.heap_bufs = raw_data(cloned)
	dst.count     = len(bufs)
	return nil
}

_buf_list_slice :: proc(bl: ^_Buf_List) -> [][]byte {
	if bl.heap_bufs != nil {
		return bl.heap_bufs[:bl.count]
	}
	return bl.inline_bufs[:bl.count]
}

_buf_list_destroy :: proc(bl: ^_Buf_List, allocator: runtime.Allocator) {
	if bl.heap_bufs != nil {
		delete(bl.heap_bufs[:bl.count], allocator)
	}
	bl^ = {}
}

_deadline :: proc(timeout: time.Duration) -> time.Time {
	return timeout > 0 ? time.time_add(nbio.now(), timeout) : {}
}

_remaining_timeout :: proc(deadline: time.Time) -> (rem: time.Duration, expired: bool) {
	if deadline == {} {
		return nbio.NO_TIMEOUT, false
	}
	rem = time.diff(nbio.now(), deadline)
	if rem <= 0 {
		return 0, true
	}
	return rem, false
}
