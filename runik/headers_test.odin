#+build !freestanding
package runik

import "base:runtime"
import "core:fmt"
import http "http"
import "core:os"
import "core:slice"
import "core:strings"
import "core:testing"
import "core:time"

@(private = "file")
Person :: struct {user: i64}
@(private = "file")
Nobody :: struct {now: Time}
@(private = "file")
Known :: struct {now: Time, caller: Person}
@(private = "file")
Colour :: enum u8 {red, green}
@(private = "file")
Asks :: struct {
	id:     i64,
	title:  string `json:"x-title" from:"header" rule:"max=8"`,
	count:  Maybe(i32) `json:"x-count" from:"header"`,
	since:  Maybe(Time) `json:"if-modified-since" from:"header"`,
	colour: Colour `json:"x-colour" from:"header" default:"green"`,
	deep:   bool `json:"x-deep" from:"header" default:"false"`,
	share:  f64 `json:"x-share" from:"header" default:"0.5"`,
}
@(private = "file")
Heard :: struct {id: i64, title: string, count: Maybe(i32), since: Maybe(Time), colour: Colour, deep: bool, share: f64}
@(private = "file")
Sends :: struct {
	title: string `json:"x-title" from:"header"`,
	text:  string,
}
@(private = "file")
Key :: struct {key: string `json:"x-api-key" from:"header"`}
@(private = "file")
Keyed :: struct {
	id:  i64,
	key: string `json:"x-api-key" from:"header"`,
}
@(private = "file")
Wrong_Key :: distinct Failure(403)
@(private = "file")
Key_Error :: union {Wrong_Key}

@(private = "file")
hear_all :: proc(caps: ^Nobody, input: Asks) -> Heard {
	return {input.id, input.title, input.count, input.since, input.colour, input.deep, input.share}
}
@(private = "file")
hear_both :: proc(caps: ^Nobody, input: Sends) -> Sends_Back {
	return {input.title, input.text}
}
@(private = "file")
Sends_Back :: struct {title, text: string}
@(private = "file")
check_key :: proc(caps: ^Nobody, input: Key) -> Key_Error {
	return nil if input.key == "right" else Wrong_Key{"no such key"}
}
@(private = "file")
with_key :: proc(caps: ^Nobody, input: Keyed) -> string {
	return input.key
}

@(private = "file")
Everything_Sent :: struct {
	n:      i64 `from:"query" default:"0"`,
	fields: []Header `from:"headers"`,
	text:   string,
}
@(private = "file")
All_Sent :: struct {fields: []Header `from:"headers"`}
@(private = "file")
say_them :: proc(caps: ^Nobody, input: All_Sent) -> []Header {
	return input.fields
}
@(private = "file")
say_them_and_more :: proc(caps: ^Nobody, input: Everything_Sent) -> Everything_Said {
	return {input.n, len(input.fields), input.text}
}
@(private = "file")
Everything_Said :: struct {
	n:     i64,
	count: int,
	text:  string,
}

@(private = "file")
contract_that_reads :: proc(app: ^App) {
	route(app, "GET /all", type_of(say_them), say_them)
	route(app, "POST /all", type_of(say_them_and_more), say_them_and_more)
	step(app, "step checkKey", type_of(check_key), check_key)
	route(app, "GET /asks/:id", type_of(hear_all), hear_all)
	route(app, "POST /asks", type_of(hear_both), hear_both)
	route(app, "GET /keyed/:id", type_of(with_key), with_key, before = {"checkKey"})
	route(app, "GET /plain", type_of(nothing), nothing)
	route(app, "WS /ws/asks", type_of(hear_both), hear_both)
}
@(private = "file")
nothing :: proc(caps: ^Nobody) {}

// A table of headers that grows keeps two values of one name in their order, wherever they lie in it.
@(test)
a_header_that_comes_twice_keeps_its_order :: proc(t: ^testing.T) {
	for i in 0 ..< 2000 {
		headers: http.Headers
		headers.allocator = context.temp_allocator
		name := fmt.tprintf("x-hop-%d", i)
		http.headers_add(&headers, name, "first")
		http.headers_add(&headers, name, "second")
		for k in 0 ..< 30 {
			http.headers_add(&headers, fmt.tprintf("x-other-%d", k), "")
		}
		values := http.headers_get_all_iterator(&headers, name)
		for expected in ([]string{"first", "second"}) {
			value, _ := http.headers_get_all_iter(&values)
			if !testing.expectf(t, value == expected, "%s: %q comes where %q was", name, value, expected) {
				return
			}
		}
	}
}

// A cookie with a new login goes out with an answer that nobody keeps, whatever the contract says about it.
@(test)
a_new_login_is_in_no_cache :: proc(t: ^testing.T) {
	@(static) w: With_Keys
	key := new_key()
	start_with_keys(t, &w, key, contract = contract_that_says)
	defer stop_with_keys(&w)
	for path in ([]string{"/mine/on", "/mine/nothing", "/mine/rows"}) {
		for from in ([]time.Duration{0, -10 * time.Minute}) {
			token := sealed_with(key, `{"user":7`, from = from, kind = w.app.token.kind)
			answer := ask_on(w.server.endpoint.port, fmt.tprintf("GET %s\r\nCookie: %s=%s", path, cookie_name(&w.app), token))
			is_new := header(answer, "Set-Cookie") != ""
			testing.expectf(t, is_new == (from != 0), "%s: %s", path, answer)
			testing.expectf(t, strings.contains(answer, "no-store") == is_new && strings.contains(answer, "max-age") != is_new, "%s: %s", path, answer)
		}
	}
}

