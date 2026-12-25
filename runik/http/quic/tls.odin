package quic

import "base:runtime"

import "core:c"
import "core:crypto"
import "core:crypto/hash"
import "core:crypto/hkdf"
import "core:dynlib"

// The handshake of QUIC with the libssl that HTTPS uses. OpenSSL 3.5 gives a QUIC library what it needs: the bytes of the
// handshake without records, and the secrets. The keys come out of the secrets here, and EVP seals the packets.

@(private)
Dispatch :: struct {
	id:   c.int,
	call: rawptr,
}

@(private)
Openssl :: struct {
	SSL_set_quic_tls_cbs:              proc "c" (s: rawptr, table: [^]Dispatch, arg: rawptr) -> c.int,
	SSL_set_quic_tls_transport_params: proc "c" (s: rawptr, params: [^]u8, n: c.size_t) -> c.int,
	SSL_set_accept_state:              proc "c" (s: rawptr),
	SSL_set_connect_state:             proc "c" (s: rawptr),
	SSL_do_handshake:                  proc "c" (s: rawptr) -> c.int,
	SSL_read:                          proc "c" (s: rawptr, buf: rawptr, n: c.int) -> c.int,
	SSL_get_error:                     proc "c" (s: rawptr, ret: c.int) -> c.int,
	SSL_get_current_cipher:            proc "c" (s: rawptr) -> rawptr,
	SSL_CIPHER_get_protocol_id:        proc "c" (cipher: rawptr) -> u16,
	SSL_ctrl:                          proc "c" (s: rawptr, cmd: c.int, larg: c.long, parg: rawptr) -> c.long,
	SSL_set_ex_data:                   proc "c" (s: rawptr, index: c.int, data: rawptr) -> c.int,
	SSL_free:                          proc "c" (s: rawptr),
	SSL_new:                           proc "c" (ctx: rawptr) -> rawptr,
	SSL_CTX_new:                       proc "c" (method: rawptr) -> rawptr,
	SSL_CTX_set_alpn_protos:           proc "c" (ctx: rawptr, protos: [^]u8, n: c.uint) -> c.int,
	TLS_client_method:                 proc "c" () -> rawptr,
	ERR_clear_error:                   proc "c" (),
	EVP_CIPHER_fetch:                  proc "c" (libctx: rawptr, name, properties: cstring) -> rawptr,
	EVP_CIPHER_CTX_new:                proc "c" () -> rawptr,
	EVP_CIPHER_CTX_free:               proc "c" (x: rawptr),
	EVP_CIPHER_CTX_set_padding:        proc "c" (x: rawptr, pad: c.int) -> c.int,
	EVP_CIPHER_CTX_ctrl:               proc "c" (x: rawptr, type, arg: c.int, ptr: rawptr) -> c.int,
	EVP_EncryptInit_ex:                proc "c" (x, cipher, engine: rawptr, key, iv: [^]u8) -> c.int,
	EVP_EncryptUpdate:                 proc "c" (x: rawptr, out: [^]u8, n: ^c.int, input: [^]u8, len: c.int) -> c.int,
	EVP_EncryptFinal_ex:               proc "c" (x: rawptr, out: [^]u8, n: ^c.int) -> c.int,
	EVP_DecryptInit_ex:                proc "c" (x, cipher, engine: rawptr, key, iv: [^]u8) -> c.int,
	EVP_DecryptUpdate:                 proc "c" (x: rawptr, out: [^]u8, n: ^c.int, input: [^]u8, len: c.int) -> c.int,
	EVP_DecryptFinal_ex:               proc "c" (x: rawptr, out: [^]u8, n: ^c.int) -> c.int,
	__handle:                          dynlib.Library,
}

@(private) o: Openssl

@(private) SSL_CTRL_SET_MIN_PROTO_VERSION :: 123
@(private) TLS1_3                         :: 0x0304
@(private) SSL_ERROR_WANT_READ            :: 2
@(private) SSL_ERROR_WANT_WRITE           :: 3
@(private) EVP_CTRL_AEAD_GET_TAG          :: 0x10
@(private) EVP_CTRL_AEAD_SET_TAG          :: 0x11

