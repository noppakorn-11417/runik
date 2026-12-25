// Package paseto makes and opens tokens of PASETO v4, on core:crypto and with nothing of Runik in it. The
// specification is at https://github.com/paseto-standard/paseto-spec.
//
//	local   sealed with a key. Whoever has no key can neither read nor make one
//	public  signed. Everybody can read it, and only whoever has the secret key can make one
//
// What is in a token is a text to this package. Whoever opens one has to look at the times in it.
package paseto

import "core:crypto"
import "core:crypto/blake2b"
import "core:crypto/chacha20"
import "core:crypto/ed25519"
import "core:encoding/endian"
import "core:strings"

LOCAL :: "v4.local."
PUBLIC :: "v4.public."

// A longer token does not fit into a cookie, and nobody works on one.
LONGEST :: 4000

// A key is for one version and one purpose, so each kind has a type of its own.
Local_Key :: struct {
	bytes: [32]byte,
}
Secret_Key :: struct {
	key: ed25519.Private_Key,
}
Public_Key :: struct {
	key: ed25519.Public_Key,
}

// seal makes a token that only this key opens. Everybody can read the footer, and nobody can change it. `implicit`
// is not in the token, and whoever opens it has to say the same.
seal :: proc(key: ^Local_Key, payload: string, footer := "", implicit := "") -> string {
	nonce: [32]byte
	crypto.rand_bytes(nonce[:])
	return seal_with(key, nonce, payload, footer, implicit)
}

// seal_with is for the test vectors, which say the nonce. Two tokens must never have the same one.
@(private)
seal_with :: proc(key: ^Local_Key, nonce: [32]byte, payload, footer, implicit: string) -> string {
	nonce := nonce
	keys: Keys
	split(&keys, key, nonce[:])
	defer crypto.zero_explicit(&keys, size_of(keys))

	raw := make([]byte, 32 + len(payload) + 32)
	copy(raw, nonce[:])
	sealed := raw[32:][:len(payload)]
	crypt(&keys, sealed, transmute([]byte)payload)
	tag := tag_of(&keys, nonce[:], sealed, transmute([]byte)footer, transmute([]byte)implicit)
	copy(raw[32 + len(payload):], tag[:])
	return put_together(LOCAL, raw, footer)
}

// open gives what is in a token that this key has sealed. It decrypts nothing before the tag is right.
open :: proc(key: ^Local_Key, token: string, implicit := "") -> (payload, footer: string, ok: bool) {
	raw, said := take_apart(token, LOCAL) or_return
	if len(raw) < 64 {
		return
	}
	nonce, sealed, tag := raw[:32], raw[32:len(raw) - 32], raw[len(raw) - 32:]
	keys: Keys
	split(&keys, key, nonce)
	defer crypto.zero_explicit(&keys, size_of(keys))

	expected := tag_of(&keys, nonce, sealed, transmute([]byte)said, transmute([]byte)implicit)
	if crypto.compare_constant_time(expected[:], tag) != 1 {
		return
	}
	crypt(&keys, sealed, sealed)
	return string(sealed), said, true
}

// sign makes a token that everybody can read.
sign :: proc(key: ^Secret_Key, payload: string, footer := "", implicit := "") -> string {
	raw := make([]byte, len(payload) + ed25519.SIGNATURE_SIZE)
	copy(raw, payload)
	ed25519.sign(&key.key, to_sign(raw[:len(payload)], footer, implicit), raw[len(payload):])
	return put_together(PUBLIC, raw, footer)
}

// verify gives what is in a token that was signed with the secret half of this key.
verify :: proc(key: ^Public_Key, token: string, implicit := "") -> (payload, footer: string, ok: bool) {
	raw, said := take_apart(token, PUBLIC) or_return
	if len(raw) < ed25519.SIGNATURE_SIZE {
		return
	}
	message, signature := raw[:len(raw) - ed25519.SIGNATURE_SIZE], raw[len(raw) - ed25519.SIGNATURE_SIZE:]
	if !ed25519.verify(&key.key, to_sign(message, said, implicit), signature) {
		return
	}
	return string(message), said, true
}

// footer_of reads the footer before the token is open. It is only good for picking a key: anybody could have
// written it.
footer_of :: proc(token: string) -> (footer: string, ok: bool) {
	if len(token) > LONGEST || strings.count(token, ".") != 3 {
		return
	}
	return string(from_base64(token[strings.last_index_byte(token, '.') + 1:]) or_return), true
}

// read_key reads a key as PASERK writes it: k4.local. and 32 bytes.
read_key :: proc(text: string) -> (key: Local_Key, ok: bool) {
	if !strings.has_prefix(text, "k4.local.") {
		return
	}
	bytes := from_base64(text[len("k4.local."):]) or_return
	if len(bytes) != 32 {
		return
	}
	copy(key.bytes[:], bytes)
	return key, true
}

write_key :: proc(key: ^Local_Key) -> string {
	b := strings.builder_make()
	strings.write_string(&b, "k4.local.")
	to_base64(&b, key.bytes[:])
	return strings.to_string(b)
}

