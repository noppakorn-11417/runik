#+private
package live

import "base:runtime"
import "core:c"
import "core:dynlib"
import "core:fmt"
import "core:nbio"
import "core:net"
import "core:os"
import "core:reflect"
import "core:strings"
import "core:sync"
import "core:sys/posix"
import "core:testing"
import "core:time"

import nbio_tls "../http/nbio_tls"
import "../https"
import "../ws"

// The tests of this package run twice: once as they are, and once with every connection over TLS.
OVER_TLS :: #config(LIVE_OVER_TLS, false)

// Line is what a client has to the server. It waits, but not for ever.
Line :: struct {
	socket: net.TCP_Socket,
	tls:    ^Client_Tls, // nil without TLS
}

// Client_Tls is the TLS of a client. A test may write in one thread and read in another, and OpenSSL wants only one of
// them at a time. So nobody waits while they have the lock.
Client_Tls :: struct {
	lock:     sync.Mutex,
	ssl:      rawptr,
	patience: time.Duration,
}

dial :: proc(trial: ^Trial) -> (l: Line) {
	err: net.Network_Error
	l.socket, err = net.dial_tcp(net.Endpoint{net.IP4_Loopback, trial.port})
	fmt.assertf(err == nil, "%v", err)
	if OVER_TLS {
		l.tls = new(Client_Tls, runtime.heap_allocator())
		l.tls.ssl = lib.SSL_new(lib.ctx)
		_ = net.set_blocking(l.socket, false)
		lib.SSL_set_fd(l.tls.ssl, c.int(l.socket))
		lib.SSL_set_connect_state(l.tls.ssl)
	}
	be_patient(l, 10 * time.Second)
	return
}

be_patient :: proc(l: Line, patience: time.Duration) {
	if l.tls != nil {
		l.tls.patience = patience
		return
	}
	_ = net.set_option(l.socket, .Receive_Timeout, 10 * time.Second)
	_ = net.set_option(l.socket, .Send_Timeout, patience)
}

// write_to says how much went, and whether that is all of it.
write_to :: proc(l: Line, bytes: []u8) -> (n: int, is_all: bool) {
	if l.tls == nil {
		err: net.TCP_Send_Error
		n, err = net.send_tcp(l.socket, bytes)
		return n, err == nil
	}
	for n < len(bytes) {
		took := patiently(l, raw_data(bytes[n:]), len(bytes) - n, lib.SSL_write)
		if took <= 0 {
			return n, false
		}
		n += took
	}
	return n, true
}

// read_from gives 0 at the end, which is only fine when the server has said that it is one.
read_from :: proc(l: Line, buf: []u8) -> (n: int, is_fine: bool) {
	if l.tls == nil {
		err: net.TCP_Recv_Error
		n, err = net.recv_tcp(l.socket, buf)
		return n, err == nil
	}
	n = patiently(l, raw_data(buf), len(buf), lib.SSL_read)
	return max(n, 0), n >= 0
}

// sealed is what write_to would send for these bytes. It goes nowhere, so a test can send a part of it.
sealed :: proc(l: ^Line, bytes: []u8) -> []u8 {
	if l.tls == nil {
		return bytes
	}
	pair: [2]posix.FD
	posix.socketpair(.UNIX, .STREAM, .IP, &pair)
	defer posix.close(pair[0])
	defer posix.close(pair[1])
	lib.SSL_set_fd(l.tls.ssl, c.int(pair[0]))
	lib.SSL_write(l.tls.ssl, raw_data(bytes), c.int(len(bytes)))
	lib.SSL_set_fd(l.tls.ssl, c.int(l.socket))
	out := make([]u8, len(bytes) + 100, context.temp_allocator)
	return out[:max(posix.read(pair[1], raw_data(out), len(out)), 0)]
}

// patiently is an SSL_read or an SSL_write that waits. 0 is the end that the server has said, and -1 any other.
patiently :: proc(l: Line, at: rawptr, size: int, step: proc "c" (s: rawptr, buf: rawptr, n: c.int) -> c.int) -> int {
	WANT_READ, WANT_WRITE, ZERO_RETURN :: 2, 3, 6
	for began := time.tick_now(); time.tick_since(began) < l.tls.patience; {
		what, n: c.int
		{
			sync.guard(&l.tls.lock)
			lib.ERR_clear_error()
			if n = step(l.tls.ssl, at, c.int(size)); n > 0 {
				return int(n)
			}
			what = lib.SSL_get_error(l.tls.ssl, n)
		}
		switch what {
		case WANT_READ, WANT_WRITE:
			// Not for longer than this: the other thread may have read what this one waits for.
			one := posix.pollfd{fd = posix.FD(l.socket), events = {.IN} if what == WANT_READ else {.OUT}}
			posix.poll(&one, 1, 20)
		case ZERO_RETURN:
			return 0
		case:
			return -1
		}
	}
	return -1
}