TAG :: 16
IV  :: 12

// Suite is what a cipher suite of TLS 1.3 means for the packets.
@(private)
Suite :: struct {
	name, hp_name:          cstring,
	aead, hp:               rawptr, // EVP_CIPHER
	key:                    int,
	hash:                   hash.Algorithm,
	is_chacha:              bool,
	max_seal, max_failures: u64, // RFC 9001, 6.6
}

@(private)
suites := [3]Suite {
	{name = "AES-128-GCM", hp_name = "AES-128-ECB", key = 16, hash = .SHA256, max_seal = 1 << 23, max_failures = 1 << 52},
	{name = "AES-256-GCM", hp_name = "AES-256-ECB", key = 32, hash = .SHA384, max_seal = 1 << 23, max_failures = 1 << 52},
	{name = "ChaCha20-Poly1305", hp_name = "ChaCha20", key = 32, hash = .SHA256, is_chacha = true, max_seal = 1 << 62, max_failures = 1 << 36},
}

@(private)
load_openssl :: proc() -> bool {
	if !open(&o, "LIBSSL", "", "libssl.3.dylib", "libssl.so.3", "/opt/homebrew/opt/openssl@3/lib/") {
		return false
	}
	for &s in suites {
		s.aead = o.EVP_CIPHER_fetch(nil, s.name, nil)
		s.hp = o.EVP_CIPHER_fetch(nil, s.hp_name, nil)
		if s.aead == nil || s.hp == nil {
			return false
		}
	}
	return true
}

// Tls is the handshake of a connection, and the first field of what ngtcp2 gets as its user data.
Tls :: struct {
	conn:      Conn,
	ssl:       rawptr,
	is_client: bool,
	is_done:   bool,
	tx, rx:    Level, // of the last secret in each direction
	refused:   c.int, // why ngtcp2 did not take the transport parameters of the other side
	input:     [Level]Input,
	params:    [256]u8, // OpenSSL reads them when it needs them
}

// What the other side sent in CRYPTO frames, and OpenSSL has not taken yet.
@(private)
Input :: struct {
	data: [dynamic]u8,
	at:   int,
}

// tls_begin gives `t` its SSL, before the first packet. `ssl` belongs to `t` from now on.
tls_begin :: proc(t: ^Tls, conn: Conn, ssl: rawptr, is_client := false) -> bool {
	t.conn, t.ssl, t.is_client = conn, ssl, is_client
	for &input in t.input {
		input.data.allocator = runtime.heap_allocator()
	}
	if o.SSL_set_quic_tls_cbs(ssl, &callbacks[0], t) != 1 {
		return false
	}
	o.SSL_ctrl(ssl, SSL_CTRL_SET_MIN_PROTO_VERSION, TLS1_3, nil)
	o.SSL_set_ex_data(ssl, 0, t) // so that ALPN knows that this one is for h3
	if is_client {
		o.SSL_set_connect_state(ssl)
	} else {
		o.SSL_set_accept_state(ssl)
	}
	return true
}

tls_end :: proc(t: ^Tls) {
	if t.ssl != nil {
		o.SSL_free(t.ssl)
	}
	for &input in t.input {
		delete(input.data)
	}
}

// client_ssl gives an SSL for a client that takes any certificate: for loads and tests only.
client_ssl :: proc() -> rawptr {
	@(static) ctx: rawptr
	if ctx == nil {
		ctx = o.SSL_CTX_new(o.TLS_client_method())
		alpn := [?]u8{2, 'h', '3'}
		o.SSL_CTX_set_alpn_protos(ctx, &alpn[0], len(alpn))
	}
	return o.SSL_new(ctx)
}

// ---- What ngtcp2 calls. `set_callbacks` puts them in place.

