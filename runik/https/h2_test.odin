package https

import "base:runtime"
import "core:c"
import "core:dynlib"
import "core:fmt"
import http "../http"
import "core:net"
import "core:os"
import "core:strconv"
import "core:strings"
import "core:sync"
import "core:testing"
import "core:thread"
import "core:time"

// ---- Minimal nghttp2 client bindings (pre-1.60 symbol names so Ubuntu 24.04 libnghttp2 1.59 works too)

@(private = "file")
H2_Frame_Header :: struct {
	length:    c.size_t,
	stream_id: i32,
	type:      u8,
	flags:     u8,
	reserved:  u8,
}

@(private = "file")
H2_Name_Value :: struct {
	name, value:         [^]u8,
	name_len, value_len: c.size_t,
	flags:               u8,
}

@(private = "file")
H2_Setting :: struct {
	id:    i32,
	value: u32,
}

@(private = "file")
H2_Data_Provider :: struct {
	source: rawptr,
	read:   proc "c" (session: rawptr, stream_id: i32, buf: [^]u8, length: c.size_t, flags: ^u32, source: ^rawptr, user_data: rawptr) -> int,
}

@(private = "file")
H2_Client_Lib :: struct {
	callbacks_new:                        proc "c" (cbs: ^rawptr) -> c.int,
	callbacks_del:                        proc "c" (cbs: rawptr),
	callbacks_set_on_header_callback:     proc "c" (cbs: rawptr, cb: rawptr),
	callbacks_set_on_data_chunk_recv_callback: proc "c" (cbs: rawptr, cb: rawptr),
	callbacks_set_on_stream_close_callback: proc "c" (cbs: rawptr, cb: rawptr),
	client_new:                           proc "c" (session: ^rawptr, cbs: rawptr, user_data: rawptr) -> c.int,
	del:                                  proc "c" (session: rawptr),
	mem_recv:                             proc "c" (session: rawptr, data: [^]u8, n: c.size_t) -> int,
	mem_send:                             proc "c" (session: rawptr, data: ^[^]u8) -> int,
	want_read:                            proc "c" (session: rawptr) -> c.int,
	want_write:                           proc "c" (session: rawptr) -> c.int,
	__handle:                             dynlib.Library,
}

@(private = "file")
H2_Client_Submit :: struct {
	settings: proc "c" (session: rawptr, flags: u8, iv: [^]H2_Setting, n: c.size_t) -> c.int,
	request:  proc "c" (session: rawptr, pri_spec: rawptr, nva: [^]H2_Name_Value, n: c.size_t, data: ^H2_Data_Provider, stream_user_data: rawptr) -> i32,
	__handle: dynlib.Library,
}

@(private)
H2_Client_Ssl :: struct {
	TLS_client_method:      proc "c" () -> rawptr,
	SSL_CTX_new:            proc "c" (method: rawptr) -> rawptr,
	SSL_CTX_free:           proc "c" (ctx: rawptr),
	SSL_CTX_set_alpn_protos: proc "c" (ctx: rawptr, protos: [^]u8, protos_len: c.uint) -> c.int,
	SSL_new:                proc "c" (ctx: rawptr) -> rawptr,
	SSL_free:               proc "c" (s: rawptr),
	SSL_set_fd:             proc "c" (s: rawptr, fd: c.int) -> c.int,
	SSL_connect:            proc "c" (s: rawptr) -> c.int,
	SSL_read:               proc "c" (s: rawptr, buf: rawptr, n: c.int) -> c.int,
	SSL_write:              proc "c" (s: rawptr, buf: rawptr, n: c.int) -> c.int,
	SSL_get0_alpn_selected: proc "c" (s: rawptr, data: ^[^]u8, n: ^c.uint),
}

@(private = "file")
h2_client_lib_load :: proc() -> (lib: H2_Client_Lib, sub: H2_Client_Submit, ok: bool) {
	NAME :: "libnghttp2.14.dylib" when ODIN_OS == .Darwin else "libnghttp2.so.14"
	paths := [?]string{os.get_env("LIBNGHTTP2", context.temp_allocator), NAME, "/opt/homebrew/opt/libnghttp2/lib/" + NAME}
	for path in paths {
		if path == "" {
			continue
		}
		n, a := dynlib.initialize_symbols(&lib, path, "nghttp2_session_")
		if !a || n < 11 {
			continue
		}
		m, b := dynlib.initialize_symbols(&sub, path, "nghttp2_submit_")
		if !b || m < 2 {
			continue
		}
		return lib, sub, true
	}
	return {}, {}, false
}

