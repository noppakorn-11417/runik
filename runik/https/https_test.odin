package https

import "core:c"
import "core:dynlib"
import "core:fmt"
import http "../http"
import "core:nbio"
import "core:net"
import "core:os"
import "core:reflect"
import "core:strings"
import "core:sync"
import "core:testing"
import "core:thread"
import "core:time"

// A server of core:http/server with plain HTTP and HTTPS, and clients of OpenSSL that are told what to offer.
// The certificates are made for each test by the openssl command, which every machine that builds has.

@(private = "file")
Running :: struct {
	certificate: Certificate,
	server:      http.Server,
	thread:      ^thread.Thread, // of the server
	is_open:     sync.Sema,
	dir:         string,
	threads:     int, // 2 when this is 0
	patience:    time.Duration, // for a handshake. A minute when this is 0, because the machine is busy with other tests
	handlers:    []http.Handler, // or "hello"
	limits:      http.Limits, // for an answer
	confirmed:   proc(socket: nbio.TCP_Socket) -> int, // what the kernel says of a client
}

@(private = "file")
hello := [?]http.Handler{proc(ctx: ^http.Ctx) {http.respond_plain(ctx, "hello")}}

// start serves "hello" on an ephemeral port, and HTTPS on another, until stop.
@(private = "file")
start :: proc(t: ^testing.T, r: ^Running) -> bool {
	dir, err := os.make_directory_temp("", "runik-https-*", context.allocator)
	if !testing.expectf(t, err == nil, "no folder for the certificates: %v", err) {
		return false
	}
	r.dir = dir
	if !make_pair(t, r.dir, "first") {
		return false
	}
	problem := open(&r.certificate, fmt.tprintf("%s/server.crt", r.dir), fmt.tprintf("%s/server.key", r.dir))
	if !testing.expect_value(t, problem, "") {
		return false
	}
	r.server = http.server_make({
		port                  = http.OS_ASSIGNED_PORT,
		tls                   = r.certificate.provider,
		tls_port              = http.OS_ASSIGNED_PORT,
		tls_handshake_timeout = r.patience if r.patience > 0 else time.Minute,
		thread_count          = r.threads if r.threads > 0 else 2,
		handlers              = r.handlers if r.handlers != nil else hello[:],
		response_limits       = r.limits,
		confirmed_by_client   = r.confirmed,
	})
	r.thread = thread.create_and_start_with_poly_data(r, proc(r: ^Running) {
		fmt.assertf(http.listen(&r.server) == nil, "cannot listen")
		watch(&r.certificate)
		sync.post(&r.is_open)
		fmt.assertf(http.serve(&r.server) == nil, "cannot serve")
		stop_watching(&r.certificate)
		http.server_destroy(&r.server)
	})
	sync.wait(&r.is_open)
	return true
}

@(private = "file")
stop :: proc(r: ^Running) {
	http.shutdown(&r.server)
	thread.destroy(r.thread) // which waits for it to end
	close(&r.certificate)
	os.remove_all(r.dir)
	delete(r.dir)
}

// make_pair writes a new certificate and key as server.crt and server.key, in two steps as a person does.
@(private = "file")
make_pair :: proc(t: ^testing.T, dir, name: string, between: proc() = nil) -> bool {
	state, stdout, stderr, err := os.process_exec({command = {"openssl", "req", "-x509", "-newkey", "rsa:2048", "-nodes", "-days", "1", "-subj", fmt.tprintf("/CN=%s", name), "-keyout", fmt.tprintf("%s/new.key", dir), "-out", fmt.tprintf("%s/new.crt", dir)}}, context.temp_allocator)
	if !testing.expectf(t, err == nil && state.exit_code == 0, "openssl cannot make a certificate: %v %s%s", err, stdout, stderr) {
		return false
	}
	os.rename(fmt.tprintf("%s/new.crt", dir), fmt.tprintf("%s/server.crt", dir))
	if between != nil {
		between()
	}
	os.rename(fmt.tprintf("%s/new.key", dir), fmt.tprintf("%s/server.key", dir))
	return true
}

