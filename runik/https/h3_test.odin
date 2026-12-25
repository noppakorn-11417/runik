package https

import "base:runtime"
import "core:c"
import "core:crypto"
import "core:fmt"
import http "../http"
import quic "../http/quic"
import "core:mem"
import "core:nbio"
import "core:net"
import "core:os"
import "core:strconv"
import "core:strings"
import "core:sync"
import "core:sys/posix"
import "core:testing"
import "core:thread"
import "core:time"

// ---- Minimal HTTP/3 client built on package quic for end-to-end tests

@(private = "file")
H3_Answer :: struct {
	status:       int,
	content_type: string,
	x_clean:      string,
	alt_svc:      string,
	body:         [dynamic]byte,
	closed:       bool,
	error_code:   u64,
}

@(private = "file")
H3_Body_Source :: struct {
	data:     []byte,
	offset:   int,
	defer_at: int, // if >= 0, stall with H3_ERR_WOULDBLOCK once offset reaches defer_at
}

@(private = "file")
H3_Client :: struct {
	using tls:     quic.Tls, // MUST be first field for package quic
	h3:            quic.H3,
	socket:        net.UDP_Socket,
	local, remote: quic.Sockaddr,
	ctx:           runtime.Context,
	is_shaken:     bool,
	is_gone:       bool,
	saw_goaway:    bool,
	goaway_id:     i64,
	stingy:        bool, // initial_max_stream_data_bidi_local = 0 (refuses to take responses)
	streams:       map[i64]^H3_Answer,
	sources:       map[i64]^H3_Body_Source,
}

@(private = "file") h3_cli_cbs: quic.Callbacks
@(private = "file") h3_cli_h3_cbs: quic.H3_Callbacks
@(private = "file") h3_cli_once: sync.Once

@(private = "file")
h3_cli_init_cbs :: proc() {
	quic.set_callbacks(&h3_cli_cbs)
	h3_cli_cbs.get_new_connection_id = rawptr(h3_cli_on_new_id)
	h3_cli_cbs.handshake_completed = rawptr(h3_cli_on_shaken)
	h3_cli_cbs.recv_rx_key = rawptr(h3_cli_on_key)
	h3_cli_cbs.recv_stream_data = rawptr(h3_cli_on_stream_data)
	h3_cli_cbs.acked_stream_data_offset = rawptr(h3_cli_on_acked)
	h3_cli_cbs.stream_close = rawptr(h3_cli_on_stream_close)
	h3_cli_cbs.extend_max_stream_data = rawptr(h3_cli_on_max_data)

	h3_cli_h3_cbs.recv_header = rawptr(h3_cli_on_field)
	h3_cli_h3_cbs.recv_data = rawptr(h3_cli_on_data)
	h3_cli_h3_cbs.stream_close = rawptr(h3_cli_on_h3_close)
	h3_cli_h3_cbs.shutdown = rawptr(h3_cli_on_shutdown)
}

@(private = "file")
h3_cli_on_shutdown :: proc "c" (_: quic.H3, id: i64, cl: ^H3_Client) -> c.int {
	cl.saw_goaway = true
	cl.goaway_id = id
	return 0
}

@(private = "file")
h3_cli_on_new_id :: proc "c" (_: quic.Conn, cid: ^quic.Cid, token: ^[16]u8, n: c.size_t, cl: ^H3_Client) -> c.int {
	context = cl.ctx
	cid.len = n
	crypto.rand_bytes(cid.data[:n])
	crypto.rand_bytes(token[:])
	return 0
}

@(private = "file")
h3_cli_on_shaken :: proc "c" (_: quic.Conn, cl: ^H3_Client) -> c.int {
	cl.is_shaken = true
	return 0
}

@(private = "file")
h3_cli_on_key :: proc "c" (conn: quic.Conn, level: quic.Level, cl: ^H3_Client) -> c.int {
	if level != .One_Rtt {
		return 0
	}
	settings: quic.H3_Settings
	quic.h3.settings_default_versioned(quic.V1, &settings)
	if quic.h3.conn_client_new_versioned(&cl.h3, quic.V1, &h3_cli_h3_cbs, quic.V1, &settings, nil, cl) != 0 {
		return quic.ERR_CALLBACK_FAILURE
	}
	ids: [3]i64
	for &id in ids {
		if quic.ng.conn_open_uni_stream(conn, &id, nil) != 0 {
			return quic.ERR_CALLBACK_FAILURE
		}
	}
	if quic.h3.conn_bind_control_stream(cl.h3, ids[0]) != 0 || quic.h3.conn_bind_qpack_streams(cl.h3, ids[1], ids[2]) != 0 {
		return quic.ERR_CALLBACK_FAILURE
	}
	return 0
}

@(private = "file")
h3_cli_on_stream_data :: proc "c" (conn: quic.Conn, flags: u32, id: i64, _: u64, data: [^]u8, n: c.size_t, cl: ^H3_Client, _: rawptr) -> c.int {
	if cl.h3 == nil {
		return 0
	}
	taken := quic.h3.conn_read_stream(cl.h3, id, data, n, 1 if flags & quic.STREAM_DATA_FIN != 0 else 0)
	if taken < 0 {
		return quic.ERR_CALLBACK_FAILURE
	}
	quic.ng.conn_extend_max_stream_offset(conn, id, u64(taken))
	quic.ng.conn_extend_max_offset(conn, u64(taken))
	return 0
}

@(private = "file")
h3_cli_on_acked :: proc "c" (_: quic.Conn, id: i64, _: u64, n: u64, cl: ^H3_Client, _: rawptr) -> c.int {
	if cl.h3 != nil {
		_ = quic.h3.conn_add_ack_offset(cl.h3, id, n)
	}
	return 0
}

@(private = "file")
h3_cli_on_stream_close :: proc "c" (_: quic.Conn, flags: u32, id: i64, code: u64, cl: ^H3_Client, _: rawptr) -> c.int {
	if cl.h3 != nil {
		app_code := code if flags & quic.STREAM_CLOSE_CODE_SET != 0 else quic.H3_NO_ERROR
		_ = quic.h3.conn_close_stream(cl.h3, id, app_code)
	}
	return 0
}

@(private = "file")
h3_cli_on_max_data :: proc "c" (_: quic.Conn, id: i64, _: u64, cl: ^H3_Client, _: rawptr) -> c.int {
	if cl.h3 != nil {
		_ = quic.h3.conn_unblock_stream(cl.h3, id)
	}
	return 0
}

