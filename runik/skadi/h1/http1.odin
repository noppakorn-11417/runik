// package skadi_h1 takes requests out of a stream that comes in any pieces. It calls nobody, keeps no time and knows no connection.
//
// A request that comes whole is read where it lies, and nothing is copied. That is nearly every one. Only when something is missing
// a Part is made, and it remembers how far everything has been read. So no byte of a body is looked at twice, and a head is read four
// times at most, all in all, however small the pieces are.
//
// How the bytes were cut changes nothing. The same bytes get the same answer, and every limit is about what was sent. Only when that
// is can differ: a mistake in the middle of a head that came in many pieces is seen a little later, and at the latest by `stopped`.
package skadi_h1

import "base:intrinsics"
import "base:runtime"
import "core:fmt"
import "core:simd"
import head "../head"

// With -define:COUNT=true it counts how many bytes of heads were read, for ../cuts.
COUNT :: #config(COUNT, false)
when COUNT { @(thread_local) looked: int }

Event :: enum u8 {
	More,        // everything was used, and something is missing
	Request,     // one is there. It is good until `done`
	Continue,    // its body is missing, and the client waits for a word before it sends that
	Failed,      // it cannot be answered. Where the next one would begin, nobody knows
	Away,        // its head is there, and `takes` has said no. The head is where it was, in `data` or in the part, and nothing behind it was looked at
}

// Bug is a mistake that the simulation in ../sim puts in, and has to find. See PLANTED in ../core.
Bug :: enum u8 {
	None,
	Head_Limit_By_The_Cut,      // a head that is too long is taken when it comes whole
	Body_Of_Two_Buffers,        // what is there of a body is taken for all of it
	Head_Of_Somebody_Else,      // a body is there at last, and in the meantime another connection has read its own head
	Trailers_Are_A_Request,     // behind the last chunk there may be fields
	Extra_Not_Counted,          // an extension of a chunk without an end
	Nobody_Says_Go_On,          // the client waits for a word before it sends its body
	Read_Before_The_End,        // the head is read anew only when it has doubled, and nobody looks for its end
	The_Same_At_The_Beginning,  // the fields begin like those of the request before, and are taken for the same
	Somebody_Elses_Cookie,      // fields with a secret in them are found by everybody. ../cuts looks for this one
}

PLANTED :: #config(SKADI_SIM, false)
planted :: #force_inline proc "contextless" (c: ^Common, bug: Bug) -> bool { when PLANTED { return c.bug == bug } else { return false } }

// Common is what all connections of a thread share.
Common :: struct {
	names:     ^head.Names,
	tables:    head.Tables,
	bug:       Bug,
	head_max:  int,        // at most 16 KB, because places in a head have 16 bits
	body_max:  int,
	extra_max: int,        // so many bytes may be around the chunks of a body, besides 8 for each of its bytes, and so many behind it
	memo:      []Memo,     // fields that came more than once, and were read once. Their number is a power of two, or none
	fields:    head.Fields,
	tail:      [dynamic]u8,
	secret:    u64,        // the names in a head that are nobody else's business
	loose:     bool,       // an address may have what RFC 3986 does not want there and some programs send all the same: `"`, `<`, `>` and a backslash
	takes:     proc(q: ^Request) -> bool,   // whether a request is for this server, as soon as its head is there. nil: each of them is
	last_id:   u32,
}

// Memo is the fields of a request, and what they say. A client sends the same ones again and again, only the first line changes. To
// see that two are the same takes a tenth of the time that it takes to read them.
Memo :: struct {
	tag:    u64,           // of fields that were here last. Only who comes a second time is kept
	owner:  u32,           // of fields with a secret: only the same connection may find them, or somebody could find out by the time
	                       // that an answer takes whether another one has sent the same
	fields: head.Fields,
	bytes:  [MEMO_SIZE + head.SLACK]u8,
}
MEMO_SIZE :: 1024

// make_common needs a memo whose length is a power of two, or none.
make_common :: proc(c: ^Common, names: ^head.Names, tables: head.Tables, memo: []Memo, head_max, body_max, extra_max: int) {
	c^ = {names = names, tables = tables, memo = memo, head_max = head_max, body_max = body_max, extra_max = extra_max}
	c.tail = make([dynamic]u8, 0, extra_max)
	for name, i in head.KNOWN {
		switch name {
		case "cookie", "authorization", "proxy-authorization", "idempotency-key": c.secret |= 1 << uint(i)
		}
	}
}