// The part of libssl that a client needs, from the library that the server loaded.
@(private = "file")
Client_Ssl :: struct {
	TLS_client_method:          proc "c" () -> rawptr,
	SSL_CTX_new:                proc "c" (method: rawptr) -> rawptr,
	SSL_CTX_free:               proc "c" (ctx: rawptr),
	SSL_CTX_ctrl:               proc "c" (ctx: rawptr, cmd: c.int, larg: c.long, parg: rawptr) -> c.long,
	SSL_CTX_set_security_level: proc "c" (ctx: rawptr, level: c.int),
	SSL_new:                    proc "c" (ctx: rawptr) -> rawptr,
	SSL_free:                   proc "c" (s: rawptr),
	SSL_set_fd:                 proc "c" (s: rawptr, fd: c.int) -> c.int,
	SSL_connect:                proc "c" (s: rawptr) -> c.int,
	SSL_key_update:             proc "c" (s: rawptr, what: c.int) -> c.int,
	SSL_do_handshake:           proc "c" (s: rawptr) -> c.int,
	SSL_read:                   proc "c" (s: rawptr, buf: rawptr, n: c.int) -> c.int,
	SSL_write:                  proc "c" (s: rawptr, buf: rawptr, n: c.int) -> c.int,
	SSL_get_version:            proc "c" (s: rawptr) -> cstring,
	SSL_get1_peer_certificate:  proc "c" (s: rawptr) -> rawptr,
	X509_get_subject_name:      proc "c" (x: rawptr) -> rawptr,
	X509_NAME_oneline:          proc "c" (name: rawptr, buf: [^]u8, size: c.int) -> cstring,
	X509_free:                  proc "c" (x: rawptr),
}

@(private = "file")
client_ssl :: proc() -> (lib: Client_Ssl) {
	for field in reflect.struct_fields_zipped(Client_Ssl) {
		address, found := dynlib.symbol_address(ssl.__handle, field.name)
		fmt.assertf(found, "libssl has no %s", field.name)
		(^rawptr)(uintptr(&lib) + field.offset)^ = address
	}
	return
}

@(private = "file")
TLS1_1_VERSION :: 0x0302
@(private = "file")
SSL_CTRL_SET_MAX_PROTO_VERSION :: 124

@(private = "file")
Visit :: struct {
	shook:   bool, // the handshake succeeded
	version: string,
	subject: string, // of the certificate of the server
	answer:  string,
}

// visit connects over TLS, offering versions up to `highest` (0 for all), and asks for /. It reads the answer after `before_reading`.
@(private = "file")
visit :: proc(port: int, highest: c.long = 0, before_reading: proc() = nil) -> (v: Visit) {
	lib := client_ssl()
	socket, err := net.dial_tcp(net.IP4_Loopback, port)
	fmt.assertf(err == nil, "cannot connect: %v", err)
	defer net.close(socket)
	net.set_option(socket, .Receive_Timeout, 20 * time.Second)
	ctx := lib.SSL_CTX_new(lib.TLS_client_method())
	defer lib.SSL_CTX_free(ctx)
	if highest != 0 {
		lib.SSL_CTX_set_security_level(ctx, 0) // so that the client offers what OpenSSL no longer does by itself
		lib.SSL_CTX_ctrl(ctx, SSL_CTRL_SET_MIN_PROTO_VERSION, highest, nil)
		lib.SSL_CTX_ctrl(ctx, SSL_CTRL_SET_MAX_PROTO_VERSION, highest, nil)
	}
	s := lib.SSL_new(ctx)
	defer lib.SSL_free(s)
	lib.SSL_set_fd(s, c.int(socket))
	if lib.SSL_connect(s) != 1 {
		return
	}
	v.shook = true
	v.version = strings.clone_from_cstring(lib.SSL_get_version(s), context.temp_allocator)
	if certificate := lib.SSL_get1_peer_certificate(s); certificate != nil {
		buf: [256]u8
		v.subject = strings.clone_from_cstring(lib.X509_NAME_oneline(lib.X509_get_subject_name(certificate), &buf[0], len(buf)), context.temp_allocator)
		lib.X509_free(certificate)
	}
	request := "GET / HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n"
	lib.SSL_write(s, raw_data(request), c.int(len(request)))
	if before_reading != nil {
		before_reading()
	}
	answer: [dynamic]u8
	answer.allocator = context.temp_allocator
	for {
		buf: [1024]u8
		n := lib.SSL_read(s, &buf[0], len(buf))
		if n <= 0 {
			break
		}
		append(&answer, ..buf[:n])
	}
	v.answer = string(answer[:])
	return
}

