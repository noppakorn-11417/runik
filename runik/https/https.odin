// HTTPS for `serve`: the side of a server in core:nbio/tls, on OpenSSL 3. OpenSSL is loaded when an app is told
// to answer HTTPS, so an app that is not needs no OpenSSL to build or to run.
//
// A connection stays on the event loop of the thread that accepted it. OpenSSL reads and writes the socket,
// which does not block, and when it would block the connection waits with nbio.poll: no thread waits for a
// client, and a handshake that stalls ends when its time is up. Nor does a client keep the thread by sending without end:
// OpenSSL reads through read_some, which ends that.
//
// What a server that is open to the internet wants, and nothing to choose:
//
//	TLS 1.2 and 1.3            older versions are refused
//	ECDHE with an AEAD          the ciphers of TLS 1.2 (Mozilla's "intermediate"); TLS 1.3 has only such ones
//	no renegotiation, no compression
//	ALPN                        http/1.1 when the client offers it, otherwise nothing, which means the same
//	session tickets             one key for every thread, so that a client comes back without a full handshake
package https

import "base:runtime"
import "core:c"
import "core:dynlib"
import "core:fmt"
import "core:nbio"
import nbio_tls "../http/nbio_tls"
import "core:os"
import "core:strings"
import "core:sync"
import "core:sys/posix"
import "core:time"

// Certificate is what `Options.tls` of core:http/server gets, and the files it was made of.
Certificate :: struct {
	provider:         nbio_tls.Provider,
	certificate, key: string,
	changed:          [2]time.Time, // when the files in use were written
	refused:          [2]time.Time, // and those of the last pair that did not fit, which is said once
	timer:            ^nbio.Operation, // of watch
}

// open reads a certificate with its chain and its key, both PEM files. The problem is for people.
open :: proc(t: ^Certificate, certificate, key: string) -> (problem: string) {
	sync.once_do(&ssl_once, load_libssl)
	if ssl.TLS_server_method == nil {
		return "cannot load OpenSSL 3: install it (macOS: brew install openssl@3, Debian: apt install libssl3), or set LIBSSL to the path of libssl"
	}
	t.certificate, t.key = strings.clone(certificate), strings.clone(key)
	t.changed = changed(t)
	p := new(Provider)
	if p.ctx, problem = make_ctx(certificate, key); problem != "" {
		free(p)
		return
	}
	t.provider = {ctx = p, vtable = &VTABLE}
	return ""
}

// close comes after the server is gone. One that never opened may be closed too.
close :: proc(t: ^Certificate) {
	assert(t.timer == nil, "stop_watching comes first")
	nbio_tls.destroy(&t.provider)
	delete(t.certificate)
	delete(t.key)
	t^ = {}
}

// watch looks at the two files once a second, on the event loop of this thread, and takes over a new pair
// without a restart. Connections that are open keep the pair they began with. A pair that is half written
// does not fit, and is tried again a second later.
watch :: proc(t: ^Certificate) {
	t.timer = nbio.timeout_poly(time.Second, t, proc(_: ^nbio.Operation, t: ^Certificate) {
		watch(t)
		now := changed(t)
		if now == t.changed || now == t.refused {
			return
		}
		ctx, problem := make_ctx(t.certificate, t.key)
		if problem != "" {
			fmt.eprintfln("runik: the new certificate is not taken over yet: %s", problem)
			t.refused = now
			return
		}
		t.changed = now
		p := (^Provider)(t.provider.ctx)
		sync.lock(&p.lock)
		old := p.ctx
		p.ctx = ctx
		sync.unlock(&p.lock)
		ssl.SSL_CTX_free(old) // a connection that uses it holds a reference of its own
		fmt.eprintfln("runik: took over the certificate of %s", t.certificate)
	})
}

// stop_watching comes on the thread of watch, while its event loop is still there.
stop_watching :: proc(t: ^Certificate) {
	if t.timer != nil {
		nbio.remove(t.timer)
		t.timer = nil
	}
}

@(private)
changed :: proc(t: ^Certificate) -> (at: [2]time.Time) {
	for path, i in ([]string{t.certificate, t.key}) {
		if info, err := os.stat(path, context.temp_allocator); err == nil {
			at[i] = info.modification_time
		}
	}
	return
}

