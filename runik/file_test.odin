#+build !freestanding
package runik

import "core:fmt"
import "core:strings"
import "core:testing"

@(private = "file")
Nobody :: struct {now: Time}
@(private = "file")
Whole :: struct {photo: File `from:"body"`}
@(private = "file")
Tagged :: struct {
	etag:  string `from:"header"`,
	photo: File `from:"body"`,
}
@(private = "file")
Slow :: struct {wait: Wait}
@(private = "file")
Typed :: struct {type: string}

@(private = "file")
give_back :: proc(caps: ^Nobody, input: Whole) -> File {
	return input.photo
}
@(private = "file")
show :: proc(caps: ^Nobody, input: File) -> File {
	return input
}
@(private = "file")
letters :: proc(caps: ^Nobody) -> Tagged {
	return {`"v1"`, {contents = Bytes(transmute([]byte)strings.repeat("abcdefghij", 200)), content_type = "text/plain"}}
}

// With `wait` a handler runs on a thread of its own when there is no sandbox.
@(private = "file")
from_another_thread :: proc(caps: ^Slow, input: Typed) -> File {
	return {contents = Bytes(transmute([]byte)string("photo")), content_type = strings.clone(input.type)}
}

@(private = "file")
contract_with_files :: proc(app: ^App) {
	route(app, "GET /slow", type_of(from_another_thread), from_another_thread)
	route(app, "PUT /back", type_of(give_back), give_back)
	route(app, "POST /show", type_of(show), show)
	route(app, "GET /letters", type_of(letters), letters)
	route(app, "POST /made", type_of(show), show, status = 201)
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

// Its type and its name are what somebody else has said. So neither can do any harm, and neither can make the turn fail.
@(test)
a_file_has_a_type_and_a_name :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	app: App
	testing.expect_value(t, open(&app, contract_with_files), "")
	NONE :: "application/octet-stream"
	PLAIN :: "text/plain; charset=utf-8"
	show_it :: proc(app: ^App, type, name: Maybe(string)) -> (content, disposition: string) {
		input, _ := to_json(File{contents = Bytes(transmute([]byte)string("a")), content_type = type, filename = name})
		out, _ := call(app, "POST", "/show", input)
		fmt.assertf(out.status == 200 && out.page == "a" && len(out.headers) < 2, "%v", out)
		return out.content, out.headers[0][1] if len(out.headers) == 1 else ""
	}
	for c in ([][2]string {
			{"image/png", "image/png"},
			{"Image/SVG+XML", "image/svg+xml"},
			{"text/html;charset=UTF-8", "text/html; charset=UTF-8"},
			{"text/csv ;   header=present", "text/csv; header=present"},
			{"image/png;", "image/png"},
			// No page can load these as a script.
			{"text/javascript", PLAIN},
			{"Application/JavaScript; charset=utf-8", PLAIN},
			{"application/x-javascript", PLAIN},
			{"text/javascript1.5", PLAIN},
			{"application/ecmascript", PLAIN},
			{"text/jscript", PLAIN},
			{"text/LiveScript", PLAIN},
			// And these are no types.
			{"", NONE},
			{"png", NONE},
			{"image/", NONE},
			{"/png", NONE},
			{"image /png", NONE},
			{"image/p ng", NONE},
			{"image/png\r\nSet-Cookie: a=b", NONE},
			{"image/png; a=\r\nb", NONE},
			{"ภาพ/png", NONE},
			{"image/png; a=ก", NONE},
		}) {
		content, _ := show_it(&app, c[0], nil)
		testing.expectf(t, content == c[1], "%q goes out as %q, and not as %q", c[0], content, c[1])
	}
	content, disposition := show_it(&app, nil, nil)
	testing.expect(t, content == NONE && disposition == "", content)

	STAR :: "; filename*=UTF-8''"
	for c in ([][2]string {
			{"", ""}, // it is shown, and not saved
			{"a.png", `attachment; filename="a.png"`},
			{"my cat (2).png", `attachment; filename="my cat (2).png"`},
			{"a=b?.png", `attachment; filename="a=b?.png"`},
			{"=?utf-8?B?YS5leGU=?=", `attachment; filename="=?utf-8?B?YS5leGU=?="` + STAR + "%3D%3Futf-8%3FB%3FYS5leGU%3D%3F%3D"},
			{"ภาพ 1.png", `attachment; filename="___ 1.png"` + STAR + "%E0%B8%A0%E0%B8%B2%E0%B8%9E%201.png"},
			{`a"b%22c.png`, `attachment; filename="a_b_22c.png"` + STAR + "a%22b%2522c.png"},
			{"../../etc/passwd", `attachment; filename=".._.._etc_passwd"`},
			{`C:\a.png`, `attachment; filename="C:_a.png"`},
			{"a\r\nSet-Cookie: b.png", `attachment; filename="a__Set-Cookie: b.png"`},
			{"photo\u202egnp.exe", `attachment; filename="photo_gnp.exe"`}, // it would be shown as photoexe.png
			{"🥚.png", `attachment; filename="_.png"` + STAR + "%F0%9F%A5%9A.png"},
		}) {
		_, said := show_it(&app, "image/png", c[0])
		testing.expectf(t, said == c[1], "%q is called\n%s, and not\n%s", c[0], said, c[1])
		testing.expect(t, fits_in_header(said), said)
	}
	_, long := show_it(&app, nil, strings.repeat("ก", 1000))
	testing.expect_value(t, strings.count(long, "%E0%B8%81"), 85) // of 255 bytes
}