destroy_common :: proc(c: ^Common) { delete(c.tail) }

// Reader is what a connection has between two calls: nothing, when requests come whole.
Reader :: struct {
	part: ^Part,
	id:   u32,             // a name for the memo, once it needs one
	hint: u16,             // where its last fields were found
}

Part :: struct {
	text:   [dynamic]u8,   // the head
	body:   [dynamic]u8,   // what is there of the body, without what is around the chunks
	behind: [dynamic]u8,   // the fields behind it
	tried:  int,           // so long the head was when somebody read it last
	missing: int,          // of a body with a length
	using chunks: Chunks,
	in_body, in_chunks: bool,
}

Request :: struct {
	using h: head.Head,
	text:    [^]u8,        // where the places in the head begin
	other_host: string,    // out of a whole address. Then it counts, and not the field
	body:    []u8,
	trailers: []u8,        // the fields behind a body in chunks, each with the end of its line
	status:  int,          // when it has failed
	door:    int,          // through which it came, and whether TLS is spoken there. Not from here: whoever calls the handler writes it down
	tls:     bool,
}

// step reads on. `used` bytes of `data` are done with, and with More that is all of them.
step :: proc(c: ^Common, r: ^Reader, q: ^Request, data: []u8, memory: runtime.Allocator) -> (used: int, event: Event) {
	p := r.part
	if p != nil && p.in_body { return go_on(c, r, q, data) }
	q.trailers = nil
	size: int
	if p == nil {
		size = read(c, r, q, data)
		if q.status != 0 { return len(data), .Failed }
		if size == 0 {
			if len(data) == 0 { return 0, .More }
			if !keep(r, q, data, memory) { return len(data), .Failed }
			return len(data), .More
		}
		used = size
		q.text = raw_data(data)
	} else {
		// Only what is new can bring the end of the head. It is read as a whole when that is there, and otherwise each time when
		// it has become twice as long: that finds a mistake early.
		was := len(p.text)
		used = min(len(data), c.head_max - was)
		if reserve(&p.text, was + used + head.SLACK) != nil { return fail(q, data, 500) }
		append(&p.text, ..data[:used])
		at := ending(p.text[:], was) if !planted(c, .Read_Before_The_End) else 0
		if at > 0 {
			used = at - was
			resize(&p.text, at)
		} else if len(p.text) < 2 * p.tried && len(p.text) < c.head_max { return used, .More }
		p.tried = len(p.text)
		size = read(c, r, q, p.text[:])
		if q.status != 0 { return len(data), .Failed }
		if size == 0 { return used, .More }
		q.text = raw_data(p.text)
	}

	// The head is there. When somebody else is to answer, the limit for a body is his business too.
	if c.takes != nil {
		if !c.takes(q) { return used if p != nil else 0, .Away }
		if q.body_len > c.body_max { return fail(q, data, 413) }
	}

	// What about the body?
	rest := data[used:]
	switch {
	case q.chunked:
		if p == nil {
			// It is put together where it lies.
			// The tail is short, and hardly ever there. So it goes into memory that all share.
			clear(&c.tail)
			k := Chunks{tail = &c.tail}
			to, at := 0, 0
			for {
				piece, what := next(c, &k, rest, &at)
				switch what {
				case .Piece: copy(rest[to:], piece); to += len(piece); continue
				case .End: q.body, q.trailers = rest[:to], c.tail[:]; return used + at, .Request
				case .Failed: return fail(q, data, k.status)
				case .More:
				}
				break
			}
			if !keep(r, q, data[:used], memory) || !hold(r.part, q, rest[:to]) { return len(data), .Failed }
			r.part.chunks, r.part.in_body, r.part.in_chunks = k, true, true
			r.part.chunks.tail = &r.part.behind
			if n, _ := append(&r.part.behind, ..c.tail[:]); n < len(c.tail) { return fail(q, data, 500) }
			return len(data), wait_for(c, q, len(rest) == 0)
		}
		p.in_body, p.in_chunks, p.chunks = true, true, {tail = &p.behind}
	case q.body_len == 0: q.body = nil; return used, .Request
	case planted(c, .Body_Of_Two_Buffers) && len(rest) > 0 && len(rest) < q.body_len: q.body = rest; return len(data), .Request
	case p == nil && len(rest) >= q.body_len: q.body = rest[:q.body_len]; return used + q.body_len, .Request
	case:
		if p == nil {
			if !keep(r, q, data[:used], memory) { return len(data), .Failed }
			p = r.part
		}
		p.in_body, p.missing = true, q.body_len
	}
	if len(rest) == 0 { return used, wait_for(c, q, true) }
	more, e := go_on(c, r, q, rest)
	return used + more, e
}