// The part of libssl that is used. Some of these live in libcrypto, which libssl brings along.
@(private)
Libssl :: struct {
	TLS_server_method:                  proc "c" () -> rawptr,
	SSL_CTX_new:                        proc "c" (method: rawptr) -> rawptr,
	SSL_CTX_free:                       proc "c" (ctx: rawptr),
	SSL_CTX_ctrl:                       proc "c" (ctx: rawptr, cmd: c.int, larg: c.long, parg: rawptr) -> c.long,
	SSL_CTX_set_options:                proc "c" (ctx: rawptr, op: u64) -> u64,
	SSL_CTX_use_certificate_chain_file: proc "c" (ctx: rawptr, file: cstring) -> c.int,
	SSL_CTX_use_PrivateKey_file:        proc "c" (ctx: rawptr, file: cstring, type: c.int) -> c.int,
	SSL_CTX_check_private_key:          proc "c" (ctx: rawptr) -> c.int,
	SSL_CTX_set_cipher_list:            proc "c" (ctx: rawptr, list: cstring) -> c.int,
	SSL_CTX_set_alpn_select_cb:         proc "c" (ctx: rawptr, cb: Alpn_Select, arg: rawptr),
	SSL_new:                            proc "c" (ctx: rawptr) -> rawptr,
	SSL_free:                           proc "c" (s: rawptr),
	SSL_set_fd:                         proc "c" (s: rawptr, fd: c.int) -> c.int,
	SSL_set0_rbio:                      proc "c" (s: rawptr, bio: rawptr),
	BIO_meth_new:                       proc "c" (type: c.int, name: cstring) -> rawptr,
	BIO_meth_set_read:                  proc "c" (method: rawptr, read: proc "c" (bio: rawptr, out: rawptr, n: c.int) -> c.int) -> c.int,
	BIO_meth_set_ctrl:                  proc "c" (method: rawptr, ctrl: proc "c" (bio: rawptr, cmd: c.int, larg: c.long, parg: rawptr) -> c.long) -> c.int,
	BIO_new:                            proc "c" (method: rawptr) -> rawptr,
	BIO_set_data:                       proc "c" (bio: rawptr, data: rawptr),
	BIO_get_data:                       proc "c" (bio: rawptr) -> rawptr,
	BIO_set_init:                       proc "c" (bio: rawptr, init: c.int),
	BIO_set_flags:                      proc "c" (bio: rawptr, flags: c.int),
	BIO_clear_flags:                    proc "c" (bio: rawptr, flags: c.int),
	SSL_set_accept_state:               proc "c" (s: rawptr),
	SSL_do_handshake:                   proc "c" (s: rawptr) -> c.int,
	SSL_read:                           proc "c" (s: rawptr, buf: rawptr, n: c.int) -> c.int,
	SSL_write:                          proc "c" (s: rawptr, buf: rawptr, n: c.int) -> c.int,
	SSL_get_error:                      proc "c" (s: rawptr, ret: c.int) -> c.int,
	SSL_shutdown:                       proc "c" (s: rawptr) -> c.int,
	SSL_has_pending:                    proc "c" (s: rawptr) -> c.int,
	ERR_clear_error:                    proc "c" (),
	ERR_get_error:                      proc "c" () -> c.ulong,
	ERR_error_string_n:                 proc "c" (e: c.ulong, buf: [^]u8, len: c.size_t),
	__handle:                           dynlib.Library,
}

@(private)
Alpn_Select :: #type proc "c" (s: rawptr, out: ^[^]u8, outlen: ^u8, input: [^]u8, inlen: c.uint, arg: rawptr) -> c.int

@(private)
ssl: Libssl
@(private)
ssl_once: sync.Once
@(private)
reader: rawptr // the BIO_METHOD of read_some

@(private) SSL_CTRL_MODE                       :: 33
@(private) SSL_CTRL_SET_READ_AHEAD             :: 41
@(private) SSL_CTRL_SET_MIN_PROTO_VERSION      :: 123
@(private) TLS1_2_VERSION                      :: 0x0303
@(private) SSL_OP_IGNORE_UNEXPECTED_EOF        :: u64(1) << 7
@(private) SSL_OP_NO_COMPRESSION               :: u64(1) << 17
@(private) SSL_OP_NO_RENEGOTIATION             :: u64(1) << 30
@(private) SSL_MODE_ENABLE_PARTIAL_WRITE       :: 0x1
@(private) SSL_MODE_ACCEPT_MOVING_WRITE_BUFFER :: 0x2
@(private) SSL_MODE_RELEASE_BUFFERS            :: 0x10
@(private) SSL_FILETYPE_PEM                    :: 1
@(private) SSL_ERROR_WANT_READ                 :: 2
@(private) SSL_ERROR_WANT_WRITE                :: 3
@(private) SSL_ERROR_ZERO_RETURN               :: 6
@(private) SSL_TLSEXT_ERR_OK                   :: 0
@(private) SSL_TLSEXT_ERR_NOACK                :: 3
@(private) BIO_TYPE_SOURCE_SINK                :: 0x0400
@(private) BIO_CTRL_EOF                        :: 2
@(private) BIO_FLAGS_READ                      :: 0x01
@(private) BIO_FLAGS_SHOULD_RETRY              :: 0x08
// The most plaintext that one record carries.
@(private) RECORD :: 16384