@(private)
h2_client_ssl_load :: proc() -> (lib: H2_Client_Ssl) {
	load_sym :: proc(handle: dynlib.Library, name: string, dst: ^rawptr) {
		addr, found := dynlib.symbol_address(handle, name)
		fmt.assertf(found, "libssl has no %s", name)
		dst^ = addr
	}
	load_sym(ssl.__handle, "TLS_client_method", (^rawptr)(&lib.TLS_client_method))
	load_sym(ssl.__handle, "SSL_CTX_new", (^rawptr)(&lib.SSL_CTX_new))
	load_sym(ssl.__handle, "SSL_CTX_free", (^rawptr)(&lib.SSL_CTX_free))
	load_sym(ssl.__handle, "SSL_CTX_set_alpn_protos", (^rawptr)(&lib.SSL_CTX_set_alpn_protos))
	load_sym(ssl.__handle, "SSL_new", (^rawptr)(&lib.SSL_new))
	load_sym(ssl.__handle, "SSL_free", (^rawptr)(&lib.SSL_free))
	load_sym(ssl.__handle, "SSL_set_fd", (^rawptr)(&lib.SSL_set_fd))
	load_sym(ssl.__handle, "SSL_connect", (^rawptr)(&lib.SSL_connect))
	load_sym(ssl.__handle, "SSL_read", (^rawptr)(&lib.SSL_read))
	load_sym(ssl.__handle, "SSL_write", (^rawptr)(&lib.SSL_write))
	load_sym(ssl.__handle, "SSL_get0_alpn_selected", (^rawptr)(&lib.SSL_get0_alpn_selected))
	return
}

@(private)
H2_Answer :: struct {
	status:       int,
	content_type: string,
	x_clean:      string,
	alt_svc:      string,
	body:         [dynamic]byte,
	closed:       bool,
	error_code:   u32,
}

@(private)
H2_Client_Conn :: struct {
	lib:     H2_Client_Lib,
	sub:     H2_Client_Submit,
	ssl_lib: H2_Client_Ssl,
	sock:    net.TCP_Socket,
	ssl_ctx: rawptr,
	ssl_obj: rawptr,
	session: rawptr,
	cbs:     rawptr,
	alpn:    string,
	ctx:     runtime.Context,
	streams: map[i32]^H2_Answer,
}

@(private = "file")
h2_client_on_header :: proc "c" (_: rawptr, frame: ^H2_Frame_Header, name: [^]u8, name_len: c.size_t, value: [^]u8, value_len: c.size_t, _: u8, user_data: rawptr) -> c.int {
	cc := (^H2_Client_Conn)(user_data)
	context = cc.ctx
	ans, ok := cc.streams[frame.stream_id]
	if !ok {
		return 0
	}
	k := string(name[:name_len])
	v := string(value[:value_len])
	switch k {
	case ":status":
		ans.status, _ = strconv.parse_int(v)
	case "content-type":
		ans.content_type = strings.clone(v)
	case "x-clean":
		ans.x_clean = strings.clone(v)
	case "alt-svc":
		ans.alt_svc = strings.clone(v)
	}
	return 0
}

@(private = "file")
h2_client_on_data :: proc "c" (_: rawptr, _: u8, stream_id: i32, data: [^]u8, n: c.size_t, user_data: rawptr) -> c.int {
	cc := (^H2_Client_Conn)(user_data)
	context = cc.ctx
	if ans, ok := cc.streams[stream_id]; ok && n > 0 {
		append(&ans.body, ..data[:n])
	}
	return 0
}

@(private = "file")
h2_client_on_close :: proc "c" (_: rawptr, stream_id: i32, error_code: u32, user_data: rawptr) -> c.int {
	cc := (^H2_Client_Conn)(user_data)
	context = cc.ctx
	if ans, ok := cc.streams[stream_id]; ok {
		ans.closed = true
		ans.error_code = error_code
	}
	return 0
}

