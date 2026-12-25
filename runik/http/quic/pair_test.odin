package quic

import "core:c"
import "core:crypto"
import "core:fmt"
import "core:log"
import "core:os"
import "core:strings"
import "core:testing"

// A client and a server of this package in one process, without a network.

@(private="file")
End :: struct {
	using tls: Tls,
	keys:      bit_set[Level],
	is_shaken: bool,
}

@(private="file")
on_new_id :: proc "c" (_: Conn, cid: ^Cid, token: ^[16]u8, n: c.size_t, _: ^End) -> c.int {
	cid.len = n
	on_rand(&cid.data[0], n, nil)
	on_rand(&token[0], 16, nil)
	return 0
}

@(private="file")
on_shaken :: proc "c" (_: Conn, e: ^End) -> c.int {
	e.is_shaken = true
	return 0
}

@(private="file")
on_key :: proc "c" (_: Conn, level: Level, e: ^End) -> c.int {
	e.keys += {level}
	return 0
}

@(test)
handshake :: proc(t: ^testing.T) {
	if !load() {
		if os.get_env("REQUIRE_H3", context.temp_allocator) == "1" {
			testing.expect(t, false, "REQUIRE_H3=1 is set but QUIC libraries did not load")
		}
		return
	}
	cb: Callbacks
	set_callbacks(&cb)
	cb.get_new_connection_id = rawptr(on_new_id)
	cb.handshake_completed = rawptr(on_shaken)
	cb.recv_tx_key = rawptr(on_key)

	ctx := o.SSL_CTX_new(server_method())
	defer free_ctx(ctx)
	if !testing.expect(t, use_certificate(t, ctx)) {
		return
	}
	here, there: [28]u8
	when ODIN_OS == .Darwin {
		here[0], here[1] = 16, 2
		there[0], there[1], there[3] = 16, 2, 9
	} else {
		here[0] = 2
		there[0], there[3] = 2, 9
	}
	client, server: End
	ts := now()

	settings: Settings
	ng.settings_default_versioned(V1, &settings)
	settings.initial_ts = ts
	params: Transport_Params
	ng.transport_params_default_versioned(V1, &params)
	params.initial_max_streams_uni, params.initial_max_streams_bidi, params.initial_max_data = 3, 10, 100_000
	dcid, scid := Cid{len = 16}, Cid{len = 8}
	crypto.rand_bytes(dcid.data[:16])
	crypto.rand_bytes(scid.data[:8])
	client_path := Path{local = {&here, 16}, remote = {&there, 16}}
	server_path := Path{local = {&there, 16}, remote = {&here, 16}}
	testing.expect_value(t, ng.conn_client_new_versioned(&client.conn, &dcid, &scid, &client_path, V1, V1, &cb, V1, &settings, V1, &params, nil, &client), c.int(0))
	testing.expect(t, tls_begin(&client.tls, client.conn, client_ssl(), is_client = true))

	info: Pkt_Info
	buf: [1500]u8
	for _ in 0 ..< 10 {
		for {
			n := ng.conn_writev_stream_versioned(client.conn, nil, V1, &info, &buf[0], len(buf), nil, 0, -1, nil, 0, ts)
			testing.expectf(t, n >= 0, "client write: %s", ng.strerror(c.int(n)))
			if n <= 0 {
				break
			}
			if server.conn == nil {
				hd: Pkt_Hd
				testing.expect_value(t, ng.accept(&hd, &buf[0], c.size_t(n)), c.int(0))
				params.original_dcid, params.original_dcid_present = hd.dcid, 1
				id := Cid{len = 8}
				crypto.rand_bytes(id.data[:8])
				testing.expect_value(t, ng.conn_server_new_versioned(&server.conn, &hd.scid, &id, &server_path, hd.version, V1, &cb, V1, &settings, V1, &params, nil, &server), c.int(0))
				testing.expect(t, tls_begin(&server.tls, server.conn, o.SSL_new(ctx)))
			}
			rv := ng.conn_read_pkt_versioned(server.conn, &server_path, V1, &info, &buf[0], c.size_t(n), ts)
			testing.expectf(t, rv == 0, "server read: %s, alert %d", ng.strerror(rv), ng.conn_get_tls_alert(server.conn))
		}
		for {
			n := ng.conn_writev_stream_versioned(server.conn, nil, V1, &info, &buf[0], len(buf), nil, 0, -1, nil, 0, ts)
			testing.expectf(t, n >= 0, "server write: %s", ng.strerror(c.int(n)))
			if n <= 0 {
				break
			}
			rv := ng.conn_read_pkt_versioned(client.conn, &client_path, V1, &info, &buf[0], c.size_t(n), ts)
			testing.expectf(t, rv == 0, "client read: %s, alert %d", ng.strerror(rv), ng.conn_get_tls_alert(client.conn))
		}
		ts += SECOND / 100
	}
	testing.expect(t, client.is_shaken && server.is_shaken)
	log.info("client", client.keys, "server", server.keys, "params", server.params[:80])
	for e in ([?]^End{&client, &server}) {
		ng.conn_del(e.conn)
		tls_end(&e.tls)
	}
}

@(private="file")
More :: struct {
	TLS_server_method:                  proc "c" () -> rawptr,
	SSL_CTX_free:                       proc "c" (ctx: rawptr),
	SSL_CTX_use_certificate_chain_file: proc "c" (ctx: rawptr, file: cstring) -> c.int,
	SSL_CTX_use_PrivateKey_file:        proc "c" (ctx: rawptr, file: cstring, type: c.int) -> c.int,
	__handle:                           rawptr,
}
@(private="file") more: More

@(private="file")
server_method :: proc() -> rawptr {
	open(&more, "LIBSSL", "", "libssl.3.dylib", "libssl.so.3", "/opt/homebrew/opt/openssl@3/lib/")
	return more.TLS_server_method()
}

@(private="file")
free_ctx :: proc(ctx: rawptr) {
	more.SSL_CTX_free(ctx)
}

@(private="file")
use_certificate :: proc(t: ^testing.T, ctx: rawptr) -> bool {
	dir, err := os.make_directory_temp("", "runik-quic-cert-*", context.temp_allocator)
	if err != nil {
		return false
	}
	defer os.remove_all(dir)
	crt := fmt.tprintf("%s/server.crt", dir)
	key := fmt.tprintf("%s/server.key", dir)
	state, stdout, stderr, perr := os.process_exec({command = {"openssl", "req", "-x509", "-newkey", "rsa:2048", "-nodes", "-days", "1", "-subj", "/CN=localhost", "-keyout", key, "-out", crt}}, context.temp_allocator)
	if !testing.expectf(t, perr == nil && state.exit_code == 0, "openssl failed: %v %s%s", perr, stdout, stderr) {
		return false
	}
	c_crt := strings.clone_to_cstring(crt, context.temp_allocator)
	c_key := strings.clone_to_cstring(key, context.temp_allocator)
	return more.SSL_CTX_use_certificate_chain_file(ctx, c_crt) == 1 && more.SSL_CTX_use_PrivateKey_file(ctx, c_key, 1) == 1
}