@(test)
a_client_of_tls_13_gets_its_answer :: proc(t: ^testing.T) {
	r: Running
	if !start(t, &r) {
		return
	}
	defer stop(&r)
	v := visit(r.server.tls_endpoint.port)
	testing.expect(t, v.shook)
	testing.expect_value(t, v.version, "TLSv1.3")
	testing.expect_value(t, v.subject, "/CN=first")
	testing.expectf(t, strings.has_prefix(v.answer, "HTTP/1.1 200") && strings.has_suffix(v.answer, "hello"), "over TLS: %q", v.answer)

	// The other port is plain HTTP, with the same handlers.
	socket, err := net.dial_tcp(net.IP4_Loopback, r.server.endpoint.port)
	testing.expect_value(t, err, nil)
	defer net.close(socket)
	net.set_option(socket, .Receive_Timeout, 20 * time.Second)
	net.send_tcp(socket, transmute([]byte)string("GET / HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n"))
	answer: [1024]byte
	got := 0
	for {
		n, recv_err := net.recv_tcp(socket, answer[got:])
		if n == 0 || recv_err != nil {
			break
		}
		got += n
	}
	testing.expectf(t, strings.has_prefix(string(answer[:got]), "HTTP/1.1 200") && strings.has_suffix(string(answer[:got]), "hello"), "plain: %q", answer[:got])
}

// TLS 1.2 is still taken, and 1.1 no longer, even from a client that offers nothing else.
// The same as who_takes_slowly_is_served, over TLS: a send that has waited goes on in the middle of a record, and nothing of it is
// lost or there twice.
@(test)
who_takes_slowly_is_served_over_tls :: proc(t: ^testing.T) {
	Slow :: struct {
		is_over:   sync.Sema, // an answer
		body:      []byte,
		looks:     int, // atomic: how often the server has asked
		confirmed: int, // atomic
		more:      int, // atomic: so many bytes of it with each look
		waits:     int, // for so many looks
		has_ended: bool, // an answer that nobody takes
	}
	@(static) slow: Slow
	slow = {body = make([]byte, 10_000_000)} // more than the buffers of the system take
	defer delete(slow.body)
	for &b, i in slow.body {
		b = u8('a' + i % 26 + i / 1000 % 2)
	}
	@(static) handlers := [?]http.Handler{proc(ctx: ^http.Ctx) {
		http.response_defer(ctx, &slow, proc(_: ^http.Ctx, slow: ^Slow) {
			sync.post(&slow.is_over)
		})
		http.respond_bytes(ctx, slow.body)
	}}
	r := Running {
		handlers = handlers[:],
		limits = {min = 200 * time.Millisecond, min_rate = 10_000, rate_add = time.Millisecond}, // a look each 50 ms, and pieces of 1 MB
		confirmed = proc(_: nbio.TCP_Socket) -> int {
			sync.atomic_add(&slow.looks, 1)
			return sync.atomic_add(&slow.confirmed, sync.atomic_load(&slow.more)) + 1000
		},
	}
	if !start(t, &r) {
		return
	}
	defer stop(&r)

	// A machine that is too busy to look for 200 ms ends an answer as well, so it has more than one try.
	slow.more = 1 << 30
	for _ in 0 ..< 10 {
		sync.atomic_store(&slow.looks, 0)
		v := visit(r.server.tls_endpoint.port, before_reading = proc() {
			is_over := false
			for slow.waits = 0; slow.waits < 12 && !is_over; slow.waits = sync.atomic_load(&slow.looks) {
				is_over = sync.wait_with_timeout(&slow.is_over, 10 * time.Millisecond)
			}
			if is_over {
				sync.post(&slow.is_over)
			}
		})
		sync.wait(&slow.is_over)
		if slow.waits >= 12 {
			_, _, body := strings.partition(v.answer, "\r\n\r\n")
			testing.expectf(t, body == string(slow.body), "%d bytes have come, and they are not those that were sent", len(body))
			break
		}
	}
	testing.expectf(t, slow.waits >= 12, "the server has looked %d times, and then its patience was over", slow.waits)

	sync.atomic_store(&slow.more, 0)
	visit(r.server.tls_endpoint.port, before_reading = proc() {
		slow.has_ended = sync.wait_with_timeout(&slow.is_over, 20 * time.Second)
	})
	testing.expect(t, slow.has_ended, "somebody who takes nothing is still served")
}