@(private)
h2_client_open :: proc(cc: ^H2_Client_Conn, port: int, use_tls: bool) -> bool {
	ok: bool
	cc.lib, cc.sub, ok = h2_client_lib_load()
	if !ok {
		return false
	}
	cc.ctx = context
	sock, err := net.dial_tcp(net.IP4_Loopback, port)
	if err != nil {
		return false
	}
	net.set_option(sock, .Receive_Timeout, 10 * time.Second)
	cc.sock = sock
	if use_tls {
		cc.ssl_lib = h2_client_ssl_load()
		cc.ssl_ctx = cc.ssl_lib.SSL_CTX_new(cc.ssl_lib.TLS_client_method())
		protos := [?]u8{2, 'h', '2', 8, 'h', 't', 't', 'p', '/', '1', '.', '1'}
		cc.ssl_lib.SSL_CTX_set_alpn_protos(cc.ssl_ctx, &protos[0], len(protos))
		cc.ssl_obj = cc.ssl_lib.SSL_new(cc.ssl_ctx)
		cc.ssl_lib.SSL_set_fd(cc.ssl_obj, c.int(sock))
		if cc.ssl_lib.SSL_connect(cc.ssl_obj) != 1 {
			return false
		}
		alpn_ptr: [^]u8
		alpn_len: c.uint
		cc.ssl_lib.SSL_get0_alpn_selected(cc.ssl_obj, &alpn_ptr, &alpn_len)
		if alpn_len > 0 {
			cc.alpn = strings.clone(string(alpn_ptr[:alpn_len]))
		}
	}
	if cc.lib.callbacks_new(&cc.cbs) != 0 {
		return false
	}
	cc.lib.callbacks_set_on_header_callback(cc.cbs, rawptr(h2_client_on_header))
	cc.lib.callbacks_set_on_data_chunk_recv_callback(cc.cbs, rawptr(h2_client_on_data))
	cc.lib.callbacks_set_on_stream_close_callback(cc.cbs, rawptr(h2_client_on_close))
	if cc.lib.client_new(&cc.session, cc.cbs, cc) != 0 {
		return false
	}
	settings := [?]H2_Setting{{4, 1 << 20}} // initial window size 1 MB so large responses flow smoothly
	cc.sub.settings(cc.session, 0, &settings[0], len(settings))
	return h2_client_flush(cc)
}

@(private)
h2_client_close :: proc(cc: ^H2_Client_Conn) {
	if cc.session != nil {
		cc.lib.del(cc.session)
	}
	if cc.cbs != nil {
		cc.lib.callbacks_del(cc.cbs)
	}
	if cc.ssl_obj != nil {
		cc.ssl_lib.SSL_free(cc.ssl_obj)
	}
	if cc.ssl_ctx != nil {
		cc.ssl_lib.SSL_CTX_free(cc.ssl_ctx)
	}
	if cc.sock != {} {
		net.close(cc.sock)
	}
	delete(cc.alpn)
	for _, ans in cc.streams {
		delete(ans.content_type)
		delete(ans.x_clean)
		delete(ans.alt_svc)
		delete(ans.body)
		free(ans)
	}
	delete(cc.streams)
}

@(private = "file")
h2_client_write_all :: proc(cc: ^H2_Client_Conn, data: []byte) -> bool {
	at := 0
	for at < len(data) {
		n: int
		if cc.ssl_obj != nil {
			n = int(cc.ssl_lib.SSL_write(cc.ssl_obj, raw_data(data[at:]), c.int(len(data) - at)))
			if n <= 0 {
				return false
			}
		} else {
			err: net.TCP_Send_Error
			n, err = net.send_tcp(cc.sock, data[at:])
			if err != nil || n <= 0 {
				return false
			}
		}
		at += n
	}
	return true
}

@(private)
h2_client_flush :: proc(cc: ^H2_Client_Conn) -> bool {
	for {
		data: [^]u8
		n := cc.lib.mem_send(cc.session, &data)
		if n < 0 {
			return false
		}
		if n == 0 {
			return true
		}
		if !h2_client_write_all(cc, data[:n]) {
			return false
		}
	}
}

@(private)
h2_client_step :: proc(cc: ^H2_Client_Conn) -> bool {
	if !h2_client_flush(cc) {
		return false
	}
	buf: [16384]byte
	n: int
	if cc.ssl_obj != nil {
		n = int(cc.ssl_lib.SSL_read(cc.ssl_obj, &buf[0], len(buf)))
		if n <= 0 {
			return false
		}
	} else {
		err: net.TCP_Recv_Error
		n, err = net.recv_tcp(cc.sock, buf[:])
		if err != nil || n <= 0 {
			return false
		}
	}
	if cc.lib.mem_recv(cc.session, &buf[0], c.size_t(n)) < 0 {
		return false
	}
	return h2_client_flush(cc)
}