set_callbacks :: proc(cb: ^Callbacks) {
	cb.client_initial = rawptr(on_client_initial)
	cb.recv_client_initial = rawptr(on_recv_client_initial)
	cb.recv_retry = rawptr(on_recv_retry)
	cb.recv_crypto_data = rawptr(on_crypto_data)
	cb.encrypt = rawptr(seal)
	cb.decrypt = rawptr(unseal)
	cb.hp_mask = rawptr(mask)
	cb.update_key = rawptr(on_update_key)
	cb.delete_crypto_aead_ctx = rawptr(on_delete)
	cb.delete_crypto_cipher_ctx = rawptr(on_delete)
	cb.get_path_challenge_data = rawptr(on_path_challenge)
	cb.rand = rawptr(on_rand)
}

@(private)
on_client_initial :: proc "c" (conn: Conn, t: ^Tls) -> c.int {
	context = runtime.default_context()
	// For a server that first wants to know whether we are where we say.
	if x, ok := retry_seal(); ok {
		suite := Crypto_Aead{&suites[0], TAG}
		ng.conn_set_retry_aead(conn, &suite, &x)
	}
	if !install_initial(t, conn, ng.conn_get_dcid(conn)) || !set_params(t) {
		return ERR_CALLBACK_FAILURE
	}
	return advance(t)
}

@(private)
on_recv_client_initial :: proc "c" (conn: Conn, dcid: ^Cid, t: ^Tls) -> c.int {
	context = runtime.default_context()
	return 0 if install_initial(t, conn, dcid) else ERR_CALLBACK_FAILURE
}

@(private)
on_recv_retry :: proc "c" (conn: Conn, hd: ^Pkt_Hd, t: ^Tls) -> c.int {
	context = runtime.default_context()
	return 0 if install_initial(t, conn, &hd.scid) else ERR_CALLBACK_FAILURE
}

@(private)
set_params :: proc(t: ^Tls) -> bool {
	n := ng.conn_encode_local_transport_params(t.conn, &t.params[0], len(t.params))
	return n > 0 && o.SSL_set_quic_tls_transport_params(t.ssl, &t.params[0], c.size_t(n)) == 1
}

@(private)
on_crypto_data :: proc "c" (conn: Conn, level: Level, offset: u64, data: [^]u8, n: c.size_t, t: ^Tls) -> c.int {
	context = runtime.default_context()
	if _, err := append(&t.input[level].data, ..data[:n]); err != nil {
		return ERR_CALLBACK_FAILURE
	}
	return advance(t)
}

@(private)
advance :: proc "contextless" (t: ^Tls) -> c.int {
	o.ERR_clear_error()
	if !t.is_done {
		if rv := o.SSL_do_handshake(t.ssl); rv != 1 {
			e := o.SSL_get_error(t.ssl, rv)
			if e == SSL_ERROR_WANT_READ || e == SSL_ERROR_WANT_WRITE {
				return 0
			}
			return t.refused if t.refused != 0 else ERR_CRYPTO
		}
		t.is_done = true
		ng.conn_tls_handshake_completed(t.conn)
	}
	// Tickets for a client. Nothing else is allowed to come now.
	buf: [16]u8
	if rv := o.SSL_read(t.ssl, &buf, len(buf)); rv <= 0 {
		e := o.SSL_get_error(t.ssl, rv)
		return 0 if e == SSL_ERROR_WANT_READ || e == SSL_ERROR_WANT_WRITE else ERR_CRYPTO
	}
	return ERR_CRYPTO
}

@(private)
on_rand :: proc "c" (dest: [^]u8, n: c.size_t, _: rawptr) {
	context = runtime.default_context()
	crypto.rand_bytes(dest[:n])
}

@(private)
on_path_challenge :: proc "c" (_: Conn, data: ^[8]u8, _: rawptr) -> c.int {
	context = runtime.default_context()
	crypto.rand_bytes(data[:])
	return 0
}

@(private)
on_delete :: proc "c" (_: Conn, x: ^Crypto_Handle, _: rawptr) {
	if x.handle != nil {
		o.EVP_CIPHER_CTX_free(x.handle)
	}
}