@(private)
CIPHERS_TLS12 :: "ECDHE-ECDSA-AES128-GCM-SHA256:ECDHE-RSA-AES128-GCM-SHA256:ECDHE-ECDSA-AES256-GCM-SHA384:ECDHE-RSA-AES256-GCM-SHA384:ECDHE-ECDSA-CHACHA20-POLY1305:ECDHE-RSA-CHACHA20-POLY1305"

@(private)
load_libssl :: proc() {
	NAME :: "libssl.3.dylib" when ODIN_OS == .Darwin else "libssl.so.3"
	paths := [?]string{os.get_env("LIBSSL", context.temp_allocator), NAME, "/opt/homebrew/opt/openssl@3/lib/" + NAME, "/usr/local/opt/openssl@3/lib/" + NAME}
	for path in paths {
		if path == "" {
			continue
		}
		if _, ok := dynlib.initialize_symbols(&ssl, path); ok {
			break
		}
	}
	// Every one of them is needed.
	for symbol in ([^]rawptr)(&ssl)[:size_of(Libssl) / size_of(rawptr) - 1] {
		if symbol == nil {
			ssl.TLS_server_method = nil
			return
		}
	}
	// OpenSSL writes with write(2), which raises SIGPIPE on a socket that the client has closed.
	posix.signal(.SIGPIPE, auto_cast posix.SIG_IGN)
	reader = ssl.BIO_meth_new(BIO_TYPE_SOURCE_SINK, "runik")
	ssl.BIO_meth_set_read(reader, read_some)
	ssl.BIO_meth_set_ctrl(reader, answer_openssl)
}

// So often one call of OpenSSL may look at the socket. A record that does not come at once needs two.
@(private)
LOOKS :: 2

// read_some is where OpenSSL gets the bytes of a client from. One call of it goes on for as long as something comes, until
// it has something for the server. So a client that only changes its keys, again and again, would keep the thread in there
// and everybody else waiting. After LOOKS it hears that there is nothing more now, and nbio.poll says at once that
// there is, when the others have had their turn.
@(private)
read_some :: proc "c" (bio: rawptr, out: rawptr, n: c.int) -> c.int {
	st := (^State)(ssl.BIO_get_data(bio))
	ssl.BIO_clear_flags(bio, BIO_FLAGS_READ | BIO_FLAGS_SHOULD_RETRY)
	got := -1
	if st.looks > 0 {
		st.looks -= 1
		got = posix.recv(posix.FD(st.socket), out, c.size_t(n), {})
		if got >= 0 {
			st.at_end = got == 0
			return c.int(got)
		}
		if e := posix.errno(); e != .EAGAIN && e != .EWOULDBLOCK && e != .EINTR {
			return -1
		}
	}
	ssl.BIO_set_flags(bio, BIO_FLAGS_READ | BIO_FLAGS_SHOULD_RETRY)
	return -1
}

@(private)
answer_openssl :: proc "c" (bio: rawptr, cmd: c.int, _: c.long, _: rawptr) -> c.long {
	st := (^State)(ssl.BIO_get_data(bio))
	return c.long(cmd == BIO_CTRL_EOF && st != nil && st.at_end)
}

@(private)
Provider :: struct {
	lock: sync.Mutex, // of ctx
	ctx:  rawptr, // what new connections get
}