@(private = "file")
h3_cli_on_field :: proc "c" (_: quic.H3, id: i64, _: i32, name, value: rawptr, _: u8, cl: ^H3_Client, _: rawptr) -> c.int {
	context = cl.ctx
	ans, ok := cl.streams[id]
	if !ok {
		return 0
	}
	n := quic.h3.rcbuf_get_buf(name)
	v := quic.h3.rcbuf_get_buf(value)
	k := string(n.base[:n.len])
	val := string(v.base[:v.len])
	switch k {
	case ":status":
		ans.status, _ = strconv.parse_int(val)
	case "content-type":
		ans.content_type = strings.clone(val)
	case "x-clean":
		ans.x_clean = strings.clone(val)
	case "alt-svc":
		ans.alt_svc = strings.clone(val)
	}
	return 0
}

@(private = "file")
h3_cli_on_data :: proc "c" (_: quic.H3, id: i64, data: [^]u8, n: c.size_t, cl: ^H3_Client, _: rawptr) -> c.int {
	context = cl.ctx
	if ans, ok := cl.streams[id]; ok && n > 0 {
		append(&ans.body, ..data[:n])
	}
	return 0
}

@(private = "file")
h3_cli_on_h3_close :: proc "c" (_: quic.H3, id: i64, code: u64, cl: ^H3_Client, _: rawptr) -> c.int {
	context = cl.ctx
	if ans, ok := cl.streams[id]; ok {
		ans.closed = true
		ans.error_code = code
	}
	return 0
}

@(private = "file")
h3_cli_read_body :: proc "c" (_: quic.H3, id: i64, vecs: [^]quic.Vec, count: c.size_t, flags: ^u32, cl: ^H3_Client, _: rawptr) -> int {
	context = cl.ctx
	src, ok := cl.sources[id]
	if !ok || src == nil {
		flags^ |= quic.H3_FLAG_EOF
		return 0
	}
	if src.defer_at >= 0 && src.offset >= src.defer_at {
		return quic.H3_ERR_WOULDBLOCK
	}
	avail := len(src.data) - src.offset
	if src.defer_at >= 0 {
		avail = min(avail, src.defer_at - src.offset)
	}
	if avail == 0 {
		if src.defer_at < 0 {
			flags^ |= quic.H3_FLAG_EOF
			return 0
		}
		return quic.H3_ERR_WOULDBLOCK
	}
	n := min(avail, 16384)
	if count > 0 {
		vecs[0] = {raw_data(src.data[src.offset:]), c.size_t(n)}
		src.offset += n
	}
	if src.defer_at < 0 && src.offset >= len(src.data) {
		flags^ |= quic.H3_FLAG_EOF
	}
	return 1
}

@(private = "file")
h3_loopback_addr :: proc(port: int) -> (to: quic.Sockaddr) {
	when ODIN_OS == .Darwin {
		to.data[0], to.data[1] = 16, 2
	} else {
		to.data[0] = 2
	}
	to.data[2], to.data[3] = u8(port >> 8), u8(port)
	to.data[4], to.data[7] = 127, 1
	to.len = 16
	return
}

@(private = "file")
h3_cli_open :: proc(cl: ^H3_Client, port: int, stingy := false) -> bool {
	sync.once_do(&h3_cli_once, h3_cli_init_cbs)
	cl.ctx = context
	cl.stingy = stingy
	any_sock, serr := net.create_socket(.IP4, .UDP)
	if serr != nil {
		return false
	}
	cl.socket = any_sock.(net.UDP_Socket)
	cl.remote = h3_loopback_addr(port)
	if posix.connect(posix.FD(cl.socket), (^posix.sockaddr)(&cl.remote.data), 16) != .OK {
		net.close(cl.socket)
		return false
	}
	length := posix.socklen_t(len(cl.local.data))
	posix.getsockname(posix.FD(cl.socket), (^posix.sockaddr)(&cl.local.data), &length)
	cl.local.len = u32(length)
	_ = net.set_blocking(cl.socket, false)

	settings: quic.Settings
	quic.ng.settings_default_versioned(quic.V1, &settings)
	settings.initial_ts = quic.now()
	params: quic.Transport_Params
	quic.ng.transport_params_default_versioned(quic.V1, &params)
	params.initial_max_stream_data_bidi_local = 0 if stingy else 1 << 20
	params.initial_max_stream_data_uni = 1 << 20
	params.initial_max_data = 16 << 20
	params.initial_max_streams_uni = 16
	params.max_idle_timeout = 30 * quic.SECOND
	dcid, scid := quic.Cid{len = 16}, quic.Cid{len = 8}
	crypto.rand_bytes(dcid.data[:16])
	crypto.rand_bytes(scid.data[:8])
	path := quic.Path{local = {&cl.local.data, cl.local.len}, remote = {&cl.remote.data, cl.remote.len}}
	if quic.ng.conn_client_new_versioned(&cl.conn, &dcid, &scid, &path, quic.V1, quic.V1, &h3_cli_cbs, quic.V1, &settings, quic.V1, &params, nil, cl) != 0 {
		net.close(cl.socket)
		return false
	}
	if !quic.tls_begin(&cl.tls, cl.conn, quic.client_ssl(), is_client = true) {
		quic.ng.conn_del(cl.conn)
		quic.tls_end(&cl.tls)
		net.close(cl.socket)
		return false
	}
	return true
}

@(private = "file")
h3_cli_close :: proc(cl: ^H3_Client) {
	if cl.h3 != nil {
		quic.h3.conn_del(cl.h3)
		cl.h3 = nil
	}
	if cl.conn != nil {
		quic.ng.conn_del(cl.conn)
		cl.conn = nil
	}
	quic.tls_end(&cl.tls)
	if cl.socket != {} {
		net.close(cl.socket)
		cl.socket = {}
	}
	for _, ans in cl.streams {
		delete(ans.content_type)
		delete(ans.x_clean)
		delete(ans.alt_svc)
		delete(ans.body)
		free(ans)
	}
	delete(cl.streams)
	delete(cl.sources)
}