// id_of names a key without giving it away, for the footer.
id_of :: proc(key: ^Local_Key) -> string {
	ID :: "k4.lid."
	ctx: blake2b.Context
	blake2b.init(&ctx, 33)
	blake2b.update(&ctx, transmute([]byte)string(ID))
	blake2b.update(&ctx, transmute([]byte)write_key(key))
	hash: [33]byte
	blake2b.final(&ctx, hash[:])
	b := strings.builder_make()
	strings.write_string(&b, ID)
	to_base64(&b, hash[:])
	return strings.to_string(b)
}

// Keys are what a token makes of its key and its nonce.
@(private)
Keys :: struct {
	crypt: [56]byte, // 32 of a key for XChaCha20 and 24 of a nonce
	tag:   [32]byte,
}

@(private)
split :: proc(keys: ^Keys, key: ^Local_Key, nonce: []byte) {
	half :: proc(key: ^Local_Key, purpose: string, nonce, out: []byte) {
		ctx: blake2b.Context
		blake2b.init_mac(&ctx, key.bytes[:], len(out))
		blake2b.update(&ctx, transmute([]byte)purpose)
		blake2b.update(&ctx, nonce)
		blake2b.final(&ctx, out)
	}
	half(key, "paseto-encryption-key", nonce, keys.crypt[:])
	half(key, "paseto-auth-key-for-aead", nonce, keys.tag[:])
}

@(private)
crypt :: proc(keys: ^Keys, out, data: []byte) {
	ctx: chacha20.Context
	chacha20.init(&ctx, keys.crypt[:32], keys.crypt[32:])
	defer chacha20.reset(&ctx)
	chacha20.xor_bytes(&ctx, out, data)
}

// The tag and the signature are over all parts, each with its length before it, so that nothing can be moved from
// one part into the next. The specification calls this PAE.
@(private)
tag_of :: proc(keys: ^Keys, nonce, sealed, footer, implicit: []byte) -> (tag: [32]byte) {
	number :: proc(ctx: ^blake2b.Context, n: int) {
		bytes: [8]byte
		endian.unchecked_put_u64le(bytes[:], u64(n))
		blake2b.update(ctx, bytes[:])
	}
	ctx: blake2b.Context
	blake2b.init_mac(&ctx, keys.tag[:], len(tag))
	parts := [?][]byte{transmute([]byte)string(LOCAL), nonce, sealed, footer, implicit}
	number(&ctx, len(parts))
	for part in parts {
		number(&ctx, len(part))
		blake2b.update(&ctx, part)
	}
	blake2b.final(&ctx, tag[:])
	return
}

@(private)
to_sign :: proc(message: []byte, footer, implicit: string) -> []byte {
	number :: proc(out: ^[dynamic]byte, n: int) {
		bytes: [8]byte
		endian.unchecked_put_u64le(bytes[:], u64(n))
		append(out, ..bytes[:])
	}
	parts := [?][]byte{transmute([]byte)string(PUBLIC), message, transmute([]byte)footer, transmute([]byte)implicit}
	out: [dynamic]byte
	number(&out, len(parts))
	for part in parts {
		number(&out, len(part))
		append(&out, ..part)
	}
	return out[:]
}

@(private)
put_together :: proc(header: string, raw: []byte, footer: string) -> string {
	b := strings.builder_make(0, len(header) + (len(raw) + len(footer)) * 4 / 3 + 8)
	strings.write_string(&b, header)
	to_base64(&b, raw)
	if footer != "" {
		strings.write_byte(&b, '.')
		to_base64(&b, transmute([]byte)footer)
	}
	return strings.to_string(b)
}

@(private)
take_apart :: proc(token, header: string) -> (raw: []byte, footer: string, ok: bool) {
	if len(token) > LONGEST || !strings.has_prefix(token, header) {
		return
	}
	body, dot, rest := strings.partition(token[len(header):], ".")
	if dot != "" && rest == "" {
		return
	}
	raw = from_base64(body) or_return
	return raw, string(from_base64(rest) or_return), true
}

// Base64 for URLs, without `=` at the end. There is one way to write any bytes, and every other one is refused:
// otherwise two texts would be the same token.
@(private)
to_base64 :: proc(b: ^strings.Builder, data: []byte) {
	LETTERS := "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_"
	held, bits: u32
	for c in data {
		held = held << 8 | u32(c)
		bits += 8
		for bits >= 6 {
			bits -= 6
			strings.write_byte(b, LETTERS[held >> bits & 63])
		}
	}
	if bits > 0 {
		strings.write_byte(b, LETTERS[held << (6 - bits) & 63])
	}
}

@(private)
from_base64 :: proc(text: string) -> (data: []byte, ok: bool) {
	if len(text) % 4 == 1 {
		return
	}
	data = make([]byte, len(text) * 3 / 4)
	held, bits: u32
	at := 0
	for c in transmute([]byte)text {
		value: u32
		switch c {
		case 'A' ..= 'Z':
			value = u32(c - 'A')
		case 'a' ..= 'z':
			value = u32(c - 'a') + 26
		case '0' ..= '9':
			value = u32(c - '0') + 52
		case '-':
			value = 62
		case '_':
			value = 63
		case:
			return nil, false
		}
		held = held << 6 | value
		bits += 6
		if bits >= 8 {
			bits -= 8
			data[at] = byte(held >> bits)
			at += 1
		}
	}
	return data, held & (1 << bits - 1) == 0
}
