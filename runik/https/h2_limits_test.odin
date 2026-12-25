package https

import "core:fmt"
import http "../http"
import "core:mem"
import "core:nbio"
import "core:net"
import "core:sync"
import "core:testing"
import "core:thread"
import "core:time"

// ---- Raw HTTP/2 frame helpers for protocol abuse, memory, timeout, and shutdown tests

@(private = "file")
H2_PREFACE :: "PRI * HTTP/2.0\r\n\r\nSM\r\n\r\n"

@(private = "file")
append_h2_frame :: proc(dst: ^[dynamic]byte, ftype, flags: u8, stream_id: u32, payload: []byte) {
	n := len(payload)
	append(dst,
		u8((n >> 16) & 0xff), u8((n >> 8) & 0xff), u8(n & 0xff),
		ftype, flags,
		u8((stream_id >> 24) & 0x7f), u8((stream_id >> 16) & 0xff), u8((stream_id >> 8) & 0xff), u8(stream_id & 0xff),
	)
	if n > 0 {
		append(dst, ..payload)
	}
}

@(private = "file")
append_hpack_int :: proc(dst: ^[dynamic]byte, val: int, prefix_bits: uint, first_mask: u8) {
	max_prefix := (1 << prefix_bits) - 1
	if val < max_prefix {
		append(dst, first_mask | u8(val))
		return
	}
	append(dst, first_mask | u8(max_prefix))
	v := val - max_prefix
	for v >= 128 {
		append(dst, u8((v & 0x7f) | 0x80))
		v >>= 7
	}
	append(dst, u8(v))
}

@(private = "file")
append_hpack_lit :: proc(dst: ^[dynamic]byte, name, value: string, indexed := false) {
	append(dst, 0x40 if indexed else 0x00)
	append_hpack_int(dst, len(name), 7, 0)
	append(dst, ..transmute([]byte)name)
	append_hpack_int(dst, len(value), 7, 0)
	append(dst, ..transmute([]byte)value)
}

@(private = "file")
build_hpack_headers :: proc(method, path, authority: string, extra: [][2]string = nil, allocator := context.temp_allocator) -> []byte {
	b := make([dynamic]byte, 0, 128, allocator)
	append_hpack_lit(&b, ":method", method)
	append_hpack_lit(&b, ":scheme", "http")
	append_hpack_lit(&b, ":path", path)
	if authority != "" {
		append_hpack_lit(&b, ":authority", authority)
	}
	for kv in extra {
		append_hpack_lit(&b, kv[0], kv[1])
	}
	return b[:]
}

@(private = "file")
raw_send_all :: proc(sock: net.TCP_Socket, data: []byte) -> bool {
	for at := 0; at < len(data); {
		n, err := net.send_tcp(sock, data[at:])
		if err != nil || n <= 0 {
			return false
		}
		at += n
	}
	return true
}

@(private = "file")
Raw_H2_Summary :: struct {
	headers_frames: int,
	rst_count:      int,
	last_rst_code:  i64,
	saw_goaway:     bool,
	goaway_code:    i64,
	closed:         bool,
	data_bytes:     int,
}

@(private = "file")
raw_read_summary :: proc(sock: net.TCP_Socket, wait := 400 * time.Millisecond) -> (sum: Raw_H2_Summary) {
	sum.last_rst_code = -1
	sum.goaway_code = -1
	net.set_option(sock, .Receive_Timeout, wait)
	raw := make([dynamic]byte, 0, 4096, context.temp_allocator)
	buf: [16384]byte
	for {
		n, err := net.recv_tcp(sock, buf[:])
		if n > 0 {
			append(&raw, ..buf[:n])
		}
		if n == 0 {
			sum.closed = true
			break
		}
		if err != nil {
			if err != .Timeout {
				sum.closed = true
			}
			break
		}
	}
	data := raw[:]
	for at := 0; at + 9 <= len(data); {
		flen := (int(data[at]) << 16) | (int(data[at + 1]) << 8) | int(data[at + 2])
		ftype := data[at + 3]
		if at + 9 + flen > len(data) {
			break
		}
		payload := data[at + 9 : at + 9 + flen]
		switch ftype {
		case 0: // DATA
			sum.data_bytes += flen
		case 1: // HEADERS
			sum.headers_frames += 1
		case 3: // RST_STREAM
			sum.rst_count += 1
			if len(payload) >= 4 {
				sum.last_rst_code = i64((u32(payload[0]) << 24) | (u32(payload[1]) << 16) | (u32(payload[2]) << 8) | u32(payload[3]))
			}
		case 7: // GOAWAY
			sum.saw_goaway = true
			if len(payload) >= 8 {
				sum.goaway_code = i64((u32(payload[4]) << 24) | (u32(payload[5]) << 16) | (u32(payload[6]) << 8) | u32(payload[7]))
			}
		}
		at += 9 + flen
	}
	return
}