@(private = "file")
h3_cli_step :: proc(cl: ^H3_Client, wait_ms: i32 = 10) -> bool {
	if cl.is_gone {
		return false
	}
	buf: [2048]u8
	info: quic.Pkt_Info
	ts := quic.now()
	// Flush outgoing packets first.
	for !cl.is_gone {
		n := 0
		for {
			id, fin, taken, count := i64(-1), c.int(0), -1, 0
			vecs: [16]quic.Vec
			if cl.h3 != nil {
				count = max(0, quic.h3.conn_writev_stream(cl.h3, &id, &fin, &vecs[0], len(vecs)))
			}
			flags := u32(quic.FLAG_MORE) | (u32(quic.FLAG_FIN) if fin != 0 else 0)
			n = quic.ng.conn_writev_stream_versioned(cl.conn, nil, quic.V1, &info, &buf[0], 1452, &taken, flags, id, &vecs[0], c.size_t(count), ts)
			if n == quic.ERR_WRITE_MORE || (n >= 0 && id >= 0 && taken >= 0) {
				_ = quic.h3.conn_add_write_offset(cl.h3, id, c.size_t(taken))
			}
			if n == quic.ERR_STREAM_DATA_BLOCKED {
				quic.h3.conn_block_stream(cl.h3, id)
				continue
			}
			if n != quic.ERR_WRITE_MORE {
				break
			}
		}
		if n <= 0 {
			if n < 0 {
				cl.is_gone = true
			}
			break
		}
		_ = posix.send(posix.FD(cl.socket), &buf[0], c.size_t(n), {})
	}
	if cl.is_gone {
		return false
	}
	fd := posix.pollfd{fd = posix.FD(cl.socket), events = {.IN}}
	if posix.poll(&fd, 1, wait_ms) > 0 {
		ts = quic.now()
		path := quic.Path{local = {&cl.local.data, cl.local.len}, remote = {&cl.remote.data, cl.remote.len}}
		for {
			n := posix.recv(posix.FD(cl.socket), &buf[0], len(buf), {})
			if n <= 0 {
				break
			}
			if rv := quic.ng.conn_read_pkt_versioned(cl.conn, &path, quic.V1, &info, &buf[0], c.size_t(n), ts); rv != 0 {
				cl.is_gone = true
				return false
			}
		}
	}
	ts = quic.now()
	if !cl.is_gone && quic.ng.conn_get_expiry(cl.conn) <= ts {
		if quic.ng.conn_handle_expiry(cl.conn, ts) != 0 {
			cl.is_gone = true
			return false
		}
	}
	return !cl.is_gone
}

@(private = "file")
h3_cli_handshake :: proc(cl: ^H3_Client, timeout := 5 * time.Second) -> bool {
	deadline := time.tick_add(time.tick_now(), timeout)
	for !cl.is_shaken && !cl.is_gone {
		if time.tick_diff(time.tick_now(), deadline) <= 0 {
			return false
		}
		_ = h3_cli_step(cl, 10)
	}
	return cl.is_shaken && cl.h3 != nil && !cl.is_gone
}

@(private = "file")
h3_cli_submit :: proc(cl: ^H3_Client, method, path: string, extra: [][2]string = nil, body_src: ^H3_Body_Source = nil) -> (i64, ^H3_Answer, bool) {
	id: i64
	if quic.ng.conn_open_bidi_stream(cl.conn, &id, nil) != 0 {
		return -1, nil, false
	}
	nva: [dynamic]quic.Name_Value
	nva.allocator = context.temp_allocator
	add :: proc(nva: ^[dynamic]quic.Name_Value, k, v: string) {
		append(nva, quic.Name_Value{raw_data(k), raw_data(v), len(k), len(v), 0})
	}
	add(&nva, ":method", method)
	add(&nva, ":scheme", "https")
	add(&nva, ":authority", "localhost")
	add(&nva, ":path", path)
	for kv in extra {
		add(&nva, kv[0], kv[1])
	}
	ans := new(H3_Answer)
	cl.streams[id] = ans
	dr: quic.H3_Data_Reader
	dr_ptr: ^quic.H3_Data_Reader
	if body_src != nil {
		cl.sources[id] = body_src
		dr = {rawptr(h3_cli_read_body)}
		dr_ptr = &dr
	}
	if quic.h3.conn_submit_request(cl.h3, id, raw_data(nva), len(nva), dr_ptr, nil) != 0 {
		return -1, ans, false
	}
	return id, ans, true
}

@(private = "file")
h3_require_or_skip :: proc(t: ^testing.T) -> bool {
	if http.h3_load() {
		return true
	}
	if os.get_env("REQUIRE_H3", context.temp_allocator) == "1" {
		testing.expect(t, false, "REQUIRE_H3=1 is set but libngtcp2/libnghttp3/OpenSSL 3.5+ failed to load")
	}
	return false
}

// ---- Test server fixture for HTTP/3 tests

@(private = "file")
H3_Test_Server :: struct {
	certificate: Certificate,
	server:      http.Server,
	thread:      ^thread.Thread,
	is_open:     sync.Sema,
	dir:         string,
	file_path:   string,
	big_payload: []byte,
	handlers:    [2]http.Handler,
}