// ---- What OpenSSL calls

@(private)
callbacks := [7]Dispatch {
	{2001, rawptr(ssl_send)},
	{2002, rawptr(ssl_receive)},
	{2003, rawptr(ssl_release)},
	{2004, rawptr(ssl_secret)},
	{2005, rawptr(ssl_params)},
	{2006, rawptr(ssl_alert)},
	{0, nil},
}

@(private)
ssl_send :: proc "c" (_: rawptr, buf: [^]u8, n: c.size_t, taken: ^c.size_t, t: ^Tls) -> c.int {
	if ng.conn_submit_crypto_data(t.conn, t.tx, buf, n) != 0 {
		return 0
	}
	taken^ = n
	return 1
}

@(private)
ssl_receive :: proc "c" (_: rawptr, buf: ^[^]u8, n: ^c.size_t, t: ^Tls) -> c.int {
	input := &t.input[t.rx]
	buf^ = raw_data(input.data)[input.at:]
	left := len(input.data) - input.at
	n^ = c.size_t(left)
	return 1
}

@(private)
ssl_release :: proc "c" (_: rawptr, n: c.size_t, t: ^Tls) -> c.int {
	input := &t.input[t.rx]
	input.at += int(n)
	if input.at == len(input.data) {
		context = runtime.default_context()
		clear(&input.data)
		input.at = 0
	}
	return 1
}

@(private)
ssl_params :: proc "c" (_: rawptr, params: [^]u8, n: c.size_t, t: ^Tls) -> c.int {
	t.refused = ng.conn_decode_and_set_remote_transport_params(t.conn, params, n)
	return 1 if t.refused == 0 else 0
}

@(private)
ssl_alert :: proc "c" (_: rawptr, alert: u8, t: ^Tls) -> c.int {
	ng.conn_set_tls_alert(t.conn, alert)
	return 1
}

@(private)
ssl_secret :: proc "c" (_: rawptr, protection: u32, direction: c.int, secret: [^]u8, n: c.size_t, t: ^Tls) -> c.int {
	context = runtime.default_context()
	level: Level
	switch protection {
	case 2: level = .Handshake
	case 3: level = .One_Rtt
	case:   return 1 // 0-RTT is off
	}
	suite: ^Suite
	switch o.SSL_CIPHER_get_protocol_id(o.SSL_get_current_cipher(t.ssl)) {
	case 0x1301: suite = &suites[0]
	case 0x1302: suite = &suites[1]
	case 0x1303: suite = &suites[2]
	case:        return 0
	}
	ctx := crypto_ctx(suite)
	ng.conn_set_crypto_ctx(t.conn, &ctx)

	is_write := direction != 0
	k, ok := make_keys(suite, secret[:n], is_write)
	if !ok {
		return 0
	}
	rv: c.int
	switch {
	case level == .Handshake && is_write: rv = ng.conn_install_tx_handshake_key(t.conn, &k.aead, &k.iv[0], IV, &k.hp)
	case level == .Handshake:             rv = ng.conn_install_rx_handshake_key(t.conn, &k.aead, &k.iv[0], IV, &k.hp)
	case is_write:                        rv = ng.conn_install_tx_key(t.conn, secret, n, &k.aead, &k.iv[0], IV, &k.hp)
	case:                                 rv = ng.conn_install_rx_key(t.conn, secret, n, &k.aead, &k.iv[0], IV, &k.hp)
	}
	if rv != 0 {
		on_delete(nil, &k.aead, nil)
		on_delete(nil, &k.hp, nil)
		return 0
	}
	if is_write {
		t.tx = level
		// The library completes the parameters of a server with this key, and OpenSSL sends them next.
		if level == .Handshake && !t.is_client && !set_params(t) {
			return 0
		}
	} else {
		t.rx = level
	}
	return 1
}

// ---- Keys (RFC 9001, 5)