// done gives back what a request had.
done :: proc(r: ^Reader) {
	if r.part == nil { return }
	delete(r.part.text); delete(r.part.body); delete(r.part.behind)
	free(r.part, r.part.text.allocator)
	r.part = nil
}

// stopped is for a client from whom nothing more comes, or not in time: is what is there already wrong? Then this is the answer.
stopped :: proc(c: ^Common, r: ^Reader, q: ^Request) -> (status: int) {
	if r.part == nil || r.part.in_body { return 0 }
	read(c, r, q, r.part.text[:])
	return q.status
}

// has_come is how much of the body of a request is there.
has_come :: #force_inline proc(r: ^Reader) -> int { return len(r.part.body) if r.part != nil else 0 }

// begun says whether a part of a request is there, so that somebody waits for the rest.
begun :: #force_inline proc(r: ^Reader) -> bool { return r.part != nil }

@(private)
fail :: proc(q: ^Request, data: []u8, status: int) -> (int, Event) { q.status = status; return len(data), .Failed }

@(private)
wait_for :: proc(c: ^Common, q: ^Request, nothing_yet: bool) -> Event { return .Continue if nothing_yet && !planted(c, .Nobody_Says_Go_On) && q.minor == 1 && q.known & (1 << head.EXPECT) != 0 else .More }

// keep makes the Part, with a head or the beginning of one.
@(private)
keep :: proc(r: ^Reader, q: ^Request, data: []u8, memory: runtime.Allocator) -> bool {
	p, err := new(Part, memory)
	if err != nil || p == nil { q.status = 500; return false }
	r.part = p
	p.text.allocator, p.body.allocator, p.behind.allocator = memory, memory, memory
	if reserve(&p.text, len(data) + head.SLACK) != nil { q.status = 500; return false }
	append(&p.text, ..data)
	p.tried = len(data)
	return true
}

@(private)
hold :: proc(p: ^Part, q: ^Request, piece: []u8) -> bool {
	n, _ := append(&p.body, ..piece)
	if n < len(piece) { q.status = 500; return false }
	return true
}

// go_on takes more of a body.
@(private)
go_on :: proc(c: ^Common, r: ^Reader, q: ^Request, data: []u8) -> (used: int, event: Event) {
	p := r.part
	if !p.in_chunks {
		used = min(p.missing, len(data))
		if !hold(p, q, data[:used]) { return len(data), .Failed }
		p.missing -= used
		if p.missing > 0 { return used, .More }
	} else {
		loop: for {
			piece, what := next(c, &p.chunks, data, &used)
			switch what {
			case .Piece: if !hold(p, q, piece) { return len(data), .Failed }
			case .End: break loop
			case .Failed: return fail(q, data, p.status)
			case .More: return len(data), .More
			}
		}
	}
	// The head was read when it came, but by now another connection has been here. It takes 70 ns.
	if !planted(c, .Head_Of_Somebody_Else) {
		size := read(c, r, q, p.text[:])
		fmt.assertf(size == len(p.text) && q.status == 0, "the head was good, and now it is not: %d of %d, %d: %q", size, len(p.text), q.status, string(p.text[:]))
	}
	q.text, q.body, q.trailers = raw_data(p.text), p.body[:], p.behind[:]
	return used, .Request
}

// ending finds the empty line that ends a head, in `text`, of which everything before `from` has been looked at.
@(private)
ending :: proc(text: []u8, from: int) -> int {
	for i := max(from, 3); i < len(text); i += 1 {
		if text[i] == '\n' && text[i - 1] == '\r' && text[i - 2] == '\n' && text[i - 3] == '\r' {
			// One empty line may come before a request. Two are no request either way.
			return i + 1
		}
	}
	return 0
}

