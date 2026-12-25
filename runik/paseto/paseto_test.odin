package paseto

import "core:crypto/ed25519"
import "core:encoding/hex"
import "core:encoding/json"
import "core:fmt"
import "core:strings"
import "core:testing"

@(private = "file")
Vector :: struct {
	name:        string,
	expect_fail: bool `json:"expect-fail"`,
	key, nonce:  string,
	public_key:  string `json:"public-key"`,
	secret_key:  string `json:"secret-key"`,
	token:       string,
	footer:      string,
	payload:     Maybe(string),
	implicit:    string `json:"implicit-assertion"`,
}

// The key of the test vectors of PASERK, and the id that they give it.
@(private = "file")
KEY :: "k4.local.cHFyc3R1dnd4eXp7fH1-f4CBgoOEhYaHiImKi4yNjo8"
@(private = "file")
KEY_ID :: "k4.lid.iVtYQDjr5gEijCSjJC3fQaJm7nCeQSeaty0Jixy8dbsk"

@(private = "file")
CLAIMS :: `{"login":1001,"user":1,"role":"member","iat":"2026-12-25T15:00:00Z","exp":"2027-01-24T15:00:00Z"}`

@(test)
the_official_vectors_come_out_right :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	bytes :: proc(text: string, out: []byte) {
		decoded, _ := hex.decode(transmute([]byte)text)
		copy(out, decoded)
	}
	all: struct {
		tests: []Vector,
	}
	testing.expect_value(t, json.unmarshal(#load("v4.json"), &all), nil)
	testing.expect_value(t, len(all.tests), 17)
	for v in all.tests {
		payload, footer, again: string
		ok: bool
		if v.key != "" {
			key: Local_Key
			nonce: [32]byte
			bytes(v.key, key.bytes[:])
			bytes(v.nonce, nonce[:])
			payload, footer, ok = open(&key, v.token, v.implicit)
			again = seal_with(&key, nonce, v.payload.? or_else "", v.footer, v.implicit)
		} else {
			public: Public_Key
			secret: Secret_Key
			half: [32]byte
			bytes(v.public_key, half[:])
			testing.expect(t, ed25519.public_key_set_bytes(&public.key, half[:]))
			bytes(v.secret_key[:64], half[:])
			testing.expect(t, ed25519.private_key_set_bytes(&secret.key, half[:]))
			payload, footer, ok = verify(&public, v.token, v.implicit)
			again = sign(&secret, v.payload.? or_else "", v.footer, v.implicit)
		}
		testing.expectf(t, ok != v.expect_fail, "%s: it opens: %v", v.name, ok)
		if ok {
			testing.expectf(t, payload == v.payload.? && footer == v.footer, "%s: it has %s and %s", v.name, payload, footer)
			testing.expectf(t, again == v.token, "%s: made again it is %s", v.name, again)
		}
	}
}

@(test)
a_key_is_read_as_it_was_written :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	key, ok := read_key(KEY)
	testing.expect(t, ok)
	testing.expect_value(t, write_key(&key), KEY)
	testing.expect_value(t, id_of(&key), KEY_ID)
	for wrong in ([]string{"", "k4.local.", KEY[:len(KEY) - 1], KEY + "A", KEY + "=", " " + KEY, "k3.local." + KEY[9:], "k4.public." + KEY[9:], KEY[9:]}) {
		_, ok = read_key(wrong)
		testing.expectf(t, !ok, "%q was taken for a key", wrong)
	}
}

@(test)
a_changed_token_does_not_open :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	key, _ := read_key(KEY)
	FOOTER :: `{"kid":"` + KEY_ID + `"}`
	token := seal(&key, CLAIMS, FOOTER, "teams.Session")
	payload, footer, ok := open(&key, token, "teams.Session")
	testing.expect(t, ok && payload == CLAIMS && footer == FOOTER)
	footer, ok = footer_of(token)
	testing.expect(t, ok && footer == FOOTER)

	refused :: proc(t: ^testing.T, key: ^Local_Key, token: string, loc := #caller_location) {
		_, _, ok := open(key, token, "teams.Session")
		testing.expectf(t, !ok, "this was opened: %s", token, loc = loc)
	}
	for i in 0 ..< len(token) {
		refused(t, &key, token[:i])
		refused(t, &key, strings.concatenate({token[:i], token[i + 1:]}))
		for other in "Ab0-_.=" {
			if token[i] != u8(other) {
				refused(t, &key, fmt.aprintf("%s%c%s", token[:i], other, token[i + 1:]))
			}
		}
	}
	refused(t, &key, strings.concatenate({token, "."}))
	refused(t, &key, strings.concatenate({token, "A"}))

	// Of another kind, and of another key.
	_, _, ok = open(&key, token, "teams.Renewal")
	testing.expect(t, !ok)
	key.bytes[31] ~= 1
	refused(t, &key, token)
}

// The same nonce twice would give away what two tokens have in common.
@(test)
no_two_tokens_are_the_same :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	key, _ := read_key(KEY)
	one, other := seal(&key, CLAIMS), seal(&key, CLAIMS)
	testing.expect(t, one[:len(LOCAL) + 42] != other[:len(LOCAL) + 42])
}