// end_half is a client that says nothing more, and still listens.
end_half :: proc(l: Line) {
	if l.tls != nil {
		sync.guard(&l.tls.lock)
		lib.SSL_shutdown(l.tls.ssl)
	}
	net.shutdown(l.socket, .Send)
}

// drop is a client that goes without a word.
drop :: proc(l: Line) {
	net.close(l.socket)
	if l.tls != nil {
		lib.SSL_free(l.tls.ssl)
		free(l.tls, runtime.heap_allocator())
	}
}

// The part of libssl that a client needs.
Client_Library :: struct {
	TLS_client_method:     proc "c" () -> rawptr,
	SSL_CTX_new:           proc "c" (method: rawptr) -> rawptr,
	SSL_CTX_ctrl:          proc "c" (ctx: rawptr, cmd: c.int, larg: c.long, parg: rawptr) -> c.long,
	SSL_new:               proc "c" (ctx: rawptr) -> rawptr,
	SSL_free:              proc "c" (s: rawptr),
	SSL_set_fd:            proc "c" (s: rawptr, fd: c.int) -> c.int,
	SSL_set_connect_state: proc "c" (s: rawptr),
	SSL_do_handshake:      proc "c" (s: rawptr) -> c.int,
	SSL_read:              proc "c" (s: rawptr, buf: rawptr, n: c.int) -> c.int,
	SSL_write:             proc "c" (s: rawptr, buf: rawptr, n: c.int) -> c.int,
	SSL_shutdown:          proc "c" (s: rawptr) -> c.int,
	SSL_key_update:        proc "c" (s: rawptr, what: c.int) -> c.int,
	SSL_get_error:         proc "c" (s: rawptr, ret: c.int) -> c.int,
	ERR_clear_error:       proc "c" (),
	ctx:                   rawptr,
}

lib:         Client_Library
certificate: https.Certificate
is_ready:    sync.Once

// certificate_of_tests makes a certificate for this run, and gets the client ready as well.
certificate_of_tests :: proc() -> nbio_tls.Provider {
	sync.once_do(&is_ready, proc() {
		context.allocator = runtime.heap_allocator() // it lasts longer than the test that comes first
		dir, dir_err := os.make_directory_temp("", "runik-live-*", context.temp_allocator)
		fmt.assertf(dir_err == nil, "no folder for the certificate: %v", dir_err)
		defer os.remove_all(dir)
		key, crt := fmt.tprintf("%s/server.key", dir), fmt.tprintf("%s/server.crt", dir)
		state, _, stderr, err := os.process_exec({command = {"openssl", "req", "-x509", "-newkey", "ec", "-pkeyopt", "ec_paramgen_curve:prime256v1", "-nodes", "-days", "1", "-subj", "/CN=x", "-keyout", key, "-out", crt}}, context.temp_allocator)
		fmt.assertf(err == nil && state.exit_code == 0, "openssl cannot make a certificate: %v %s", err, stderr)
		problem := https.open(&certificate, crt, key)
		fmt.assertf(problem == "", "%s", problem)

		NAME :: "libssl.3.dylib" when ODIN_OS == .Darwin else "libssl.so.3"
		for path in ([?]string{os.get_env("LIBSSL", context.temp_allocator), NAME, "/opt/homebrew/opt/openssl@3/lib/" + NAME, "/usr/local/opt/openssl@3/lib/" + NAME}) {
			library, is_there := dynlib.load_library(path)
			if path == "" || !is_there {
				continue
			}
			for field in reflect.struct_fields_zipped(Client_Library) {
				if !strings.contains(field.name, "_") {
					continue
				}
				address, found := dynlib.symbol_address(library, field.name)
				fmt.assertf(found, "libssl has no %s", field.name)
				(^rawptr)(uintptr(&lib) + field.offset)^ = address
			}
			break
		}
		lib.ctx = lib.SSL_CTX_new(lib.TLS_client_method())
		PARTIAL_WRITE, MOVING_BUFFER :: 0x1, 0x2
		lib.SSL_CTX_ctrl(lib.ctx, 33, PARTIAL_WRITE | MOVING_BUFFER, nil)
	})
	return certificate.provider
}

// change_keys sends new keys, and may ask the server for its own. False when the server takes nothing more.
change_keys :: proc(l: Line, asks: bool) -> bool {
	sync.guard(&l.tls.lock)
	lib.ERR_clear_error()
	lib.SSL_key_update(l.tls.ssl, 1 if asks else 0)
	return lib.SSL_do_handshake(l.tls.ssl) == 1
}

