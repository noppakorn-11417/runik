// Package quic is what a trial of HTTP/3 needs besides the server: the parts of libngtcp2 and libnghttp3 that are used,
// the handshake and the keys from OpenSSL, and packets in batches.
//
// The layouts are the oldest that the libraries know (version 1 of each struct), so that this works with ngtcp2 1.11 of
// Debian 13 as well as with 1.23. h3lab/sizes.c prints the same numbers from the C headers.
package quic

import "core:c"
import "core:dynlib"
import "core:os"
import "core:sync"

Conn :: distinct rawptr // ngtcp2_conn

Cid :: struct {
	len:  c.size_t,
	data: [20]u8,
}

Vec :: struct {
	base: [^]u8,
	len:  c.size_t,
}

Addr :: struct {
	addr: rawptr,
	len:  u32,
}

Path :: struct {
	local, remote: Addr,
	user_data:     rawptr,
}

Pkt_Info :: struct #align (8) {
	ecn: u8,
}

Pkt_Hd :: struct {
	dcid, scid: Cid,
	pkt_num:    i64,
	token:      [^]u8,
	token_len:  c.size_t,
	pkt_num_len, len: c.size_t,
	version:    u32,
	type:       u8,
	flags:      u8,
}

Version_Cid :: struct {
	version:  u32,
	dcid:     [^]u8,
	dcid_len: c.size_t,
	scid:     [^]u8,
	scid_len: c.size_t,
}

Transport_Params :: struct {
	preferred_addr:                      [12]u64,
	original_dcid:                       Cid,
	initial_scid:                        Cid,
	retry_scid:                          Cid,
	initial_max_stream_data_bidi_local:  u64,
	initial_max_stream_data_bidi_remote: u64,
	initial_max_stream_data_uni:         u64,
	initial_max_data:                    u64,
	initial_max_streams_bidi:            u64,
	initial_max_streams_uni:             u64,
	max_idle_timeout:                    u64,
	max_udp_payload_size:                u64,
	active_connection_id_limit:          u64,
	ack_delay_exponent:                  u64,
	max_ack_delay:                       u64,
	max_datagram_frame_size:             u64,
	stateless_reset_token_present:       u8,
	disable_active_migration:            u8,
	original_dcid_present:               u8,
	initial_scid_present:                u8,
	retry_scid_present:                  u8,
	preferred_addr_present:              u8,
	stateless_reset_token:               [16]u8,
	grease_quic_bit:                     u8,
	version_info:                        struct {
		chosen: u32,
		available: [^]u8,
		available_len: c.size_t,
	},
	version_info_present:                u8,
}

Settings :: struct {
	qlog_write:                     rawptr,
	cc_algo:                        c.int,
	initial_ts:                     u64,
	initial_rtt:                    u64,
	log_printf:                     rawptr,
	max_tx_udp_payload_size:        c.size_t,
	token:                          [^]u8,
	token_len:                      c.size_t,
	token_type:                     c.int,
	rand_ctx:                       rawptr,
	max_window:                     u64,
	max_stream_window:              u64,
	ack_thresh:                     c.size_t,
	no_tx_udp_payload_size_shaping: u8,
	handshake_timeout:              u64,
	preferred_versions:             [^]u32,
	preferred_versions_len:         c.size_t,
	available_versions:             [^]u32,
	available_versions_len:         c.size_t,
	original_version:               u32,
	no_pmtud:                       u8,
	initial_pkt_num:                u32,
}