@(private = "file")
H2_Body_Source :: struct {
	data:       []byte,
	offset:     int,
	defer_at:   int, // if >= 0, return NGHTTP2_ERR_DEFERRED once offset reaches defer_at (without EOF)
}

@(private = "file")
h2_client_read_body :: proc "c" (_: rawptr, _: i32, buf: [^]u8, length: c.size_t, flags: ^u32, source: ^rawptr, _: rawptr) -> int {
	src := (^H2_Body_Source)(source^)
	if src.defer_at >= 0 && src.offset >= src.defer_at {
		return -508 // NGHTTP2_ERR_DEFERRED
	}
	avail := len(src.data) - src.offset
	if src.defer_at >= 0 {
		avail = min(avail, src.defer_at - src.offset)
	}
	n := min(int(length), avail)
	if n > 0 {
		runtime.mem_copy(buf, raw_data(src.data[src.offset:]), n)
		src.offset += n
	}
	if src.defer_at < 0 && src.offset >= len(src.data) {
		flags^ |= 0x01 // NGHTTP2_DATA_FLAG_EOF
	}
	return n
}

@(private)
h2_client_submit :: proc(cc: ^H2_Client_Conn, method, path: string, extra_headers: [][2]string = nil, body_src: ^H2_Body_Source = nil) -> (i32, ^H2_Answer) {
	nva: [dynamic]H2_Name_Value
	nva.allocator = context.temp_allocator
	add :: proc(nva: ^[dynamic]H2_Name_Value, k, v: string) {
		append(nva, H2_Name_Value{raw_data(k), raw_data(v), len(k), len(v), 0})
	}
	scheme := "https" if cc.ssl_obj != nil else "http"
	add(&nva, ":method", method)
	add(&nva, ":scheme", scheme)
	add(&nva, ":authority", "localhost")
	add(&nva, ":path", path)
	for h in extra_headers {
		add(&nva, h[0], h[1])
	}
	prov: H2_Data_Provider
	prov_ptr: ^H2_Data_Provider
	if body_src != nil {
		prov = {source = body_src, read = h2_client_read_body}
		prov_ptr = &prov
	}
	sid := cc.sub.request(cc.session, nil, raw_data(nva), len(nva), prov_ptr, nil)
	ans := new(H2_Answer)
	cc.streams[sid] = ans
	return sid, ans
}

// ---- Simple HTTP/1.1 client for exact comparison against HTTP/2

@(private = "file")
Simple_Response :: struct {
	status:       int,
	content_type: string,
	x_clean:      string,
	body:         string,
}

@(private = "file")
http1_request :: proc(port: int, method, path: string, body: []byte) -> (res: Simple_Response, ok: bool) {
	sock, err := net.dial_tcp(net.IP4_Loopback, port)
	if err != nil {
		return {}, false
	}
	defer net.close(sock)
	net.set_option(sock, .Receive_Timeout, 10 * time.Second)

	req := strings.builder_make(context.temp_allocator)
	fmt.sbprintf(&req, "%s %s HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n", method, path)
	if len(body) > 0 {
		fmt.sbprintf(&req, "Content-Length: %d\r\n", len(body))
	}
	strings.write_string(&req, "\r\n")
	head := transmute([]byte)strings.to_string(req)
	for at := 0; at < len(head); {
		n, serr := net.send_tcp(sock, head[at:])
		if serr != nil || n <= 0 {
			return {}, false
		}
		at += n
	}
	for at := 0; at < len(body); {
		n, serr := net.send_tcp(sock, body[at:])
		if serr != nil || n <= 0 {
			return {}, false
		}
		at += n
	}

	raw: [dynamic]byte
	raw.allocator = context.temp_allocator
	for {
		buf: [16384]byte
		n, rerr := net.recv_tcp(sock, buf[:])
		if n > 0 {
			append(&raw, ..buf[:n])
		}
		if n <= 0 || rerr != nil {
			break
		}
	}
	raw_str := string(raw[:])
	sep := strings.index(raw_str, "\r\n\r\n")
	if sep < 0 {
		return {}, false
	}
	head_str := raw_str[:sep]
	rest := raw_str[sep + 4:]
	lines := head_str
	first, _ := strings.split_lines_iterator(&lines)
	parts := strings.split(first, " ", context.temp_allocator)
	if len(parts) < 2 {
		return {}, false
	}
	res.status, _ = strconv.parse_int(parts[1])
	is_chunked := false
	for line in strings.split_lines_iterator(&lines) {
		colon := strings.index_byte(line, ':')
		if colon < 0 {
			continue
		}
		k := strings.to_lower(strings.trim_space(line[:colon]), context.temp_allocator)
		v := strings.trim_space(line[colon + 1:])
		switch k {
		case "content-type":
			res.content_type = strings.clone(v, context.temp_allocator)
		case "x-clean":
			res.x_clean = strings.clone(v, context.temp_allocator)
		case "transfer-encoding":
			if strings.contains(strings.to_lower(v, context.temp_allocator), "chunked") {
				is_chunked = true
			}
		}
	}
	if method == "HEAD" {
		res.body = ""
	} else if is_chunked {
		decoded: [dynamic]byte
		decoded.allocator = context.temp_allocator
		cur := rest
		for len(cur) > 0 {
			eol := strings.index(cur, "\r\n")
			if eol < 0 {
				break
			}
			chunk_len, parsed := strconv.parse_int(strings.trim_space(cur[:eol]), 16)
			if !parsed || chunk_len == 0 {
				break
			}
			cur = cur[eol + 2:]
			if chunk_len > len(cur) {
				break
			}
			append(&decoded, ..transmute([]byte)cur[:chunk_len])
			cur = cur[chunk_len + 2:]
		}
		res.body = string(decoded[:])
	} else {
		res.body = rest
	}
	return res, true
}