// Whoever opens a file that somebody else has sent gets nothing that runs in the name of the app.
@(test)
a_file_is_no_page_of_the_app :: proc(t: ^testing.T) {
	@(static) w: With_Keys
	w.app.compress = true
	start_with_keys(t, &w, new_key(), contract = contract_with_files)
	defer stop_with_keys(&w)
	port := w.server.endpoint.port
	LONG :: "0123456789012345678901234567890123456789012345678901234567890123456789012345678901234567890123456789012345678901234567890123456789" +
		"0123456789012345678901234567890123456789012345678901234567890123456789012345678901234567890123456789012345678901234567890123456789"
	SCRIPT :: "<script>steal()</script>"
	for c in ([][3]string {
			{"text/html", "text/html", "sandbox"},
			{"text/HTML; charset=utf-8", "text/html; charset=utf-8", "sandbox"},
			{"application/xhtml+xml", "application/xhtml+xml", "sandbox"},
			{"image/svg+xml", "image/svg+xml", "sandbox"},
			{"text/xml", "text/xml", "sandbox"},
			{"application/xml; charset=utf-8", "application/xml; charset=utf-8", "sandbox"},
			{"text/xsl", "text/xsl", "sandbox"}, // Chromium shows it as XML
			{"image/png;x=y,text/html", "image/png", ""}, // and takes the last one of these for the type
			{"video/webm;codecs=vp8,opus", "video/webm", ""}, // which it says itself about a film that it has recorded
			{"multipart/x-mixed-replace; boundary=b", "application/octet-stream", ""}, // its parts have types of their own
			{"text/plain, text/html", "application/octet-stream", ""},
			{"text/x-anything", "text/x-anything", "sandbox"},
			{"image/png; a=" + LONG, "application/octet-stream", ""}, // no proxy takes a header without an end
			{"application/pdf", "application/pdf", ""}, // Chrome shows none in a sandbox
			{"text/javascript", "text/plain; charset=utf-8", ""},
			{"image/png", "image/png", ""},
			{"nonsense", "application/octet-stream", ""},
		}) {
		answer := ask_on(port, fmt.tprintf("PUT /back\r\nContent-Type: %s\r\nAccept-Encoding: gzip\r\nContent-Length: %d\r\n\r\n%s", c[0], len(SCRIPT), SCRIPT))
		testing.expectf(t, status_of(answer) == "200" && body_of(answer) == SCRIPT, "%s: %s", c[0], answer)
		testing.expectf(t, header(answer, "X-Content-Type-Options") == "nosniff" && header(answer, "Content-Type") == c[1] && header(answer, "Content-Security-Policy") == c[2], "%s: %s", c[0], answer)
	}
}