Callbacks :: struct {
	client_initial:                 rawptr,
	recv_client_initial:            rawptr,
	recv_crypto_data:               rawptr,
	handshake_completed:            rawptr,
	recv_version_negotiation:       rawptr,
	encrypt:                        rawptr,
	decrypt:                        rawptr,
	hp_mask:                        rawptr,
	recv_stream_data:               rawptr,
	acked_stream_data_offset:       rawptr,
	stream_open:                    rawptr,
	stream_close:                   rawptr,
	recv_stateless_reset:           rawptr,
	recv_retry:                     rawptr,
	extend_max_local_streams_bidi:  rawptr,
	extend_max_local_streams_uni:   rawptr,
	rand:                           rawptr,
	get_new_connection_id:          rawptr,
	remove_connection_id:           rawptr,
	update_key:                     rawptr,
	path_validation:                rawptr,
	select_preferred_addr:          rawptr,
	stream_reset:                   rawptr,
	extend_max_remote_streams_bidi: rawptr,
	extend_max_remote_streams_uni:  rawptr,
	extend_max_stream_data:         rawptr,
	dcid_status:                    rawptr,
	handshake_confirmed:            rawptr,
	recv_new_token:                 rawptr,
	delete_crypto_aead_ctx:         rawptr,
	delete_crypto_cipher_ctx:       rawptr,
	recv_datagram:                  rawptr,
	ack_datagram:                   rawptr,
	lost_datagram:                  rawptr,
	get_path_challenge_data:        rawptr,
	stream_stop_sending:            rawptr,
	version_negotiation:            rawptr,
	recv_rx_key:                    rawptr,
	recv_tx_key:                    rawptr,
	tls_early_data_rejected:        rawptr,
}

Crypto_Aead :: struct {
	handle:       rawptr,
	max_overhead: c.size_t,
}

Crypto_Ctx :: struct {
	aead:                   Crypto_Aead,
	md:                     rawptr,
	hp:                     rawptr,
	max_encryption:         u64,
	max_decryption_failure: u64,
}

// ngtcp2_crypto_aead_ctx, ngtcp2_crypto_cipher_ctx
Crypto_Handle :: struct {
	handle: rawptr,
}

Ccerr :: struct {
	type:       c.int,
	error_code: u64,
	frame_type: u64,
	reason:     [^]u8,
	reason_len: c.size_t,
}

#assert(size_of(Cid) == 32 && offset_of(Cid, data) == 8)
#assert(size_of(Vec) == 16)
#assert(size_of(Path) == 40 && offset_of(Path, remote) == 16)
#assert(size_of(Pkt_Info) == 8)
#assert(size_of(Pkt_Hd) == 112 && offset_of(Pkt_Hd, scid) == 32 && offset_of(Pkt_Hd, pkt_num) == 64 && offset_of(Pkt_Hd, token) == 72 && offset_of(Pkt_Hd, version) == 104 && offset_of(Pkt_Hd, type) == 108 && offset_of(Pkt_Hd, flags) == 109)
#assert(size_of(Version_Cid) == 40 && offset_of(Version_Cid, dcid) == 8 && offset_of(Version_Cid, scid_len) == 32)
#assert(size_of(Transport_Params) == 344 && offset_of(Transport_Params, original_dcid) == 96 && offset_of(Transport_Params, initial_max_stream_data_bidi_local) == 192 && offset_of(Transport_Params, initial_max_streams_bidi) == 224 && offset_of(Transport_Params, max_idle_timeout) == 240 && offset_of(Transport_Params, max_ack_delay) == 272 && offset_of(Transport_Params, stateless_reset_token_present) == 288 && offset_of(Transport_Params, original_dcid_present) == 290 && offset_of(Transport_Params, stateless_reset_token) == 294 && offset_of(Transport_Params, grease_quic_bit) == 310 && offset_of(Transport_Params, version_info) == 312 && offset_of(Transport_Params, version_info_present) == 336)
#assert(size_of(Settings) == 168 && offset_of(Settings, initial_ts) == 16 && offset_of(Settings, max_tx_udp_payload_size) == 40 && offset_of(Settings, token) == 48 && offset_of(Settings, max_window) == 80 && offset_of(Settings, ack_thresh) == 96 && offset_of(Settings, handshake_timeout) == 112 && offset_of(Settings, original_version) == 152 && offset_of(Settings, no_pmtud) == 156 && offset_of(Settings, initial_pkt_num) == 160)
#assert(size_of(Callbacks) == 320 && offset_of(Callbacks, encrypt) == 40 && offset_of(Callbacks, recv_stream_data) == 64 && offset_of(Callbacks, rand) == 128 && offset_of(Callbacks, update_key) == 152 && offset_of(Callbacks, stream_reset) == 176 && offset_of(Callbacks, extend_max_stream_data) == 200 && offset_of(Callbacks, delete_crypto_aead_ctx) == 232 && offset_of(Callbacks, get_path_challenge_data) == 272 && offset_of(Callbacks, recv_tx_key) == 304)
#assert(size_of(Crypto_Ctx) == 48 && offset_of(Crypto_Ctx, hp) == 24 && offset_of(Crypto_Ctx, max_encryption) == 32)
#assert(size_of(Ccerr) == 40 && offset_of(Ccerr, error_code) == 8 && offset_of(Ccerr, reason) == 24)