// The times of headers go from the year 1 to 9999, as those of JSON do.
@(test)
a_time_in_a_header :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	for c in ([][2]string {
			{"2026-12-26T16:23:41Z", "Sat, 26 Dec 2026 16:23:41 GMT"},
			{"2024-02-29T00:00:00Z", "Thu, 29 Feb 2024 00:00:00 GMT"},
			{"9999-12-31T23:59:59Z", "Fri, 31 Dec 9999 23:59:59 GMT"},
			{"2300-01-01T00:00:00Z", "Mon, 01 Jan 2300 00:00:00 GMT"},
			{"1969-12-31T23:59:59Z", "Wed, 31 Dec 1969 23:59:59 GMT"},
			{"1601-01-01T00:00:00Z", "Mon, 01 Jan 1601 00:00:00 GMT"},
			{"0001-01-01T00:00:00Z", "Mon, 01 Jan 0001 00:00:00 GMT"},
		}) {
		at, _ := read_time(c[0])
		text, is_written := http_date(at)
		testing.expectf(t, is_written && text == c[1], "%s is written as %q", c[0], text)
		back, is_read := read_http_date(c[1])
		testing.expectf(t, is_read && back == at, "%s is read as %v", c[1], back)
	}
	part, _ := http_date(1_798_302_221_999_999) // a header has no parts of a second
	testing.expect_value(t, part, "Sat, 26 Dec 2026 16:23:41 GMT")
	for never in ([]Time{min(Time), max(Time), 253_402_300_800_000_000}) {
		_, is_written := http_date(never)
		testing.expect(t, !is_written)
	}
	for text in ([]string {
			"", "yesterday", "2026-12-26T16:23:41Z", "Sat, 26 Dec 2026 16:23:41", "Sat, 26 Dec 2026 16:23:41 UTC", "Say, 26 Dec 2026 16:23:41 GMT",
			"atS, 26 Dec 2026 16:23:41 GMT", "Sat, 26 ecJ 2026 16:23:41 GMT", "Sat, 30 Feb 2026 16:23:41 GMT", "Sat, 26 Dec 2026 25:23:41 GMT",
			"Sat, 26 Dec-2026 16:23:41 GMT", "Sat, 26xDecx2026 16:23:41 GMT", "Sat, +6 Dec 2026 16:23:41 GMT", "Sat, 26 Dec 2026 16.23.41 GMT",
		}) {
		_, is_read := read_http_date(text)
		testing.expectf(t, !is_read, "%q is a time", text)
	}
}

@(private = "file")
status_of :: proc(answer: string) -> string {
	return answer[len("HTTP/1.1 "):][:3] if len(answer) > 12 else answer
}
@(private = "file")
body_of :: proc(answer: string) -> string {
	_, _, body := strings.partition(answer, "\r\n\r\n")
	return body
}
@(private = "file")
refusal :: proc(message: string) -> string {
	return fmt.tprintf(`{{"error":"invalid","message":"%s"}}`, message)
}

@(test)
a_header_is_a_field_of_the_input :: proc(t: ^testing.T) {
	@(static) w: With_Keys
	start_with_keys(t, &w, new_key(), contract = contract_that_reads)
	defer stop_with_keys(&w)
	ASKS :: "GET /asks/5\r\nX-Title: eggs"
	POST :: "POST /asks\r\nX-Title: eggs\r\nContent-Length: "
	usual :: `{"id":5,"title":"eggs","colour":"green","deep":false,"share":0.5}`
	for c in ([][3]string {
			{ASKS, "200", usual},
			{"GET /asks/5\r\nx-TITLE:   eggs  ", "200", usual},
			// Every browser sends some that nobody has asked for.
			{ASKS + "\r\nX-Other: 1\r\nAccept: */*\r\nX-Counts: 7", "200", usual},
			{ASKS + "\r\nX-Count: 7\r\nX-Colour: red\r\nX-Deep: true\r\nX-Share: 1e2\r\nIf-Modified-Since: Sat, 26 Dec 2026 16:23:41 GMT", "200",
				`{"id":5,"title":"eggs","count":7,"since":"2026-12-26T16:23:41.000Z","colour":"red","deep":true,"share":100.0}`},
			// Nothing is decoded, because this is no URL.
			{"GET /asks/5\r\nX-Title: a%20+b", "200", `{"id":5,"title":"a%20+b","colour":"green","deep":false,"share":0.5}`},
			{"GET /asks/5\r\nX-Title: ไข่", "200", `{"id":5,"title":"ไข่","colour":"green","deep":false,"share":0.5}`},
			{"GET /asks/5\r\nX-Title:", "200", `{"id":5,"title":"","colour":"green","deep":false,"share":0.5}`},
			// One text can come in two lines. A number cannot.
			{"GET /asks/5\r\nX-Title: a\r\nX-Other: 1\r\nX-Title: b, c", "200", `{"id":5,"title":"a, b, c","colour":"green","deep":false,"share":0.5}`},
			{ASKS + "\r\nX-Count: 7\r\nX-Count: 7", "400", refusal("x-count: given twice")},
			{"GET /asks/5", "400", refusal("x-title: missing")},
			{ASKS + "\r\nX-Count: seven", "400", refusal("x-count: wrong type")},
			{ASKS + "\r\nX-Count:", "400", refusal("x-count: wrong type")},
			{ASKS + "\r\nX-Count: 3000000000", "400", refusal("x-count: out of range")},
			{ASKS + "\r\nX-Colour: blue", "400", refusal("x-colour: not one of red, green")},
			{ASKS + "\r\nIf-Modified-Since: 2026-12-26T16:23:41Z", "400", refusal("if-modified-since: not a time such as Sat, 26 Dec 2026 16:23:41 GMT")},
			{"GET /asks/5\r\nX-Title: 123456789", "400", refusal("x-title: max=8")},
			{"GET /asks/5\r\nX-Title: \xff", "400", refusal("x-title: not a text that can be stored")},
			// Each field has one place.
			{"GET /asks/5?x-title=eggs", "400", refusal("x-title: this comes in a header, not in the query")},
			{POST + "14\r\n\r\n" + `{"text":"milk"}`, "400", ""}, // one byte is missing
			{POST + "15\r\n\r\n" + `{"text":"milk"}`, "200", `{"title":"eggs","text":"milk"}`},
			{"POST /asks\r\nContent-Length: 32\r\n\r\n" + `{"text":"milk","x-title":"eggs"}`, "400", refusal("x-title: this comes in a header, not in the body")},
			{POST + "32\r\n\r\n" + `{"text":"milk","x-title":"eggs"}`, "400", refusal("x-title: given twice")},
			// A step reads one, and the handler has it too.
			{"GET /keyed/1\r\nX-Api-Key: right", "200", "right"},
			{"GET /keyed/1\r\nX-Api-Key: other", "403", `{"error":"wrong_key","message":"no such key"}`},
			{"GET /keyed/1", "400", refusal("x-api-key: missing")},
		}) {
		answer := ask_on(w.server.endpoint.port, c[0])
		testing.expectf(t, status_of(answer) == c[1] && (c[2] == "" || body_of(answer) == c[2]), "%s\nexpected %s %s, got %s", c[0], c[1], c[2], answer)
	}
}