@(private)
crypto_ctx :: proc(s: ^Suite) -> Crypto_Ctx {
	return {aead = {s, TAG}, md = s, hp = s, max_encryption = s.max_seal, max_decryption_failure = s.max_failures}
}

// Keys of one direction.
@(private)
Keys :: struct {
	aead, hp: Crypto_Handle,
	iv:       [IV]u8,
}

// expand_label is HKDF-Expand-Label of TLS 1.3, without a context.
@(private)
expand_label :: proc(algorithm: hash.Algorithm, secret: []u8, label: string, out: []u8) {
	info: [32]u8
	n := 6 + len(label)
	info[1], info[2] = u8(len(out)), u8(n)
	copy(info[3:], "tls13 ")
	copy(info[9:], label)
	hkdf.expand(algorithm, secret, info[:4 + n], out)
}

@(private)
make_keys :: proc(s: ^Suite, secret: []u8, to_seal: bool) -> (k: Keys, ok: bool) {
	hp: [32]u8
	expand_label(s.hash, secret, "quic hp", hp[:s.key])
	k.aead, k.iv = make_aead(s, secret, to_seal) or_return
	k.hp.handle = o.EVP_CIPHER_CTX_new()
	ok = k.hp.handle != nil && o.EVP_EncryptInit_ex(k.hp.handle, s.hp, nil, &hp[0], nil) == 1
	if ok && !s.is_chacha {
		o.EVP_CIPHER_CTX_set_padding(k.hp.handle, 0)
	}
	if !ok {
		on_delete(nil, &k.aead, nil)
		on_delete(nil, &k.hp, nil)
	}
	return
}

@(private)
make_aead :: proc(s: ^Suite, secret: []u8, to_seal: bool) -> (x: Crypto_Handle, iv: [IV]u8, ok: bool) {
	key: [32]u8
	expand_label(s.hash, secret, "quic key", key[:s.key])
	expand_label(s.hash, secret, "quic iv", iv[:])
	x.handle = o.EVP_CIPHER_CTX_new()
	if x.handle == nil {
		return
	}
	init := o.EVP_EncryptInit_ex if to_seal else o.EVP_DecryptInit_ex
	ok = init(x.handle, s.aead, nil, &key[0], nil) == 1
	if !ok {
		on_delete(nil, &x, nil)
	}
	return
}

// initial_secrets are those of the first packets, which anybody can read who has seen the first of all.
@(private)
initial_secrets :: proc(dcid: []u8) -> (client, server: [32]u8) {
	salt := [?]u8{0x38, 0x76, 0x2c, 0xf7, 0xf5, 0x59, 0x34, 0xb3, 0x4d, 0x17, 0x9a, 0xe6, 0xa4, 0xc8, 0x0c, 0xad, 0xcc, 0xbb, 0x7f, 0x0a}
	initial: [32]u8
	hkdf.extract(.SHA256, salt[:], dcid, initial[:])
	expand_label(.SHA256, initial[:], "client in", client[:])
	expand_label(.SHA256, initial[:], "server in", server[:])
	return
}

@(private)
install_initial :: proc(t: ^Tls, conn: Conn, dcid: ^Cid) -> bool {
	client, server := initial_secrets(dcid.data[:dcid.len])
	suite := &suites[0]
	ctx := crypto_ctx(suite)
	ng.conn_set_initial_crypto_ctx(conn, &ctx)
	rx, tx: Keys
	rx = make_keys(suite, server[:] if t.is_client else client[:], false) or_return
	tx = make_keys(suite, client[:] if t.is_client else server[:], true) or_return
	return ng.conn_install_initial_key(conn, &rx.aead, &rx.iv[0], &rx.hp, &tx.aead, &tx.iv[0], &tx.hp, IV) == 0
}