// ---- Test server fixture for HTTP/2 Part 1

@(private = "file")
H2_Test_Server :: struct {
	certificate: Certificate,
	server:      http.Server,
	thread:      ^thread.Thread,
	is_open:     sync.Sema,
	dir:         string,
	file_path:   string,
	handlers:    [2]http.Handler,
}

@(private = "file")
h2_test_handler :: proc(data: rawptr, ctx: ^http.Ctx) {
	srv := (^H2_Test_Server)(data)
	switch ctx.req.line.target {
	case "/hello":
		http.respond_plain(ctx, "hello world")
	case "/json":
		Item :: struct {
			ok: bool,
			n:  int,
		}
		_ = http.respond_json(ctx, Item{ok = true, n = 42})
	case "/echo":
		body, _ := http.body_parser_collect(ctx)
		http.respond_plain(ctx, string(body))
	case "/empty":
		ctx.res.status = .No_Content
		http.respond(ctx)
	case "/clean-header":
		_ = http.set_header(ctx, "X-Clean", "a\rb\nc")
		http.respond_plain(ctx, "ok")
	case "/stream":
		_ = http.set_header(ctx, .Content_Type, "text/plain; charset=utf-8")
		http.send_chunk(ctx, {transmute([]byte)string("part1-")})
		http.send_chunk(ctx, {transmute([]byte)string("part2-")})
		http.send_chunk(ctx, {transmute([]byte)string("part3")})
		http.respond(ctx)
	case "/file":
		http.respond_file_path(ctx, srv.file_path)
	case "/protected":
		auth, has := http.get_header(ctx, "Authorization")
		if !has || auth != "Bearer secret" {
			ctx.res.status = .Unauthorized
			http.respond_plain(ctx, "denied")
			return
		}
		http.body(ctx, proc(ctx: ^http.Ctx, data: []byte, is_partial: bool) {
			total := http.context_get(ctx, int)
			if total == nil {
				total, _ = http.context_add(ctx, int(0))
			}
			total^ += len(data)
			if !is_partial {
				msg := fmt.aprintf("got %d", total^, allocator = http.transaction_allocator(ctx))
				http.respond_plain(ctx, msg)
			}
		})
	case:
		ctx.res.status = .Not_Found
		http.respond_plain(ctx, "not found")
	}
}

@(private = "file")
H2_HANDSHAKE_TIMEOUT :: 2 * time.Second

@(private = "file")
h2_make_pair :: proc(t: ^testing.T, dir, name: string) -> bool {
	state, stdout, stderr, err := os.process_exec({command = {"openssl", "req", "-x509", "-newkey", "rsa:2048", "-nodes", "-days", "1", "-subj", fmt.tprintf("/CN=%s", name), "-keyout", fmt.tprintf("%s/server.key", dir), "-out", fmt.tprintf("%s/server.crt", dir)}}, context.temp_allocator)
	if !testing.expectf(t, err == nil && state.exit_code == 0, "openssl cannot make a certificate: %v %s%s", err, stdout, stderr) {
		return false
	}
	return true
}

