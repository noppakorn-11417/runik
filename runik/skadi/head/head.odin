// The head of an HTTP/1.1 request in two stages, as simdjson reads JSON.
//
// Stage 1 looks at 64 bytes at once and makes two numbers of 64 bits out of them: which bytes no token has, and which
// bytes no value has. Stage 2 never looks at a byte twice: it goes from bit to bit. The end of a name is the next bit
// of the first number, the end of a value the next bit of the second.
//
// What it needs from whoever receives: 64 bytes after the data that may be read. What is in them does not matter, and
// nothing in them can change the answer.
package skadi_head

import "base:intrinsics"
import "core:simd"

// A View is a piece of the head. A head has at most 16 KB, so 16 bits say where it is.
View   :: struct { at, len: u16 }
Header :: struct { name, value: View }

Head :: struct {
	method, path, query: View,     // from the first byte of the request
	minor: u8,
	close: bool,
	chunked: bool,
	fields_at: int,                // the places in the fields count from here
	using fields: ^Fields,
	body_at, body_len: int,
	wanted: int,
}

// Fields is everything behind the first line. It says the same for the same bytes, whatever stands in the first line, so whoever
// meets the same fields again need not read them again.
Fields :: struct {
	size:   int,         // with the empty line at the end
	known:  u64,         // which of the names in KNOWN are there
	twice:  u64,         // and which of them more than once
	length: int,         // of the body, or -1 when nobody says so
	count:  u16,
	coded:  bool,        // it comes in chunks
	leaves: bool,        // the client wants the connection to end
	place:  [64]u8,      // for each one that is there, the number of its first header
	headers: [MAX_HEADERS]Header,
}

MAX_HEADERS :: 128
MAX_HEAD    :: 16 << 10
SLACK       :: 64

// ---- Stage 1 ----

// A byte is in a class when the bits of its low half and of its high half meet. Five bits are the token characters
// (row 2, row 3, rows 4 and 6, rows 5 and 6, row 7) and three are what ends a value (row 0 without the tab, row 1, DEL).
// So one pair of lookups answers both questions.
TOKEN_BITS :: 0b0001_1111
END_BITS   :: 0b1110_0000

// tables is what a generator would write into the program.
tables :: proc "contextless" () -> (low, high: [16]u8) {
	in_row :: proc "contextless" (row: int, set: string) -> (bits: u16) {
		for c in transmute([]u8)set { if int(c >> 4) == row { bits |= 1 << (c & 15) } }
		return
	}
	T :: "!#$%&'*+-.0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZ^_`abcdefghijklmnopqrstuvwxyz|~"
	classes := [8]struct { rows: u16, lows: u16 } {
		{1 << 2, in_row(2, T)},
		{1 << 3, in_row(3, T)},
		{1 << 4 | 1 << 6, in_row(4, T)},
		{1 << 5 | 1 << 6, in_row(5, T)},
		{1 << 7, in_row(7, T)},
		{1 << 0, 0xffff &~ (1 << 9)},
		{1 << 1, 0xffff},
		{1 << 7, 1 << 15},
	}
	for class, bit in classes {
		for i in 0 ..< 16 {
			if class.lows & (1 << uint(i)) != 0 { low[i]  |= 1 << uint(bit) }
			if class.rows & (1 << uint(i)) != 0 { high[i] |= 1 << uint(bit) }
		}
	}
	return
}

when ODIN_ARCH == .arm64 {
	@(private, default_calling_convention = "none")
	foreign _ {
		@(link_name = "llvm.aarch64.neon.addp.v16i8") addp :: proc(a, b: simd.u8x16) -> simd.u8x16 ---
	}

	// 64 answers of 0 or 255 become 64 bits.
	@(private)
	gather :: #force_inline proc "contextless" (a, b, c, d: simd.u8x16) -> u64 {
		BITS :: simd.u8x16{1, 2, 4, 8, 16, 32, 64, 128, 1, 2, 4, 8, 16, 32, 64, 128}
		x := addp(addp(a & BITS, b & BITS), addp(c & BITS, d & BITS))
		return simd.extract(transmute(simd.u64x2)addp(x, x), 0)
	}
} else {
	@(private)
	gather :: #force_inline proc "contextless" (a, b, c, d: simd.u8x16) -> u64 {
		return u64(transmute(u16)simd.extract_msbs(a))       | u64(transmute(u16)simd.extract_msbs(b)) << 16 |
		       u64(transmute(u16)simd.extract_msbs(c)) << 32 | u64(transmute(u16)simd.extract_msbs(d)) << 48
	}
}

