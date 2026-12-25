package ws

import "core:math/rand"
import "core:slice"
import "core:testing"
import "core:unicode/utf8"

@(test)
accept_key_of_the_rfc :: proc(t: ^testing.T) {
	out: [28]u8
	testing.expect(t, accept_key("dGhlIHNhbXBsZSBub25jZQ==", &out))
	testing.expect_value(t, string(out[:]), "s3pPLMBiTxaQ9kYGzzhZRbK+xOo=")
	testing.expect(t, !accept_key("short", &out))
	testing.expect(t, !accept_key("dGhlIHNhbXBsZSBub25jZQaa", &out))
}

// unmask_bytes is unmask one byte at a time, as the RFC says it.
unmask_bytes :: proc(dst, src: [^]u8, n: int, key: u32) -> u32 {
	k := transmute([4]u8)key
	for i in 0 ..< n {
		dst[i] = src[i] ~ k[i & 3]
	}
	turn := u32(n & 3) * 8
	return key >> turn | key << ((32 - turn) & 31)
}

@(test)
unmask_does_what_the_rfc_says :: proc(t: ^testing.T) {
	src, want, got: [400]u8
	for &b in src { b = u8(rand.uint32()) }
	for n in 0 ..= 300 {
		for gap in 0 ..= 17 {
			key := rand.uint32()
			from := 17
			next_key := unmask_bytes(raw_data(want[:]), raw_data(src[from:]), n, key)
			// In place, or to somewhere before it, as for the later fragments of a message.
			got = src
			got_key := unmask(raw_data(got[from - gap:]), raw_data(got[from:]), n, key)
			testing.expectf(t, slice.equal(got[from - gap:][:n], want[:n]), "%d bytes moved by %d", n, gap)
			testing.expectf(t, got_key == next_key, "the key after %d bytes", n)
			testing.expect(t, slice.equal(got[:from - gap], src[:from - gap]) && slice.equal(got[from + n:], src[from + n:]), "bytes around it changed")
		}
	}
}

// utf8_dfa takes one byte after the other through the table.
utf8_dfa :: proc(state: u8, data: []u8) -> u8 {
	s := uint(state)
	for b in data {
		s = uint(UTF8_DFA[256 + s + uint(UTF8_DFA[b])])
	}
	return u8(s)
}

// Up to four bytes that matter, at every place in and around the blocks. All of these edges at all of these places are
// 170 million texts, and they agree. Here are 1.8 million of them, and tools/fuzz makes up others.
@(test)
utf8_agrees_with_the_table :: proc(t: ^testing.T) {
	try :: proc(t: ^testing.T, pad: string, before, after: int, bytes: [4]u8) -> bool {
		compare :: proc(t: ^testing.T, data: []u8) -> bool {
			want := utf8_dfa(UTF8_ACCEPT, data)
			ok := utf8_validate(UTF8_ACCEPT, data) == want && utf8.valid_string(string(data)) == (want == UTF8_ACCEPT)
			return testing.expectf(t, ok, "%x", data)
		}
		buf: [200]u8
		at := 0
		for at + len(pad) <= before {
			at += copy(buf[at:], pad)
		}
		for ; at < before; at += 1 {
			buf[at] = 'x'
		}
		bytes := bytes
		end := at + copy(buf[at:], bytes[:])
		for end + len(pad) <= at + 4 + after {
			end += copy(buf[end:], pad)
		}
		for cut in 0 ..= (3 if after == 0 else 0) {
			compare(t, buf[:end - cut]) or_return
		}
		return true
	}
	edges := [?]u8{0x00, 0x7F, 0x80, 0x8F, 0x90, 0x9F, 0xA0, 0xBF, 0xC0, 0xC1, 0xC2, 0xDF, 0xE0, 0xE1, 0xEC, 0xED, 0xEE, 0xEF, 0xF0, 0xF1, 0xF3, 0xF4, 0xF5, 0xF7, 0xF8, 0xFF}
	for a in edges {
		for b in edges {
			for c in edges {
				for d in edges {
					if !try(t, "a", 14, 20, {a, b, c, d}) {return}
				}
			}
		}
	}
	few := [?]u8{0x7F, 0x80, 0x90, 0xA0, 0xBF, 0xC1, 0xC2, 0xE0, 0xED, 0xF0, 0xF4, 0xF5}
	for pad in ([]string{"a", "ก", "é", "😀"}) {
		for before in ([]int{0, 1, 13, 14, 15, 16, 47, 61, 62, 63, 64, 77, 78, 79}) {
			for after in ([]int{0, 1, 3, 20}) {
				for a in few {
					for b in few {
						for c in few {
							if !try(t, pad, before, after, {a, b, c, 0x80}) || !try(t, pad, before, after, {a, b, c, 'a'}) {return}
						}
					}
				}
			}
		}
	}
}