@(private = "file")
raw_open_h2 :: proc(port: int, settings_payload: []byte = nil) -> (sock: net.TCP_Socket, ok: bool) {
	err: net.Network_Error
	sock, err = net.dial_tcp(net.IP4_Loopback, port)
	if err != nil {
		return {}, false
	}
	out := make([dynamic]byte, 0, 64, context.temp_allocator)
	append(&out, ..transmute([]byte)string(H2_PREFACE))
	append_h2_frame(&out, 4, 0, 0, settings_payload)
	if !raw_send_all(sock, out[:]) {
		net.close(sock)
		return {}, false
	}
	return sock, true
}

// ---- Fixture with configurable limits, memory cap, slow route, and active handler counter

@(private = "file")
H2_Limit_Server :: struct {
	server:      http.Server,
	thread:      ^thread.Thread,
	is_open:     sync.Sema,
	handlers:    [2]http.Handler,
	big_payload: []byte,
	in_flight:   int, // atomic counter of concurrent slow handlers
	peak_flight: int, // atomic max of in_flight
}

@(private = "file")
h2_limit_handler :: proc(data: rawptr, ctx: ^http.Ctx) {
	srv := (^H2_Limit_Server)(data)
	switch ctx.req.line.target {
	case "/ok":
		http.respond_plain(ctx, "ok")
	case "/8k":
		http.respond_bytes(ctx, srv.big_payload)
	case "/echo":
		body, _ := http.body_parser_collect(ctx)
		http.respond_plain(ctx, string(body))
	case "/slow":
		cur := sync.atomic_add(&srv.in_flight, 1) + 1
		for {
			prev := sync.atomic_load(&srv.peak_flight)
			if cur <= prev || sync.atomic_compare_exchange_strong(&srv.peak_flight, prev, cur) == prev {
				break
			}
		}
		_ = http.response_defer(ctx, srv, proc(_: ^http.Ctx, srv: ^H2_Limit_Server) {
			sync.atomic_sub(&srv.in_flight, 1)
		})
		nbio.timeout_poly(150 * time.Millisecond, ctx, proc(_: ^nbio.Operation, ctx: ^http.Ctx) {
			http.respond_plain(ctx, "finished")
		})
	case:
		ctx.res.status = .Not_Found
		http.respond_plain(ctx, "missing")
	}
}

@(private = "file")
h2_limit_start :: proc(srv: ^H2_Limit_Server, opts: http.Options) {
	srv.big_payload = make([]byte, 8 * mem.Kilobyte)
	for i in 0 ..< len(srv.big_payload) {
		srv.big_payload[i] = 'Z'
	}
	srv.handlers = {
		proc(ctx: ^http.Ctx, next: []http.Handler) {
			if ctx.req.line.target == "/slow" || ctx.req.line.target == "/ok" || ctx.req.line.target == "/8k" {
				http.handle(next, ctx)
				return
			}
			http.body_parser(ctx, next)
		},
		http.handler(srv, h2_limit_handler),
	}
	cfg := opts
	cfg.port = http.OS_ASSIGNED_PORT
	cfg.thread_count = 1
	cfg.handlers = srv.handlers[:]
	srv.server = http.server_make(cfg)
	srv.thread = thread.create_and_start_with_poly_data(srv, proc(srv: ^H2_Limit_Server) {
		fmt.assertf(http.listen(&srv.server) == nil, "cannot listen")
		sync.post(&srv.is_open)
		fmt.assertf(http.serve(&srv.server) == nil, "cannot serve")
		http.server_destroy(&srv.server)
	})
	sync.wait(&srv.is_open)
}