// An operation can get all headers as a list. It has their names in small letters and in order, and those that carry a login are
// not in it.
@(test)
all_headers_are_a_list :: proc(t: ^testing.T) {
	@(static) w: With_Keys
	start_with_keys(t, &w, new_key(), contract = contract_that_reads)
	defer stop_with_keys(&w)
	port := w.server.endpoint.port
	for c in ([][3]string {
			{"GET /all", "200", `[{"name":"connection","value":"close"},{"name":"host","value":"x"}]`},
			{"GET /all\r\nX-B: 2\r\nx-a:  1 \r\nX-A: 3\r\nx-B:\r\nx-c: ไข่", "200",
				`[{"name":"connection","value":"close"},{"name":"host","value":"x"},{"name":"x-a","value":"1"},{"name":"x-a","value":"3"},{"name":"x-b","value":"2"},{"name":"x-b","value":""},{"name":"x-c","value":"ไข่"}]`},
			{"GET /all\r\nAuthorization: Bearer a\r\nCOOKIE: a=b\r\nProxy-Authorization: Basic c\r\nCookie: c=d", "200", `[{"name":"connection","value":"close"},{"name":"host","value":"x"}]`},
			{"GET /all\r\nX-A: \xff", "400", refusal("x-a: not a text that can be stored")},
			{"GET /all?fields=1", "400", refusal("fields: this comes in a header, not in the query")},
			{"POST /all?n=2\r\nX-A: 1\r\nContent-Length: 15\r\n\r\n" + `{"text":"milk"}`, "200", `{"n":2,"count":4,"text":"milk"}`},
			{"POST /all\r\nContent-Length: 27\r\n\r\n" + `{"text":"milk","fields":[]}`, "400", refusal("fields: given twice")},
		}) {
		answer := ask_on(port, c[0])
		testing.expectf(t, status_of(answer) == c[1] && body_of(answer) == c[2], "%s\nexpected %s %s, got %s", c[0], c[1], c[2], answer)
		testing.expectf(t, header(answer, "Vary") == ("*" if strings.has_prefix(c[0], "GET") else ""), "%s\n%s", c[0], answer)
	}
	// As many as a request may have, one of them again and again.
	many := strings.builder_make(context.temp_allocator)
	strings.write_string(&many, "GET /all")
	for i in 0 ..< 97 {
		fmt.sbprintf(&many, "\r\nX-%d: %d", i % 90, i)
	}
	answer := ask_on(port, strings.to_string(many))
	testing.expect(t, status_of(answer) == "200" && strings.count(body_of(answer), `"name"`) == 99 && strings.contains(answer, `{"name":"x-5","value":"5"},{"name":"x-5","value":"95"}`), answer)
}

// Nothing that a client has sent gets into the head of an answer, whatever that is.
@(test)
no_header_comes_back :: proc(t: ^testing.T) {
	@(static) w: With_Keys
	w.app.origins = {"https://a.example"}
	start_with_keys(t, &w, new_key(), contract = contract_that_reads)
	defer stop_with_keys(&w)
	names := []string{"X-Nonsense", "Vary", "Allow", "Location", "Set-Cookie", "ETag", "Server", "Via", "Link", "Origin", "Referer", "X-Request-Id", "Access-Control-Allow-Origin", "Access-Control-Request-Headers", "Content-Disposition", "X-Forwarded-Host"}
	for line in ([]string{"GET /plain", "GET /all", "GET /asks/5", "GET /keyed/1", "OPTIONS /plain", "PUT /plain", "GET /nowhere"}) {
		nonsense := strings.builder_make(context.temp_allocator)
		strings.write_string(&nonsense, line)
		for i in 0 ..< 97 {
			fmt.sbprintf(&nonsense, "\r\n%s%s: nonsense-%d", names[i % len(names)], "" if i < len(names) else fmt.tprint("-", i, sep = ""), i)
		}
		head, _, _ := strings.partition(ask_on(w.server.endpoint.port, strings.to_string(nonsense)), "\r\n\r\n")
		testing.expectf(t, strings.has_prefix(head, "HTTP/1.1 ") && !strings.contains(strings.to_lower(head, context.temp_allocator), "nonsense"), "%s: %s", line, head)
	}
}

// An OPTIONS hears what the address can do. No handler runs for it, no step and no login, and what comes with it is thrown
// away.
@(test)
an_address_says_what_it_can_do :: proc(t: ^testing.T) {
	@(static) w: With_Keys
	start_with_keys(t, &w, new_key(), contract = proc(app: ^App) {
		contract_that_reads(app)
		token(app, Person, "1d")
		route(app, "GET /mine", type_of(look_as_caller), look_as_caller, takes = {.Bearer})
		route(app, "PUT /asks/:id", type_of(with_key), with_key, before = {"checkKey"})
		web(app, "web", {{"app.js", transmute([]byte)string("1")}})
	})
	defer stop_with_keys(&w)
	port := w.server.endpoint.port
	for c in ([][3]string {
			{"/plain", "200", "GET, HEAD, OPTIONS"},
			{"/all", "200", "GET, HEAD, POST, OPTIONS"},
			{"/asks", "200", "POST, OPTIONS"},
			{"/asks/5?x=1", "200", "GET, HEAD, PUT, OPTIONS"},
			{"/mine", "200", "GET, HEAD, OPTIONS"},
			{"/ws/asks", "200", "GET, HEAD, OPTIONS"},
			{"/app.js", "200", "GET, HEAD, OPTIONS"},
			{"/plain\r\nContent-Length: 5\r\n\r\nhello", "200", "GET, HEAD, OPTIONS"},
			{"/plain\r\nTransfer-Encoding: chunked\r\n\r\n2\r\nhi\r\n0\r\n\r\n", "200", "GET, HEAD, OPTIONS"},
			{"/plain\r\nOrigin: https://b.example\r\nSec-Fetch-Site: cross-site\r\nAccess-Control-Request-Method: GET", "200", "GET, HEAD, OPTIONS"},
			{"/nowhere", "404", ""},
			{"/app.css", "404", ""},
		}) {
		answer := ask_on(port, strings.concatenate({"OPTIONS ", c[0]}, context.temp_allocator))
		testing.expectf(t, status_of(answer) == c[1] && header(answer, "Allow") == c[2] && !strings.contains(answer, "Access-Control-"), "%s: %s", c[0], answer)
		testing.expectf(t, c[1] == "404" || body_of(answer) == "" && header(answer, "Content-Length") == "0", "%s: %s", c[0], answer)
	}
	wrong := ask_on(port, "DELETE /asks/5")
	testing.expect(t, status_of(wrong) == "405" && header(wrong, "Allow") == "GET, HEAD, PUT, OPTIONS", wrong)
	context.allocator = context.temp_allocator
	out, _ := call(&w.app, "OPTIONS", "/all", "")
	testing.expect(t, out.status == 200 && out.allow == "GET, HEAD, POST, OPTIONS" && out.response == "")
}