@(private)
make_ctx :: proc(certificate, key: string) -> (ctx: rawptr, problem: string) {
	ssl.ERR_clear_error()
	ctx = ssl.SSL_CTX_new(ssl.TLS_server_method())
	if ctx == nil {
		return nil, openssl_problem("cannot make an SSL_CTX")
	}
	defer if problem != "" {
		ssl.SSL_CTX_free(ctx)
		ctx = nil
	}
	ssl.SSL_CTX_ctrl(ctx, SSL_CTRL_SET_MIN_PROTO_VERSION, TLS1_2_VERSION, nil)
	// A client that goes without close_notify ends its stream as one that sends a FIN: the length of a request
	// is in HTTP, not in TLS.
	ssl.SSL_CTX_set_options(ctx, SSL_OP_NO_COMPRESSION | SSL_OP_NO_RENEGOTIATION | SSL_OP_IGNORE_UNEXPECTED_EOF)
	// An idle connection gives its buffers back until it has something to read or to write.
	ssl.SSL_CTX_ctrl(ctx, SSL_CTRL_MODE, SSL_MODE_ENABLE_PARTIAL_WRITE | SSL_MODE_ACCEPT_MOVING_WRITE_BUFFER | SSL_MODE_RELEASE_BUFFERS, nil)
	// One read takes what the socket has, not a header and then the rest of the record.
	ssl.SSL_CTX_ctrl(ctx, SSL_CTRL_SET_READ_AHEAD, 1, nil)
	if ssl.SSL_CTX_set_cipher_list(ctx, CIPHERS_TLS12) != 1 {
		return ctx, openssl_problem("the ciphers of TLS 1.2")
	}
	// The key first: a certificate that does not fit it then leaves no key, which the check below says in words.
	if ssl.SSL_CTX_use_PrivateKey_file(ctx, strings.clone_to_cstring(key, context.temp_allocator), SSL_FILETYPE_PEM) != 1 {
		return ctx, openssl_problem(fmt.tprintf("cannot use the key %s", key))
	}
	if ssl.SSL_CTX_use_certificate_chain_file(ctx, strings.clone_to_cstring(certificate, context.temp_allocator)) != 1 {
		return ctx, openssl_problem(fmt.tprintf("cannot use the certificate %s", certificate))
	}
	ssl.ERR_clear_error()
	if ssl.SSL_CTX_check_private_key(ctx) != 1 {
		ssl.ERR_clear_error()
		return ctx, fmt.tprintf("the key %s does not belong to the certificate %s", key, certificate)
	}
	ssl.SSL_CTX_set_alpn_select_cb(ctx, alpn_select, nil)
	return ctx, ""
}

@(private)
alpn_select :: proc "c" (_: rawptr, out: ^[^]u8, outlen: ^u8, input: [^]u8, inlen: c.uint, _: rawptr) -> c.int {
	for i := 0; i < int(inlen); {
		n := int(input[i])
		if i + 1 + n > int(inlen) {
			break
		}
		if string(input[i + 1:][:n]) == "http/1.1" {
			out^ = input[i + 1:]
			outlen^ = u8(n)
			return SSL_TLSEXT_ERR_OK
		}
		i += 1 + n
	}
	return SSL_TLSEXT_ERR_NOACK
}

@(private)
openssl_problem :: proc(what: string) -> string {
	buf: [256]u8
	e := ssl.ERR_get_error()
	ssl.ERR_clear_error()
	if e == 0 {
		return what
	}
	ssl.ERR_error_string_n(e, &buf[0], len(buf))
	return fmt.tprintf("%s: %s", what, cstring(&buf[0]))
}

@(private, rodata)
VTABLE := nbio_tls.Provider_VTable {
	provider_destroy   = provider_destroy,
	connection_init    = connection_init,
	connection_destroy = connection_destroy,
	handshake          = handshake,
	send               = send,
	recv               = recv,
	close              = close_connection,
	cancel             = cancel,
	recv_now           = recv_now,
	send_now           = send_now,
	send_on            = send_on,
	end_now            = end_now,
}

@(private)
provider_destroy :: proc(p: rawptr) {
	ssl.SSL_CTX_free((^Provider)(p).ctx)
	free(p)
}

@(private)
Flag :: enum u8 {
	Open, // the handshake is done
	Fatal, // OpenSSL failed, or a record may be half written, so not even close_notify goes out
	Late, // Fatal only because the time of a send was up, so `send_on` can go on with it
	Destroyed, // the state goes once no callback of it is on the stack
}