Tables :: struct { low, high: simd.u8x16 }

@(private)
classify :: #force_inline proc "contextless" (p: [^]u8, t: Tables) -> (stop, end: u64) {
	x: [4]simd.u8x16 = ---
	#unroll for i in 0 ..< 4 {
		v := intrinsics.unaligned_load((^simd.u8x16)(p[i * 16:]))
		x[i] = simd.runtime_swizzle(t.low, v & simd.u8x16(15)) & simd.runtime_swizzle(t.high, simd.shr(v, simd.u8x16(4)))
	}
	no :: #force_inline proc "contextless" (v: simd.u8x16, $B: u8) -> simd.u8x16 { return simd.lanes_eq(v & simd.u8x16(B), simd.u8x16(0)) }
	yes :: #force_inline proc "contextless" (v: simd.u8x16, $B: u8) -> simd.u8x16 { return simd.lanes_ne(v & simd.u8x16(B), simd.u8x16(0)) }
	stop = gather(no(x[0], TOKEN_BITS), no(x[1], TOKEN_BITS), no(x[2], TOKEN_BITS), no(x[3], TOKEN_BITS))
	end = gather(yes(x[0], END_BITS), yes(x[1], END_BITS), yes(x[2], END_BITS), yes(x[3], END_BITS))
	return
}

// The first line needs two more: where a blank is, and where a question mark is.
@(private)
blanks :: #force_inline proc "contextless" (p: [^]u8) -> (blank, question: u64) {
	b, q: [4]simd.u8x16 = ---, ---
	#unroll for i in 0 ..< 4 {
		v := intrinsics.unaligned_load((^simd.u8x16)(p[i * 16:]))
		b[i] = simd.lanes_eq(v, simd.u8x16(' ')) | simd.lanes_eq(v, simd.u8x16('\t'))
		q[i] = simd.lanes_eq(v, simd.u8x16('?'))
	}
	return gather(b[0], b[1], b[2], b[3]), gather(q[0], q[1], q[2], q[3])
}

// ---- The names that HTTP or a framework asks for ----

@(rodata) KNOWN := [64]string {
	"host", "connection", "content-length", "transfer-encoding", "content-type", "expect", "upgrade", "te", "trailer",
	"keep-alive", "accept", "accept-encoding", "accept-language", "user-agent", "referer", "origin", "cookie",
	"authorization", "cache-control", "pragma", "if-none-match", "if-modified-since", "if-match", "if-unmodified-since",
	"if-range", "range", "date", "via", "forwarded", "x-forwarded-for", "x-forwarded-proto", "x-forwarded-host",
	"x-request-id", "traceparent", "tracestate", "sec-websocket-key", "sec-websocket-version", "sec-websocket-protocol",
	"sec-websocket-extensions", "sec-fetch-dest", "sec-fetch-mode", "sec-fetch-site", "sec-fetch-user", "sec-ch-ua",
	"sec-ch-ua-mobile", "sec-ch-ua-platform", "upgrade-insecure-requests", "priority", "dnt", "http2-settings",
	"proxy-connection", "proxy-authorization", "content-encoding", "accept-charset", "from", "max-forwards",
	"access-control-request-method", "access-control-request-headers", "last-event-id", "x-real-ip", "x-requested-with",
	"early-data", "idempotency-key", "content-language",
}
HOST, CONNECTION, CONTENT_LENGTH, TRANSFER_ENCODING, EXPECT :: 0, 1, 2, 3, 5

// A name is told by its first eight bytes, its last eight and its length. The number that sends each of the 64 names to
// a place of its own among 256 is looked for once: a generator would write it into the program.
Names :: struct {
	key:   u64,
	place: [256]u8,                                  // the number of the name, 255 for none
	names: [64]struct #align(16) { first, last: u64, len: u64, middle: u64 },
}

LOWER :: 0x2020202020202020

@(private)
ends :: #force_inline proc "contextless" (p: [^]u8, size: int) -> (first, last: u64) #no_bounds_check {
	last = intrinsics.unaligned_load((^u64)(p[size - 8:])) | LOWER
	if size >= 8 { return intrinsics.unaligned_load((^u64)(p)) | LOWER, last }
	last >>= uint(64 - size * 8)
	return last, last
}

@(private)
hash :: #force_inline proc "contextless" (key, first, last: u64, size: int) -> u64 {
	x := (first ~ (last << 29 | last >> 35) + u64(size)) * key
	return (x ~ x >> 32) * key >> 56
}