// What an answer depends on is in its Vary, also when it is a refusal. It has the names of the contract, and none that
// somebody has sent.
@(test)
a_get_says_which_headers_it_reads :: proc(t: ^testing.T) {
	@(static) w: With_Keys
	w.app.origins = {"https://a.example"}
	start_with_keys(t, &w, new_key(), contract = contract_that_reads)
	defer stop_with_keys(&w)
	NONSENSE :: "\r\nX-Nonsense: 1\r\nX-More: Vary\r\nVary: X-Mine"
	varies :: proc(answer: string) -> string {
		head, _, _ := strings.partition(answer, "\r\n\r\n")
		names := make([dynamic]string, context.temp_allocator)
		for line in strings.split_lines_iterator(&head) {
			if strings.has_prefix(line, "Vary: ") {
				append(&names, line[len("Vary: "):])
			}
		}
		slice.sort(names[:]) // two of them can come in any order
		return strings.join(names[:], " | ", context.temp_allocator)
	}
	HEADERS :: "Origin | x-title, x-count, if-modified-since, x-colour, x-deep, x-share"
	for c in ([][3]string {
			{"GET /asks/5\r\nX-Title: a", "200", HEADERS},
			{"HEAD /asks/5\r\nX-Title: a", "200", HEADERS},
			{"GET /asks/5", "400", HEADERS},
			{"GET /keyed/1\r\nX-Api-Key: right", "200", "Origin | x-api-key"},
			{"GET /keyed/1\r\nX-Api-Key: other", "403", "Origin | x-api-key"},
			{"GET /plain", "204", "Origin"},
			{"GET /nowhere", "404", "Origin"},
			{"POST /asks\r\nX-Title: a\r\nContent-Length: 13\r\n\r\n" + `{"text":"no"}`, "200", "Origin"}, // nobody keeps the answer to a POST
		}) {
		line, _, more := strings.partition(c[0], "\r\n")
		answer := ask_on(w.server.endpoint.port, fmt.tprintf("%s%s%s%s", line, NONSENSE, "\r\n" if more != "" else "", more))
		testing.expectf(t, status_of(answer) == c[1] && varies(answer) == c[2], "%s\nexpected %s with %q, got %s", c[0], c[1], c[2], answer)
	}
	// The pages of other sites may send what the contract names, and see what an answer has.
	ahead := ask_on(w.server.endpoint.port, "OPTIONS /keyed/1\r\nOrigin: https://a.example\r\nAccess-Control-Request-Method: GET\r\nAccess-Control-Request-Headers: x-api-key")
	testing.expectf(t, header(ahead, "Access-Control-Allow-Headers") == "Authorization, Content-Type, x-api-key, x-title, x-count, if-modified-since, x-colour, x-deep, x-share", "%s", ahead)
}

// A WebSocket brings its headers once, and every message has them.
@(test)
the_headers_of_a_websocket_are_for_all_messages :: proc(t: ^testing.T) {
	@(static) w: With_Keys
	start_with_keys(t, &w, new_key(), contract = contract_that_reads)
	defer stop_with_keys(&w)
	port := w.server.endpoint.port
	c := open_socket(t, port, "/ws/asks", "X-Title: eggs\r\nX-Other: 1\r\nX-Title: ham\r\n")
	defer hang_up(c)
	for _ in 0 ..< 3 {
		say_over(c, `{"text":"milk"}`)
		testing.expect_value(t, hear(c), `text {"title":"eggs, ham","text":"milk"}`)
	}
	say_over(c, `{"text":"milk","x-title":"own"}`)
	testing.expect_value(t, hear(c), "text " + `{"error":"invalid","message":"x-title: given twice"}`)
	_, answer := ask_for(port, "/ws/asks")
	testing.expect(t, status_of(answer) == "400" && body_of(answer) == refusal("x-title: missing"), answer)
}

// ---- answers

@(private = "file")
Note :: struct {id: i64, title: string}
@(private = "file")
Made :: struct {
	location: string `from:"header"`,
	note:     Note `from:"body"`,
}
@(private = "file")
Seen :: struct {
	etag:          Maybe(string) `from:"header"`,
	last_modified: Maybe(Time) `json:"last-modified" from:"header"`,
	note:          Note `from:"body"`,
}
@(private = "file")
Left :: struct {
	left:   i32 `json:"x-left" from:"header"`,
	colour: Colour `json:"x-colour" from:"header"`,
	is_new: bool `json:"x-new" from:"header"`,
	until:  Time `json:"x-until" from:"header"`,
	title:  string,
	count:  Maybe(i64),
}
@(private = "file")
Sent_On :: struct {location: string `from:"header"`}
@(private = "file")
Sent_Away :: struct {location: string `from:"header" to:"anywhere"`}
@(private = "file")
Drawing :: struct {
	etag:  string `from:"header"`,
	image: Bytes `from:"body"`,
}
@(private = "file")
Wants :: struct {text: string}
@(private = "file")
Wants_Seen :: struct {
	etag:  Maybe(string),
	since: Maybe(Time),
}
@(private = "file")
Any_Header :: struct {
	any:  string `json:"x-any" from:"header"`,
	note: Note `from:"body"`,
}
@(private = "file")
Any_Caching :: struct {
	caching: string `json:"cache-control" from:"header"`,
	note:    Note `from:"body"`,
}