@(private)
State :: struct {
	conn:      ^nbio_tls.Connection,
	ssl:       rawptr,
	socket:    nbio.TCP_Socket,
	allocator: runtime.Allocator,
	flags:     bit_set[Flag; u8],
	depth:     int, // callbacks of this connection on the stack, and a recv that the kernel has
	looks:     int, // so often may OpenSSL look at the socket before its call returns
	at_end:    bool, // the client sends nothing more
	hs:        nbio_tls._Callback_Slot,
	closing:   nbio_tls._Callback_Slot,
	rx:        nbio_tls._IO_Slot,
	tx:        nbio_tls._IO_Slot,
	rx_buf:    []byte,
	tx_bufs:   nbio_tls._Buf_List,
	tx_at:     int, // the piece that is written now
	tx_before: int, // so many bytes of a send were written when its time was up
	// What waits for the socket: the handshake or the close, the recv, the send, and callbacks for the next tick.
	ctl_op, rx_op, tx_op, later: ^nbio.Operation,
}

@(private)
connection_init :: proc(conn: ^nbio_tls.Connection, _: string) -> nbio_tls.Error {
	p := (^Provider)(conn.provider.ctx)
	ssl.ERR_clear_error()
	sync.lock(&p.lock)
	s := ssl.SSL_new(p.ctx)
	sync.unlock(&p.lock)
	if s == nil {
		return .Backend_Error
	}
	if ssl.SSL_set_fd(s, c.int(uintptr(conn.socket))) != 1 {
		ssl.SSL_free(s)
		return .Backend_Error
	}
	ssl.SSL_set_accept_state(s)
	st, err := new(State, conn.allocator)
	if err != nil {
		ssl.SSL_free(s)
		return err
	}
	st^ = {conn = conn, ssl = s, socket = conn.socket, allocator = conn.allocator}
	bio := ssl.BIO_new(reader)
	if bio == nil {
		ssl.SSL_free(s)
		free(st, st.allocator)
		return .Backend_Error
	}
	ssl.BIO_set_data(bio, st)
	ssl.BIO_set_init(bio, 1)
	ssl.SSL_set0_rbio(s, bio) // it writes to the socket itself
	conn.handle = st
	return nil
}

@(private)
connection_destroy :: proc(conn: ^nbio_tls.Connection) {
	st := (^State)(conn.handle)
	if st == nil {
		return
	}
	conn.handle = nil
	st.flags += {.Destroyed}
	stop_waiting(st)
	if st.later != nil {
		nbio.remove(st.later)
		st.later = nil
	}
	close_socket(st)
	if st.depth == 0 {
		free_state(st)
	}
}

@(private)
free_state :: proc(st: ^State) {
	nbio_tls._buf_list_destroy(&st.tx_bufs, st.allocator)
	ssl.SSL_free(st.ssl)
	free(st, st.allocator)
}

@(private)
close_socket :: proc(st: ^State) {
	if st.socket != {} {
		nbio.close(st.socket)
		st.socket = {}
		if st.conn != nil {
			st.conn.socket = {}
		}
	}
}

@(private)
stop_waiting :: proc(st: ^State) {
	for op in ([]^^nbio.Operation{&st.ctl_op, &st.rx_op, &st.tx_op}) {
		if op^ != nil {
			// A recv may write into its buffer until its callback, which the cancel calls.
			if op^.type == .Recv {
				nbio.cancel(op^)
			} else {
				nbio.remove(op^)
			}
			op^ = nil
		}
	}
}

// enter and leave bracket every callback of nbio, so that a connection destroyed inside one is freed after it.
@(private)
enter :: #force_inline proc(st: ^State) {
	st.depth += 1
}

@(private)
leave :: #force_inline proc(st: ^State) {
	st.depth -= 1
	if .Destroyed in st.flags && st.depth == 0 {
		free_state(st)
	}
}

// done_io finishes an operation. Called from within the caller's own call it waits for the next tick, because
// nobody expects a callback before the call that asks for it has returned.
@(private)
done_io :: proc(st: ^State, slot: ^nbio_tls._IO_Slot, n: int, err: nbio_tls.Error, now: bool) {
	if !now {
		slot.state, slot.n, slot.err = .Done, n, err
		later(st)
		return
	}
	cb, ud := slot.cb, slot.ud
	slot^ = {}
	if cb != nil && .Destroyed not_in st.flags {
		cb(st.conn, n, err, ud)
	}
}

@(private)
done :: proc(st: ^State, slot: ^nbio_tls._Callback_Slot, err: nbio_tls.Error, now: bool) {
	if !now {
		slot.state, slot.err = .Done, err
		later(st)
		return
	}
	cb, ud := slot.cb, slot.ud
	slot^ = {}
	if cb != nil && .Destroyed not_in st.flags {
		cb(st.conn, err, ud)
	}
}