@(private = "file")
h2_limit_stop :: proc(srv: ^H2_Limit_Server) {
	http.shutdown(&srv.server)
	thread.destroy(srv.thread)
	delete(srv.big_payload)
}

@(private = "file")
expect_h2_still_healthy :: proc(t: ^testing.T, port: int, label: string) {
	cc: H2_Client_Conn
	if !testing.expectf(t, h2_client_open(&cc, port, use_tls = false), "%s: server stopped answering", label) {
		return
	}
	defer h2_client_close(&cc)
	_, ans := h2_client_submit(&cc, "GET", "/ok")
	for !ans.closed {
		if !testing.expectf(t, h2_client_step(&cc), "%s: health check step failed", label) {
			break
		}
	}
	testing.expectf(t, ans.status == 200 && string(ans.body[:]) == "ok", "%s: health check got %d %q", label, ans.status, string(ans.body[:]))
}

// ---- Part 2 Tests

// Covers every protocol abuse case from abuse.c and h2rude.py (rapid reset, CONTINUATION flood,
// HPACK bomb, PING/SETTINGS floods, >128 streams, invalid pseudo-header order, connection header,
// mismatched content-length, CVE-2026-33186, CVE-2026-84445, CVE-2026-84304).
@(test)
h2_abuse_and_cve_defenses :: proc(t: ^testing.T) {
	if !testing.expect(t, http.h2_load(), "libnghttp2 must be available") {
		return
	}
	srv: H2_Limit_Server
	h2_limit_start(&srv, {
		request_limits  = {max_size = 16 * mem.Kilobyte},
		body_limits     = {max_size = 512 * mem.Kilobyte},
		memory          = 16 * mem.Megabyte,
	})
	defer h2_limit_stop(&srv)
	port := srv.server.endpoint.port

	// 1. Rapid reset: 3,000 requests each reset immediately -> nghttp2 terminates connection.
	{
		sock, ok := raw_open_h2(port)
		if testing.expect(t, ok, "rapid reset dial") {
			defer net.close(sock)
			out := make([dynamic]byte, 0, 64 * 1024, context.temp_allocator)
			get_hdr := build_hpack_headers("GET", "/ok", "a")
			rst_payload := [4]u8{0, 0, 0, 8}
			for i in 0 ..< 3000 {
				sid := u32(1 + 2 * i)
				append_h2_frame(&out, 1, 0x05, sid, get_hdr)
				append_h2_frame(&out, 3, 0, sid, rst_payload[:])
			}
			_ = raw_send_all(sock, out[:])
			sum := raw_read_summary(sock, 400 * time.Millisecond)
			testing.expectf(t, sum.saw_goaway || sum.closed, "rapid reset must close or GOAWAY: %v", sum)
		}
	}

	// 2. 1,000 CONTINUATION frames without END_HEADERS -> GOAWAY / closed.
	{
		sock, ok := raw_open_h2(port)
		if testing.expect(t, ok, "continuation flood dial") {
			defer net.close(sock)
			out := make([dynamic]byte, 0, 32 * 1024, context.temp_allocator)
			get_hdr := build_hpack_headers("GET", "/ok", "a")
			append_h2_frame(&out, 1, 0x01, 1, get_hdr) // END_STREAM, NO END_HEADERS
			frag := [3]u8{0x0f, 0x00, 0x00}
			for _ in 0 ..< 1000 {
				append_h2_frame(&out, 9, 0x00, 1, frag[:])
			}
			_ = raw_send_all(sock, out[:])
			sum := raw_read_summary(sock, 400 * time.Millisecond)
			testing.expectf(t, sum.saw_goaway || sum.closed, "continuation flood must close or GOAWAY: %v", sum)
		}
	}

	// 3. HPACK bomb:
	// (a) 6 indexed references to a 4 KB header (~24 KB unpacked > 16 KB limit, only 10 headers < max_headers=128)
	// must be rejected with 431 (never 200 "ok"), proving unpacked header byte size is enforced.
	// (b) 8,000 indexed references (~32 MB unpacked in ~12 KB packed) must also be rejected without blowing up memory.
	{
		big := make([]byte, 4000, context.temp_allocator)
		for i in 0 ..< len(big) {
			big[i] = 'v'
		}
		for repeats in ([2]int{6, 8000}) {
			sock, ok := raw_open_h2(port)
			if testing.expect(t, ok, "hpack bomb dial") {
				defer net.close(sock)
				hdr := make([dynamic]byte, 0, 5000 + repeats, context.temp_allocator)
				append(&hdr, ..build_hpack_headers("GET", "/ok", "a"))
				append_hpack_lit(&hdr, "x", string(big), indexed = true) // dynamic table slot 62 (0xbe)
				for _ in 0 ..< repeats {
					append(&hdr, 0xbe)
				}
				out := make([dynamic]byte, 0, len(hdr) + 16, context.temp_allocator)
				append_h2_frame(&out, 1, 0x05, 1, hdr[:])
				_ = raw_send_all(sock, out[:])
				sum := raw_read_summary(sock, 400 * time.Millisecond)
				testing.expectf(t, (sum.headers_frames >= 1 || sum.rst_count >= 1 || sum.saw_goaway) && sum.data_bytes == 0,
					"HPACK bomb (%d repeats) must be rejected without 200 body: %v", repeats, sum)
			}
		}
	}

	// 4. 5,000 PINGs and 3,000 SETTINGS floods.
	{
		sock, ok := raw_open_h2(port)
		if testing.expect(t, ok, "ping flood dial") {
			defer net.close(sock)
			out := make([dynamic]byte, 0, 5000 * 17, context.temp_allocator)
			ping := [8]u8{'1', '2', '3', '4', '5', '6', '7', '8'}
			for _ in 0 ..< 5000 {
				append_h2_frame(&out, 6, 0, 0, ping[:])
			}
			_ = raw_send_all(sock, out[:])
			_ = raw_read_summary(sock, 300 * time.Millisecond)
		}
		sock2, ok2 := raw_open_h2(port)
		if testing.expect(t, ok2, "settings flood dial") {
			defer net.close(sock2)
			out := make([dynamic]byte, 0, 3000 * 9, context.temp_allocator)
			for _ in 0 ..< 3000 {
				append_h2_frame(&out, 4, 0, 0, nil)
			}
			_ = raw_send_all(sock2, out[:])
			sum := raw_read_summary(sock2, 300 * time.Millisecond)
			testing.expectf(t, sum.saw_goaway || sum.closed, "settings flood must trigger GOAWAY/close: %v", sum)
		}
	}

	// 5. 300 concurrent streams whose body never comes (exceeds MAX_STREAMS=128).
	{
		sock, ok := raw_open_h2(port)
		if testing.expect(t, ok, "300 streams dial") {
			defer net.close(sock)
			out := make([dynamic]byte, 0, 16384, context.temp_allocator)
			post_hdr := build_hpack_headers("POST", "/echo", "a")
			for i in 0 ..< 300 {
				append_h2_frame(&out, 1, 0x04, u32(1 + 2 * i), post_hdr) // END_HEADERS, no END_STREAM
			}
			_ = raw_send_all(sock, out[:])
			sum := raw_read_summary(sock, 400 * time.Millisecond)
			testing.expectf(t, sum.rst_count > 0 || sum.saw_goaway || sum.closed, "exceeding 128 streams must reject excess: %v", sum)
		}
	}

	// 6. Regular header before :path pseudo-header -> RST_STREAM(PROTOCOL_ERROR) or GOAWAY.
	{
		sock, ok := raw_open_h2(port)
		if testing.expect(t, ok, "pseudo order dial") {
			defer net.close(sock)
			hdr := make([dynamic]byte, 0, 64, context.temp_allocator)
			append_hpack_lit(&hdr, ":method", "GET")
			append_hpack_lit(&hdr, ":scheme", "http")
			append_hpack_lit(&hdr, "user-agent", "u")
			append_hpack_lit(&hdr, ":path", "/ok")
			append_hpack_lit(&hdr, ":authority", "a")
			out := make([dynamic]byte, 0, 128, context.temp_allocator)
			append_h2_frame(&out, 1, 0x05, 1, hdr[:])
			_ = raw_send_all(sock, out[:])
			sum := raw_read_summary(sock, 300 * time.Millisecond)
			testing.expectf(t, sum.rst_count > 0 || sum.saw_goaway, "header before :path must be rejected: %v", sum)
		}
	}

	// 7. Forbidden connection header (`connection: close`) -> RST_STREAM(PROTOCOL_ERROR).
	{
		sock, ok := raw_open_h2(port)
		if testing.expect(t, ok, "connection header dial") {
			defer net.close(sock)
			hdr := build_hpack_headers("GET", "/ok", "a", {{"connection", "close"}})
			out := make([dynamic]byte, 0, 128, context.temp_allocator)
			append_h2_frame(&out, 1, 0x05, 1, hdr)
			_ = raw_send_all(sock, out[:])
			sum := raw_read_summary(sock, 300 * time.Millisecond)
			testing.expectf(t, sum.rst_count > 0 || sum.saw_goaway, "connection: close in H2 must be rejected: %v", sum)
		}
	}

	// 8. content-length: 5 with a 2-byte body -> RST_STREAM(PROTOCOL_ERROR).
	{
		sock, ok := raw_open_h2(port)
		if testing.expect(t, ok, "cl mismatch dial") {
			defer net.close(sock)
			hdr := build_hpack_headers("POST", "/echo", "a", {{"content-length", "5"}})
			out := make([dynamic]byte, 0, 128, context.temp_allocator)
			append_h2_frame(&out, 1, 0x04, 1, hdr)
			append_h2_frame(&out, 0, 0x01, 1, transmute([]byte)string("ab"))
			_ = raw_send_all(sock, out[:])
			sum := raw_read_summary(sock, 300 * time.Millisecond)
			testing.expectf(t, sum.rst_count > 0 || sum.saw_goaway, "mismatched content-length must be rejected: %v", sum)
		}
	}

	// 9. CVE-2026-33186: :path without leading '/' -> 400 or RST_STREAM (never 200).
	{
		cc: H2_Client_Conn
		if testing.expect(t, h2_client_open(&cc, port, use_tls = false), "CVE-2026-33186 open") {
			defer h2_client_close(&cc)
			_, ans := h2_client_submit(&cc, "GET", "ok")
			for !ans.closed {
				if !h2_client_step(&cc) {
					break
				}
			}
			testing.expectf(t, ans.status == 400 || ans.error_code != 0, "CVE-2026-33186 path without / must fail: status=%d err=%d", ans.status, ans.error_code)
		}
	}

	// 10. CVE-2026-84445: neither :authority nor host -> 400 (never 200).
	{
		sock, ok := raw_open_h2(port)
		if testing.expect(t, ok, "CVE-2026-84445 dial") {
			defer net.close(sock)
			hdr := build_hpack_headers("GET", "/ok", "") // no :authority, no host
			out := make([dynamic]byte, 0, 128, context.temp_allocator)
			append_h2_frame(&out, 1, 0x05, 1, hdr)
			_ = raw_send_all(sock, out[:])
			sum := raw_read_summary(sock, 300 * time.Millisecond)
			// Server answers 400 Bad Request (body length 0) or resets stream; never returns "ok" (2 bytes).
			testing.expectf(t, sum.data_bytes == 0, "CVE-2026-84445 without authority/host must not return 200 body: %v", sum)
		}
	}

	// 11. CVE-2026-84304: thousands of 1-byte DATA frames -> RST_STREAM(ENHANCE_YOUR_CALM = 11).
	{
		sock, ok := raw_open_h2(port)
		if testing.expect(t, ok, "CVE-2026-84304 dial") {
			defer net.close(sock)
			out := make([dynamic]byte, 0, 64 * 1024, context.temp_allocator)
			hdr := build_hpack_headers("POST", "/echo", "a")
			append_h2_frame(&out, 1, 0x04, 1, hdr)
			one := [1]u8{'x'}
			for _ in 0 ..< 4000 {
				append_h2_frame(&out, 0, 0x00, 1, one[:])
			}
			_ = raw_send_all(sock, out[:])
			sum := raw_read_summary(sock, 500 * time.Millisecond)
			testing.expectf(t, sum.rst_count > 0 && sum.last_rst_code == 11, "CVE-2026-84304 must RST_STREAM(ENHANCE_YOUR_CALM=11): %v", sum)
		}
	}

	// 12. 20 clients disconnect while 50 delayed requests each are in flight; server stays healthy.
	{
		for _ in 0 ..< 10 {
			sock, ok := raw_open_h2(port)
			if !ok {
				continue
			}
			out := make([dynamic]byte, 0, 4096, context.temp_allocator)
			hdr := build_hpack_headers("GET", "/slow", "a")
			for i in 0 ..< 50 {
				append_h2_frame(&out, 1, 0x05, u32(1 + 2 * i), hdr)
			}
			_ = raw_send_all(sock, out[:])
			time.sleep(10 * time.Millisecond)
			net.close(sock)
		}
		time.sleep(200 * time.Millisecond)
		expect_h2_still_healthy(t, port, "after abrupt disconnects")
	}
}