@(private = "file")
h2_test_start :: proc(t: ^testing.T, srv: ^H2_Test_Server, h2: bool) -> bool {
	dir, err := os.make_directory_temp("", "runik-h2-*", context.allocator)
	if !testing.expectf(t, err == nil, "cannot make temp dir: %v", err) {
		return false
	}
	srv.dir = dir
	if !h2_make_pair(t, srv.dir, "h2test") {
		return false
	}
	srv.file_path = fmt.aprintf("%s/sample.txt", srv.dir)
	file_bytes := make([]byte, 100 * 1024)
	defer delete(file_bytes)
	for i in 0 ..< len(file_bytes) {
		file_bytes[i] = byte('A' + (i % 26))
	}
	if werr := os.write_entire_file(srv.file_path, file_bytes); werr != nil {
		testing.expectf(t, false, "cannot write sample file: %v", werr)
		return false
	}
	problem := open(&srv.certificate, fmt.tprintf("%s/server.crt", srv.dir), fmt.tprintf("%s/server.key", srv.dir), h2 = h2)
	if !testing.expect_value(t, problem, "") {
		return false
	}
	srv.handlers = {
		proc(ctx: ^http.Ctx, next: []http.Handler) {
			if ctx.req.line.target == "/protected" {
				http.handle(next, ctx)
				return
			}
			http.body_parser(ctx, next)
		},
		http.handler(srv, h2_test_handler),
	}
	srv.server = http.server_make({
		port                  = http.OS_ASSIGNED_PORT,
		tls                   = srv.certificate.provider,
		tls_port              = http.OS_ASSIGNED_PORT,
		tls_handshake_timeout = H2_HANDSHAKE_TIMEOUT,
		thread_count          = 2,
		body_limits           = {max_size = 512 * 1024},
		handlers              = srv.handlers[:],
	})
	srv.thread = thread.create_and_start_with_poly_data(srv, proc(srv: ^H2_Test_Server) {
		fmt.assertf(http.listen(&srv.server) == nil, "cannot listen")
		sync.post(&srv.is_open)
		fmt.assertf(http.serve(&srv.server) == nil, "cannot serve")
		http.server_destroy(&srv.server)
	})
	sync.wait(&srv.is_open)
	return true
}

@(private = "file")
h2_test_stop :: proc(srv: ^H2_Test_Server) {
	http.shutdown(&srv.server)
	thread.destroy(srv.thread)
	close(&srv.certificate)
	os.remove_all(srv.dir)
	delete(srv.file_path)
	delete(srv.dir)
}

// ---- Part 1 Tests