@(test)
utf8_in_pieces :: proc(t: ^testing.T) {
	alphabet := [?]string{"a", "z", " ", "ก", "ข้าว", "é", "€", "😀", "\u07FF", "\uFFFF", "\U0010FFFF", "0123456789abcdef0123456789"}
	buf: [600]u8
	for _ in 0 ..< 20_000 {
		n := 0
		size := rand.int_max(500)
		for n < size { n += copy(buf[n:], alphabet[rand.int_max(len(alphabet))]) }
		if rand.int_max(3) == 0 && n > 0 {
			buf[rand.int_max(n)] = u8(rand.uint32())
		}
		data := buf[:n]
		want := utf8_dfa(UTF8_ACCEPT, data)
		state: u8 = UTF8_ACCEPT
		for rest := data; len(rest) > 0; {
			k := 1 + rand.int_max(min(len(rest), 1 + rand.int_max(200)))
			state = utf8_validate(state, rest[:k])
			rest = rest[k:]
		}
		if !testing.expectf(t, state == want, "%x", data) { return }
	}
}

// What a client would send.
frame :: proc(out: ^[dynamic]u8, opcode: u8, payload: string, fin := true, key: u32 = 0x3d21fa37, masked := true) {
	append(out, opcode | (0x80 if fin else 0))
	n := len(payload)
	bit: u8 = 0x80 if masked else 0
	switch {
	case n < 126:     append(out, bit | u8(n))
	case n <= 0xFFFF: append(out, bit | 126, u8(n >> 8), u8(n))
	case:
		append(out, bit | 127)
		for i := 56; i >= 0; i -= 8 { append(out, u8(n >> uint(i))) }
	}
	k := transmute([4]u8)key
	if masked { append(out, k[0], k[1], k[2], k[3]) }
	for i in 0 ..< n { append(out, payload[i] ~ (k[i & 3] if masked else 0)) }
}

Seen :: struct {
	kind:    Event_Kind,
	opcode:  Opcode,
	code:    u16,
	payload: string,
}

@(test)
a_key_is_base64 :: proc(t: ^testing.T) {
	out: [28]u8
	for key in ([]string{"!!!!!!!!!!!!!!!!!!!!!!==", "                      ==", "short", "", "dGhlIHNhbXBsZSBub25jZQ=x", "========================", "dGhlIHNhbXBsZSBub25jZ===", "dGhlIHNhbXBsZSBub25-ZQ=="}) {
		testing.expectf(t, !accept_key(key, &out), "%q is taken for a key", key)
	}
}

@(test)
nothing_comes_after_a_close :: proc(t: ^testing.T) {
	bytes := make([dynamic]u8, context.temp_allocator)
	frame(&bytes, 0x8, "\x03\xe8bye")
	frame(&bytes, 0x1, "still talking")
	d := Decoder{buf = raw_data(bytes), cap = u32(len(bytes)), tail = u32(len(bytes))}
	event := next(&d, 1000)
	testing.expect_value(t, event.kind, Event_Kind.Close)
	testing.expect_value(t, event.code, 1000)
	testing.expect_value(t, string(event.payload), "bye")
	testing.expect_value(t, next(&d, 1000).kind, Event_Kind.More)
	testing.expect_value(t, d.head, d.tail)
}