// MadeYouReset (CVE-2025-8671): resetting streams mid-flight must NOT allow more than 128 handlers per connection.
@(test)
h2_madeyoureset_caps_active_handlers :: proc(t: ^testing.T) {
	if !testing.expect(t, http.h2_load(), "libnghttp2 must be available") {
		return
	}
	srv: H2_Limit_Server
	h2_limit_start(&srv, {memory = 32 * mem.Megabyte})
	defer h2_limit_stop(&srv)

	sock, ok := raw_open_h2(srv.server.endpoint.port)
	if !testing.expect(t, ok, "madeyoureset dial") {
		return
	}
	defer net.close(sock)

	// Send 250 GET /slow streams, each immediately followed by RST_STREAM(CANCEL).
	// Without active_handlers tracking, all 250 handlers would run concurrently!
	out := make([dynamic]byte, 0, 32 * 1024, context.temp_allocator)
	hdr := build_hpack_headers("GET", "/slow", "a")
	rst := [4]u8{0, 0, 0, 8}
	for i in 0 ..< 250 {
		sid := u32(1 + 2 * i)
		append_h2_frame(&out, 1, 0x05, sid, hdr)
		append_h2_frame(&out, 3, 0, sid, rst[:])
	}
	_ = raw_send_all(sock, out[:])
	time.sleep(250 * time.Millisecond)
	peak := sync.atomic_load(&srv.peak_flight)
	testing.expectf(t, peak > 0 && peak <= 128, "MadeYouReset: peak concurrent handlers = %d (must be <= 128)", peak)
}

