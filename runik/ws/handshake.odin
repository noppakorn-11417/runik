package ws

import "core:crypto/legacy/sha1"
import "core:encoding/base64"

// The value of `Sec-WebSocket-Accept` for a `Sec-WebSocket-Key`. False when that is no key: 16 bytes in base64.
accept_key :: proc(key: string, out: ^[28]u8) -> bool {
	if len(key) != 24 || key[22:] != "==" {
		return false
	}
	nonce: [16]u8
	if decoded, err := base64.decode_into_buf(nonce[:], key); err != nil || len(decoded) != len(nonce) {
		return false
	}
	ctx: sha1.Context
	sha1.init(&ctx)
	sha1.update(&ctx, transmute([]u8)key)
	sha1.update(&ctx, transmute([]u8)string("258EAFA5-E914-47DA-95CA-C5AB0DC85B11"))
	digest: [sha1.DIGEST_SIZE]u8
	sha1.final(&ctx, digest[:])
	_, err := base64.encode_into_buf(out[:], digest[:])
	return err == nil
}