V1        :: 1 // of every struct above, and the version of QUIC
FLAG_MORE :: 0x01
FLAG_FIN  :: 0x02

STREAM_DATA_FIN       :: 0x01
STREAM_CLOSE_CODE_SET :: 0x01

ERR_STREAM_DATA_BLOCKED :: -208
ERR_CRYPTO              :: -213
ERR_DECRYPT             :: -218
ERR_STREAM_SHUT_WR      :: -219
ERR_STREAM_NOT_FOUND    :: -220
ERR_CLOSING             :: -223
ERR_DRAINING            :: -224
ERR_WRITE_MORE          :: -230
ERR_RETRY               :: -231
ERR_DROP_CONN           :: -232
ERR_VERSION_NEGOTIATION :: -235
ERR_HANDSHAKE_TIMEOUT   :: -236
ERR_IDLE_CLOSE          :: -238
ERR_CALLBACK_FAILURE    :: -502

MIN_PAYLOAD :: 1200
NEVER       :: max(u64)
SECOND      :: u64(1e9)

Level :: enum c.int {
	Initial,
	Handshake,
	One_Rtt,
	Zero_Rtt,
}

Ngtcp2 :: struct {
	accept:                                     proc "c" (hd: ^Pkt_Hd, pkt: [^]u8, n: c.size_t) -> c.int,
	pkt_decode_version_cid:                     proc "c" (vc: ^Version_Cid, data: [^]u8, n, short_dcid_len: c.size_t) -> c.int,
	pkt_write_version_negotiation:              proc "c" (dest: [^]u8, n: c.size_t, random: u8, dcid: [^]u8, dcid_len: c.size_t, scid: [^]u8, scid_len: c.size_t, sv: [^]u32, nsv: c.size_t) -> int,
	conn_set_retry_aead:                        proc "c" (conn: Conn, aead: ^Crypto_Aead, x: ^Crypto_Handle),
	pkt_write_retry:                            proc "c" (dest: [^]u8, n: c.size_t, version: u32, dcid, scid, odcid: ^Cid, token: [^]u8, token_len: c.size_t, encrypt: rawptr, aead: ^Crypto_Aead, x: ^Crypto_Handle) -> int,
	settings_default_versioned:                 proc "c" (version: c.int, s: ^Settings),
	transport_params_default_versioned:         proc "c" (version: c.int, p: ^Transport_Params),
	conn_server_new_versioned:                  proc "c" (conn: ^Conn, dcid, scid: ^Cid, path: ^Path, version: u32, cv: c.int, callbacks: ^Callbacks, sv: c.int, settings: ^Settings, pv: c.int, params: ^Transport_Params, mem, user_data: rawptr) -> c.int,
	conn_client_new_versioned:                  proc "c" (conn: ^Conn, dcid, scid: ^Cid, path: ^Path, version: u32, cv: c.int, callbacks: ^Callbacks, sv: c.int, settings: ^Settings, pv: c.int, params: ^Transport_Params, mem, user_data: rawptr) -> c.int,
	conn_del:                                   proc "c" (conn: Conn),
	conn_read_pkt_versioned:                    proc "c" (conn: Conn, path: ^Path, pv: c.int, pi: ^Pkt_Info, pkt: [^]u8, n: c.size_t, ts: u64) -> c.int,
	conn_writev_stream_versioned:               proc "c" (conn: Conn, path: ^Path, pv: c.int, pi: ^Pkt_Info, dest: [^]u8, n: c.size_t, taken: ^int, flags: u32, stream_id: i64, vecs: [^]Vec, count: c.size_t, ts: u64) -> int,
	conn_write_connection_close_versioned:      proc "c" (conn: Conn, path: ^Path, pv: c.int, pi: ^Pkt_Info, dest: [^]u8, n: c.size_t, ccerr: ^Ccerr, ts: u64) -> int,
	conn_get_expiry:                            proc "c" (conn: Conn) -> u64,
	conn_handle_expiry:                         proc "c" (conn: Conn, ts: u64) -> c.int,
	conn_update_pkt_tx_time:                    proc "c" (conn: Conn, ts: u64),
	conn_get_pto:                               proc "c" (conn: Conn) -> u64,
	conn_get_send_quantum:                      proc "c" (conn: Conn) -> c.size_t,
	conn_get_path_max_tx_udp_payload_size:      proc "c" (conn: Conn) -> c.size_t,
	conn_get_max_tx_udp_payload_size:           proc "c" (conn: Conn) -> c.size_t,
	conn_open_uni_stream:                       proc "c" (conn: Conn, id: ^i64, user_data: rawptr) -> c.int,
	conn_open_bidi_stream:                      proc "c" (conn: Conn, id: ^i64, user_data: rawptr) -> c.int,
	conn_extend_max_stream_offset:              proc "c" (conn: Conn, id: i64, n: u64) -> c.int,
	conn_extend_max_offset:                     proc "c" (conn: Conn, n: u64),
	conn_extend_max_streams_bidi:               proc "c" (conn: Conn, n: c.size_t),
	conn_shutdown_stream_read:                  proc "c" (conn: Conn, flags: u32, id: i64, code: u64) -> c.int,
	conn_shutdown_stream_write:                 proc "c" (conn: Conn, flags: u32, id: i64, code: u64) -> c.int,
	conn_get_max_data_left:                     proc "c" (conn: Conn) -> u64,
	conn_get_dcid:                              proc "c" (conn: Conn) -> ^Cid,
	conn_get_handshake_completed:               proc "c" (conn: Conn) -> c.int,
	conn_initiate_immediate_migration:          proc "c" (conn: Conn, path: ^Path, ts: u64) -> c.int,
	conn_get_tls_alert:                         proc "c" (conn: Conn) -> u8,
	conn_get_ccerr:                             proc "c" (conn: Conn) -> ^Ccerr,
	conn_set_tls_alert:                         proc "c" (conn: Conn, alert: u8),
	conn_set_initial_crypto_ctx:                proc "c" (conn: Conn, ctx: ^Crypto_Ctx),
	conn_set_crypto_ctx:                        proc "c" (conn: Conn, ctx: ^Crypto_Ctx),
	conn_install_initial_key:                   proc "c" (conn: Conn, rx_aead: ^Crypto_Handle, rx_iv: [^]u8, rx_hp: ^Crypto_Handle, tx_aead: ^Crypto_Handle, tx_iv: [^]u8, tx_hp: ^Crypto_Handle, iv_len: c.size_t) -> c.int,
	conn_install_rx_handshake_key:              proc "c" (conn: Conn, aead: ^Crypto_Handle, iv: [^]u8, iv_len: c.size_t, hp: ^Crypto_Handle) -> c.int,
	conn_install_tx_handshake_key:              proc "c" (conn: Conn, aead: ^Crypto_Handle, iv: [^]u8, iv_len: c.size_t, hp: ^Crypto_Handle) -> c.int,
	conn_install_rx_key:                        proc "c" (conn: Conn, secret: [^]u8, secret_len: c.size_t, aead: ^Crypto_Handle, iv: [^]u8, iv_len: c.size_t, hp: ^Crypto_Handle) -> c.int,
	conn_install_tx_key:                        proc "c" (conn: Conn, secret: [^]u8, secret_len: c.size_t, aead: ^Crypto_Handle, iv: [^]u8, iv_len: c.size_t, hp: ^Crypto_Handle) -> c.int,
	conn_submit_crypto_data:                    proc "c" (conn: Conn, level: Level, data: [^]u8, n: c.size_t) -> c.int,
	conn_decode_and_set_remote_transport_params: proc "c" (conn: Conn, data: [^]u8, n: c.size_t) -> c.int,
	conn_encode_local_transport_params:         proc "c" (conn: Conn, dest: [^]u8, n: c.size_t) -> int,
	conn_tls_handshake_completed:               proc "c" (conn: Conn),
	ccerr_default:                              proc "c" (e: ^Ccerr),
	ccerr_set_liberr:                           proc "c" (e: ^Ccerr, liberr: c.int, reason: [^]u8, n: c.size_t),
	ccerr_set_tls_alert:                        proc "c" (e: ^Ccerr, alert: u8, reason: [^]u8, n: c.size_t),
	ccerr_set_application_error:                proc "c" (e: ^Ccerr, code: u64, reason: [^]u8, n: c.size_t),
	err_is_fatal:                               proc "c" (liberr: c.int) -> c.int,
	strerror:                                   proc "c" (liberr: c.int) -> cstring,
	__handle:                                   dynlib.Library,
}

