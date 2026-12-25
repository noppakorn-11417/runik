package quic

import "core:c"
import "core:crypto/hash"
import "core:encoding/hex"
import "core:os"
import "core:testing"

// The examples of RFC 9001, appendix A.

@(private="file")
is :: proc(t: ^testing.T, got: []u8, want: string, loc := #caller_location) {
	testing.expect_value(t, string(hex.encode(got, context.temp_allocator)), want, loc = loc)
}

@(private="file")
bytes :: proc(text: string) -> []u8 {
	b, _ := hex.decode(transmute([]u8)text, context.temp_allocator)
	return b
}

@(test)
initial_keys :: proc(t: ^testing.T) {
	client, server := initial_secrets(bytes("8394c8f03e515708"))
	is(t, client[:], "c00cf151ca5be075ed0ebfb5c80323c42d6b7db67881289af4008f1f6c357aea")
	is(t, server[:], "3c199828fd139efd216c155ad844cc81fb82fa8d7446fa7d78be803acdda951b")
	check :: proc(t: ^testing.T, algorithm: hash.Algorithm, secret: []u8, key, iv, hp: string) {
		k, i, h: [32]u8
		n := len(key) / 2
		expand_label(algorithm, secret, "quic key", k[:n])
		expand_label(algorithm, secret, "quic iv", i[:12])
		expand_label(algorithm, secret, "quic hp", h[:n])
		is(t, k[:n], key)
		is(t, i[:12], iv)
		is(t, h[:n], hp)
	}
	check(t, .SHA256, client[:], "1f369613dd76d5467730efcbe3b1a22d", "fa044b2f42a3fd3b46fb255c", "9f50449e04a0e810283a1e9933adedd2")
	check(t, .SHA256, server[:], "cf3a5331653c364c88f0f379b6067e37", "0ac1493ca1905853b0bba03e", "c206b8d9b9f0f37644430b490eeaa314")
	chacha := bytes("9ac312a7f877468ebe69422748ad00a15443f18203a07d6060f688f30f21632b")
	check(t, .SHA256, chacha, "c6d98ff3441c3fe1b2182094f69caa2ed4b716b65488960a7a984979fb23e1c8", "e0459b3474bdd0e44a41c144", "25a282b9e82f06f21f488917a4fc8f1b73573685608597d0efcb076b0ab7a7a4")
	ku: [32]u8
	expand_label(.SHA256, chacha, "quic ku", ku[:])
	is(t, ku[:], "1223504755036d556342ee9361d253421a826c9ecdf3c7148684b36b714881f9")
}

@(test)
packets :: proc(t: ^testing.T) {
	if !load() {
		if os.get_env("REQUIRE_H3", context.temp_allocator) == "1" {
			testing.expect(t, false, "REQUIRE_H3=1 is set but QUIC libraries did not load")
		}
		return
	}
	_, server := initial_secrets(bytes("8394c8f03e515708"))
	client, _ := initial_secrets(bytes("8394c8f03e515708"))
	hide :: proc(t: ^testing.T, s: ^Suite, secret: []u8, sample, want: string) {
		k, ok := make_keys(s, secret, true)
		testing.expect(t, ok)
		out: [16]u8
		hp := Crypto_Handle{s}
		testing.expect_value(t, mask(&out[0], &hp, &k.hp, raw_data(bytes(sample))), c.int(0))
		is(t, out[:5], want)
		on_delete(nil, &k.aead, nil)
		on_delete(nil, &k.hp, nil)
	}
	hide(t, &suites[0], client[:], "d1b1c98dd7689fb8ec11d242b123dc9b", "437b9aec36")
	hide(t, &suites[0], server[:], "2cd0991cd25b0aac406a5816b6394100", "2ec0d8356a")
	chacha := bytes("9ac312a7f877468ebe69422748ad00a15443f18203a07d6060f688f30f21632b")
	hide(t, &suites[2], chacha, "5e5cd55c41f69080575d7999c25a5bfb", "aefefe7d03")

	// A.5: one PING, and back again
	x, _, ok := make_aead(&suites[2], chacha, true)
	testing.expect(t, ok)
	nonce, head, text := bytes("e0459b3474bdd0e46d417eb0"), bytes("4200bff4"), bytes("01")
	out: [17]u8
	testing.expect_value(t, seal(&out[0], nil, &x, raw_data(text), 1, raw_data(nonce), IV, raw_data(head), c.size_t(len(head))), c.int(0))
	is(t, out[:], "655e5cd55c41f69080575d7999c25a5bfb")
	on_delete(nil, &x, nil)

	for &s in suites {
		secret := bytes("9ac312a7f877468ebe69422748ad00a15443f18203a07d6060f688f30f21632b9ac312a7f877468ebe69422748ad00a1")[:hash.DIGEST_SIZES[s.hash]]
		a, _, a_ok := make_aead(&s, secret, true)
		b, _, b_ok := make_aead(&s, secret, false)
		testing.expect(t, a_ok && b_ok)
		plain, sealed, opened: [1300]u8
		for &p, i in plain {
			p = u8(i)
		}
		for n in ([?]int{1, 15, 16, 17, 100, 1200, 1284}) {
			for round in 0 ..< 3 {
				nonce[0] = u8(round)
				testing.expect_value(t, seal(&sealed[0], nil, &a, &plain[0], c.size_t(n), raw_data(nonce), IV, raw_data(head), 4), c.int(0))
				testing.expect_value(t, unseal(&opened[0], nil, &b, &sealed[0], c.size_t(n + TAG), raw_data(nonce), IV, raw_data(head), 4), c.int(0))
				testing.expect(t, string(opened[:n]) == string(plain[:n]))
				sealed[n / 2] ~= 1
				testing.expect_value(t, unseal(&opened[0], nil, &b, &sealed[0], c.size_t(n + TAG), raw_data(nonce), IV, raw_data(head), 4), c.int(ERR_DECRYPT))
			}
		}
		testing.expect_value(t, unseal(&opened[0], nil, &b, &sealed[0], 15, raw_data(nonce), IV, raw_data(head), 4), c.int(ERR_DECRYPT))
		on_delete(nil, &a, nil)
		on_delete(nil, &b, nil)
	}
}