// Feeds `bytes` in the pieces that `size` gives, in a buffer that begins small, and lists what came out.
decode :: proc(bytes: []u8, size: proc(rest: int) -> int, client := false, max_message: u32 = 1 << 24) -> [dynamic]Seen {
	seen := make([dynamic]Seen, context.temp_allocator)
	d := Decoder{flags = {.Client} if client else {}}
	d.cap = 150
	d.buf = raw_data(make([]u8, d.cap, context.temp_allocator))
	rest := bytes
	for {
		for {
			event := next(&d, max_message)
			if event.kind == .More { break }
			append(&seen, Seen{event.kind, event.opcode, event.code, string(slice.clone(event.payload, context.temp_allocator))})
			if event.kind == .Failed || event.kind == .Close { return seen }
		}
		if len(rest) == 0 { return seen }
		if d.head == d.tail && d.message == .Continuation {
			move_to(&d, d.buf, d.cap)
			assert(drained(&d) && d.tail == (HEADROOM if u64(d.cap) >= wanted(&d) else 0))
		}
		if d.cap - d.tail < 32 || u64(d.cap) < wanted(&d) {
			cap := max(d.cap, u32(wanted(&d)))
			buf := raw_data(make([]u8, cap, context.temp_allocator)) if cap > d.cap else d.buf
			move_to(&d, buf, cap)
		}
		n := min(size(len(rest)), int(d.cap - d.tail), len(rest))
		assert(n > 0)
		copy(d.buf[d.tail:d.cap], rest[:n])
		d.tail += u32(n)
		rest = rest[n:]
	}
}

all_at_once :: proc(rest: int) -> int { return rest }
one_by_one  :: proc(_: int) -> int { return 1 }
by_chance   :: proc(rest: int) -> int { return 1 + rand.int_max(rest) if rand.int_max(3) == 0 else 1 + rand.int_max(min(rest, 40)) }

expect_seen :: proc(t: ^testing.T, bytes: []u8, want: []Seen, client := false, max_message: u32 = 1 << 24, loc := #caller_location) {
	ways := [?]proc(int) -> int{all_at_once, one_by_one, by_chance, by_chance, by_chance}
	for way in ways {
		got := decode(bytes, way, client, max_message)
		testing.expectf(t, slice.equal(got[:], want), "got %v\nwant %v", got[:], want, loc = loc)
	}
	free_all(context.temp_allocator)
}

@(test)
examples_of_the_rfc :: proc(t: ^testing.T) {
	expect_seen(t, {0x81, 0x05, 0x48, 0x65, 0x6c, 0x6c, 0x6f}, {{.Message, .Text, 0, "Hello"}}, client = true)
	expect_seen(t, {0x81, 0x85, 0x37, 0xfa, 0x21, 0x3d, 0x7f, 0x9f, 0x4d, 0x51, 0x58}, {{.Message, .Text, 0, "Hello"}})
	expect_seen(t, {0x01, 0x03, 0x48, 0x65, 0x6c, 0x80, 0x02, 0x6c, 0x6f}, {{.Message, .Text, 0, "Hello"}}, client = true)
	expect_seen(t, {0x89, 0x05, 0x48, 0x65, 0x6c, 0x6c, 0x6f}, {{.Ping, .Continuation, 0, "Hello"}}, client = true)
	expect_seen(t, {0x8a, 0x85, 0x37, 0xfa, 0x21, 0x3d, 0x7f, 0x9f, 0x4d, 0x51, 0x58}, {{.Pong, .Continuation, 0, "Hello"}})
}