// ---- nghttp3

H3 :: distinct rawptr // nghttp3_conn

// nghttp3_nv, which nghttp2_nv is too
Name_Value :: struct {
	name, value:         [^]u8,
	name_len, value_len: c.size_t,
	flags:               u8,
}

H3_Settings :: struct {
	max_field_section_size:           u64,
	qpack_max_dtable_capacity:        c.size_t,
	qpack_encoder_max_dtable_capacity: c.size_t,
	qpack_blocked_streams:            c.size_t,
	enable_connect_protocol:          u8,
	h3_datagram:                      u8,
}

H3_Callbacks :: struct {
	acked_stream_data: rawptr,
	stream_close:      rawptr,
	recv_data:         rawptr,
	deferred_consume:  rawptr,
	begin_headers:     rawptr,
	recv_header:       rawptr,
	end_headers:       rawptr,
	begin_trailers:    rawptr,
	recv_trailer:      rawptr,
	end_trailers:      rawptr,
	stop_sending:      rawptr,
	end_stream:        rawptr,
	reset_stream:      rawptr,
	shutdown:          rawptr,
	recv_settings:     rawptr,
}

H3_Data_Reader :: struct {
	read_data: rawptr,
}

#assert(size_of(Name_Value) == 40 && offset_of(Name_Value, flags) == 32)
#assert(size_of(H3_Settings) == 40 && offset_of(H3_Settings, qpack_blocked_streams) == 24 && offset_of(H3_Settings, h3_datagram) == 33)
#assert(size_of(H3_Callbacks) == 120 && offset_of(H3_Callbacks, recv_header) == 40 && offset_of(H3_Callbacks, end_stream) == 88 && offset_of(H3_Callbacks, recv_settings) == 112)