@(test)
h2_same_answers_as_http1 :: proc(t: ^testing.T) {
	if !testing.expect(t, http.h2_load(), "libnghttp2 must be available for HTTP/2 tests") {
		return
	}
	srv: H2_Test_Server
	if !h2_test_start(t, &srv, h2 = true) {
		return
	}
	defer h2_test_stop(&srv)

	large_body := make([]byte, 128 * 1024)
	defer delete(large_body)
	for i in 0 ..< len(large_body) {
		large_body[i] = byte('a' + (i % 26))
	}

	Case :: struct {
		name:   string,
		method: string,
		path:   string,
		body:   []byte,
	}
	cases := [?]Case{
		{"GET plain", "GET", "/hello", nil},
		{"GET json", "GET", "/json", nil},
		{"POST small body", "POST", "/echo", transmute([]byte)string("ping-pong")},
		{"POST 128KB body", "POST", "/echo", large_body},
		{"HEAD", "HEAD", "/hello", nil},
		{"GET 404", "GET", "/missing", nil},
		{"GET 204", "GET", "/empty", nil},
		{"GET clean header", "GET", "/clean-header", nil},
		{"GET streamed chunks", "GET", "/stream", nil},
		{"GET file >64KB", "GET", "/file", nil},
	}

	// Open one HTTP/2 TLS connection and one h2c connection.
	h2_tls: H2_Client_Conn
	if !testing.expect(t, h2_client_open(&h2_tls, srv.server.tls_endpoint.port, use_tls = true), "open H2 TLS client") {
		return
	}
	defer h2_client_close(&h2_tls)
	testing.expect_value(t, h2_tls.alpn, "h2")

	h2_plain: H2_Client_Conn
	if !testing.expect(t, h2_client_open(&h2_plain, srv.server.endpoint.port, use_tls = false), "open h2c client") {
		return
	}
	defer h2_client_close(&h2_plain)

	run_h2 :: proc(t: ^testing.T, cc: ^H2_Client_Conn, tc: Case) -> ^H2_Answer {
		src := H2_Body_Source{data = tc.body, defer_at = -1}
		src_ptr: ^H2_Body_Source = &src if len(tc.body) > 0 else nil
		extra: [][2]string
		cl_buf: [20]byte
		cl_hdr: [1][2]string
		if len(tc.body) > 0 {
			cl_hdr[0] = {"content-length", strconv.write_int(cl_buf[:], i64(len(tc.body)), 10)}
			extra = cl_hdr[:]
		}
		_, ans := h2_client_submit(cc, tc.method, tc.path, extra, src_ptr)
		for !ans.closed {
			if !testing.expectf(t, h2_client_step(cc), "%s: H2 step failed", tc.name) {
				break
			}
		}
		return ans
	}

	for tc in cases {
		h1, h1_ok := http1_request(srv.server.endpoint.port, tc.method, tc.path, tc.body)
		if !testing.expectf(t, h1_ok, "%s: HTTP/1.1 request failed", tc.name) {
			continue
		}

		ans_tls := run_h2(t, &h2_tls, tc)
		testing.expectf(t, ans_tls.status == h1.status, "%s (H2 TLS): status %d != %d", tc.name, ans_tls.status, h1.status)
		testing.expectf(t, ans_tls.content_type == h1.content_type, "%s (H2 TLS): content-type %q != %q", tc.name, ans_tls.content_type, h1.content_type)
		testing.expectf(t, ans_tls.x_clean == h1.x_clean, "%s (H2 TLS): x-clean %q != %q", tc.name, ans_tls.x_clean, h1.x_clean)
		testing.expectf(t, string(ans_tls.body[:]) == h1.body, "%s (H2 TLS): body len %d != %d", tc.name, len(ans_tls.body), len(h1.body))

		ans_plain := run_h2(t, &h2_plain, tc)
		testing.expectf(t, ans_plain.status == h1.status, "%s (h2c): status %d != %d", tc.name, ans_plain.status, h1.status)
		testing.expectf(t, ans_plain.content_type == h1.content_type, "%s (h2c): content-type %q != %q", tc.name, ans_plain.content_type, h1.content_type)
		testing.expectf(t, ans_plain.x_clean == h1.x_clean, "%s (h2c): x-clean %q != %q", tc.name, ans_plain.x_clean, h1.x_clean)
		testing.expectf(t, string(ans_plain.body[:]) == h1.body, "%s (h2c): body len %d != %d", tc.name, len(ans_plain.body), len(h1.body))
	}

	// Verify header control-char sanitization produced spaces (not truncation).
	h1_clean, _ := http1_request(srv.server.endpoint.port, "GET", "/clean-header", nil)
	testing.expect_value(t, h1_clean.x_clean, "a b c")

	// Verify 20 concurrent multiplexed streams on one H2 connection.
	batch: [20]^H2_Answer
	for i in 0 ..< len(batch) {
		_, batch[i] = h2_client_submit(&h2_tls, "GET", "/hello")
	}
	for {
		all_done := true
		for ans in batch {
			if !ans.closed {
				all_done = false
				break
			}
		}
		if all_done {
			break
		}
		if !testing.expect(t, h2_client_step(&h2_tls), "multiplexed H2 step failed") {
			break
		}
	}
	for ans, i in batch {
		testing.expectf(t, ans.status == 200 && string(ans.body[:]) == "hello world", "stream %d: status=%d body=%q", i, ans.status, string(ans.body[:]))
	}
}