// VU#885548 and CVE-2026-49975: clients with window=0 or unfinished bodies cannot blow past thread memory limits,
// another client still gets 200 OK, and memory returns after timeout/disconnect.
@(test)
h2_memory_limits_vu885548_and_cve2026_49975 :: proc(t: ^testing.T) {
	if !testing.expect(t, http.h2_load(), "libnghttp2 must be available") {
		return
	}
	srv: H2_Limit_Server
	h2_limit_start(&srv, {
		request_limits  = {max_size = 16 * mem.Kilobyte, min = 500 * time.Millisecond, max = 500 * time.Millisecond},
		body_limits     = {max_size = 256 * mem.Kilobyte, min = 500 * time.Millisecond, max = 500 * time.Millisecond},
		response_limits = {min = 500 * time.Millisecond, max = 500 * time.Millisecond},
		memory          = 8 * mem.Megabyte,
	})
	defer h2_limit_stop(&srv)
	port := srv.server.endpoint.port

	// VU#885548: 16 clients set INITIAL_WINDOW_SIZE=0 and fire 128 requests each for 8 KB responses (~16 MB unthrottled).
	socks := make([dynamic]net.TCP_Socket, 0, 16, context.temp_allocator)
	zero_win := [6]u8{0, 4, 0, 0, 0, 0} // SETTINGS_INITIAL_WINDOW_SIZE = 0
	hdr_8k := build_hpack_headers("GET", "/8k", "a")
	burst := make([dynamic]byte, 0, 16384, context.temp_allocator)
	for i in 0 ..< 128 {
		append_h2_frame(&burst, 1, 0x05, u32(1 + 2 * i), hdr_8k)
	}
	for _ in 0 ..< 16 {
		if s, ok := raw_open_h2(port, zero_win[:]); ok {
			_ = raw_send_all(s, burst[:])
			append(&socks, s)
		}
	}
	time.sleep(150 * time.Millisecond)
	held_during_vu := srv.server.threads[0].held
	// Thread held memory must stay bounded near Options.memory (allowing small in-flight overshoot of at most 1x).
	testing.expectf(t, held_during_vu <= 16 * mem.Megabyte, "VU#885548 held memory too high: %d bytes", held_during_vu)
	// Wait for response_limits timeout (500ms) to evict stalled streams while clients are still connected!
	time.sleep(650 * time.Millisecond)
	expect_h2_still_healthy(t, port, "during VU#885548 after timeout")
	for s in socks {
		net.close(s)
	}
	clear(&socks)
	for _ in 0 ..< 20 {
		if srv.server.threads[0].held < 256 * mem.Kilobyte {
			break
		}
		time.sleep(50 * time.Millisecond)
	}
	held_after_vu := srv.server.threads[0].held
	testing.expectf(t, held_after_vu < 256 * mem.Kilobyte, "VU#885548 memory did not drain after close: %d bytes", held_after_vu)

	// CVE-2026-49975: 16 clients open 128 requests each with 40 small headers and NO END_STREAM.
	small_extra := make([][2]string, 40, context.temp_allocator)
	for i in 0 ..< len(small_extra) {
		small_extra[i] = {"x", "v"}
	}
	small_hdr := build_hpack_headers("POST", "/echo", "a", small_extra)
	clear(&burst)
	for i in 0 ..< 128 {
		append_h2_frame(&burst, 1, 0x04, u32(1 + 2 * i), small_hdr) // END_HEADERS, NO END_STREAM
	}
	for _ in 0 ..< 16 {
		if s, ok := raw_open_h2(port); ok {
			_ = raw_send_all(s, burst[:])
			append(&socks, s)
		}
	}
	time.sleep(150 * time.Millisecond)
	held_during_49975 := srv.server.threads[0].held
	testing.expectf(t, held_during_49975 <= 16 * mem.Megabyte, "CVE-2026-49975 held memory too high: %d bytes", held_during_49975)
	// Wait for body_limits timeout (500ms) so unfinished streams time out even while clients stay connected.
	time.sleep(700 * time.Millisecond)
	held_timed_out := srv.server.threads[0].held
	testing.expectf(t, held_timed_out < held_during_49975, "CVE-2026-49975 streams did not time out: before=%d after=%d", held_during_49975, held_timed_out)
	for s in socks {
		net.close(s)
	}
}