H3_FLAG_EOF          :: 0x01
H3_NO_ERROR          :: 0x100
H3_INTERNAL_ERROR    :: 0x102
H3_FRAME_ERROR       :: 0x106
H3_EXCESSIVE_LOAD    :: 0x107
H3_ID_ERROR          :: 0x108
H3_SETTINGS_ERROR    :: 0x109
H3_REQUEST_REJECTED  :: 0x10b
H3_REQUEST_CANCELLED :: 0x10c
H3_ERR_WOULDBLOCK    :: -103
H3_ERR_STREAM_NOT_FOUND :: -601
H3_ERR_CALLBACK      :: -902

Nghttp3 :: struct {
	settings_default_versioned:      proc "c" (version: c.int, s: ^H3_Settings),
	conn_server_new_versioned:       proc "c" (h: ^H3, cv: c.int, callbacks: ^H3_Callbacks, sv: c.int, settings: ^H3_Settings, mem, user_data: rawptr) -> c.int,
	conn_client_new_versioned:       proc "c" (h: ^H3, cv: c.int, callbacks: ^H3_Callbacks, sv: c.int, settings: ^H3_Settings, mem, user_data: rawptr) -> c.int,
	conn_del:                        proc "c" (h: H3),
	conn_bind_control_stream:        proc "c" (h: H3, id: i64) -> c.int,
	conn_bind_qpack_streams:         proc "c" (h: H3, encoder, decoder: i64) -> c.int,
	conn_read_stream:                proc "c" (h: H3, id: i64, data: [^]u8, n: c.size_t, fin: c.int) -> int,
	conn_writev_stream:              proc "c" (h: H3, id: ^i64, fin: ^c.int, vecs: [^]Vec, count: c.size_t) -> int,
	conn_add_write_offset:           proc "c" (h: H3, id: i64, n: c.size_t) -> c.int,
	conn_add_ack_offset:             proc "c" (h: H3, id: i64, n: u64) -> c.int,
	conn_block_stream:               proc "c" (h: H3, id: i64),
	conn_unblock_stream:             proc "c" (h: H3, id: i64) -> c.int,
	conn_close_stream:               proc "c" (h: H3, id: i64, code: u64) -> c.int,
	conn_shutdown_stream_read:       proc "c" (h: H3, id: i64) -> c.int,
	conn_shutdown_stream_write:      proc "c" (h: H3, id: i64),
	conn_submit_response:            proc "c" (h: H3, id: i64, nva: [^]Name_Value, n: c.size_t, dr: ^H3_Data_Reader) -> c.int,
	conn_submit_request:             proc "c" (h: H3, id: i64, nva: [^]Name_Value, n: c.size_t, dr: ^H3_Data_Reader, user_data: rawptr) -> c.int,
	conn_submit_shutdown_notice:     proc "c" (h: H3) -> c.int,
	conn_shutdown:                   proc "c" (h: H3) -> c.int,
	conn_is_drained:                 proc "c" (h: H3) -> c.int,
	conn_resume_stream:              proc "c" (h: H3, id: i64) -> c.int,
	conn_set_stream_user_data:       proc "c" (h: H3, id: i64, user_data: rawptr) -> c.int,
	conn_set_max_client_streams_bidi: proc "c" (h: H3, n: u64),
	rcbuf_get_buf:                   proc "c" (buf: rawptr) -> Vec,
	err_infer_quic_app_error_code:   proc "c" (liberr: c.int) -> u64,
	__handle:                        dynlib.Library,
}