names_make :: proc() -> (n: Names) {
	buffer: [80]u8
	for name, i in KNOWN {
		copy(buffer[16:], name)
		p := ([^]u8)(&buffer[16])
		first, last := ends(p, len(name))
		middle := intrinsics.unaligned_load((^u64)(p[8:])) | LOWER if len(name) > 16 else 0
		n.names[i] = {first, last, u64(len(name)), middle}
	}
	seed := u64(0x9e3779b97f4a7c15)
	search: for {
		seed = seed * 0xd1342543de82ef95 + 1
		n.key = seed | 1
		n.place = 255
		for name, i in n.names {
			h := hash(n.key, name.first, name.last, int(name.len))
			if n.place[h] != 255 { continue search }
			n.place[h] = u8(i)
		}
		return
	}
}

@(private)
lookup :: #force_inline proc "contextless" (n: ^Names, p: [^]u8, size: int) -> int #no_bounds_check {
	first, last := ends(p, size)
	at := n.place[hash(n.key, first, last, size)]
	if at == 255 { return -1 }
	name := &n.names[at]
	if (name.first ~ first) | (name.last ~ last) | (name.len ~ u64(size)) != 0 { return -1 }
	if size > 16 {
		if intrinsics.unaligned_load((^u64)(p[8:])) | LOWER != name.middle { return -1 }
		if size > 24 && !is(string(p[16:][:size - 24]), KNOWN[at][16:][:size - 24]) { return -1 }
	}
	return int(at)
}

// find_name says which of KNOWN a name is, or -1. The 8 bytes before the name may be read, and what is in them does not matter.
find_name :: proc "contextless" (n: ^Names, p: [^]u8, size: int) -> int { return lookup(n, p, size) }

// ---- Stage 2 ----

HTTP_1 :: u64('H') | u64('T') << 8 | u64('T') << 16 | u64('P') << 24 | u64('/') << 32 | u64('1') << 40 | u64('.') << 48 | u64('0') << 56
CRLF   :: u16('\r') | u16('\n') << 8

// parse reads the head at the start of `data`. `size` is where the body starts, 0 when the head is not whole yet. What
// is after `n` may be anything: it can send the loop on, and the check at the end or at the next 64 bytes stops it.
parse :: proc(h: ^Head, f: ^Fields, names: ^Names, t: Tables, data: [^]u8, n: int) -> (size: int, status: int) {
	if size, status = parse_line(h, t, data, n); size == 0 { return }
	at := size
	if size, status = parse_fields(f, names, t, data, at, n); size == 0 { return }
	h.fields = f
	return finish(h, at, n)
}

// parse_line reads the first line, and says where the fields begin.
parse_line :: proc(h: ^Head, t: Tables, data: [^]u8, n: int) -> (size: int, status: int) #no_bounds_check {
	if n == 0 { return 0, 0 }
	i := 0
	if data[0] == '\r' {
		// One empty line may come before a request. Its first half alone says nothing yet.
		if n < 2 { return 0, 0 }
		if data[1] == '\n' { i = 2 }
	}

	block := 0
	stop, end := classify(data, t)
	blank, question := blanks(data)

	from := i
	m := stop >> uint(i)
	for m == 0 {
		block += 64
		if block >= n { return 0, 400 if n - from > 32 else 0 }
		stop, end = classify(data[block:], t)
		blank, question = blanks(data[block:])
		i, m = block, stop
	}
	i += int(intrinsics.count_trailing_zeros(m))
	if i >= n { return 0, 400 if n - from > 32 else 0 }
	if data[i] != ' ' || i == from { return 0, 400 }
	h.method = {u16(from), u16(i - from)}

	// The target ends at the first blank, and a control character in it is a mistake.
	i += 1
	from = i
	if i - block >= 64 {
		block += 64
		if block >= n { return 0, 0 }
		stop, end = classify(data[block:], t)
		blank, question = blanks(data[block:])
	}
	ask := -1
	above := ~u64(0) << uint(i & 63)
	for {
		m = (end | blank) & above
		q := question & above
		if m != 0 { q &= m ~ (m - 1) }
		if ask < 0 && q != 0 { ask = block + int(intrinsics.count_trailing_zeros(q)) }
		if m != 0 { break }
		block += 64
		if block >= n { return 0, 414 if n > MAX_HEAD else 0 }
		if block > MAX_HEAD { return 0, 414 }
		stop, end = classify(data[block:], t)
		blank, question = blanks(data[block:])
		above = ~u64(0)
	}
	i = block + int(intrinsics.count_trailing_zeros(m))
	if i >= n { return 0, 414 if n > MAX_HEAD else 0 }
	if data[i] != ' ' || i == from { return 0, 400 }
	if ask >= 0 {
		h.path, h.query = {u16(from), u16(ask - from)}, {u16(ask + 1), u16(i - ask - 1)}
	} else {
		h.path, h.query = {u16(from), u16(i - from)}, {}
	}
	i += 1

	if n - i < 10 { return 0, 0 }
	version := intrinsics.unaligned_load((^u64)(data[i:])) ~ HTTP_1
	if version >> 57 != 0 || version << 8 != 0 { return 0, 505 if other_version(data[i:]) else 400 }
	h.minor = u8(version >> 56)
	if intrinsics.unaligned_load((^u16)(data[i + 8:])) != CRLF { return 0, 400 }
	i += 10
	return i, 0
}