@(private = "file")
make_note :: proc(caps: ^Nobody, input: Wants) -> Made {
	return {input.text, {5, "eggs"}}
}
@(private = "file")
look_at :: proc(caps: ^Nobody, input: Wants_Seen) -> Seen {
	return {input.etag, input.since, {5, "eggs"}}
}
@(private = "file")
look_as_caller :: proc(caps: ^Known, input: Wants_Seen) -> Seen {
	return {input.etag, input.since, {5, "eggs"}}
}
@(private = "file")
what_is_left :: proc(caps: ^Nobody) -> Left {
	return {3, .red, true, 1_798_302_221_000_000, "milk", nil}
}
@(private = "file")
send_on :: proc(caps: ^Nobody, input: Wants) -> Sent_On {
	return {input.text}
}
@(private = "file")
send_away :: proc(caps: ^Nobody, input: Wants) -> Sent_Away {
	return {input.text}
}
@(private = "file")
draw :: proc(caps: ^Nobody) -> Drawing {
	return {`"1"`, Bytes(transmute([]byte)string("<svg/>"))}
}
@(private = "file")
as_csv :: proc(caps: ^Nobody) -> string {
	return "a,b\n"
}
@(private = "file")
any_header :: proc(caps: ^Nobody, input: Wants) -> Any_Header {
	return {input.text, {5, "eggs"}}
}
@(private = "file")
any_caching :: proc(caps: ^Nobody, input: Wants) -> Any_Caching {
	return {input.text, {5, "eggs"}}
}
@(private = "file")
own_caching :: proc(caps: ^Known, input: Wants) -> Any_Caching {
	return {input.text, {5, "eggs"}}
}
@(private = "file")
Long :: struct {
	etag: string `from:"header"`,
	text: string `from:"body"`,
}
@(private = "file")
long_text :: proc(caps: ^Nobody) -> Long {
	return {`"v5"`, strings.repeat("eggs ", 1000)}
}
@(private = "file")
send_caller_on :: proc(caps: ^Known) -> Sent_On {
	return {"/notes/5"}
}
@(private = "file")
nothing_for_caller :: proc(caps: ^Known) {}
@(private = "file")
Rows :: struct {
	caller: Person,
	sent:   Sent(Note),
}
@(private = "file")
rows_for_caller :: proc(caps: ^Rows) -> []Note {
	if caps.sent.count > 0 {
		return nil
	}
	notes := make([]Note, 1)
	notes[0] = {5, "eggs"}
	return notes
}

@(private = "file")
person_now :: proc(caps: ^Nobody, input: Person) -> Person {
	return input
}

@(private = "file")
contract_that_says :: proc(app: ^App) {
	@(static) files: [1]runtime.Load_Directory_File
	files = {{"note.html", transmute([]byte)string("<p>{{title}}</p>")}}
	pages(app, files[:])
	token(app, Person, "30d")
	step(app, "step personNow", type_of(person_now), person_now, every = "5m")
	route(app, "PUT /notes", type_of(make_note), make_note, status = 201)
	route(app, "GET /notes", type_of(look_at), look_at)
	route(app, "PUT /look", type_of(look_at), look_at)
	route(app, "GET /note.html", type_of(look_at), look_at, page = "pages/note.html", says = {{"cache-control", "max-age=60"}, {"x-frame-options", "DENY"}})
	route(app, "GET /mine", type_of(look_as_caller), look_as_caller, takes = {.Cookie})
	route(app, "GET /left", type_of(what_is_left), what_is_left, says = {{"x-kind", "long one"}})
	route(app, "GET /on", type_of(send_on), send_on, status = 303)
	route(app, "GET /away", type_of(send_away), send_away, status = 302)
	route(app, "POST /later", type_of(nothing), nothing, status = 202)
	route(app, "GET /drawing", type_of(draw), draw, content = "image/svg+xml")
	route(app, "GET /csv", type_of(as_csv), as_csv, content = "text/csv; charset=utf-8", says = {{"content-disposition", `attachment; filename="a.csv"`}})
	route(app, "GET /any", type_of(any_header), any_header)
	route(app, "GET /caching", type_of(any_caching), any_caching)
	route(app, "GET /mine/caching", type_of(own_caching), own_caching, takes = {.Bearer})
	route(app, "GET /long", type_of(long_text), long_text)
	route(app, "GET /mine/on", type_of(send_caller_on), send_caller_on, status = 302, takes = {.Cookie}, says = {{"cache-control", "private, max-age=3600"}})
	route(app, "GET /mine/nothing", type_of(nothing_for_caller), nothing_for_caller, takes = {.Cookie}, says = {{"cache-control", "private, max-age=3600"}})
	route(app, "GET /mine/rows", type_of(rows_for_caller), rows_for_caller, takes = {.Cookie}, says = {{"cache-control", "private, max-age=3600"}})
}

// headers_in are the lines of an answer with these names, in the order of the answer.
@(private = "file")
headers_in :: proc(answer: string, names: ..string) -> string {
	lines := make([dynamic]string, context.temp_allocator)
	for name in names {
		append(&lines, fmt.tprintf("%s: %s", name, header(answer, name)))
	}
	return strings.join(lines[:], "\n", context.temp_allocator)
}

@(test)
an_answer_has_a_status_and_headers :: proc(t: ^testing.T) {
	@(static) w: With_Keys
	w.app.headers = {{"X-Frame-Options", "SAMEORIGIN"}, {"X-Site", "mine"}}
	start_with_keys(t, &w, new_key(), contract = contract_that_says)
	defer stop_with_keys(&w)
	port := w.server.endpoint.port
	NOTE :: `{"id":5,"title":"eggs"}`
	for c in ([][5]string { // a request, its status, the names of headers, these headers, the body
			{"PUT /notes\r\nContent-Length: 19\r\n\r\n" + `{"text":"/notes/5"}`, "201", "location Content-Type", "location: /notes/5\nContent-Type: application/json", NOTE},
			{"GET /left", "200", "x-left x-colour x-new x-until x-kind Content-Type",
				"x-left: 3\nx-colour: red\nx-new: true\nx-until: Sat, 26 Dec 2026 16:23:41 GMT\nx-kind: long one\nContent-Type: application/json", `{"title":"milk"}`},
			{"GET /on?text=/notes/5", "303", "location Content-Type", "location: /notes/5\nContent-Type: ", ""},
			{"GET /away?text=https://example.com/a?b=c", "302", "location", "location: https://example.com/a?b=c", ""},
			{"POST /later\r\nContent-Length: 0", "202", "Content-Type Content-Length", "Content-Type: \nContent-Length: 0", ""},
			{"GET /csv", "200", "Content-Type X-Content-Type-Options content-disposition Content-Security-Policy",
				"Content-Type: text/csv; charset=utf-8\nX-Content-Type-Options: nosniff\ncontent-disposition: attachment; filename=\"a.csv\"\nContent-Security-Policy: ", "a,b\n"},
			{"GET /drawing", "200", "Content-Type X-Content-Type-Options Content-Security-Policy etag Cache-Control",
				"Content-Type: image/svg+xml\nX-Content-Type-Options: nosniff\nContent-Security-Policy: sandbox\netag: \"1\"\nCache-Control: no-cache", "<svg/>"},
			// What nobody has set is not there, and then the framework says nothing about caches either.
			{"GET /notes", "200", "etag last-modified Cache-Control X-Content-Type-Options", "etag: \nlast-modified: \nCache-Control: \nX-Content-Type-Options: ", NOTE},
			// The contract knows better than --header.
			{"GET /note.html?etag=\"a\"", "200", "x-frame-options X-Site cache-control etag", "x-frame-options: DENY\nX-Site: mine\ncache-control: max-age=60\netag: \"a\"", "<p>eggs</p>"},
		}) {
		answer := ask_on(port, c[0])
		got := headers_in(answer, ..strings.fields(c[2], context.temp_allocator))
		// --header has set this one under its own name, which stays.
		got, _ = strings.replace_all(got, "x-frame-options: \n", fmt.tprintf("x-frame-options: %s\n", header(answer, "X-Frame-Options")), context.temp_allocator)
		testing.expectf(t, status_of(answer) == c[1] && got == c[3] && body_of(answer) == c[4], "%s\nexpected %s\n%s\n%s\ngot %s", c[0], c[1], c[3], c[4], answer)
	}
	head := ask_on(port, "HEAD /notes?etag=\"a\"")
	testing.expect(t, status_of(head) == "200" && header(head, "etag") == `"a"` && header(head, "Content-Length") == fmt.tprint(len(NOTE)) && body_of(head) == "", head)
}