@(private)
later :: proc(st: ^State) {
	if st.later != nil {
		return
	}
	st.later = nbio.next_tick_poly(st, proc(_: ^nbio.Operation, st: ^State) {
		st.later = nil
		enter(st)
		defer leave(st)
		// The recv before the send: when both were canceled, the server hears of the recv first.
		if st.hs.state == .Done {
			done(st, &st.hs, st.hs.err, true)
		}
		if st.rx.state == .Done && .Destroyed not_in st.flags {
			done_io(st, &st.rx, st.rx.n, st.rx.err, true)
		}
		if st.tx.state == .Done && .Destroyed not_in st.flags {
			done_io(st, &st.tx, st.tx.n, st.tx.err, true)
		}
		if st.closing.state == .Done && .Destroyed not_in st.flags {
			done(st, &st.closing, st.closing.err, true)
		}
	})
}

// wait polls the socket for what OpenSSL wants, and `step` goes on from there, also when the time is up.
@(private)
wait :: proc(st: ^State, op: ^^nbio.Operation, want: c.int, deadline: time.Time, step: proc(st: ^State, now: bool)) {
	events := nbio.Poll_Events{.Receive} if want == SSL_ERROR_WANT_READ else {.Send}
	timeout, expired := nbio_tls._remaining_timeout(deadline)
	if expired {
		timeout = 1 // 0 would be none
	}
	op^ = nbio.poll_poly3(st.socket, events, st, op, step, proc(o: ^nbio.Operation, st: ^State, op: ^^nbio.Operation, step: proc(st: ^State, now: bool)) {
		op^ = nil
		if o.poll.result == .Canceled {
			return
		}
		enter(st)
		defer leave(st)
		step(st, true)
	}, timeout)
}

@(private)
expired :: #force_inline proc(deadline: time.Time) -> bool {
	_, e := nbio_tls._remaining_timeout(deadline)
	return e
}

// fresh comes before every call that may read.
@(private)
fresh :: #force_inline proc(st: ^State) {
	st.looks = LOOKS
	ssl.ERR_clear_error()
}

// failed says what an SSL call that did not succeed means, or what it waits for.
@(private)
failed :: proc(st: ^State, ret: c.int, handshake := false) -> (want: c.int, err: nbio_tls.Error) {
	switch e := ssl.SSL_get_error(st.ssl, ret); e {
	case SSL_ERROR_WANT_READ, SSL_ERROR_WANT_WRITE:
		return e, nil
	case SSL_ERROR_ZERO_RETURN:
		return 0, nbio_tls.TLS_Error.Close_Notify
	case:
		st.flags += {.Fatal}
		ssl.ERR_clear_error()
		return 0, nbio_tls.TLS_Error.Handshake_Failed if handshake else nbio_tls.TLS_Error.Closed
	}
}

@(private)
handshake :: proc(conn: ^nbio_tls.Connection, cb: nbio_tls.Callback, ud: rawptr, timeout: time.Duration) {
	st := (^State)(conn.handle)
	st.conn = conn
	st.hs = {state = .Active, deadline = nbio_tls._deadline(timeout), cb = cb, ud = ud}
	step_handshake(st, false)
}

@(private)
step_handshake :: proc(st: ^State, now: bool) {
	if expired(st.hs.deadline) {
		done(st, &st.hs, nbio_tls.TLS_Error.Handshake_Timeout, now)
		return
	}
	fresh(st)
	ret := ssl.SSL_do_handshake(st.ssl)
	if ret == 1 {
		st.flags += {.Open}
		done(st, &st.hs, nil, now)
		return
	}
	want, err := failed(st, ret, handshake = true)
	if err != nil {
		done(st, &st.hs, err, now)
		return
	}
	wait(st, &st.ctl_op, want, st.hs.deadline, step_handshake)
}

@(private)
recv :: proc(conn: ^nbio_tls.Connection, buf: []byte, cb: nbio_tls.IO_Callback, ud: rawptr, timeout: time.Duration) {
	st := (^State)(conn.handle)
	st.conn = conn
	st.rx = {state = .Active, deadline = nbio_tls._deadline(timeout), cb = cb, ud = ud}
	if .Open not_in st.flags || .Fatal in st.flags || st.socket == {} {
		done_io(st, &st.rx, 0, nbio_tls.TLS_Error.Closed, false)
		return
	}
	st.rx_buf = buf
	// What OpenSSL has read already is there now. Otherwise a read would only learn that the socket has nothing.
	if ssl.SSL_has_pending(st.ssl) == 1 {
		step_rx(st, false)
	} else {
		wait(st, &st.rx_op, SSL_ERROR_WANT_READ, st.rx.deadline, step_rx)
	}
}