@(test)
tls_11_is_refused :: proc(t: ^testing.T) {
	r: Running
	if !start(t, &r) {
		return
	}
	defer stop(&r)
	v := visit(r.server.tls_endpoint.port, TLS1_2_VERSION)
	testing.expect_value(t, v.version, "TLSv1.2")
	testing.expectf(t, strings.has_suffix(v.answer, "hello"), "over TLS 1.2: %q", v.answer)
	v = visit(r.server.tls_endpoint.port, TLS1_1_VERSION)
	testing.expectf(t, !v.shook, "a client of TLS 1.1 got in, with %s", v.version)
}

// A client that starts a handshake and stops holds up nobody, and is gone when the time for it is up.
@(test)
a_stalled_handshake_ends :: proc(t: ^testing.T) {
	r := Running{patience = 4 * time.Second}
	if !start(t, &r) {
		return
	}
	defer stop(&r)
	since := time.tick_now() // before the server hears of it
	stalled, err := net.dial_tcp(net.IP4_Loopback, r.server.tls_endpoint.port)
	testing.expect_value(t, err, nil)
	defer net.close(stalled)
	net.set_option(stalled, .Receive_Timeout, 20 * time.Second)
	net.send_tcp(stalled, []byte{0x16, 0x03, 0x01, 0x02, 0x00, 0x01}) // the beginning of a ClientHello

	v := visit(r.server.tls_endpoint.port)
	testing.expectf(t, strings.has_suffix(v.answer, "hello"), "next to the stalled one: %q", v.answer)

	buf: [16]byte
	n, _ := net.recv_tcp(stalled, buf[:])
	waited := time.tick_since(since)
	testing.expect_value(t, n, 0)
	testing.expectf(t, waited >= r.patience && waited < 15 * time.Second, "the stalled handshake ended after %v", waited)
}