@(test)
messages_of_every_size :: proc(t: ^testing.T) {
	long := make([]u8, 70_000)
	defer delete(long)
	for &b, i in long { b = u8('a' + i % 26) }
	for n in ([?]int{0, 1, 2, 3, 4, 5, 7, 8, 9, 15, 16, 17, 63, 64, 65, 124, 125, 126, 127, 128, 200, 65534, 65535, 65536, 65537, 70_000}) {
		bytes: [dynamic]u8
		defer delete(bytes)
		frame(&bytes, 0x2, string(long[:n]), key = rand.uint32())
		frame(&bytes, 0x1, string(long[:n]), key = rand.uint32())
		expect_seen(t, bytes[:], {{.Message, .Binary, 0, string(long[:n])}, {.Message, .Text, 0, string(long[:n])}})
	}
}

@(test)
fragments_with_control_frames_between :: proc(t: ^testing.T) {
	bytes: [dynamic]u8
	defer delete(bytes)
	frame(&bytes, 0x1, "ข้าว\xe0", fin = false, key = 0x01020304) // ends in the middle of a character
	frame(&bytes, 0x9, "still there?", key = 0x99aabbcc)
	frame(&bytes, 0x0, "", fin = false)
	frame(&bytes, 0x0, "\xb8\x9c", fin = false, key = 0xdeadbeef)
	frame(&bytes, 0xA, "")
	frame(&bytes, 0x0, "ัด", key = 0x55667788)
	frame(&bytes, 0x2, "next")
	frame(&bytes, 0x8, "\x03\xe8bye")
	frame(&bytes, 0x2, "nobody reads this")
	expect_seen(t, bytes[:], {
		{.Ping, .Continuation, 0, "still there?"},
		{.Pong, .Continuation, 0, ""},
		{.Message, .Text, 0, "ข้าวผัด"},
		{.Message, .Binary, 0, "next"},
		{.Close, .Continuation, 1000, "bye"},
	})
}

@(test)
what_the_other_side_may_not_do :: proc(t: ^testing.T) {
	Case :: struct { bytes: []u8, code: u16, name: string }
	cases := [?]Case{
		{{0x81, 0x01, 'a'}, PROTOCOL_ERROR, "a client that does not mask"},
		{{0xC1, 0x80, 0, 0, 0, 0}, PROTOCOL_ERROR, "RSV1 without an extension"},
		{{0xA1, 0x80, 0, 0, 0, 0}, PROTOCOL_ERROR, "RSV2"},
		{{0x91, 0x80, 0, 0, 0, 0}, PROTOCOL_ERROR, "RSV3"},
		{{0x83, 0x80, 0, 0, 0, 0}, PROTOCOL_ERROR, "opcode 3"},
		{{0x87, 0x80, 0, 0, 0, 0}, PROTOCOL_ERROR, "opcode 7"},
		{{0x8B, 0x80, 0, 0, 0, 0}, PROTOCOL_ERROR, "opcode B"},
		{{0x8F, 0x80, 0, 0, 0, 0}, PROTOCOL_ERROR, "opcode F"},
		{{0x09, 0x80, 0, 0, 0, 0}, PROTOCOL_ERROR, "a ping in fragments"},
		{{0x89, 0xFE, 0, 126, 0, 0, 0, 0}, PROTOCOL_ERROR, "a ping of 126 bytes"},
		{{0x80, 0x80, 0, 0, 0, 0}, PROTOCOL_ERROR, "a continuation of nothing"},
		{{0x01, 0x80, 0, 0, 0, 0, 0x81, 0x80, 0, 0, 0, 0}, PROTOCOL_ERROR, "a message inside a message"},
		{{0x81, 0xFE, 0, 125, 0, 0, 0, 0}, PROTOCOL_ERROR, "125 in two bytes"},
		{{0x81, 0xFF, 0, 0, 0, 0, 0, 0, 0xFF, 0xFF, 0, 0, 0, 0}, PROTOCOL_ERROR, "65535 in eight bytes"},
		{{0x81, 0xFF, 0x80, 0, 0, 0, 0, 1, 0, 0, 0, 0, 0, 0}, PROTOCOL_ERROR, "a length with the highest bit"},
		{{0x82, 0xFF, 0, 0, 0, 1, 0, 0, 0, 0, 0, 0, 0, 0}, TOO_BIG, "4 GB"},
		{{0x82, 0xFE, 0x10, 0x01, 0, 0, 0, 0}, TOO_BIG, "more than the limit"},
		{{0x88, 0x81, 0, 0, 0, 0, 3}, PROTOCOL_ERROR, "a close of one byte"},
		{{0x88, 0x82, 0, 0, 0, 0, 0x03, 0xED}, PROTOCOL_ERROR, "a close with 1005"},
		{{0x88, 0x82, 0, 0, 0, 0, 0x03, 0xE7}, PROTOCOL_ERROR, "a close with 999"},
		{{0x88, 0x82, 0, 0, 0, 0, 0x13, 0x88}, PROTOCOL_ERROR, "a close with 5000"},
		{{0x88, 0x83, 0, 0, 0, 0, 0x03, 0xE8, 0xFF}, INVALID_DATA, "a reason that is no UTF-8"},
		{{0x81, 0x82, 0, 0, 0, 0, 0xC0, 0x80}, INVALID_DATA, "an overlong zero"},
		{{0x81, 0x82, 0, 0, 0, 0, 0xE0, 0xB8}, INVALID_DATA, "half a character"},
		{{0x81, 0x83, 0, 0, 0, 0, 0xED, 0xA0, 0x80}, INVALID_DATA, "a surrogate"},
	}
	for c in cases {
		for way in ([?]proc(int) -> int{all_at_once, one_by_one}) {
			got := decode(c.bytes, way, max_message = 4096)
			testing.expectf(t, len(got) == 1 && got[0].kind == .Failed && got[0].code == c.code, "%s: %v", c.name, got[:])
		}
	}
	free_all(context.temp_allocator)
}