@(private)
on_update_key :: proc "c" (conn: Conn, rx_secret, tx_secret: [^]u8, rx_aead: ^Crypto_Handle, rx_iv: [^]u8, tx_aead: ^Crypto_Handle, tx_iv: [^]u8, current_rx, current_tx: [^]u8, n: c.size_t, t: ^Tls) -> c.int {
	context = runtime.default_context()
	suite := &suites[0]
	switch o.SSL_CIPHER_get_protocol_id(o.SSL_get_current_cipher(t.ssl)) {
	case 0x1302: suite = &suites[1]
	case 0x1303: suite = &suites[2]
	}
	expand_label(suite.hash, current_rx[:n], "quic ku", rx_secret[:n])
	expand_label(suite.hash, current_tx[:n], "quic ku", tx_secret[:n])
	rx, rx_i, rx_ok := make_aead(suite, rx_secret[:n], false)
	tx, tx_i, tx_ok := make_aead(suite, tx_secret[:n], true)
	if !rx_ok || !tx_ok {
		on_delete(nil, &rx, nil)
		on_delete(nil, &tx, nil)
		return ERR_CALLBACK_FAILURE
	}
	rx_aead^, tx_aead^ = rx, tx
	copy(rx_iv[:IV], rx_i[:])
	copy(tx_iv[:IV], tx_i[:])
	return 0
}

// ---- Packets

@(private)
seal :: proc "c" (dest: [^]u8, _: ^Crypto_Aead, x: ^Crypto_Handle, text: [^]u8, n: c.size_t, nonce: [^]u8, _: c.size_t, aad: [^]u8, aad_len: c.size_t) -> c.int {
	x, length := x.handle, c.int(0)
	if o.EVP_EncryptInit_ex(x, nil, nil, nil, nonce) != 1 ||
	   o.EVP_EncryptUpdate(x, nil, &length, aad, c.int(aad_len)) != 1 ||
	   o.EVP_EncryptUpdate(x, dest, &length, text, c.int(n)) != 1 ||
	   o.EVP_EncryptFinal_ex(x, dest[n:], &length) != 1 ||
	   o.EVP_CIPHER_CTX_ctrl(x, EVP_CTRL_AEAD_GET_TAG, TAG, dest[n:]) != 1 {
		return ERR_CALLBACK_FAILURE
	}
	return 0
}

@(private)
unseal :: proc "c" (dest: [^]u8, _: ^Crypto_Aead, x: ^Crypto_Handle, text: [^]u8, sealed: c.size_t, nonce: [^]u8, _: c.size_t, aad: [^]u8, aad_len: c.size_t) -> c.int {
	if sealed < TAG {
		return ERR_DECRYPT
	}
	x, length := x.handle, c.int(0)
	n := sealed - TAG
	if o.EVP_DecryptInit_ex(x, nil, nil, nil, nonce) != 1 ||
	   o.EVP_CIPHER_CTX_ctrl(x, EVP_CTRL_AEAD_SET_TAG, TAG, text[n:]) != 1 ||
	   o.EVP_DecryptUpdate(x, nil, &length, aad, c.int(aad_len)) != 1 ||
	   o.EVP_DecryptUpdate(x, dest, &length, text, c.int(n)) != 1 ||
	   o.EVP_DecryptFinal_ex(x, dest[n:], &length) != 1 {
		return ERR_DECRYPT
	}
	return 0
}

// mask gives the five bytes that hide the number of a packet.
@(private)
mask :: proc "c" (dest: [^]u8, hp, x: ^Crypto_Handle, sample: [^]u8) -> c.int {
	n: c.int
	if (^Suite)(hp.handle).is_chacha {
		zero: [5]u8
		if o.EVP_EncryptInit_ex(x.handle, nil, nil, nil, sample) != 1 || o.EVP_EncryptUpdate(x.handle, dest, &n, &zero[0], 5) != 1 {
			return ERR_CALLBACK_FAILURE
		}
		return 0
	}
	out: [32]u8
	if o.EVP_EncryptUpdate(x.handle, &out[0], &n, sample, 16) != 1 {
		return ERR_CALLBACK_FAILURE
	}
	copy(dest[:5], out[:5])
	return 0
}