// Whatever a handler returns, a client never gets a header of its own into an answer, and is never sent to another site
// that the contract does not allow. The turn has failed then.
@(test)
what_cannot_stand_in_a_header_fails :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	app: App
	testing.expect_value(t, open(&app, contract_that_says), "")
	fails := [?]string{"a\r\nSet-Cookie: session=1", "a\nb", "a\rb", "ก", "é", "a\tb", "a\x7f", "a\x01b", " a", "a "}
	for c in ([]struct {
			path:    string,
			right:   []string,
			is_also: []string, // wrong for this one
		} {
			{"/on", {"/", "/notes/5", "/a?b=//c", "/ok"}, {"//example.com", "https://example.com", `/\example.com`, `\/example.com`, "notes/5", "", "/a b", "javascript:alert(1)"}},
			{"/away", {"/", "//example.com", "https://example.com/a"}, {"", "/a b", `https:\\example.com`}},
			{"/notes", {`"v5"`, `W/"v5"`, `""`}, {"v5", `"v5`, `v5"`, `"v"5"`, `"`, "", `W/v5`, `w/"v5"`, `"v 5"`}},
			{"/any", {"", "a b", "public"}, {}},
			{"/caching", {"public", "max-age=5"}, {}},
			{"/mine/caching", {"private", "max-age=5, Private", "no-store", "no-cache ,private"}, {"public", "max-age=5", "", "privately", "no-cache"}},
		}) {
		caller := Person{7}
		field := "etag" if c.path == "/notes" else "text"
		asked :: proc(app: ^App, path, field, value: string, caller: rawptr) -> Outcome {
			query := strings.builder_make()
			for b in transmute([]byte)value {
				fmt.sbprintf(&query, "%%%2X", b)
			}
			text, _ := strings.replace_all(strings.to_string(query), " ", "0")
			out, _ := call(app, "GET", fmt.aprintf("%s?%s=%s", path, field, text), "", caller)
			return out
		}
		for value in c.right {
			out := asked(&app, c.path, field, value, &caller)
			testing.expectf(t, out.status < 400 && len(out.headers) == 1 && out.headers[0][1] == value, "%s with %q: %v", c.path, value, out)
		}
		for list in ([][]string{fails[:], c.is_also}) {
			for value in list {
				out := asked(&app, c.path, field, value, &caller)
				testing.expectf(t, out.status == 500 && len(out.headers) == 0 && out.page == "" && strings.contains(out.fault, "of its answer is"), "%s with %q: %v", c.path, value, out)
			}
		}
	}
}

// A client that has the answer already hears so, and gets nothing twice.
@(test)
a_client_that_has_it_hears_only_that :: proc(t: ^testing.T) {
	@(static) w: With_Keys
	w.app.compress = true
	key := new_key()
	start_with_keys(t, &w, key, contract = contract_that_says)
	defer stop_with_keys(&w)
	port := w.server.endpoint.port
	V5 :: `?etag="v5"`
	SINCE :: "?since=2026-12-26T16:23:41Z"
	for c in ([][2]string {
			{"GET /notes" + V5, "200"},
			{"GET /notes" + V5 + "\r\nIf-None-Match: \"v5\"", "304"},
			{"HEAD /notes" + V5 + "\r\nIf-None-Match: \"v5\"", "304"},
			{"GET /notes" + V5 + "\r\nIf-None-Match: \"v4\", \"v5\"", "304"},
			{"GET /notes" + V5 + "\r\nIf-None-Match: \"v4\"\r\nIf-None-Match: \"v5\"", "304"},
			{"GET /notes" + V5 + "\r\nIf-None-Match: W/\"v5\"", "304"},
			{"GET /notes" + V5 + "\r\nIf-None-Match: *", "304"},
			{"GET /notes?etag=W/\"v5\"\r\nIf-None-Match: \"v5\"", "304"},
			{"GET /notes" + V5 + "\r\nIf-None-Match: \"v4\"", "200"},
			{"GET /notes" + V5 + "\r\nIf-None-Match: v5", "200"},
			{"GET /notes" + SINCE + "\r\nIf-Modified-Since: Sat, 26 Dec 2026 16:23:41 GMT", "304"},
			{"GET /notes" + SINCE + "\r\nIf-Modified-Since: Sat, 26 Dec 2026 16:23:40 GMT", "200"},
			{"GET /notes" + SINCE + "\r\nIf-Modified-Since: yesterday", "200"},
			{"GET /notes" + SINCE + "&etag=\"v5\"\r\nIf-None-Match: \"v4\"\r\nIf-Modified-Since: Sat, 26 Dec 2026 16:23:41 GMT", "200"}, // the ETag counts more
			{"GET /notes\r\nIf-None-Match: \"v5\"", "200"},
			{"GET /note.html" + V5 + "\r\nIf-None-Match: \"v5\"", "304"},
			{"GET /drawing\r\nIf-None-Match: \"1\"", "304"},
			// It has changed something, so its answer is news.
			{"PUT /look\r\nIf-None-Match: \"v5\"\r\nContent-Length: 17\r\n\r\n" + `{"etag":"\"v5\""}`, "200"},
		}) {
		answer := ask_on(port, c[0])
		testing.expectf(t, status_of(answer) == c[1], "%s\nexpected %s, got %s", c[0], c[1], answer)
		if c[1] == "304" {
			testing.expectf(t, body_of(answer) == "" && header(answer, "Content-Type") == "", "%s: %s", c[0], answer)
			testing.expectf(t, header(answer, "Cache-Control") == "no-cache" || header(answer, "cache-control") == "max-age=60", "%s: %s", c[0], answer)
			testing.expectf(t, header(answer, "etag") != "" || header(answer, "last-modified") != "", "%s: %s", c[0], answer)
		}
	}
	// What a 304 says about caches is what the whole answer says, also when that is compressed.
	for coding in ([]string{"gzip", "identity"}) {
		line := fmt.tprintf("GET /long\r\nAccept-Encoding: %s", coding)
		whole, again := ask_on(port, line), ask_on(port, fmt.tprintf("%s\r\nIf-None-Match: \"v5\"", line))
		testing.expectf(t, status_of(whole) == "200" && status_of(again) == "304", "%s\n%s", whole, again)
		says :: proc(answer: string) -> string {
			return headers_in(strings.to_lower(answer, context.temp_allocator), "etag", "vary", "cache-control")
		}
		tag := `w/"v5"` if coding == "gzip" else `"v5"`
		testing.expect_value(t, says(whole), fmt.tprintf("etag: %s\nvary: accept-encoding\ncache-control: no-cache", tag))
		testing.expect_value(t, says(again), says(whole))
	}
	// Whoever is logged in keeps an answer for themselves. When the login is made fresh, it goes along with the whole answer.
	for from in ([]time.Duration{0, -10 * time.Minute}) {
		token := sealed_with(key, `{"user":7`, from = from, kind = w.app.token.kind)
		answer := ask_on(port, fmt.tprintf("GET /mine%s\r\nIf-None-Match: \"v5\"\r\nCookie: %s=%s", V5, cookie_name(&w.app), token))
		if from == 0 {
			testing.expect(t, status_of(answer) == "304" && header(answer, "Cache-Control") == "private, no-cache" && header(answer, "Set-Cookie") == "", answer)
		} else {
			testing.expect(t, status_of(answer) == "200" && header(answer, "Cache-Control") == "no-store" && header(answer, "Set-Cookie") != "" && body_of(answer) != "", answer)
		}
	}
}