// parse_fields reads what comes behind the first line, from `at` on, and says where the body begins.
parse_fields :: proc(f: ^Fields, names: ^Names, t: Tables, data: [^]u8, at, n: int) -> (size: int, status: int) #no_bounds_check {
	i, from := at, at
	block := i &~ 63
	if block >= n { return 0, 431 if n > MAX_HEAD else 0 }
	stop, end := classify(data[block:], t)
	m: u64
	count, known, twice := 0, u64(0), u64(0)
	for {
		if i - block >= 64 {
			block = i &~ 63
			if block >= n { return 0, 431 if n > MAX_HEAD else 0 }
			stop, end = classify(data[block:], t)
		}
		from = i
		m = stop >> uint(i & 63)
		if m == 0 {
			for {
				block += 64
				if block >= n || block > MAX_HEAD + 64 { return 0, 431 if n > MAX_HEAD else 0 }
				stop, end = classify(data[block:], t)
				if stop != 0 { break }
			}
			i = block + int(intrinsics.count_trailing_zeros(stop))
		} else {
			i += int(intrinsics.count_trailing_zeros(m))
		}
		if data[i] != ':' || i == from {
			if i >= n || i == from && i + 1 >= n { return 0, 431 if n > MAX_HEAD else 0 }
			if i == from && data[i] == '\r' && data[i + 1] == '\n' { i += 2; break }
			return 0, 400
		}
		colon := i
		m = end >> uint(i & 63)
		if m == 0 {
			for {
				block += 64
				if block >= n || block > MAX_HEAD + 64 { return 0, 431 if n > MAX_HEAD else 0 }
				stop, end = classify(data[block:], t)
				if end != 0 { break }
			}
			i = block + int(intrinsics.count_trailing_zeros(end))
		} else {
			i += int(intrinsics.count_trailing_zeros(m))
		}
		if intrinsics.unaligned_load((^u16)(data[i:])) != CRLF {
			if i + 1 >= n { return 0, 431 if n > MAX_HEAD else 0 }
			return 0, 400
		}
		first, last := colon + 1, i
		for data[first] == ' ' || data[first] == '\t' { first += 1 }
		for last > first && (data[last - 1] == ' ' || data[last - 1] == '\t') { last -= 1 }
		i += 2
		if count == MAX_HEADERS { return 0, 431 if i <= n else 0 }
		f.headers[count] = {{u16(from - at), u16(colon - from)}, {u16(first - at), u16(last - first)}}

		if name := lookup(names, data[from:], colon - from); name >= 0 {
			bit := u64(1) << uint(name)
			if known & bit == 0 { f.place[name] = u8(count) }
			twice |= known & bit
			known |= bit
		}
		count += 1
	}
	if i > n { return 0, 431 if n > MAX_HEAD else 0 }
	f.size, f.count, f.known, f.twice = i - at, u16(count), known, twice

	// What HTTP itself has to know, for the names that are there. A Fields is used again, so whatever is not set here would be
	// somebody else's.
	ONCE :: u64(1 << HOST | 1 << CONTENT_LENGTH | 1 << TRANSFER_ENCODING)
	if twice & ONCE != 0 { return 0, 400 }
	f.length, f.coded, f.leaves = -1, false, false
	base := data[at:]
	if known & (1 << HOST) != 0 { if host := value_of(f, base, HOST); !host_is_valid(host) || !port_is_valid(host) { return 0, 400 } }
	if known & (1 << CONNECTION) != 0 {
		if twice & (1 << CONNECTION) == 0 { f.leaves = has_word(value_of(f, base, CONNECTION), "close") } else {
			for header in f.headers[:count] { if is(text(base, header.name), "connection") && has_word(text(base, header.value), "close") { f.leaves = true } }
		}
	}
	if known & (1 << CONTENT_LENGTH) != 0 {
		ok: bool
		f.length, ok = number(value_of(f, base, CONTENT_LENGTH))
		if !ok || known & (1 << TRANSFER_ENCODING) != 0 { return 0, 400 }
	}
	if known & (1 << TRANSFER_ENCODING) != 0 {
		if !is(value_of(f, base, TRANSFER_ENCODING), "chunked") { return 0, 400 }
		f.coded = true
	}
	return i, 0
}