@(test)
a_file_from_another_thread_has_its_type :: proc(t: ^testing.T) {
	@(static) w: With_Keys
	w.app.origins = {"https://www.example.com"}
	start_with_keys(t, &w, new_key(), contract = contract_with_files)
	defer stop_with_keys(&w)
	for i in 0 ..< 10 {
		type := fmt.tprintf("image/a-long-name-for-number-%d", i)
		answer := ask_on(w.server.endpoint.port, fmt.tprintf("GET /slow?type=%s\r\nOrigin: https://www.example.com", type))
		testing.expectf(t, header(answer, "Content-Type") == type && body_of(answer) == "photo", "%s: %s", type, answer)
		// A page of a site that --origin names can read what the file is called.
		testing.expect(t, strings.contains(header(answer, "Access-Control-Expose-Headers"), ", Content-Disposition"), answer)
	}
}

// A client can ask for a part of a file, as it can for a file of web. All of it goes out as it is, also with --compress, so
// that the bytes of a part are those of the whole.
@(test)
a_client_gets_a_part_of_a_file :: proc(t: ^testing.T) {
	@(static) w: With_Keys
	w.app.compress = true
	start_with_keys(t, &w, new_key(), contract = contract_with_files)
	defer stop_with_keys(&w)
	port := w.server.endpoint.port
	for c in ([][4]string {
			{"", "200", "", "2000"},
			{"Range: bytes=3-5", "206", "bytes 3-5/2000", "def"},
			{"Range: bytes=-2", "206", "bytes 1998-1999/2000", "ij"},
			{"Range: bytes=1997-", "206", "bytes 1997-1999/2000", "hij"},
			{"Range: bytes=2000-", "416", "bytes */2000", ""},
			{"Range: bytes=3-5\r\nIf-Range: \"v1\"", "206", "bytes 3-5/2000", "def"},
			{"Range: bytes=3-5\r\nIf-Range: \"v0\"", "200", "", "2000"}, // it has changed since, so a part would not fit
			{"Range: bytes=3-5\r\nIf-None-Match: \"v1\"", "304", "", ""},
			{"Accept-Encoding: gzip, br", "200", "", "2000"},
		}) {
		answer := ask_on(port, fmt.tprintf("GET /letters%s%s", "\r\n" if c[0] != "" else "", c[0]))
		body := body_of(answer)
		testing.expectf(t, status_of(answer) == c[1] && header(answer, "Content-Range") == c[2], "%s: expected %s, got %s", c[0], c[1], answer)
		testing.expectf(t, body == c[3] || fmt.tprint(len(body)) == c[3] && strings.has_prefix(body, "abcdefghijab"), "%s: %s", c[0], answer)
		testing.expectf(t, header(answer, "Content-Encoding") == "" && header(answer, "Vary") == "" && header(answer, "etag") == `"v1"`, "%s: %s", c[0], answer)
		testing.expectf(t, c[1] == "304" || header(answer, "Accept-Ranges") == "bytes", "%s: %s", c[0], answer)
	}
	head := ask_on(port, "HEAD /letters")
	testing.expect(t, status_of(head) == "200" && header(head, "Content-Length") == "2000" && body_of(head) == "", head)
	made := ask_on(port, "POST /made\r\nRange: bytes=0-0\r\nContent-Length: 21\r\n\r\n" + `{"contents": "YWJj" }`)
	testing.expect(t, status_of(made) == "201" && body_of(made) == "abc" && header(made, "Content-Type") == "application/octet-stream", made)
}

