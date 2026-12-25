package quic

import "base:intrinsics"

import "core:c"
import "core:crypto"
import "core:crypto/aead"

// Retry (RFC 9000, 8.1). When many handshakes are open, a client first has to show that what we send reaches it, before
// it costs more than a packet. We remember nothing meanwhile: the token holds the id that the client made up, and the time.

Retry_Key :: distinct [32]u8

TOKEN_BYTES :: 1 + 12 + 8 + 21 + 16
@(private) TOKEN_MAGIC :: 0xb6
@(private) TOKEN_TIME  :: 10 * SECOND

// write_retry writes the packet that asks the client to come again. `id` is the one that it has to come back with.
write_retry :: proc(dest: []u8, hd: ^Pkt_Hd, id: ^Cid, from: ^Sockaddr, key: ^Retry_Key, ts: u64) -> int {
	token: [TOKEN_BYTES]u8
	token[0] = TOKEN_MAGIC
	crypto.rand_bytes(token[1:13])
	text: [29]u8
	intrinsics.unaligned_store((^u64)(&text[0]), ts)
	text[8] = u8(hd.dcid.len)
	copy(text[9:], hd.dcid.data[:hd.dcid.len])
	aad := token_aad(from, id.data[:id.len])
	aead.seal_oneshot(.CHACHA20POLY1305, token[13:42], token[42:], key[:], token[1:13], aad[:], text[:])

	x, ok := retry_seal()
	defer on_delete(nil, &x, nil)
	if !ok {
		return 0
	}
	suite := Crypto_Aead{&suites[0], TAG}
	return ng.pkt_write_retry(raw_data(dest), len(dest), hd.version, &hd.scid, id, &hd.dcid, &token[0], len(token), rawptr(seal), &suite, &x)
}

// retry_seal is what makes the tag over the packet. It proves nothing but that the packet is whole: its key is in the RFC.
@(private)
retry_seal :: proc() -> (x: Crypto_Handle, ok: bool) {
	RETRY_SECRET := [16]u8{0xbe, 0x0c, 0x69, 0x0b, 0x9f, 0x66, 0x57, 0x5a, 0x1d, 0x76, 0x6b, 0x54, 0xe3, 0x68, 0xc8, 0x4e}
	x.handle = o.EVP_CIPHER_CTX_new()
	return x, x.handle != nil && o.EVP_EncryptInit_ex(x.handle, suites[0].aead, nil, &RETRY_SECRET[0], nil) == 1
}

// read_retry gives the id that the client made up first, when its token is one of ours for this address.
read_retry :: proc(hd: ^Pkt_Hd, from: ^Sockaddr, key: ^Retry_Key, ts: u64) -> (first: Cid, ok: bool) {
	if hd.token_len != TOKEN_BYTES || hd.token[0] != TOKEN_MAGIC {
		return
	}
	token := hd.token[:TOKEN_BYTES]
	text: [29]u8
	aad := token_aad(from, hd.dcid.data[:hd.dcid.len])
	aead.open_oneshot(.CHACHA20POLY1305, text[:], key[:], token[1:13], aad[:], token[13:42], token[42:]) or_return
	made := intrinsics.unaligned_load((^u64)(&text[0]))
	if made > ts || ts - made > TOKEN_TIME || text[8] > 20 {
		return
	}
	first.len = c.size_t(text[8])
	copy(first.data[:first.len], text[9:])
	return first, true
}

@(private)
token_aad :: proc(from: ^Sockaddr, id: []u8) -> (aad: [48]u8) {
	copy(aad[:28], from.data[:min(from.len, 28)])
	copy(aad[28:], id)
	return
}