@(test)
a_story_has_what_the_handler_returned :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	AT :: "2026-12-26T16:23:41.000Z\t"
	for c in ([]struct {
			line:        string,
			differences: int,
		} {
			{AT + "-\tPUT /notes\t{\"text\":\"/notes/5\"}\t201\t{\"location\":\"/notes/5\",\"note\":{\"id\":5,\"title\":\"eggs\"}}\t-", 0},
			{AT + "-\tPUT /notes\t{\"text\":\"/notes/5\"}\t200\t{\"location\":\"/notes/5\",\"note\":{\"id\":5,\"title\":\"eggs\"}}\t-", 1},
			{AT + "-\tPUT /notes\t{\"text\":\"/notes/5\"}\t201\t{\"location\":\"/notes/6\",\"note\":{\"id\":5,\"title\":\"eggs\"}}\t-", 1},
			{AT + "-\tPUT /notes\t{\"text\":\"/notes/5\"}\t201\t{\"id\":5,\"title\":\"eggs\"}\t-", 1},
			{AT + "-\tGET /on\t{\"text\":\"/notes/5\"}\t303\t{ \"location\": \"/notes/5\" }\t-", 0},
			{AT + "-\tGET /notes\t{\"etag\":\"\\\"5\\\"\"}\t200\t{\"etag\":\"\\\"5\\\"\",\"note\":{\"id\":5,\"title\":\"eggs\"}}\t-", 0},
			{AT + "-\tPOST /later\t{}\t202\t-\t-", 0},
			{AT + "-\tPOST /later\t{}\t204\t-\t-", 1},
			{AT + "-\tGET /note.html\t{\"etag\":\"\\\"5\\\"\"}\t200\t\"<p>eggs</p>\"\t-", 0},
			{AT + "-\tGET /left\t{}\t200\t{\"x-left\":3,\"x-colour\":\"red\",\"x-new\":true,\"x-until\":\"2026-12-26T16:23:41.000Z\",\"title\":\"milk\"}\t-", 0},
		}) {
		app: App
		testing.expect_value(t, open_to_try(&app, contract_that_says, nil), "")
		testing.expectf(t, replay(&app, "story", c.line) == c.differences, "%s", c.line)
	}
	app: App
	testing.expect_value(t, open_to_try(&app, contract_that_reads, nil), "")
	testing.expect_value(t, replay(&app, "story", AT + "-\tGET /keyed/:id\t{\"id\":1,\"x-api-key\":\"right\"}\t200\t\"right\"\t-"), 0)
	testing.expect_value(t, replay(&app, "story", AT + "-\tstep checkKey\t{\"x-api-key\":\"wrong\"}\t403\t{\"error\":\"wrong_key\",\"message\":\"no such key\"}\t-"), 0)
}

// A record of a live app plays again, with what came in headers and what went out in them.
@(test)
headers_are_in_a_record :: proc(t: ^testing.T) {
	@(static) w: With_Keys
	start_with_keys(t, &w, new_key(), contract = contract_that_says, records = true)
	defer stop_with_keys(&w)
	lasting := context.allocator
	defer context.allocator = lasting
	context.allocator = context.temp_allocator
	port := w.server.endpoint.port
	made := ask_on(port, "PUT /notes\r\nContent-Length: 19\r\n\r\n" + `{"text":"/notes/5"}`)
	testing.expect(t, status_of(made) == "201" && header(made, "location") == "/notes/5" && body_of(made) == `{"id":5,"title":"eggs"}`, made)
	on := ask_on(port, "GET /on?text=/notes/5")
	testing.expect(t, status_of(on) == "303" && body_of(on) == "", on)
	known := ask_on(port, "GET /notes?etag=\"v5\"\r\nIf-None-Match: \"v5\"")
	testing.expect(t, status_of(known) == "304", known)
	record := string(os.read_entire_file(w.record, context.allocator) or_else nil)
	for text in ([]string{"\t201\t{\"location\":\"/notes/5\",\"note\":", "\t303\t{\"location\":\"/notes/5\"}\t", "\t200\t{\"etag\":\"\\\"v5\\\"\",\"note\":"}) {
		testing.expectf(t, strings.contains(record, text), "%s is not in %s", text, record)
	}
	again: App
	testing.expect_value(t, open_to_try(&again, contract_that_says, nil), "")
	testing.expect_value(t, replay(&again, "record", record), 0)
}