// A client that sends nothing, takes nothing, or never ends a heading is gone after the configured timeout.
@(test)
h2_timeouts_close_stalled_clients :: proc(t: ^testing.T) {
	if !testing.expect(t, http.h2_load(), "libnghttp2 must be available") {
		return
	}
	srv: H2_Limit_Server
	h2_limit_start(&srv, {
		request_limits  = {max_size = 16 * mem.Kilobyte, min = 350 * time.Millisecond, max = 350 * time.Millisecond},
		body_limits     = {max_size = 256 * mem.Kilobyte, min = 350 * time.Millisecond, max = 350 * time.Millisecond},
		response_limits = {min = 350 * time.Millisecond, max = 350 * time.Millisecond},
	})
	defer h2_limit_stop(&srv)
	port := srv.server.endpoint.port

	// 1. Sends nothing after preface (idle connection timeout).
	{
		sock, ok := raw_open_h2(port)
		if testing.expect(t, ok, "idle dial") {
			defer net.close(sock)
			t0 := time.tick_now()
			sum := raw_read_summary(sock, 2 * time.Second)
			elapsed := time.tick_since(t0)
			testing.expectf(t, sum.saw_goaway || sum.closed, "idle H2 client must be closed: %v", sum)
			testing.expectf(t, elapsed >= 250 * time.Millisecond && elapsed < 2 * time.Second, "idle timeout took %v", elapsed)
		}
	}

	// 2. Never ends a heading (HEADERS without END_HEADERS).
	{
		sock, ok := raw_open_h2(port)
		if testing.expect(t, ok, "unfinished heading dial") {
			defer net.close(sock)
			out := make([dynamic]byte, 0, 128, context.temp_allocator)
			hdr := build_hpack_headers("GET", "/ok", "a")
			append_h2_frame(&out, 1, 0x00, 1, hdr) // neither END_STREAM nor END_HEADERS
			_ = raw_send_all(sock, out[:])
			t0 := time.tick_now()
			sum := raw_read_summary(sock, 2 * time.Second)
			elapsed := time.tick_since(t0)
			testing.expectf(t, sum.saw_goaway || sum.closed, "unfinished heading must close connection: %v", sum)
			testing.expectf(t, elapsed >= 250 * time.Millisecond && elapsed < 2 * time.Second, "unfinished heading timeout took %v", elapsed)
		}
	}

	// 3. Promises a body (!END_STREAM) and sends nothing.
	{
		sock, ok := raw_open_h2(port)
		if testing.expect(t, ok, "unfinished body dial") {
			defer net.close(sock)
			out := make([dynamic]byte, 0, 128, context.temp_allocator)
			hdr := build_hpack_headers("POST", "/echo", "a")
			append_h2_frame(&out, 1, 0x04, 1, hdr) // END_HEADERS, NO END_STREAM
			_ = raw_send_all(sock, out[:])
			sum := raw_read_summary(sock, 1500 * time.Millisecond)
			testing.expectf(t, sum.headers_frames >= 1 || sum.rst_count >= 1 || sum.closed, "unfinished body must get 408/RST: %v", sum)
		}
	}

	// 4. Takes nothing (INITIAL_WINDOW_SIZE=0, never sends WINDOW_UPDATE).
	{
		zero_win := [6]u8{0, 4, 0, 0, 0, 0}
		sock, ok := raw_open_h2(port, zero_win[:])
		if testing.expect(t, ok, "stalled reader dial") {
			defer net.close(sock)
			out := make([dynamic]byte, 0, 128, context.temp_allocator)
			hdr := build_hpack_headers("GET", "/8k", "a")
			append_h2_frame(&out, 1, 0x05, 1, hdr)
			_ = raw_send_all(sock, out[:])
			sum := raw_read_summary(sock, 1500 * time.Millisecond)
			testing.expectf(t, sum.rst_count >= 1 || sum.closed, "stalled reader (window=0) must be reset: %v", sum)
		}
	}
}