// A client that announces 10 MB and has no token gets its 401 before sending the body,
// receives RST_STREAM(NO_ERROR), and its next request on the same connection is answered.
@(test)
h2_early_401_before_ten_megabyte_body :: proc(t: ^testing.T) {
	if !testing.expect(t, http.h2_load(), "libnghttp2 must be available") {
		return
	}
	srv: H2_Test_Server
	if !h2_test_start(t, &srv, h2 = true) {
		return
	}
	defer h2_test_stop(&srv)

	for use_tls in ([2]bool{true, false}) {
		port := srv.server.tls_endpoint.port if use_tls else srv.server.endpoint.port
		cc: H2_Client_Conn
		if !testing.expectf(t, h2_client_open(&cc, port, use_tls), "open H2 client (tls=%v)", use_tls) {
			continue
		}
		defer h2_client_close(&cc)

		// Announce 10 MB Content-Length, send only 512 bytes and stall (never upload 10 MB).
		small_prefix: [512]byte
		src1 := H2_Body_Source{data = small_prefix[:], defer_at = 512}
		hdrs1 := [?][2]string{{"content-length", "10485760"}}
		_, ans1 := h2_client_submit(&cc, "POST", "/protected", hdrs1[:], &src1)
		for !ans1.closed {
			if !testing.expectf(t, h2_client_step(&cc), "early 401 step failed (tls=%v)", use_tls) {
				break
			}
		}
		testing.expect_value(t, ans1.status, 401)
		testing.expect_value(t, string(ans1.body[:]), "denied")
		testing.expect_value(t, ans1.error_code, u32(0)) // NO_ERROR
		testing.expectf(t, src1.offset <= 512, "client should not have sent 10 MB, sent %d", src1.offset)

		// Next request on the SAME HTTP/2 connection succeeds.
		payload := transmute([]byte)string("hello-after-401")
		src2 := H2_Body_Source{data = payload, defer_at = -1}
		hdrs2 := [?][2]string{{"authorization", "Bearer secret"}, {"content-length", "15"}}
		_, ans2 := h2_client_submit(&cc, "POST", "/protected", hdrs2[:], &src2)
		for !ans2.closed {
			if !testing.expectf(t, h2_client_step(&cc), "follow-up step failed (tls=%v)", use_tls) {
				break
			}
		}
		testing.expect_value(t, ans2.status, 200)
		testing.expect_value(t, string(ans2.body[:]), "got 15")
	}
}

// When h2 is false (e.g. libnghttp2 was not found), ALPN must NOT negotiate h2 and must fall back to http/1.1.
@(test)
h2_alpn_not_offered_without_library :: proc(t: ^testing.T) {
	srv: H2_Test_Server
	if !h2_test_start(t, &srv, h2 = false) {
		return
	}
	defer h2_test_stop(&srv)

	ssl_lib := h2_client_ssl_load()
	sock, err := net.dial_tcp(net.IP4_Loopback, srv.server.tls_endpoint.port)
	if !testing.expect_value(t, err, nil) {
		return
	}
	defer net.close(sock)
	net.set_option(sock, .Receive_Timeout, 10 * time.Second)
	sctx := ssl_lib.SSL_CTX_new(ssl_lib.TLS_client_method())
	defer ssl_lib.SSL_CTX_free(sctx)
	protos := [?]u8{2, 'h', '2', 8, 'h', 't', 't', 'p', '/', '1', '.', '1'}
	ssl_lib.SSL_CTX_set_alpn_protos(sctx, &protos[0], len(protos))
	sobj := ssl_lib.SSL_new(sctx)
	defer ssl_lib.SSL_free(sobj)
	ssl_lib.SSL_set_fd(sobj, c.int(sock))
	if !testing.expect_value(t, ssl_lib.SSL_connect(sobj), c.int(1)) {
		return
	}
	alpn_ptr: [^]u8
	alpn_len: c.uint
	ssl_lib.SSL_get0_alpn_selected(sobj, &alpn_ptr, &alpn_len)
	alpn := string(alpn_ptr[:alpn_len]) if alpn_len > 0 else ""
	testing.expect_value(t, alpn, "http/1.1")

	req := "GET /hello HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n"
	ssl_lib.SSL_write(sobj, raw_data(req), c.int(len(req)))
	buf: [1024]byte
	got := 0
	for {
		n := int(ssl_lib.SSL_read(sobj, &buf[got], c.int(len(buf) - got)))
		if n <= 0 {
			break
		}
		got += n
	}
	answer := string(buf[:got])
	testing.expectf(t, strings.has_prefix(answer, "HTTP/1.1 200") && strings.has_suffix(answer, "hello world"), "fallback over TLS: %q", answer)
}

@(test)
h2_connection_size_unchanged :: proc(t: ^testing.T) {
	// Before HTTP/2, Connection was 1,136 bytes on 64-bit platforms.
	testing.expect_value(t, size_of(http.Connection), 1136)
}