// A mistake in a text has to come out as soon as its byte is there, not when the frame is complete.
@(test)
fails_early :: proc(t: ^testing.T) {
	bytes: [dynamic]u8
	defer delete(bytes)
	frame(&bytes, 0x1, "\xce\xba\xe1\xbd\xb9\xcf\x83\xce\xbc\xce\xb5\xf4\x90\x80\x80edited")
	buf: [64]u8
	d := Decoder{buf = raw_data(buf[:]), cap = len(buf)}
	copy(buf[:], bytes[:6 + 12])
	d.tail = 6 + 12
	testing.expect_value(t, next(&d, 1 << 20).kind, Event_Kind.More) // F4 may still become a character
	copy(buf[d.tail:], bytes[d.tail:][:1])
	d.tail += 1
	testing.expect_value(t, next(&d, 1 << 20).code, u16(INVALID_DATA)) // F4 90 may not
}

@(test)
a_limit_counts_all_fragments :: proc(t: ^testing.T) {
	bytes: [dynamic]u8
	defer delete(bytes)
	frame(&bytes, 0x2, "12345678", fin = false)
	frame(&bytes, 0x0, "90")
	expect_seen(t, bytes[:], {{.Message, .Binary, 0, "1234567890"}}, max_message = 10)
	expect_seen(t, bytes[:], {{.Failed, .Continuation, TOO_BIG, ""}}, max_message = 9)
}

@(test)
headers_of_the_server :: proc(t: ^testing.T) {
	for n in ([?]int{0, 125, 126, 65535, 65536}) {
		out: [MAX_HEADER]u8
		size := put_header(raw_data(out[:]), .Binary, n)
		testing.expect_value(t, size, header_size(n))
		want: [dynamic]u8
		defer delete(want)
		payload := make([]u8, n)
		defer delete(payload)
		frame(&want, 0x2, string(payload), masked = false)
		testing.expect(t, slice.equal(out[:size], want[:size]))
	}
}