ng: Ngtcp2
h3: Nghttp3
@(private="file") once: sync.Once
@(private="file") is_loaded: bool

// load says whether both libraries and an OpenSSL that knows QUIC are there.
load :: proc() -> bool {
	sync.once_do(&once, proc() {
		is_loaded = open(&ng, "LIBNGTCP2", "ngtcp2_", "libngtcp2.16.dylib", "libngtcp2.so.16", "/opt/homebrew/opt/libngtcp2/lib/") &&
			open(&h3, "LIBNGHTTP3", "nghttp3_", "libnghttp3.9.dylib", "libnghttp3.so.9", "/opt/homebrew/opt/libnghttp3/lib/") &&
			load_openssl()
	})
	return is_loaded
}

// open fills `table` with the symbols of a library. All of them have to be there.
// If `variable` is set in the environment, only that path is tried.
@(private)
open :: proc(table: ^$T, variable, prefix, darwin, linux, homebrew: string) -> bool {
	name := darwin when ODIN_OS == .Darwin else linux
	brew: [256]u8
	n := copy(brew[:], homebrew)
	n += copy(brew[n:], name)
	env := os.get_env(variable, context.temp_allocator)
	env_only := [?]string{env}
	defaults := [?]string{name, string(brew[:n])}
	paths := env_only[:] if env != "" else defaults[:]
	for path in paths {
		if path == "" {
			continue
		}
		if _, ok := dynlib.initialize_symbols(table, path, prefix); !ok {
			continue
		}
		complete := true
		for symbol in ([^]rawptr)(table)[:size_of(T) / size_of(rawptr) - 1] {
			complete &&= symbol != nil
		}
		if complete {
			return true
		}
	}
	return false
}