// Somebody sends nothing but pongs, and faster than they are read. So TLS always has more of them, and they still get no more of
// the thread at once than anybody else.
@(test)
who_only_sends_pongs_has_a_turn_like_others :: proc(t: ^testing.T) {
	if !OVER_TLS {
		return
	}
	@(static) noisy: ^Connection
	@(static) times: int
	@(static) comes_back: bool
	noisy, times, comes_back = nil, 0, false
	trial: Trial
	trial.address.on_open = proc(c: ^Connection) {
		noisy = c if noisy == nil else noisy
	}
	trial.address.on_message = proc(c: ^Connection, opcode: ws.Opcode, payload: []u8) {
		echo(c, opcode, payload) // before the memory that all receive into is used again
		usual := noisy.tls.provider.vtable
		pongs := usual^
		pongs.recv_now = proc(_: ^nbio_tls.Connection, buf: []byte) -> (n: int, more: bool, wants: nbio.Poll_Events, err: nbio_tls.Error) {
			times += 1
			pong := [6]u8{0x8A, 0x80, 1, 2, 3, 4}
			return copy(buf, pong[:]), times < 10_000, {}, nil
		}
		noisy.tls.provider.vtable = &pongs
		noisy.flags += {.Unread}
		read(noisy)
		comes_back = .Due in noisy.flags
		noisy.tls.provider.vtable = usual
		noisy.flags -= {.Unread}
	}
	start(&trial)
	defer stop(t, &trial)
	first, second := connect(t, &trial), connect(t, &trial)
	defer hang_up(&first)
	defer hang_up(&second)
	say(&second, frame(TEXT, transmute([]u8)string("now")))
	expect_message(t, &second, transmute([]u8)string("now"))
	testing.expectf(t, times <= IN_A_ROW && comes_back, "it was read %d times in a row, and gets another turn: %v", times, comes_back)
}

// Either side may take new keys at any time, and nobody above TLS notices.
@(test)
new_keys_change_nothing :: proc(t: ^testing.T) {
	if !OVER_TLS {
		return
	}
	trial: Trial
	start(&trial)
	defer stop(t, &trial)
	c := connect(t, &trial)
	defer hang_up(&c)
	for i in 0 ..< 200 {
		testing.expect(t, change_keys(c, asks = i % 3 == 0))
		message := bytes_of(i * 200)
		say(&c, frame(BINARY, message))
		expect_message(t, &c, message) or_break
		free_all(context.temp_allocator)
	}
	say(&c, goodbye())
	expect_close(t, &c, 1000)
}

// TLS has to send something before it reads on, as when a client asks for new keys. The client takes nothing, so there is no
// room for that. The server waits for that room, and does not try again for ever because something is there to read. On macOS
// the kernel always finds some room, see stuff.
@(test)
who_takes_no_keys_costs_nothing :: proc(t: ^testing.T) {
	if !OVER_TLS || ODIN_OS != .Linux {
		return
	}
	@(static) deaf: ^Connection
	@(static) usual: ^nbio_tls.Provider_VTable
	@(static) has_to_send: nbio_tls.Provider_VTable
	@(static) times: int // that it was tried to read
	deaf, times = nil, 0
	trial: Trial
	trial.address.on_open = proc(c: ^Connection) {
		deaf = c if deaf == nil else deaf
	}
	trial.address.on_message = proc(c: ^Connection, opcode: ws.Opcode, payload: []u8) {
		switch string(payload) {
		case "fill it":
			// The kernel takes more as soon as some of it has got to the other side. So it is full when nothing goes for a while.
			junk: [4096]u8
			for tries := 0; tries < 20; tries += 1 {
				for posix.send(posix.FD(deaf.socket), raw_data(junk[:]), len(junk), {.NOSIGNAL}) > 0 {
					tries = 0
				}
				time.sleep(5 * time.Millisecond)
			}
			usual = deaf.tls.provider.vtable
			has_to_send = usual^
			has_to_send.recv_now = proc(_: ^nbio_tls.Connection, _: []byte) -> (n: int, more: bool, wants: nbio.Poll_Events, err: nbio_tls.Error) {
				times += 1
				return 0, false, {.Send}, nil
			}
			deaf.tls.provider.vtable = &has_to_send
		case "enough":
			deaf.tls.provider.vtable = usual
		}
		echo(c, opcode, payload)
	}
	start(&trial)
	defer stop(t, &trial)
	first, other := connect(t, &trial), connect(t, &trial)
	defer hang_up(&first)
	defer hang_up(&other)
	set_buffers(first.socket, received = 4096)
	say(&other, frame(TEXT, transmute([]u8)string("fill it")))
	expect_message(t, &other, transmute([]u8)string("fill it"))
	say(&first, frame(TEXT, transmute([]u8)string("something to read")))
	time.sleep(200 * time.Millisecond)
	say(&other, frame(TEXT, transmute([]u8)string("enough")))
	expect_message(t, &other, transmute([]u8)string("enough"))
	testing.expectf(t, times >= 1 && times <= 3, "it tried %d times to read before it could send", times)
}