@(private)
step_rx :: proc(st: ^State, now: bool) {
	if expired(st.rx.deadline) {
		done_io(st, &st.rx, 0, nbio_tls.TLS_Error.Timeout, now)
		return
	}
	fresh(st)
	n := ssl.SSL_read(st.ssl, raw_data(st.rx_buf), c.int(min(len(st.rx_buf), int(max(i32)))))
	if n > 0 {
		done_io(st, &st.rx, int(n), nil, now)
		return
	}
	want, err := failed(st, n)
	if err != nil {
		done_io(st, &st.rx, 0, err, now)
		return
	}
	wait(st, &st.rx_op, want, st.rx.deadline, step_rx)
}

@(private)
send :: proc(conn: ^nbio_tls.Connection, bufs: [][]byte, cb: nbio_tls.IO_Callback, ud: rawptr, timeout: time.Duration) {
	st := (^State)(conn.handle)
	st.conn = conn
	st.tx = {state = .Active, deadline = nbio_tls._deadline(timeout), cb = cb, ud = ud}
	if .Open not_in st.flags || .Fatal in st.flags || st.socket == {} {
		done_io(st, &st.tx, 0, nbio_tls.TLS_Error.Closed, false)
		return
	}
	nbio_tls._buf_list_destroy(&st.tx_bufs, st.allocator) // of a send that failed
	if err := nbio_tls._buf_list_init(&st.tx_bufs, bufs, st.allocator); err != nil {
		done_io(st, &st.tx, 0, err, false)
		return
	}
	st.tx_at = 0
	step_tx(st, false)
}

@(private)
send_on :: proc(conn: ^nbio_tls.Connection, cb: nbio_tls.IO_Callback, ud: rawptr, timeout: time.Duration) {
	st := (^State)(conn.handle)
	st.tx = {state = .Active, deadline = nbio_tls._deadline(timeout), cb = cb, ud = ud, n = st.tx_before}
	if .Late not_in st.flags {
		done_io(st, &st.tx, st.tx.n, nbio_tls.TLS_Error.Closed, false)
		return
	}
	st.flags -= {.Late, .Fatal}
	step_tx(st, false)
}

// Pieces smaller than a record go together into one, so that a heading and its body are one record and one
// write. The copy belongs to the thread: when OpenSSL waits for the socket it has encrypted the record already,
// and the same pieces fill it the same way when it tries again.
@(private, thread_local)
together: [RECORD]byte

@(private)
step_tx :: proc(st: ^State, now: bool) {
	if expired(st.tx.deadline) {
		if .Fatal not_in st.flags {
			st.flags += {.Fatal, .Late}
			st.tx_before = st.tx.n
		}
		done_io(st, &st.tx, st.tx.n, nbio_tls.TLS_Error.Timeout, now)
		return
	}
	bufs := nbio_tls._buf_list_slice(&st.tx_bufs)
	for st.tx_at < len(bufs) {
		at := bufs[st.tx_at]
		if len(at) == 0 {
			st.tx_at += 1
			continue
		}
		from := at
		if len(at) < RECORD && st.tx_at + 1 < len(bufs) {
			k := copy(together[:], at)
			for next in bufs[st.tx_at + 1:] {
				if k == RECORD {
					break
				}
				k += copy(together[k:], next)
			}
			from = together[:k]
		}
		fresh(st)
		n := ssl.SSL_write(st.ssl, raw_data(from), c.int(min(len(from), int(max(i32)))))
		if n <= 0 {
			want, err := failed(st, n)
			if err != nil {
				done_io(st, &st.tx, st.tx.n, err, now)
				return
			}
			wait(st, &st.tx_op, want, st.tx.deadline, step_tx)
			return
		}
		st.tx.n += int(n)
		for left := int(n); left > 0; {
			b := &bufs[st.tx_at]
			m := min(left, len(b))
			b^ = b[m:]
			left -= m
			if len(b) == 0 {
				st.tx_at += 1
			}
		}
	}
	nbio_tls._buf_list_destroy(&st.tx_bufs, st.allocator)
	done_io(st, &st.tx, st.tx.n, nil, now)
}