// Clients that send new keys without end, and ask for those of the server, are work for nothing. But a thread looks after the
// others in between.
@(test)
who_only_changes_keys_keeps_nobody :: proc(t: ^testing.T) {
	r := Running{threads = 1}
	if !start(t, &r) {
		return
	}
	defer stop(&r)
	Flood :: struct {
		port:     int,
		began:    sync.Sema,
		stop:     bool,
		too_late: bool, // nobody stopped it
	}
	flood := Flood{port = r.server.tls_endpoint.port}
	threads: [2]^thread.Thread
	for &one in threads {
		one = thread.create_and_start_with_poly_data(&flood, proc(flood: ^Flood) {
			lib := client_ssl()
			socket, err := net.dial_tcp(net.IP4_Loopback, flood.port)
			fmt.assertf(err == nil, "cannot connect: %v", err)
			defer net.close(socket)
			ctx := lib.SSL_CTX_new(lib.TLS_client_method())
			defer lib.SSL_CTX_free(ctx)
			s := lib.SSL_new(ctx)
			defer lib.SSL_free(s)
			lib.SSL_set_fd(s, c.int(socket))
			assert(lib.SSL_connect(s) == 1)
			_ = net.set_blocking(socket, false)
			REQUESTED :: 1
			for since := time.tick_now(); !sync.atomic_load(&flood.stop); {
				for _ in 0 ..< 32 {
					lib.SSL_key_update(s, REQUESTED)
					lib.SSL_do_handshake(s)
				}
				buf: [1024]u8
				lib.SSL_read(s, &buf[0], len(buf)) // the new keys of the server
				if took := time.tick_since(since); took > 5 * time.Second {
					sync.atomic_store(&flood.too_late, true)
					break
				} else if took > 100 * time.Millisecond {
					sync.post(&flood.began)
				}
			}
			sync.post(&flood.began)
		})
	}
	sync.wait(&flood.began)
	v := visit(flood.port)
	testing.expect(t, !sync.atomic_load(&flood.too_late), "nobody else got an answer as long as others changed their keys")
	testing.expectf(t, strings.has_suffix(v.answer, "hello"), "next to them: %q", v.answer)
	sync.atomic_store(&flood.stop, true)
	for one in threads {
		thread.join(one)
		thread.destroy(one)
	}
}

// A new certificate and key are taken over while the server runs. Until both are there the old pair stays.
@(test)
a_new_certificate_is_taken_over :: proc(t: ^testing.T) {
	@(static) r: Running
	if !start(t, &r) {
		return
	}
	defer stop(&r)
	testing.expect_value(t, visit(r.server.tls_endpoint.port).subject, "/CN=first")
	make_pair(t, r.dir, "second", proc() {
		// A certificate without its key: the server goes on with the pair it has.
		time.sleep(2500 * time.Millisecond)
		v := visit(r.server.tls_endpoint.port)
		fmt.assertf(v.subject == "/CN=first" && strings.has_suffix(v.answer, "hello"), "with half a pair: %v", v)
	})
	subject := ""
	for _ in 0 ..< 100 {
		v := visit(r.server.tls_endpoint.port)
		subject = v.subject
		if subject == "/CN=second" {
			testing.expectf(t, strings.has_suffix(v.answer, "hello"), "with the new pair: %q", v.answer)
			break
		}
		time.sleep(100 * time.Millisecond)
	}
	testing.expect_value(t, subject, "/CN=second")
}

@(test)
open_says_what_is_wrong :: proc(t: ^testing.T) {
	dir, err := os.make_directory_temp("", "runik-https-*", context.allocator)
	testing.expect_value(t, err, nil)
	defer delete(dir)
	defer os.remove_all(dir)
	certificate: Certificate
	defer close(&certificate)
	problem := open(&certificate, fmt.tprintf("%s/server.crt", dir), fmt.tprintf("%s/server.key", dir))
	testing.expectf(t, strings.has_prefix(problem, fmt.tprintf("cannot use the key %s/server.key", dir)), "%s", problem)
	close(&certificate)

	make_pair(t, dir, "first")
	problem = open(&certificate, fmt.tprintf("%s/none.crt", dir), fmt.tprintf("%s/server.key", dir))
	testing.expectf(t, strings.has_prefix(problem, fmt.tprintf("cannot use the certificate %s/none.crt", dir)), "%s", problem)
	close(&certificate)

	os.rename(fmt.tprintf("%s/server.key", dir), fmt.tprintf("%s/first.key", dir))
	make_pair(t, dir, "second")
	problem = open(&certificate, fmt.tprintf("%s/server.crt", dir), fmt.tprintf("%s/first.key", dir))
	testing.expect_value(t, problem, fmt.tprintf("the key %s/first.key does not belong to the certificate %s/server.crt", dir, dir))
}