@(private = "file")
h3_test_handler :: proc(data: rawptr, ctx: ^http.Ctx) {
	srv := (^H3_Test_Server)(data)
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
	case "/8k":
		http.respond_bytes(ctx, srv.big_payload)
	case "/slow":
		nbio.timeout_poly(180 * time.Millisecond, ctx, proc(_: ^nbio.Operation, ctx: ^http.Ctx) {
			http.respond_plain(ctx, "finished")
		})
	case "/slow-stream":
		_ = http.set_header(ctx, .Content_Type, "text/plain; charset=utf-8")
		http.send_chunk(ctx, {transmute([]byte)string("chunk1-")})
		nbio.timeout_poly(120 * time.Millisecond, ctx, proc(_: ^nbio.Operation, ctx: ^http.Ctx) {
			http.send_chunk(ctx, {transmute([]byte)string("chunk2-migrated")})
			http.respond(ctx)
		})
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
h3_test_start :: proc(t: ^testing.T, srv: ^H3_Test_Server, opts: http.Options = {}) -> bool {
	dir, err := os.make_directory_temp("", "runik-h3-*", context.allocator)
	if !testing.expectf(t, err == nil, "cannot make temp dir: %v", err) {
		return false
	}
	srv.dir = dir
	state, stdout, stderr, perr := os.process_exec({command = {"openssl", "req", "-x509", "-newkey", "rsa:2048", "-nodes", "-days", "1", "-subj", "/CN=h3test", "-keyout", fmt.tprintf("%s/server.key", dir), "-out", fmt.tprintf("%s/server.crt", dir)}}, context.temp_allocator)
	if !testing.expectf(t, perr == nil && state.exit_code == 0, "openssl cannot make cert: %v %s%s", perr, stdout, stderr) {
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
	srv.big_payload = make([]byte, 8 * mem.Kilobyte)
	for i in 0 ..< len(srv.big_payload) {
		srv.big_payload[i] = 'Q'
	}
	problem := open(&srv.certificate, fmt.tprintf("%s/server.crt", srv.dir), fmt.tprintf("%s/server.key", srv.dir), h2 = true)
	if !testing.expect_value(t, problem, "") {
		return false
	}
	srv.handlers = {
		proc(ctx: ^http.Ctx, next: []http.Handler) {
			if ctx.req.line.target == "/protected" || ctx.req.line.target == "/8k" || ctx.req.line.target == "/slow" || ctx.req.line.target == "/slow-stream" {
				http.handle(next, ctx)
				return
			}
			http.body_parser(ctx, next)
		},
		http.handler(srv, h3_test_handler),
	}
	cfg := opts
	cfg.port = http.OS_ASSIGNED_PORT
	cfg.tls = srv.certificate.provider
	cfg.tls_port = http.OS_ASSIGNED_PORT
	cfg.tls_handshake_timeout = 2 * time.Second
	if cfg.thread_count == 0 {
		cfg.thread_count = 1
	}
	if cfg.body_limits.max_size == 0 {
		cfg.body_limits.max_size = 512 * 1024
	}
	cfg.handlers = srv.handlers[:]
	srv.server = http.server_make(cfg)
	srv.thread = thread.create_and_start_with_poly_data(srv, proc(srv: ^H3_Test_Server) {
		fmt.assertf(http.listen(&srv.server) == nil, "cannot listen")
		sync.post(&srv.is_open)
		fmt.assertf(http.serve(&srv.server) == nil, "cannot serve")
		http.server_destroy(&srv.server)
	})
	sync.wait(&srv.is_open)
	return true
}

@(private = "file")
h3_test_stop :: proc(srv: ^H3_Test_Server) {
	http.shutdown(&srv.server)
	thread.destroy(srv.thread)
	close(&srv.certificate)
	os.remove_all(srv.dir)
	delete(srv.file_path)
	delete(srv.big_payload)
	delete(srv.dir)
}

@(private = "file")
H3_Simple_Response :: struct {
	status:       int,
	content_type: string,
	x_clean:      string,
	body:         string,
}

@(private = "file")
h3_http1_request :: proc(port: int, method, path: string, body: []byte) -> (res: H3_Simple_Response, ok: bool) {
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

// ---- HTTP/3 Part 1 Tests

// Same 10-case request list as HTTP/2 + 20 multiplexed streams + early 401 before 10 MB body.
@(test)
h3_same_answers_as_http1 :: proc(t: ^testing.T) {
	if !h3_require_or_skip(t) {
		return
	}
	srv: H3_Test_Server
	if !h3_test_start(t, &srv) {
		return
	}
	defer h3_test_stop(&srv)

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

	cl: H3_Client
	if !testing.expect(t, h3_cli_open(&cl, srv.server.tls_endpoint.port), "open H3 client") {
		return
	}
	defer h3_cli_close(&cl)
	if !testing.expect(t, h3_cli_handshake(&cl), "H3 handshake") {
		return
	}

	for tc in cases {
		h1, h1_ok := h3_http1_request(srv.server.endpoint.port, tc.method, tc.path, tc.body)
		if !testing.expectf(t, h1_ok, "%s: HTTP/1.1 failed", tc.name) {
			continue
		}
		src := H3_Body_Source{data = tc.body, defer_at = -1}
		src_ptr: ^H3_Body_Source = &src if len(tc.body) > 0 else nil
		extra: [][2]string
		cl_buf: [20]byte
		cl_hdr: [1][2]string
		if len(tc.body) > 0 {
			cl_hdr[0] = {"content-length", strconv.write_int(cl_buf[:], i64(len(tc.body)), 10)}
			extra = cl_hdr[:]
		}
		_, ans, ok := h3_cli_submit(&cl, tc.method, tc.path, extra, src_ptr)
		if !testing.expectf(t, ok, "%s: H3 submit failed", tc.name) {
			continue
		}
		deadline := time.tick_add(time.tick_now(), 5 * time.Second)
		for !ans.closed && time.tick_diff(time.tick_now(), deadline) > 0 {
			if !h3_cli_step(&cl, 10) {
				break
			}
		}
		testing.expectf(t, ans.closed, "%s (H3): did not finish", tc.name)
		testing.expectf(t, ans.status == h1.status, "%s (H3): status %d != %d", tc.name, ans.status, h1.status)
		testing.expectf(t, ans.content_type == h1.content_type, "%s (H3): content-type %q != %q", tc.name, ans.content_type, h1.content_type)
		testing.expectf(t, ans.x_clean == h1.x_clean, "%s (H3): x-clean %q != %q", tc.name, ans.x_clean, h1.x_clean)
		testing.expectf(t, string(ans.body[:]) == h1.body, "%s (H3): body len %d != %d", tc.name, len(ans.body), len(h1.body))
	}

	// 20 concurrent multiplexed streams on one HTTP/3 connection.
	batch: [20]^H3_Answer
	for i in 0 ..< len(batch) {
		_, ans, ok := h3_cli_submit(&cl, "GET", "/hello")
		testing.expectf(t, ok, "mux stream %d submit", i)
		batch[i] = ans
	}
	deadline := time.tick_add(time.tick_now(), 5 * time.Second)
	for time.tick_diff(time.tick_now(), deadline) > 0 {
		all_done := true
		for ans in batch {
			if ans != nil && !ans.closed {
				all_done = false
				break
			}
		}
		if all_done {
			break
		}
		if !h3_cli_step(&cl, 10) {
			break
		}
	}
	for ans, i in batch {
		testing.expectf(t, ans != nil && ans.closed && ans.status == 200 && string(ans.body[:]) == "hello world", "mux stream %d: %v", i, ans)
	}

	// Early 401 before 10 MB body on HTTP/3, followed by authorized POST on the same connection.
	prefix: [512]byte
	src1 := H3_Body_Source{data = prefix[:], defer_at = 512}
	hdrs1 := [?][2]string{{"content-length", "10485760"}}
	_, ans1, ok1 := h3_cli_submit(&cl, "POST", "/protected", hdrs1[:], &src1)
	if testing.expect(t, ok1, "early 401 submit") {
		dl := time.tick_add(time.tick_now(), 3 * time.Second)
		for !ans1.closed && time.tick_diff(time.tick_now(), dl) > 0 {
			if !h3_cli_step(&cl, 10) {
				break
			}
		}
		testing.expect_value(t, ans1.status, 401)
		testing.expect_value(t, string(ans1.body[:]), "denied")
		testing.expectf(t, src1.offset <= 512, "client uploaded too much before 401: %d", src1.offset)
	}
	payload := transmute([]byte)string("hello-after-401")
	src2 := H3_Body_Source{data = payload, defer_at = -1}
	hdrs2 := [?][2]string{{"authorization", "Bearer secret"}, {"content-length", "15"}}
	_, ans2, ok2 := h3_cli_submit(&cl, "POST", "/protected", hdrs2[:], &src2)
	if testing.expect(t, ok2, "second protected submit") {
		dl := time.tick_add(time.tick_now(), 3 * time.Second)
		for !ans2.closed && time.tick_diff(time.tick_now(), dl) > 0 {
			if !h3_cli_step(&cl, 10) {
				break
			}
		}
		testing.expect_value(t, ans2.status, 200)
		testing.expect_value(t, string(ans2.body[:]), "got 15")
	}
}

// In-process lossy UDP proxy (same behavior as review/http2/http3/first_lost.py):
// drops client packets matching `drop_mask` (bit i = 1-based packet i).
@(private = "file")
Lossy_Proxy :: struct {
	server_port: int,
	proxy_port:  int,
	drop_mask:   u32,
	stop:        bool,
	ready:       sync.Sema,
	thread:      ^thread.Thread,
}

@(private = "file")
lossy_proxy_run :: proc(p: ^Lossy_Proxy) {
	a_any, aerr := net.create_socket(.IP4, .UDP)
	b_any, berr := net.create_socket(.IP4, .UDP)
	if aerr != nil || berr != nil {
		sync.post(&p.ready)
		return
	}
	a := a_any.(net.UDP_Socket)
	b := b_any.(net.UDP_Socket)
	defer net.close(a)
	defer net.close(b)

	_ = net.bind(a, net.Endpoint{net.IP4_Loopback, 0})
	loc: quic.Sockaddr
	loc_len := posix.socklen_t(len(loc.data))
	posix.getsockname(posix.FD(a), (^posix.sockaddr)(&loc.data), &loc_len)
	p.proxy_port = int(loc.data[2]) << 8 | int(loc.data[3])

	srv := h3_loopback_addr(p.server_port)
	_ = posix.connect(posix.FD(b), (^posix.sockaddr)(&srv.data), 16)
	sync.post(&p.ready)

	client_addr: quic.Sockaddr
	has_client := false
	pkt_num := u32(0)
	buf: [4096]u8
	for !sync.atomic_load(&p.stop) {
		fds := [2]posix.pollfd{
			{fd = posix.FD(a), events = {.IN}},
			{fd = posix.FD(b), events = {.IN}},
		}
		if posix.poll(&fds[0], 2, 20) <= 0 {
			continue
		}
		if fds[0].revents != {} {
			alen := posix.socklen_t(len(client_addr.data))
			n := posix.recvfrom(posix.FD(a), &buf[0], len(buf), {}, (^posix.sockaddr)(&client_addr.data), &alen)
			if n > 0 {
				client_addr.len = u32(alen)
				has_client = true
				pkt_num += 1
				if pkt_num >= 32 || (p.drop_mask & (u32(1) << pkt_num)) == 0 {
					_ = posix.send(posix.FD(b), &buf[0], c.size_t(n), {})
				}
			}
		}
		if fds[1].revents != {} {
			n := posix.recv(posix.FD(b), &buf[0], len(buf), {})
			if n > 0 && has_client {
				_ = posix.sendto(posix.FD(a), &buf[0], c.size_t(n), {}, (^posix.sockaddr)(&client_addr.data), posix.socklen_t(client_addr.len))
			}
		}
	}
}

// Losing any of the first four client packets ({1}, {2}, {1,2}, {3}, {4}) still yields 200 OK over HTTP/3.
@(test)
h3_first_packets_lost_still_answers :: proc(t: ^testing.T) {
	if !h3_require_or_skip(t) {
		return
	}
	srv: H3_Test_Server
	if !h3_test_start(t, &srv) {
		return
	}
	defer h3_test_stop(&srv)

	Drop_Case :: struct {
		name: string,
		mask: u32,
	}
	cases := [?]Drop_Case{
		{"drop packet 1", 1 << 1},
		{"drop packet 2", 1 << 2},
		{"drop packets 1 and 2", (1 << 1) | (1 << 2)},
		{"drop packet 3", 1 << 3},
		{"drop packet 4", 1 << 4},
	}

	for tc in cases {
		proxy := Lossy_Proxy{server_port = srv.server.tls_endpoint.port, drop_mask = tc.mask}
		proxy.thread = thread.create_and_start_with_poly_data(&proxy, lossy_proxy_run)
		sync.wait(&proxy.ready)
		defer {
			sync.atomic_store(&proxy.stop, true)
			thread.destroy(proxy.thread)
		}

		cl: H3_Client
		if !testing.expectf(t, h3_cli_open(&cl, proxy.proxy_port), "%s: open client", tc.name) {
			continue
		}
		defer h3_cli_close(&cl)
		if !testing.expectf(t, h3_cli_handshake(&cl, 6 * time.Second), "%s: handshake failed", tc.name) {
			continue
		}
		_, ans, ok := h3_cli_submit(&cl, "GET", "/hello")
		if testing.expectf(t, ok, "%s: submit failed", tc.name) {
			dl := time.tick_add(time.tick_now(), 4 * time.Second)
			for !ans.closed && time.tick_diff(time.tick_now(), dl) > 0 {
				if !h3_cli_step(&cl, 10) {
					break
				}
			}
			testing.expectf(t, ans.closed && ans.status == 200 && string(ans.body[:]) == "hello world", "%s: got closed=%v status=%d body=%q", tc.name, ans.closed, ans.status, string(ans.body[:]))
		}
	}
}

// Covers h3abuse cases: garbage datagrams, oversized headers (431), stalled responses (memory cap + timeout),
// and unfinished request bodies (memory cap + timeout), while a normal HTTP/3 client keeps getting 200 OK.
@(test)
h3_abuse_and_memory_limits :: proc(t: ^testing.T) {
	if !h3_require_or_skip(t) {
		return
	}
	srv: H3_Test_Server
	if !h3_test_start(t, &srv, {
		request_limits  = {max_size = 16 * mem.Kilobyte, min = 500 * time.Millisecond, max = 500 * time.Millisecond},
		body_limits     = {max_size = 256 * mem.Kilobyte, min = 500 * time.Millisecond, max = 500 * time.Millisecond},
		response_limits = {min = 500 * time.Millisecond, max = 500 * time.Millisecond},
		memory          = 8 * mem.Megabyte,
	}) {
		return
	}
	defer h3_test_stop(&srv)
	port := srv.server.tls_endpoint.port

	// 1. Garbage datagrams of all 6 shapes from h3abuse.
	{
		any_sock, serr := net.create_socket(.IP4, .UDP)
		if testing.expect(t, serr == nil, "garbage socket") {
			sock := any_sock.(net.UDP_Socket)
			defer net.close(sock)
			to := h3_loopback_addr(port)
			_ = posix.connect(posix.FD(sock), (^posix.sockaddr)(&to.data), 16)
			buf: [1500]u8
			for i in 0 ..< 600 {
				n := 1 + (i * 37) % 1400
				crypto.rand_bytes(buf[:n])
				switch i % 6 {
				case 0:
				case 1:
					n = 1200
					buf[0], buf[1], buf[2], buf[3], buf[4], buf[5] = 0xc3, 0, 0, 0, 1, 8
					buf[14], buf[23], buf[24], buf[25] = 8, 0, 0x44, 0x80
				case 2:
					n = max(n, 40)
					buf[0], buf[1], buf[5] = 0xc0, 0x5a, 8
				case 3:
					buf[0] = buf[0] & 0x3f | 0x40
				case 4:
					n = max(n, 40)
					buf[0], buf[1], buf[2], buf[3], buf[4], buf[5] = 0xe0, 0, 0, 0, 1, 8
				case 5:
					n = 20
					buf[0], buf[1], buf[2], buf[3], buf[4], buf[5] = 0xc0, 0, 0, 0, 1, 250
				}
				_ = posix.send(posix.FD(sock), &buf[0], c.size_t(n), {})
			}
		}
	}

	// 2. Oversized header section -> 431 Request Header Fields Too Large without memory blowup.
	{
		cl: H3_Client
		if testing.expect(t, h3_cli_open(&cl, port) && h3_cli_handshake(&cl), "431 client handshake") {
			defer h3_cli_close(&cl)
			big := strings.repeat("x", 3000, context.temp_allocator)
			extra := [?][2]string{{"cookie", big}, {"cookie", big}, {"cookie", big}, {"cookie", big}, {"cookie", big}, {"cookie", big}}
			_, ans, ok := h3_cli_submit(&cl, "GET", "/hello", extra[:])
			if testing.expect(t, ok, "431 submit") {
				dl := time.tick_add(time.tick_now(), 3 * time.Second)
				for !ans.closed && !cl.is_gone && time.tick_diff(time.tick_now(), dl) > 0 {
					_ = h3_cli_step(&cl, 10)
				}
				// Either nghttp3 rejected at max_field_section_size or server replied 431; neither may return 200.
				testing.expectf(t, ans.status == 431 || ans.error_code != 0 || cl.is_gone, "oversized headers got status=%d err=0x%x", ans.status, ans.error_code)
			}
		}
	}

	// 3. Stalled responses ("stall" in h3abuse): 12 stingy clients request 128 x 8 KB (~12 MB unthrottled)
	//    with initial_max_stream_data_bidi_local = 0 -> held memory stays bounded, response_limits evicts them,
	//    and a normal client still gets 200 OK.
	{
		clients := make([]H3_Client, 12)
		defer {
			for &cl in clients {
				h3_cli_close(&cl)
			}
			delete(clients)
		}
		for &cl in clients {
			if testing.expect(t, h3_cli_open(&cl, port, stingy = true), "open stingy client") {
				_ = h3_cli_handshake(&cl, 3 * time.Second)
			}
		}
		for &cl in clients {
			if !cl.is_shaken {
				continue
			}
			for _ in 0 ..< 128 {
				_, _, ok := h3_cli_submit(&cl, "GET", "/8k")
				if !ok {
					break
				}
			}
			for _ in 0 ..< 8 {
				_ = h3_cli_step(&cl, 2)
			}
		}
		time.sleep(150 * time.Millisecond)
		held_peak := srv.server.threads[0].held
		testing.expectf(t, held_peak <= 12 * mem.Megabyte, "H3 stalled responses held too much memory: %d bytes", held_peak)

		// Wait for response_limits timeout (500 ms) to evict stalled streams even while clients remain open.
		time.sleep(700 * time.Millisecond)
		for &cl in clients {
			_ = h3_cli_step(&cl, 2)
		}
		held_after_timeout := srv.server.threads[0].held
		testing.expectf(t, held_after_timeout < held_peak, "H3 stalled responses did not time out: peak=%d after=%d", held_peak, held_after_timeout)

		// Normal client still gets 200 OK while stingy clients sit open.
		good: H3_Client
		if testing.expect(t, h3_cli_open(&good, port) && h3_cli_handshake(&good), "healthy H3 client during stall") {
			defer h3_cli_close(&good)
			_, ans, ok := h3_cli_submit(&good, "GET", "/hello")
			if testing.expect(t, ok, "healthy submit") {
				dl := time.tick_add(time.tick_now(), 3 * time.Second)
				for !ans.closed && time.tick_diff(time.tick_now(), dl) > 0 {
					if !h3_cli_step(&good, 10) {
						break
					}
				}
				testing.expectf(t, ans.closed && ans.status == 200 && string(ans.body[:]) == "hello world", "healthy client got %v", ans)
			}
		}
	}

	// 4. Never-coming bodies ("never" in h3abuse): 8 clients open 64 POST /echo streams whose bodies never arrive.
	{
		clients := make([]H3_Client, 8)
		never_src := H3_Body_Source{data = nil, defer_at = 0}
		hdrs := [?][2]string{{"content-length", "100000"}}
		defer {
			for &cl in clients {
				h3_cli_close(&cl)
			}
			delete(clients)
		}
		for &cl in clients {
			if testing.expect(t, h3_cli_open(&cl, port), "open never-body client") {
				_ = h3_cli_handshake(&cl, 3 * time.Second)
			}
		}
		for &cl in clients {
			if !cl.is_shaken {
				continue
			}
			for _ in 0 ..< 64 {
				_, _, ok := h3_cli_submit(&cl, "POST", "/echo", hdrs[:], &never_src)
				if !ok {
					break
				}
			}
			for _ in 0 ..< 8 {
				_ = h3_cli_step(&cl, 2)
			}
		}
		time.sleep(150 * time.Millisecond)
		held_never := srv.server.threads[0].held
		testing.expectf(t, held_never <= 12 * mem.Megabyte, "H3 unfinished bodies held too much memory: %d bytes", held_never)

		time.sleep(700 * time.Millisecond)
		for &cl in clients {
			_ = h3_cli_step(&cl, 2)
		}
		held_after_never := srv.server.threads[0].held
		testing.expectf(t, held_after_never < held_never, "H3 unfinished bodies did not time out: peak=%d after=%d", held_never, held_after_never)
	}
}

// ---- HTTP/3 Part 2 Tests

// HTTPS responses (both HTTP/1.1 TLS and HTTP/2 TLS) advertise `Alt-Svc: h3=":<port>"; ma=86400`;
// plain HTTP, h2c, and HTTP/3 responses do not emit Alt-Svc.
@(test)
h3_alt_svc_advertised_on_https :: proc(t: ^testing.T) {
	if !h3_require_or_skip(t) {
		return
	}
	srv: H3_Test_Server
	if !h3_test_start(t, &srv) {
		return
	}
	defer h3_test_stop(&srv)

	want := fmt.tprintf(`h3=":%d"; ma=86400`, srv.server.tls_endpoint.port)

	// 1. HTTP/2 over TLS advertises alt-svc.
	if http.h2_load() {
		cc: H2_Client_Conn
		if testing.expect(t, h2_client_open(&cc, srv.server.tls_endpoint.port, use_tls = true), "open H2 TLS for Alt-Svc") {
			defer h2_client_close(&cc)
			_, ans := h2_client_submit(&cc, "GET", "/hello")
			for !ans.closed {
				if !testing.expect(t, h2_client_step(&cc), "H2 TLS step") {
					break
				}
			}
			testing.expect_value(t, ans.status, 200)
			testing.expect_value(t, ans.alt_svc, want)
		}

		// Plain h2c must NOT advertise alt-svc.
		plain: H2_Client_Conn
		if testing.expect(t, h2_client_open(&plain, srv.server.endpoint.port, use_tls = false), "open h2c for Alt-Svc") {
			defer h2_client_close(&plain)
			_, ans := h2_client_submit(&plain, "GET", "/hello")
			for !ans.closed {
				if !testing.expect(t, h2_client_step(&plain), "h2c step") {
					break
				}
			}
			testing.expect_value(t, ans.status, 200)
			testing.expect_value(t, ans.alt_svc, "")
		}
	}

	// 2. HTTP/1.1 over TLS advertises Alt-Svc.
	{
		sock, err := net.dial_tcp(net.IP4_Loopback, srv.server.tls_endpoint.port)
		if testing.expectf(t, err == nil, "dial HTTPS: %v", err) {
			defer net.close(sock)
			net.set_option(sock, .Receive_Timeout, 5 * time.Second)
			ssl_lib := h2_client_ssl_load()
			ctx := ssl_lib.SSL_CTX_new(ssl_lib.TLS_client_method())
			defer ssl_lib.SSL_CTX_free(ctx)
			alpn := [?]u8{8, 'h', 't', 't', 'p', '/', '1', '.', '1'}
			ssl_lib.SSL_CTX_set_alpn_protos(ctx, &alpn[0], len(alpn))
			s := ssl_lib.SSL_new(ctx)
			defer ssl_lib.SSL_free(s)
			ssl_lib.SSL_set_fd(s, c.int(sock))
			if testing.expect(t, ssl_lib.SSL_connect(s) == 1, "HTTPS HTTP/1.1 handshake") {
				req := "GET /hello HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n"
				_ = ssl_lib.SSL_write(s, raw_data(req), c.int(len(req)))
				buf: [4096]byte
				n := ssl_lib.SSL_read(s, &buf[0], len(buf))
				if testing.expect(t, n > 0, "HTTPS HTTP/1.1 read") {
					reply := string(buf[:n])
					needle := fmt.tprintf("Alt-Svc: %s\r\n", want)
					testing.expectf(t, strings.contains(reply, needle), "HTTPS HTTP/1.1 missing %q in %q", needle, reply)
				}
			}
		}
	}

	// 3. HTTP/3 itself does NOT emit Alt-Svc.
	{
		cl: H3_Client
		if testing.expect(t, h3_cli_open(&cl, srv.server.tls_endpoint.port) && h3_cli_handshake(&cl), "H3 client") {
			defer h3_cli_close(&cl)
			_, ans, ok := h3_cli_submit(&cl, "GET", "/hello")
			if testing.expect(t, ok, "H3 submit") {
				dl := time.tick_add(time.tick_now(), 3 * time.Second)
				for !ans.closed && time.tick_diff(time.tick_now(), dl) > 0 {
					if !h3_cli_step(&cl, 10) {
						break
					}
				}
				testing.expect_value(t, ans.status, 200)
				testing.expect_value(t, ans.alt_svc, "")
			}
		}
	}
}

// Client switches to a brand-new UDP socket (new source port / 4-tuple) in the middle of a streamed response
// against a multi-threaded server (testing cross-thread CID routing on Linux SO_REUSEPORT and path migration everywhere).
@(test)
h3_connection_migration_mid_response :: proc(t: ^testing.T) {
	if !h3_require_or_skip(t) {
		return
	}
	srv: H3_Test_Server
	if !h3_test_start(t, &srv, {thread_count = 4}) {
		return
	}
	defer h3_test_stop(&srv)
	port := srv.server.tls_endpoint.port

	cl: H3_Client
	if !testing.expect(t, h3_cli_open(&cl, port) && h3_cli_handshake(&cl), "migration client handshake") {
		return
	}
	defer h3_cli_close(&cl)

	// Confirm handshake with one quick request on the original UDP socket.
	_, ans0, ok0 := h3_cli_submit(&cl, "GET", "/hello")
	if !testing.expect(t, ok0, "initial submit") {
		return
	}
	dl0 := time.tick_add(time.tick_now(), 3 * time.Second)
	for !ans0.closed && time.tick_diff(time.tick_now(), dl0) > 0 {
		if !h3_cli_step(&cl, 10) {
			break
		}
	}
	if !testing.expectf(t, ans0.closed && ans0.status == 200, "initial request failed: %v", ans0) {
		return
	}

	// Start a streamed response and wait until chunk1 arrives on socket 1.
	_, ans1, ok1 := h3_cli_submit(&cl, "GET", "/slow-stream")
	if !testing.expect(t, ok1, "slow-stream submit") {
		return
	}
	dl_chunk := time.tick_add(time.tick_now(), 2 * time.Second)
	for len(ans1.body) == 0 && !ans1.closed && time.tick_diff(time.tick_now(), dl_chunk) > 0 {
		if !h3_cli_step(&cl, 5) {
			break
		}
	}
	testing.expectf(t, string(ans1.body[:]) == "chunk1-", "expected chunk1- before migration, got %q", string(ans1.body[:]))
	pre_closed := ans1.closed

	// Migrate mid-response to a brand-new UDP socket (new ephemeral source port -> new 4-tuple).
	new_any, serr := net.create_socket(.IP4, .UDP)
	if !testing.expectf(t, serr == nil, "create migrated UDP socket: %v", serr) {
		return
	}
	new_sock := new_any.(net.UDP_Socket)
	if posix.connect(posix.FD(new_sock), (^posix.sockaddr)(&cl.remote.data), 16) != .OK {
		net.close(new_sock)
		testing.expect(t, false, "connect migrated UDP socket")
		return
	}
	new_local: quic.Sockaddr
	nlen := posix.socklen_t(len(new_local.data))
	posix.getsockname(posix.FD(new_sock), (^posix.sockaddr)(&new_local.data), &nlen)
	new_local.len = u32(nlen)
	_ = net.set_blocking(new_sock, false)

	old_sock := cl.socket
	cl.socket = new_sock
	cl.local = new_local
	net.close(old_sock)

	new_path := quic.Path{local = {&cl.local.data, cl.local.len}, remote = {&cl.remote.data, cl.remote.len}}
	rv := quic.ng.conn_initiate_immediate_migration(cl.conn, &new_path, quic.now())
	testing.expectf(t, rv == 0, "initiate_immediate_migration failed: %s (%d)", quic.ng.strerror(rv), rv)

	// The rest of the in-flight streamed response MUST arrive on the new socket!
	dl1 := time.tick_add(time.tick_now(), 4 * time.Second)
	for !ans1.closed && time.tick_diff(time.tick_now(), dl1) > 0 {
		if !h3_cli_step(&cl, 10) {
			break
		}
	}
	testing.expectf(t, ans1.closed && ans1.status == 200 && string(ans1.body[:]) == "chunk1-chunk2-migrated",
		"migrated stream got closed=%v status=%d err=0x%x body=%q (pre_closed=%v)", ans1.closed, ans1.status, ans1.error_code, string(ans1.body[:]), pre_closed)

	// And a fresh request on the migrated socket also succeeds.
	_, ans2, ok2 := h3_cli_submit(&cl, "GET", "/hello")
	if testing.expect(t, ok2, "post-migration submit") {
		dl2 := time.tick_add(time.tick_now(), 3 * time.Second)
		for !ans2.closed && time.tick_diff(time.tick_now(), dl2) > 0 {
			if !h3_cli_step(&cl, 10) {
				break
			}
		}
		testing.expectf(t, ans2.closed && ans2.status == 200 && string(ans2.body[:]) == "hello world",
			"post-migration request got closed=%v status=%d body=%q", ans2.closed, ans2.status, string(ans2.body[:]))
	}
}

// Graceful HTTP/3 shutdown sends GOAWAY, lets in-flight requests finish, and closes cleanly.
@(test)
h3_graceful_shutdown_sends_goaway_and_finishes_in_flight :: proc(t: ^testing.T) {
	if !h3_require_or_skip(t) {
		return
	}
	srv: H3_Test_Server
	if !h3_test_start(t, &srv) {
		return
	}
	defer {
		thread.destroy(srv.thread)
		close(&srv.certificate)
		os.remove_all(srv.dir)
		delete(srv.file_path)
		delete(srv.big_payload)
		delete(srv.dir)
	}

	cl: H3_Client
	if !testing.expect(t, h3_cli_open(&cl, srv.server.tls_endpoint.port) && h3_cli_handshake(&cl), "shutdown client handshake") {
		http.shutdown(&srv.server)
		return
	}
	defer h3_cli_close(&cl)

	_, ans, ok := h3_cli_submit(&cl, "GET", "/slow")
	if !testing.expect(t, ok, "submit /slow") {
		http.shutdown(&srv.server)
		return
	}
	// Flush request packets so server starts handling /slow before shutdown begins.
	for _ in 0 ..< 5 {
		_ = h3_cli_step(&cl, 10)
	}

	// Trigger graceful server shutdown while /slow is in flight!
	http.shutdown(&srv.server)

	dl := time.tick_add(time.tick_now(), 4 * time.Second)
	for !ans.closed && time.tick_diff(time.tick_now(), dl) > 0 {
		if !h3_cli_step(&cl, 10) {
			break
		}
	}
	testing.expect(t, cl.saw_goaway, "client must receive HTTP/3 GOAWAY during graceful shutdown")
	testing.expectf(t, ans.closed && ans.status == 200 && string(ans.body[:]) == "finished",
		"in-flight /slow must complete cleanly: closed=%v status=%d body=%q", ans.closed, ans.status, string(ans.body[:]))
}

// Multi-address IP_PKTINFO: binding to 0.0.0.0 still answers over HTTP/3 on 127.0.0.1 with matching source IP.
@(test)
h3_pktinfo_on_wildcard_address :: proc(t: ^testing.T) {
	if !h3_require_or_skip(t) {
		return
	}
	srv: H3_Test_Server
	if !h3_test_start(t, &srv, {address = net.IP4_Any}) {
		return
	}
	defer h3_test_stop(&srv)

	cl: H3_Client
	if !testing.expect(t, h3_cli_open(&cl, srv.server.tls_endpoint.port) && h3_cli_handshake(&cl), "wildcard H3 handshake") {
		return
	}
	defer h3_cli_close(&cl)
	_, ans, ok := h3_cli_submit(&cl, "GET", "/hello")
	if testing.expect(t, ok, "wildcard submit") {
		dl := time.tick_add(time.tick_now(), 3 * time.Second)
		for !ans.closed && time.tick_diff(time.tick_now(), dl) > 0 {
			if !h3_cli_step(&cl, 10) {
				break
			}
		}
		testing.expectf(t, ans.closed && ans.status == 200 && string(ans.body[:]) == "hello world",
			"wildcard H3 got closed=%v status=%d body=%q", ans.closed, ans.status, string(ans.body[:]))
	}
}