// read reads a head, and says how long it is, or 0 when more has to come. Nobody ever looks behind the limit: otherwise a mistake
// that comes there would be seen or not by how the bytes were cut.
@(private)
read :: proc(c: ^Common, r: ^Reader, q: ^Request, data: []u8) -> (size: int) {
	when COUNT { looked += min(len(data), c.head_max) }
	n := min(len(data), c.head_max) if !planted(c, .Head_Limit_By_The_Cut) else len(data)
	p := raw_data(data)
	if size, q.status = head.parse_line(&q.h, c.tables, p, n); size > 0 {
		at := size
		if m := remembered(c, r, p[at:], n - at); m != nil { q.fields = &m.fields } else {
			if size, q.status = head.parse_fields(&c.fields, c.names, c.tables, p, at, n); size > 0 { q.fields = &c.fields; remember(c, r, p[at:]) }
		}
		if size > 0 { size, q.status = head.finish(&q.h, at, n) }
	}
	switch {
	case q.status != 0: return 0
	case size == 0:
		if len(data) >= c.head_max { q.status = 431 if first_line(data[:n]) else 414 }
		// An empty line, and still it is no head: then nothing that comes can make it one.
		if q.status == 0 && ending(data[:n], 0) > 0 { q.status = 400 }
		return
	case q.body_len > c.body_max && c.takes == nil: q.status = 413; return 0
	}
	q.status = target(c, q, p)
	if q.status == 0 && q.known & (1 << head.EXPECT) != 0 && q.minor == 1 && !head.is(head.value(&q.h, raw_data(data), head.EXPECT), "100-continue") { q.status = 417 }
	return size if q.status == 0 else 0
}

// remembered finds the fields that this connection has sent before.
@(private)
remembered :: #force_inline proc(c: ^Common, r: ^Reader, p: [^]u8, n: int) -> ^Memo {
	if len(c.memo) == 0 { return nil }
	m := &c.memo[r.hint]
	size := m.fields.size
	if size == 0 || size > n || m.owner != 0 && m.owner != r.id && !planted(c, .Somebody_Elses_Cookie) { return nil }
	return m if same(p, &m.bytes[0], size if !planted(c, .The_Same_At_The_Beginning) else min(size, 40)) else nil
}

@(private)
remember :: proc(c: ^Common, r: ^Reader, p: [^]u8) #no_bounds_check {
	f := &c.fields
	if len(c.memo) == 0 || f.size > MEMO_SIZE || f.size < 16 { return }
	load :: #force_inline proc(p: [^]u8) -> u64 { return intrinsics.unaligned_load((^u64)(p)) }
	owner := u32(0)
	if f.known & c.secret != 0 {
		if r.id == 0 { c.last_id += 1; r.id = c.last_id }
		owner = r.id
	}
	tag := (load(p[f.size - 12:]) ~ load(p[f.size / 2:]) * 0x9e3779b97f4a7c15 ~ u64(f.size) << 32 ~ u64(owner)) * 0xd1342543de82ef95
	k := int(tag >> 48) & (len(c.memo) - 1)
	m := &c.memo[k]
	if m.tag != tag { m.tag = tag; return }
	r.hint = u16(k)
	if m.fields.size == f.size && m.owner == owner && same(p, &m.bytes[0], f.size) { return }
	m.owner = owner
	intrinsics.mem_copy_non_overlapping(&m.bytes[0], p, f.size)
	intrinsics.mem_copy_non_overlapping(&m.fields, f, int(offset_of(head.Fields, headers)) + int(f.count) * size_of(head.Header))
}