// finish puts the first line and the fields together.
finish :: proc(h: ^Head, at, n: int) -> (size: int, status: int) {
	size = at + h.size
	h.fields_at, h.body_at = at, size
	h.body_len, h.wanted = max(h.length, 0), 0
	h.close, h.chunked = h.minor == 0 || h.leaves, h.coded
	// HTTP/1.1 has a host, and HTTP/1.0 no chunks.
	if h.minor == 1 && h.known & (1 << HOST) == 0 || h.minor == 0 && h.chunked { return 0, 400 }
	if n - size < h.body_len { h.wanted = size + h.body_len }
	return
}

// other_version: HTTP/9.9 is a version, and one that nobody here speaks. HTTP/ alone is none.
other_version :: proc(p: [^]u8) -> bool {
	digit :: proc(c: u8) -> bool { return c >= '0' && c <= '9' }
	return string(p[:5]) == "HTTP/" && digit(p[5]) && p[6] == '.' && digit(p[7]) && p[8] == '\r' && p[9] == '\n'
}

text :: #force_inline proc(data: [^]u8, v: View) -> string #no_bounds_check { return string(data[v.at:][:v.len]) }
value :: #force_inline proc(h: ^Head, data: [^]u8, $NAME: int) -> string #no_bounds_check { return value_of(h.fields, data[h.fields_at:], NAME) }
value_of :: #force_inline proc(f: ^Fields, base: [^]u8, $NAME: int) -> string #no_bounds_check { return text(base, f.headers[f.place[NAME]].value) }

// name and content of a header, by its number.
header :: proc(h: ^Head, data: [^]u8, i: int) -> (name, content: string) { base := data[h.fields_at:]; return text(base, h.headers[i].name), text(base, h.headers[i].value) }

is :: #force_inline proc "contextless" (name, lower: string) -> bool #no_bounds_check {
	if len(name) != len(lower) { return false }
	diff: u8
	for i in 0 ..< len(lower) { diff |= (name[i] | 0x20) ~ lower[i] }
	return diff == 0
}

has_word :: proc(value, lower: string) -> bool {
	rest := value
	for len(rest) > 0 {
		at := 0
		for at < len(rest) && rest[at] != ',' { at += 1 }
		word := rest[:at]
		for len(word) > 0 && (word[0] == ' ' || word[0] == '\t') { word = word[1:] }
		for len(word) > 0 && (word[len(word) - 1] == ' ' || word[len(word) - 1] == '\t') { word = word[:len(word) - 1] }
		if is(word, lower) { return true }
		rest = rest[min(at + 1, len(rest)):]
	}
	return false
}

number :: proc(s: string) -> (n: int, ok: bool) {
	if len(s) == 0 || len(s) > 18 { return }
	for c in transmute([]u8)s {
		if c < '0' || c > '9' { return 0, false }
		n = n * 10 + int(c - '0')
	}
	return n, true
}

@(rodata) HOST_CHARACTER := #partial [256]bool {
	'a' ..= 'z' = true, 'A' ..= 'Z' = true, '0' ..= '9' = true, '-' = true, '.' = true, '_' = true, '~' = true, '!' = true, '$' = true,
	'&' = true, '\'' = true, '(' = true, ')' = true, '*' = true, '+' = true, ';' = true, '=' = true, ':' = true, '[' = true, ']' = true, '%' = true,
}

host_is_valid :: proc(host: string) -> bool {
	for c in transmute([]u8)host { if !HOST_CHARACTER[c] { return false } }
	return true
}

// port_is_valid looks at what stands behind the colon of a host: nothing, or a number up to 65535.
port_is_valid :: proc(host: string) -> bool {
	at := len(host)
	for at > 0 && host[at - 1] != ':' { at -= 1; if host[at] == ']' { return true } }
	if at == 0 { return true }
	port := 0
	for c in transmute([]u8)host[at:] {
		if c < '0' || c > '9' { return false }
		port = port * 10 + int(c - '0')
		if port > 65535 { return false }
	}
	return true
}

classify_for_test :: proc(p: [^]u8, t: Tables) -> (stop, end: u64) { return classify(p, t) }
