// Altered: this folder is skadi, release v0.2.0 (https://github.com/noppakorn-11417/skadi-http), with its LICENSE, and without
// its tests, its simulation and its TLS. It has seven changes, which go when a release of skadi has them:
//
//   - Some requests are for somebody else in the program. He gets the connection, with everything that was read of it: `takes` and
//     `leaves` of `Config`.
//   - A body has more time for as long as it comes fast enough: `pace`.
//   - The program hears what connections take from memory, and can say no: `holds`. And it says how many connections it has itself on
//     a thread: `have_besides`.
//   - `loose` takes an address with a quote in it, and a request may have 128 fields, not 100.
//   - `wait` gives nothing back while another thread is still in `stop`.
//   - On Linux each thread lets people in, through a socket of its own on the same port. One alone was too slow for 64 threads.
//   - Whoever gets no buffer to receive stands in a line for one. Before, thousands asked again at the same moment, and nearly all in vain.
//
// package skadi is an HTTP/1.1 server in Odin, without anything else in it: no C library and no dependency.
//
//	main :: proc() {
//		skadi.serve({port = 8080, handler = proc(q: ^skadi.Request, r: ^skadi.Response) {
//			switch skadi.path(q) {
//			case "/": skadi.text(r, "hello")
//			case:     skadi.text(r, "no such page", 404)
//			}
//		}})
//	}
//
// The handler runs on the thread that has the connection, so it may not wait for anything that takes long: whoever has to wait takes a
// ticket with `later`, and any thread gives the answer when it is there. What a handler takes from `context.temp_allocator` is gone after
// its answer, and so is the request. Whatever is in the answer is copied before that.
package skadi

import core "core"
import h1 "h1"
import head "head"
import tls "tls"

Request  :: core.Request
Response :: core.Response
Handler  :: core.Handler
Ticket   :: core.Ticket

// ---- What the client wants ----

// method is GET, HEAD, POST and so on. A handler that knows GET need not know HEAD: the server leaves the body out by itself.
method :: h1.method

// path is what stands before the question mark, as the client wrote it. It begins with a slash, or is `*`.
path :: h1.path

// query is what stands behind it, and `param` one of its values.
query :: h1.query

// host is for whom the request is, with the port if there is one.
host :: h1.host

// The body of a request is q.body, whole and without the chunks. q.door is the number of the door through which it came, and q.tls says whether TLS is
// spoken there.

// header finds a field of the request, or adds one to the answer. The name does not care about large letters. When a field came more
// than once this is the first one, and `field` gives all of them by number, of which there are q.count.
//
// To an answer it only adds what is a name and one line of text, and says whether it was. The server writes `content-length`,
// `content-type`, `date` and `connection` itself.
header :: proc{header_of, core.header}

header_of :: proc(q: ^Request, name: string) -> (value: string, ok: bool) {
	for i in 0 ..< int(q.count) {
		n, v := head.header(&q.h, q.text, i)
		if same(n, name) { return v, true }
	}
	return
}

field :: proc(q: ^Request, i: int) -> (name, value: string) { return head.header(&q.h, q.text, i) }

@(private)
same :: proc(a, b: string) -> bool {
	if len(a) != len(b) { return false }
	low :: proc(c: u8) -> u8 { return c | 0x20 if c >= 'A' && c <= 'Z' else c }
	for i in 0 ..< len(a) { if low(a[i]) != low(b[i]) { return false } }
	return true
}

// param is one value of the query, such as "milk" for "q" in ?q=milk&page=2. It is made readable: `%20` and `+` are spaces.
param :: proc(q: ^Request, name: string) -> (value: string, ok: bool) {
	rest := query(q)
	for len(rest) > 0 {
		end := 0
		for end < len(rest) && rest[end] != '&' { end += 1 }
		pair := rest[:end]
		rest = rest[min(end + 1, len(rest)):]
		mid := 0
		for mid < len(pair) && pair[mid] != '=' { mid += 1 }
		if key := unescape(pair[:mid], true); key == name { return unescape(pair[min(mid + 1, len(pair)):], true), true }
	}
	return
}

// unescape makes `%41` an A. What is no such number stays as it is. In a query a `+` is a space.
unescape :: proc(s: string, in_query := false, allocator := context.temp_allocator) -> string {
	some := false
	for c in transmute([]u8)s { some |= c == '%' || c == '+' && in_query }
	if !some { return s }
	digit :: proc(c: u8) -> int {
		switch c {
		case '0' ..= '9': return int(c - '0')
		case 'a' ..= 'f': return int(c - 'a') + 10
		case 'A' ..= 'F': return int(c - 'A') + 10
		}
		return -1
	}
	b := make([]u8, len(s), allocator)
	n := 0
	for i := 0; i < len(s); i += 1 {
		c := s[i]
		if c == '%' && i + 2 < len(s) && digit(s[i + 1]) >= 0 && digit(s[i + 2]) >= 0 { c = u8(digit(s[i + 1]) << 4 | digit(s[i + 2])); i += 2 } else if c == '+' && in_query { c = ' ' }
		b[n] = c
		n += 1
	}
	return string(b[:n])
}

// ---- TLS ----

// Side does TLS for a door. There are two that make one: tls13/ is our own, and openssl/ asks the library of that name. Both have
//
//	server :: proc(config: tls.Config) -> (side: ^tls.Side, err: tls.Error)
//
// and which one a program has says its import:
//
//	import "skadi/tls13"
//
//	certificate, _ := skadi.read_certificate("chain.pem", "key.pem")
//	side, err := tls13.server({certificates = {certificate}})
//	skadi.serve({handler = answer, doors = {{port = 443, tls = side}}})
//
// The side belongs to the program, and may be at many doors and in many servers. `side.free(side)` is for when none of them has it any more.
Side        :: tls.Side
Certificate :: tls.Certificate
TLS_Error   :: tls.Error

read_certificate   :: tls.read_certificate
delete_certificate :: tls.delete_certificate

// renew gives a side other certificates while it works: whoever comes from now on gets them, and nobody is interrupted. It may be called from any
// thread. When they are not good, those that are there stay.
renew :: proc(side: ^Side, certificates: []Certificate) -> TLS_Error { return side.renew(side, certificates) }

// ---- What the server says ----

// text, json and bytes set the whole answer: its status, what it is, and its body.
text  :: proc(r: ^Response, body: string, status := 200) { r.status, r.type, r.body = status, "text/plain; charset=utf-8", transmute([]u8)body }
html  :: proc(r: ^Response, body: string, status := 200) { r.status, r.type, r.body = status, "text/html; charset=utf-8", transmute([]u8)body }
json  :: proc(r: ^Response, body: []u8, status := 200) { r.status, r.type, r.body = status, "application/json", body }
bytes :: proc(r: ^Response, type: string, body: []u8, status := 200) { r.status, r.type, r.body = status, type, body }

// static is for a body that stays where it is as long as the server runs, such as a file that is in the program. A long one, 16 KB
// and more, is not copied at all: it goes out from where it lies. A short one is copied, because that costs less than a send of its own.
static :: proc(r: ^Response, type: string, body: []u8, status := 200) {
	r.status, r.type, r.size, r.from, r.still = status, type, len(body), raw_data(body), true
	r.fill = proc(from: rawptr, at: int, to: []u8) { copy(to, ([^]u8)(from)[at:][:len(to)]) }
}

// later says that the answer comes later. The ticket is for `answer`, on any thread and once. Until then this connection waits, and
// the thread goes on with the others.
later :: core.later