// same compares two texts of n bytes. Behind both there are 64 bytes more that may be read.
@(private)
same :: proc(a, b: [^]u8, n: int) -> bool #no_bounds_check {
	differ :: #force_inline proc(a, b: [^]u8) -> #simd[64]u8 { return simd.bit_xor(intrinsics.unaligned_load((^#simd[64]u8)(a)), intrinsics.unaligned_load((^#simd[64]u8)(b))) }
	i := 0
	for ; i + 64 <= n; i += 64 { if simd.reduce_or(differ(a[i:], b[i:])) != 0 { return false } }
	if i == n { return true }
	if n >= 64 { return simd.reduce_or(differ(a[n - 64:], b[n - 64:])) == 0 }
	d := differ(a, b)         // behind both there are 64 bytes that may be read
	d &= simd.lanes_lt(PLACES, (#simd[64]u8)(u8(n)))
	return simd.reduce_or(d) == 0
}

@(private, rodata)
PLACES := #simd[64]u8{0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16, 17, 18, 19, 20, 21, 22, 23, 24, 25, 26, 27, 28, 29, 30, 31, 32, 33, 34, 35, 36, 37, 38, 39, 40, 41, 42, 43, 44, 45, 46, 47, 48, 49, 50, 51, 52, 53, 54, 55, 56, 57, 58, 59, 60, 61, 62, 63}

@(private)
first_line :: proc(data: []u8) -> bool { for b, i in data { if b == '\n' && i > 1 { return true } }; return false }

// target looks at what is asked for, and for whom. The path is what stands behind the host when somebody sends a whole address.
@(private)
target :: #force_inline proc(c: ^Common, q: ^Request, data: [^]u8) -> (status: int) #no_bounds_check {
	q.other_host = ""
	size := int(q.query.at) + int(q.query.len) - int(q.path.at) if q.query.at > 0 else int(q.path.len)
	if !clean(data[q.path.at:], size, int(q.path.len), c.loose) { return 400 }
	if data[q.path.at] == '/' && !(q.method.len == 7 && head.text(data, q.method) == "CONNECT") { return 0 }
	return odd_target(q, data, string(data[q.path.at:][:size]))
}

@(private)
odd_target :: proc(q: ^Request, data: [^]u8, whole: string) -> (status: int) #no_bounds_check {
	method := head.text(data, q.method)
	if whole == "*" { return 0 if method == "OPTIONS" else 400 }
	if method == "CONNECT" { return 501 if whole[0] != '/' else 400 }
	skip := 7 if len(whole) > 7 && head.is(whole[:7], "http://") else 8 if len(whole) > 8 && head.is(whole[:8], "https://") else 0
	if skip == 0 { return 400 }
	at := int(q.path.at) + skip
	end := int(q.path.at) + int(q.path.len)
	i := at
	for i < end && data[i] != '/' { i += 1 }
	q.other_host = string(data[at:i])
	if len(q.other_host) == 0 || !head.host_is_valid(q.other_host) || !head.port_is_valid(q.other_host) { return 400 }
	q.path = {u16(i), u16(end - i)}
	return 0
}

// path is what is asked for. Somebody who asks for http://a asks for /.
path :: proc(q: ^Request) -> string { return head.text(q.text, q.path) if q.path.len > 0 else "/" }
query :: proc(q: ^Request) -> string { return head.text(q.text, q.query) }
method :: proc(q: ^Request) -> string { return head.text(q.text, q.method) }
host :: proc(q: ^Request) -> string {
	if len(q.other_host) > 0 { return q.other_host }
	return head.value(&q.h, q.text, head.HOST) if q.known & (1 << head.HOST) != 0 else ""
}

// clean: only what an address may have. Browsers send some things as they are that RFC 3986 wants to have written otherwise, such as
// `|` and `[`, so those are taken. What no browser sends is none: `"`, `#`, `<`, `>`, a backslash in the path, and everything over 126.
// 16 bytes at once, and what is behind the end does not count.
@(private)
clean :: #force_inline proc(p: [^]u8, size, path: int, loose: bool) -> bool #no_bounds_check {
	for i := 0; i < size; i += 16 {
		v := intrinsics.unaligned_load((^simd.u8x16)(p[i:]))
		at := simd.u8x16{0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15}
		bad := simd.lanes_ge(v, (simd.u8x16)(0x7f)) | simd.lanes_eq(v, (simd.u8x16)('#'))
		if !loose { bad |= simd.lanes_eq(v, (simd.u8x16)('"')) | simd.lanes_eq(v, (simd.u8x16)('<')) | simd.lanes_eq(v, (simd.u8x16)('>')) }
		bad &= simd.lanes_lt(at, (simd.u8x16)(u8(min(size - i, 16))))
		if !loose { bad |= simd.lanes_eq(v, (simd.u8x16)('\\')) & simd.lanes_lt(at, (simd.u8x16)(u8(clamp(path - i, 0, 16)))) }
		if simd.reduce_or(bad) != 0 { return false }
	}
	return true
}