@(test)
a_file_comes_as_the_whole_body :: proc(t: ^testing.T) {
	@(static) w: With_Keys
	start_with_keys(t, &w, new_key(), contract = contract_with_files)
	defer stop_with_keys(&w)
	port := w.server.endpoint.port
	put :: proc(port: int, header, body: string) -> string {
		return ask_on(port, fmt.tprintf("PUT /back%s\r\nContent-Length: %d\r\n\r\n%s", header, len(body), body))
	}
	every: [256]byte
	for &b, i in every {
		b = byte(i)
	}
	large := make([]byte, 10_000_000, context.temp_allocator)
	for &b, i in large {
		b = byte(i * 7 + i / 251)
	}
	for body in ([]string{"", string(every[:]), `{"contents":"YQ=="}`, string(large)}) {
		answer := put(port, "\r\nContent-Type: image/x-every", body)
		testing.expectf(t, status_of(answer) == "200" && body_of(answer) == body && header(answer, "Content-Type") == "image/x-every", "%d bytes: %d came back, %.200s", len(body), len(body_of(answer)), answer)
	}
	bare := put(port, "", "a")
	testing.expect(t, status_of(bare) == "200" && header(bare, "Content-Type") == "application/octet-stream" && header(bare, "Content-Disposition") == "", bare)
	// It may be JSON, which is a file like any other here.
	json := put(port, "\r\nContent-Type: application/json", "[1")
	testing.expect(t, body_of(json) == "[1" && header(json, "Content-Type") == "application/json", json)
	wrong := put(port, "\r\nContent-Type: image/\xff", "a")
	testing.expect(t, status_of(wrong) == "400" && strings.contains(wrong, "the Content-Type is not UTF-8"), wrong)
}

@(test)
a_story_has_the_file_as_json :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	AT :: "2026-12-26T16:23:41.000Z\t-\t"
	app: App
	testing.expect_value(t, open_to_try(&app, contract_with_files, nil), "")
	for c in ([]struct {
			line:        string,
			differences: int,
		} {
			{AT + "PUT /back\t{\"photo\":{\"contents\":\"YQ==\",\"filename\":\"ก.png\",\"contentType\":\"image/png\"}}\t200\t{\"filename\":\"ก.png\",\"contents\":\"YQ==\",\"contentType\":\"image/png\"}\t-", 0},
			{AT + "PUT /back\t{\"photo\":{\"contents\":\"YQ==\",\"filename\":\"a.png\"}}\t200\t{\"contents\":\"YQ==\"}\t-", 1},
			{AT + "PUT /back\t{\"photo\":{\"contents\":\"YQ==\",\"contentType\":\"text/javascript\"}}\t200\t{\"contents\":\"YQ==\",\"contentType\":\"text/javascript\"}\t-", 0},
			{AT + "POST /made\t{\"contents\":\"\"}\t201\t{\"contents\":\"\"}\t-", 0},
		}) {
		testing.expectf(t, replay(&app, "story", c.line) == c.differences, "%s", c.line)
	}
}

@(test)
bad_files_are_named :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	Named :: struct {
		name:  string `json:"content-disposition" from:"header"`,
		photo: File `from:"body"`,
	}
	named :: proc(caps: ^Nobody) -> Named {return {}}
	one :: proc(caps: ^Nobody) -> File {return {}}
	take :: proc(caps: ^Nobody, input: Whole) {}
	Told :: struct {text: string}
	for c in ([]struct {
			contract: proc(app: ^App),
			problem:  string,
		} {
			{proc(app: ^App) {route(app, "GET /a", type_of(named), named)}, "GET /a: a runik.File says itself of what type it is, and what it is called"},
			{proc(app: ^App) {route(app, "GET /a", type_of(one), one, content = "image/png")}, "GET /a: a runik.File says itself of what type it is, and what it is called"},
			{proc(app: ^App) {route(app, "WS /a", type_of(one), one)}, "WS /a: a message says no type, so it is no runik.File: take runik.Bytes"},
			{proc(app: ^App) {route(app, "WS /a", type_of(take), take)}, "WS /a: a message says no type, so it is no runik.File: take runik.Bytes"},
			{proc(app: ^App) {route(app, "GET /a", type_of(one), one, hears = {Told})}, "GET /a: the first message is a text, so its answer cannot be bytes"},
		}) {
		app: App
		problem := open(&app, c.contract)
		testing.expectf(t, strings.has_suffix(problem, c.problem), "expected %q, got %q", c.problem, problem)
	}
}