// The generator says these with better words. This is for a contract that somebody wrote by hand.
@(test)
bad_headers_are_named :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	Two_Bodies :: struct {a, b: Note `from:"body"`}
	two_bodies :: proc(caps: ^Nobody) -> Two_Bodies {return {}}
	Beside :: struct {
		a: Note `from:"body"`,
		b: Note,
	}
	beside :: proc(caps: ^Nobody) -> Beside {return {}}
	List_Out :: struct {a: []string `from:"header"`}
	list_out :: proc(caps: ^Nobody) -> List_Out {return {}}
	Vary_Out :: struct {vary: string `from:"header"`}
	vary_out :: proc(caps: ^Nobody) -> Vary_Out {return {}}
	List_In :: struct {a: []string `from:"header"`}
	list_in :: proc(caps: ^Nobody, input: List_In) {}
	Cookie_In :: struct {cookie: string `from:"header"`}
	cookie_in :: proc(caps: ^Nobody, input: Cookie_In) {}
	Large_In :: struct {a: string `json:"X-A" from:"header"`}
	large_in :: proc(caps: ^Nobody, input: Large_In) {}
	Login_In :: struct {authorization: string `from:"header"`}
	login_in :: proc(caps: ^Nobody, input: Login_In) {}
	number :: proc(caps: ^Nobody) -> i64 {return 0}
	Texts_In :: struct {a: []string `from:"headers"`}
	texts_in :: proc(caps: ^Nobody, input: Texts_In) {}
	all_in :: proc(caps: ^Nobody, input: All_Sent) {}
	for c in ([]struct {
			contract: proc(app: ^App),
			problem:  string,
		} {
			{proc(app: ^App) {route(app, "GET /a", type_of(two_bodies), two_bodies)}, "GET /a: b: an answer has one body"},
			{proc(app: ^App) {route(app, "GET /a", type_of(beside), beside)}, "GET /a: a is the body, and other fields are neither in it nor headers"},
			{proc(app: ^App) {route(app, "GET /a", type_of(list_out), list_out)}, "GET /a: a: a header is one number, text, bool, enum or time"},
			{proc(app: ^App) {route(app, "GET /a", type_of(vary_out), vary_out)}, "GET /a: the framework writes the header vary itself"},
			{proc(app: ^App) {route(app, "GET /a", type_of(list_in), list_in)}, "GET /a: a: a header is one number, text, bool, enum or time"},
			{proc(app: ^App) {route(app, "GET /a", type_of(cookie_in), cookie_in)}, "GET /a: cookie: this header is for the framework, and not for an app"},
			{proc(app: ^App) {route(app, "GET /a", type_of(large_in), large_in)}, "GET /a: X-A: a header is called by its name in small letters"},
			{proc(app: ^App) {route(app, "GET /a", type_of(texts_in), texts_in)}, "GET /a: a: all headers of a request are a []runik.Header"},
			{proc(app: ^App) {route(app, "WS /a", type_of(all_in), all_in)}, "WS /a: fields: only an operation that answers a request gets all headers of it"},
			{proc(app: ^App) {step(app, "step a", type_of(all_in), all_in)}, "step a: fields: only an operation that answers a request gets all headers of it"},
			{proc(app: ^App) {token(app, Person, "1d"); route(app, "GET /a", type_of(login_in), login_in)}, "GET /a: authorization: this header is for the framework, and not for an app"},
			{proc(app: ^App) {route(app, "GET /a", type_of(login_in), login_in)}, ""}, // an app without tokens has a use for it
			{proc(app: ^App) {route(app, "GET /a", type_of(nothing), nothing, says = {{"set-cookie", "a=b"}})}, "GET /a: the framework writes the header set-cookie itself"},
			{proc(app: ^App) {route(app, "GET /a", type_of(nothing), nothing, says = {{"access-control-allow-origin", "*"}})}, "GET /a: the framework writes the header access-control-allow-origin itself"},
			{proc(app: ^App) {route(app, "GET /a", type_of(nothing), nothing, says = {{"x-a", "a\r\nb"}})}, `GET /a: "a\r\nb" cannot stand in the header x-a`},
			{proc(app: ^App) {route(app, "GET /a", type_of(nothing), nothing, says = {{"X-A", "a"}})}, `GET /a: "X-A" is no name of a header in small letters`},
			{proc(app: ^App) {route(app, "GET /a", type_of(send_on), send_on, status = 303, says = {{"location", "/b"}})}, "GET /a: its answer has the header location twice"},
			{proc(app: ^App) {route(app, "GET /a", type_of(nothing), nothing, status = 404)}, "GET /a: an answer does not succeed with a 404"},
			{proc(app: ^App) {route(app, "GET /a", type_of(nothing), nothing, status = 304)}, "GET /a: an answer does not succeed with a 304"},
			{proc(app: ^App) {route(app, "GET /a", type_of(nothing), nothing, status = 206)}, "GET /a: an answer does not succeed with a 206"},
			{proc(app: ^App) {route(app, "GET /a", type_of(nothing), nothing, status = 303)}, "GET /a: a 303 needs the header location"},
			{proc(app: ^App) {route(app, "GET /a", type_of(nothing), nothing, status = 303, says = {{"location", "/b"}})}, ""},
			{proc(app: ^App) {route(app, "GET /a", type_of(number), number, status = 204)}, "GET /a: an answer with a 204 has no body"},
			{proc(app: ^App) {route(app, "GET /a", type_of(number), number, content = "text/csv")}, "GET /a: only a text or bytes can be text/csv"},
			{proc(app: ^App) {route(app, "GET /a", type_of(nothing), nothing, content = "text/csv")}, "GET /a: only a text or bytes can be text/csv"},
			{proc(app: ^App) {route(app, "GET /a", type_of(as_csv), as_csv, content = "text/html; charset=utf-8")}, "GET /a: HTML comes out of a page, where every value is escaped"},
			{proc(app: ^App) {route(app, "WS /a", type_of(nothing), nothing, status = 201)}, "WS /a: its answer has no status and no headers of its own, because it is for a step, for a WebSocket or a token"},
			{proc(app: ^App) {step(app, "step a", type_of(send_on), send_on)}, "step a: its answer has no status and no headers of its own, because it is for a step, for a WebSocket or a token"},
			{proc(app: ^App) {
					token(app, Person, "1d")
					route(app, "GET /a", type_of(look_as_caller), look_as_caller, takes = {.Bearer}, says = {{"cache-control", "public"}})
				}, "GET /a: who is logged in gets an answer of their own, so its cache-control says private or no-store"},
		}) {
		app: App
		problem := open(&app, c.contract)
		testing.expectf(t, problem == c.problem || c.problem != "" && strings.has_suffix(problem, c.problem), "expected %q, got %q", c.problem, problem)
	}
}