@(private)
recv_now :: proc(conn: ^nbio_tls.Connection, buf: []byte) -> (n: int, more: bool, wants: nbio.Poll_Events, err: nbio_tls.Error) {
	st := (^State)(conn.handle)
	if .Fatal in st.flags {
		return 0, false, {}, nbio_tls.TLS_Error.Closed
	}
	fresh(st)
	got := ssl.SSL_read(st.ssl, raw_data(buf), c.int(min(len(buf), int(max(i32)))))
	if got > 0 {
		return int(got), ssl.SSL_has_pending(st.ssl) == 1, {}, nil
	}
	wants, err = wanted(st, got)
	return
}

@(private)
send_now :: proc(conn: ^nbio_tls.Connection, buf: []byte) -> (n: int, wants: nbio.Poll_Events, err: nbio_tls.Error) {
	st := (^State)(conn.handle)
	if .Fatal in st.flags {
		return 0, {}, nbio_tls.TLS_Error.Closed
	}
	for n < len(buf) {
		fresh(st)
		took := ssl.SSL_write(st.ssl, raw_data(buf[n:]), c.int(min(len(buf) - n, int(max(i32))))) // one record
		if took <= 0 {
			wants, err = wanted(st, took)
			return
		}
		n += int(took)
	}
	return
}

@(private)
wanted :: proc(st: ^State, ret: c.int) -> (wants: nbio.Poll_Events, err: nbio_tls.Error) {
	want: c.int
	if want, err = failed(st, ret); err != nil {
		return
	}
	return {.Send} if want == SSL_ERROR_WANT_WRITE else {.Receive}, nil
}

@(private)
end_now :: proc(conn: ^nbio_tls.Connection) {
	st := (^State)(conn.handle)
	if .Fatal not_in st.flags {
		ssl.ERR_clear_error()
		ssl.SSL_shutdown(st.ssl)
		ssl.ERR_clear_error()
	}
}

@(private)
cancel :: proc(conn: ^nbio_tls.Connection) {
	st := (^State)(conn.handle)
	if st == nil {
		return
	}
	st.conn = conn
	cancel_all(st)
}

@(private)
cancel_all :: proc(st: ^State) {
	if st.tx.state == .Active && st.tx.n > 0 {
		st.flags += {.Fatal}
	}
	stop_waiting(st)
	if st.hs.state == .Active {
		done(st, &st.hs, nbio_tls.TLS_Error.Canceled, false)
	}
	if st.rx.state == .Active {
		done_io(st, &st.rx, 0, nbio_tls.TLS_Error.Canceled, false)
	}
	if st.tx.state == .Active {
		done_io(st, &st.tx, st.tx.n, nbio_tls.TLS_Error.Canceled, false)
	}
}

// close_connection sends close_notify and stops sending. Then it reads what the client still sends and throws
// it away, until the client stops too or the time is up, as core:http/server does without TLS: closing a
// socket with unread bytes resets the connection, and the client can lose the end of the answer.
@(private)
close_connection :: proc(conn: ^nbio_tls.Connection, cb: nbio_tls.Callback, ud: rawptr, timeout: time.Duration) {
	st := (^State)(conn.handle)
	st.conn = conn
	cancel_all(st)
	st.closing = {state = .Active, deadline = nbio_tls._deadline(timeout if timeout > 0 else nbio_tls.DEFAULT_CLOSE_TIMEOUT), cb = cb, ud = ud}
	if st.socket == {} {
		done(st, &st.closing, nil, false)
		return
	}
	if .Open in st.flags && .Fatal not_in st.flags {
		ssl.ERR_clear_error()
		ssl.SSL_shutdown(st.ssl) // what does not fit into the socket now is not waited for
		ssl.ERR_clear_error()
	}
	nbio.shutdown(st.socket, .Send)
	drain(st)
}

@(private, thread_local)
junk: [1024]byte

@(private)
drain :: proc(st: ^State) {
	timeout, expired := nbio_tls._remaining_timeout(st.closing.deadline)
	if expired {
		close_socket(st)
		done(st, &st.closing, nil, false)
		return
	}
	enter(st) // until the callback, which a cancel calls too
	st.ctl_op = nbio.recv_poly(st.socket, {junk[:]}, st, proc(op: ^nbio.Operation, st: ^State) {
		defer leave(st)
		if op.canceled || .Destroyed in st.flags {
			return
		}
		st.ctl_op = nil
		if op.recv.err == nil && op.recv.received > 0 {
			drain(st)
			return
		}
		close_socket(st)
		done(st, &st.closing, nil, true)
	}, timeout = timeout)
}