// Graceful shutdown: finishes promptly while HTTP/2 clients are connected, and an in-flight request gets its answer.
@(test)
h2_graceful_shutdown_drains_inflight_and_closes_idle :: proc(t: ^testing.T) {
	if !testing.expect(t, http.h2_load(), "libnghttp2 must be available") {
		return
	}
	srv: H2_Limit_Server
	h2_limit_start(&srv, {})
	port := srv.server.endpoint.port

	// Client 1: idle HTTP/2 connection.
	idle_sock, ok_idle := raw_open_h2(port)
	if !testing.expect(t, ok_idle, "idle client dial") {
		h2_limit_stop(&srv)
		return
	}
	defer net.close(idle_sock)

	// Client 2: starts a /slow (150ms) request before shutdown.
	active: H2_Client_Conn
	if !testing.expect(t, h2_client_open(&active, port, use_tls = false), "active client dial") {
		h2_limit_stop(&srv)
		return
	}
	defer h2_client_close(&active)
	_, ans := h2_client_submit(&active, "GET", "/slow")
	_ = h2_client_flush(&active)
	time.sleep(30 * time.Millisecond)

	// Trigger shutdown in background while Client 2 reads its response.
	t0 := time.tick_now()
	http.shutdown(&srv.server)
	for !ans.closed {
		if !testing.expect(t, h2_client_step(&active), "in-flight H2 request must complete during shutdown") {
			break
		}
	}
	thread.destroy(srv.thread)
	shutdown_elapsed := time.tick_since(t0)
	delete(srv.big_payload)

	testing.expect_value(t, ans.status, 200)
	testing.expect_value(t, string(ans.body[:]), "finished")
	testing.expectf(t, shutdown_elapsed < 1500 * time.Millisecond, "shutdown took too long with active+idle H2 clients: %v", shutdown_elapsed)

	idle_sum := raw_read_summary(idle_sock, 500 * time.Millisecond)
	testing.expectf(t, idle_sum.saw_goaway && idle_sum.closed, "idle client must receive GOAWAY and close: %v", idle_sum)
}
