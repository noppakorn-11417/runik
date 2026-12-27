#+build !freestanding
package runik

import "core:fmt"
import "core:strings"
import "core:testing"

@(private = "file")
Nobody :: struct {now: Time}
@(private = "file")
Colour :: enum u8 {red, green}
@(private = "file")
Filled :: struct {
	id:     i64,
	next:   string `from:"query" default:"/"`,
	key:    Maybe(string) `json:"x-key" from:"header"`,
	title:  string `rule:"min=1 max=9"`,
	count:  i32 `default:"1"`,
	price:  Maybe(f64),
	until:  Maybe(Time),
	colour: Maybe(Colour),
	is_new: bool `json:"isNew" default:"false"`,
	is_old: Maybe(bool) `json:"isOld"`,
	tags:   []string `rule:"max=2"`,
	counts: []i64,
	names:  Maybe([]string),
	photo:  Maybe(File),
	more:   []File,
}
@(private = "file")
Picture :: struct {title: string, text: Maybe(string), done: bool `default:"false"`, count: i32 `default:"5"`, photo: File, none: Maybe(File)}
@(private = "file")
Plain :: struct {title, text: string, done: bool `default:"false"`, count: Maybe(i32), tags: []string}

// Each gives back what it got, so a test sees the input as the JSON that a story has.
@(private = "file")
fill :: proc(caps: ^Nobody, input: Filled) -> Back(Filled) {
	return {input}
}
@(private = "file")
picture :: proc(caps: ^Nobody, input: Picture) -> Back(Picture) {
	return {input}
}
@(private = "file")
plain :: proc(caps: ^Nobody, input: Plain) -> Back(Plain) {
	return {input}
}
@(private = "file")
Back :: struct($T: typeid) {input: T}

@(private = "file")
contract_with_forms :: proc(app: ^App) {
	route(app, "POST /filled/:id", type_of(fill), fill, form = true)
	route(app, "POST /json/:id", type_of(fill), fill)
	route(app, "POST /picture", type_of(picture), picture, form = true)
	route(app, "POST /plain", type_of(plain), plain, form = true)
}

@(private = "file")
URLENCODED :: "application/x-www-form-urlencoded"
@(private = "file")
MULTIPART :: "multipart/form-data; boundary=x"

// multipart makes a form of `name|text`, or of `name|filename|type|bytes` for a file.
@(private = "file")
multipart :: proc(fields: ..string) -> string {
	b := strings.builder_make(context.temp_allocator)
	for field in fields {
		parts := strings.split_n(field, "|", 4, context.temp_allocator)
		fmt.sbprintf(&b, "--x\r\nContent-Disposition: form-data; name=\"%s\"", parts[0])
		if len(parts) == 4 {
			fmt.sbprintf(&b, "; filename=\"%s\"\r\nContent-Type: %s", parts[1], parts[2])
		}
		fmt.sbprintf(&b, "\r\n\r\n%s\r\n", parts[len(parts) - 1])
	}
	strings.write_string(&b, "--x--\r\n")
	return strings.to_string(b)
}

@(private = "file")
a_title_that_says :: proc(content_type: string, title := "a") -> string {
	return fmt.tprintf("--x\r\nContent-Disposition: form-data; name=\"title\"\r\nContent-Type: %s\r\n\r\n%s\r\n--x--\r\n", content_type, title)
}

@(private = "file")
send :: proc(app: ^App, target, content_type, body: string) -> string {
	out, _ := call(app, "POST", target, body, headers = {{"Content-Type", content_type}, {"X-Key", "k"}})
	return out.response
}

@(private = "file")
got :: proc(fields: string) -> string {
	return fmt.tprintf(`{{"input":{{%s}}}}`, fields)
}

@(private = "file")
wrong :: proc(message: string) -> string {
	text, _ := to_json(message)
	return fmt.tprintf(`{{"error":"invalid","message":%s}}`, text)
}

// A handler cannot tell how its input came. These are the same input in the two ways of a form, and in JSON.
@(test)
a_form_gives_the_input_of_json :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	app: App
	testing.expect_value(t, open(&app, contract_with_forms), "")
	FIRST :: `"id":7,"next":"/","x-key":"k",`
	for c in ([]struct {
			json, urlencoded: string,
			multipart:        []string,
			want:             string,
		} {
			{
				json = `{"title":"eggs","count":3,"price":1.5,"until":"2026-12-26T16:23:41Z","colour":"red","isNew":true,"isOld":false,"tags":["a","b c"],"counts":[1,2,3],"names":["n"],"more":[]}`,
				urlencoded = "title=eggs&count=3&price=1.5&until=2026-12-26T16%3A23%3A41Z&colour=red&isNew=on&isOld=false&tags=a&counts=1&counts=2&tags=b+c&counts=3&names=n",
				multipart = {"title|eggs", "count|3", "price|1.5", "until|2026-12-26T16:23:41Z", "colour|red", "isNew|on", "isOld|false", "tags|a", "counts|1", "counts|2", "tags|b c", "counts|3", "names|n"},
				want = `"title":"eggs","count":3,"price":1.5,"until":"2026-12-26T16:23:41.000Z","colour":"red","isNew":true,"isOld":false,"tags":["a","b c"],"counts":[1,2,3],"names":["n"],"more":[]`,
			},
			// What was left empty, not ticked or not picked is not there. A list is empty then, and a text is one with nothing in it.
			{
				json = `{"title":"milk","tags":[],"counts":[],"more":[]}`,
				urlencoded = "title=milk&count=&price=&until=&colour=&isOld=",
				multipart = {"title|milk", "count|", "price|", "until|", "colour|", "isOld|", "counts|", "photo||application/octet-stream|", "more||application/octet-stream|"},
				want = `"title":"milk","count":1,"isNew":false,"tags":[],"counts":[],"more":[]`,
			},
			// A browser counts a line break as one character, and sends two. Any other \r is one that somebody has typed.
			{
				json = `{"title":"a\nb\r\n\ncd\r","tags":["\n",""],"counts":[],"more":[]}`,
				urlencoded = "title=a%0D%0Ab%0D%0D%0A%0D%0Acd%0D&tags=%0D%0A&tags=",
				multipart = {"title|a\r\nb\r\r\n\r\ncd\r", "tags|\r\n", "tags|"},
				want = `"title":"a\nb\r\n\ncd\r","count":1,"isNew":false,"tags":["\n",""],"counts":[],"more":[]`,
			},
			{
				json = `{"title":"ก","isOld":true,"photo":{"filename":"ภาพ.png","contentType":"image/png","contents":"AP8="},"tags":[],"counts":[],"more":[{"contents":"MQ==","contentType":"text/x","filename":"c"},{"filename":"b","contentType":"text/plain","contents":""}]}`,
				multipart = {"title|ก", "isOld|true", "photo|ภาพ.png|image/png|\x00\xff", "more|c|text/x|1", "more|b|text/plain|"},
				want = `"title":"ก","count":1,"isNew":false,"isOld":true,"tags":[],"counts":[],"photo":{"contents":"AP8=","contentType":"image/png","filename":"ภาพ.png"},"more":[{"contents":"MQ==","contentType":"text/x","filename":"c"},{"contents":"","contentType":"text/plain","filename":"b"}]`,
			},
		}) {
		want := got(strings.concatenate({FIRST, c.want}))
		testing.expect_value(t, send(&app, "/filled/7", MULTIPART, multipart(..c.multipart)), want)
		if c.urlencoded != "" {
			testing.expect_value(t, send(&app, "/filled/7", URLENCODED, c.urlencoded), want)
			testing.expect_value(t, send(&app, "/filled/7", "application/json", c.json), want)
			testing.expect_value(t, send(&app, "/json/7", "application/json", c.json), want)
		}
	}
	// A browser sends a number as somebody has typed it.
	for typed in ([][2]string{{"count=1e3&price=.5", `"count":1000,"price":0.5`}, {"count=5.0&price=-.5", `"count":5,"price":-0.5`}, {"count=05&price=00.5", `"count":5,"price":0.5`}, {"count=-007&price=000", `"count":-7,"price":0.0`}, {"count=-7&price=2", `"count":-7,"price":2.0`}}) {
		testing.expect_value(t, send(&app, "/filled/7", URLENCODED, fmt.tprintf("title=a&%s", typed[0])), got(fmt.tprintf(`%s"title":"a",%s,"isNew":false,"tags":[],"counts":[],"more":[]`, FIRST, typed[1])))
	}
	// Some clients say with every text what it is written in. As long as that comes to the same, it is no problem.
	for said in ([]string{"text/plain", "text/plain; charset=utf-8", "text/plain; charset=\"UTF-8\"", "text/plain; charset=ISO-8859-1", "application/json"}) {
		testing.expect_value(t, send(&app, "/filled/7", MULTIPART, a_title_that_says(said)), send(&app, "/filled/7", URLENCODED, "title=a"))
	}
	// The path, the query and the headers are what they are without a form.
	testing.expect(t, strings.has_prefix(send(&app, "/filled/9?next=/b", "Application/X-WWW-Form-Urlencoded ; charset=UTF-8", "title=x"), `{"input":{"id":9,"next":"/b","x-key":"k","title":"x"`))
}

@(test)
what_does_not_fit_into_a_field_is_named :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	app: App
	testing.expect_value(t, open(&app, contract_with_forms), "")
	for c in ([]struct {
			target, content_type, body, message: string,
		} {
			{"/filled/7", URLENCODED, "", "title: missing"},
			{"/filled/7", URLENCODED, "title=", "title: min=1"},
			{"/filled/7", URLENCODED, "title=0123456789", "title: max=9"},
			{"/filled/7", URLENCODED, "title=a&title=b", "title: given twice"},
			{"/filled/7", URLENCODED, "title=a&count=two", "count: wrong type"},
			{"/filled/7", URLENCODED, "title=a&count= 2", "count: wrong type"},
			{"/filled/7", URLENCODED, "title=a&isNew=yes", "isNew: wrong type"},
			{"/filled/7", URLENCODED, "title=a&colour=blue", "colour: not one of red, green"},
			{"/filled/7", URLENCODED, "title=a&until=2026-12-26T16:23", "until: not a time such as 2026-12-23T09:00:00Z, with at most 6 digits after the second"},
			{"/filled/7", URLENCODED, "title=a&counts=1&counts=x", "counts.1: wrong type"},
			{"/filled/7", URLENCODED, "title=a&tags=1&tags=2&tags=3", "tags: max=2"},
			{"/filled/7", URLENCODED, "title=a&send=Send", "send: unknown field"},
			{"/filled/7", URLENCODED, "title=a&next=/b", "next: this comes in the query, not in the form"},
			{"/filled/7", URLENCODED, "title=a&x-key=k", "x-key: this comes in a header, not in the form"},
			{"/filled/7", URLENCODED, "title=a&id=8", "id: given twice"},
			{"/filled/7", URLENCODED, "title=a%00", "title: not a text that can be stored"},
			{"/filled/7", URLENCODED, "title=%zz", "the form is not valid percent-encoding"},
			// Without its enctype a form sends only the name of a file.
			{"/filled/7", URLENCODED, "title=a&photo=a.png", `photo: not a file: the form needs enctype="multipart/form-data"`},
			{"/filled/7", MULTIPART, multipart("title|a", "photo|a.png"), `photo: not a file: the form needs enctype="multipart/form-data"`},
			{"/filled/7", MULTIPART, multipart("title|a.txt|text/plain|a"), "title: this is a file, and the field takes none"},
			{"/filled/7", MULTIPART, multipart("title|a", "photo|a|b|c", "photo|a|b|c"), "photo: given twice"},
			{"/filled/7", URLENCODED, "title=a&count=5&count=", "count: given twice"},
			{"/filled/7", URLENCODED, "title=a&count=&count=5", "count: given twice"},
			// What one reader takes for something, and another one for something else.
			{"/filled/7", MULTIPART, multipart("title|a", "photo||text/x|1"), "photo: a file without a name"},
			{"/filled/7", URLENCODED + "; charset=utf-16", "title=a", "a form is UTF-8, and its Content-Type says something else"},
			{"/filled/7", URLENCODED + ";charset=IBM037", "title=a", "a form is UTF-8, and its Content-Type says something else"},
			{"/filled/7", MULTIPART, a_title_that_says("text/plain; charset=ibm037"), "title: a text is UTF-8, and its Content-Type says something else"},
			{"/filled/7", MULTIPART, a_title_that_says("text/plain; charset=iso-8859-1", "é"), "title: a text is UTF-8, and its Content-Type says something else"},
			{"/filled/7", MULTIPART, a_title_that_says("application/octet-stream"), "title: this is a file, and the field takes none"},
			// Nobody knows where the clock of <input type="datetime-local"> hangs.
			{"/filled/7", URLENCODED, "title=a&until=2026-12-26T16%3A23", "until: not a time such as 2026-12-23T09:00:00Z, with at most 6 digits after the second"},
			{"/filled/7", URLENCODED, "title=a&count=1.5", "count: wrong type"},
			{"/filled/7", URLENCODED, "title=a&count=.", "count: wrong type"},
			{"/filled/7", MULTIPART, "--x\r\n", "the form breaks off before its last boundary"},
			{"/filled/7", "multipart/form-data", multipart("title|a"), "the Content-Type says no boundary"},
			{"/picture", MULTIPART, multipart("title|a", "photo||application/octet-stream|"), "photo: missing"},
			// Everything that is no form counts as JSON.
			{"/filled/7", "application/json", "title=a", "the body is not a JSON object"},
			{"/filled/7", "text/plain", "title=a", "the body is not a JSON object"},
			{"/json/7", URLENCODED, "title=a", "this route takes JSON, and no form"},
			{"/json/7", MULTIPART, multipart("title|a"), "this route takes JSON, and no form"},
		}) {
		testing.expectf(t, send(&app, c.target, c.content_type, c.body) == wrong(c.message), "%s with %q: expected %s, got %s", c.target, c.body, wrong(c.message), send(&app, c.target, c.content_type, c.body))
	}
	// Of two types nobody knows which one a proxy has gone by.
	for types in ([][2]string{{URLENCODED, "application/json"}, {"application/json", URLENCODED}, {"application/json", "application/json"}}) {
		out, _ := call(&app, "POST", "/filled/7", "title=a", headers = {{"Content-Type", types[0]}, {"content-type", types[1]}})
		testing.expect_value(t, out.response, wrong("the body has two types: Content-Type is there twice"))
	}
	// A script that has nothing to say about its body says JSON all the same.
	testing.expect_value(t, send(&app, "/json/7", URLENCODED, `{"title":"a","tags":[],"counts":[],"more":[]}`), send(&app, "/filled/7", "", `{"title":"a","tags":[],"counts":[],"more":[]}`))
}

// OkHttp up to version 4, which many apps on Android have, says how long each part is. This is what its source writes.
@(test)
a_phone_fills_an_input :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	app: App
	testing.expect_value(t, open(&app, contract_with_forms), "")
	BODY :: "--x\r\nContent-Disposition: form-data; name=\"title\"\r\nContent-Length: 4\r\n\r\neggs\r\n" +
		"--x\r\nContent-Disposition: form-data; name=\"photo\"; filename=\"a.png\"\r\nContent-Type: image/png\r\nContent-Length: 2\r\n\r\n\x00\xff\r\n--x--\r\n"
	testing.expect_value(t, send(&app, "/picture", MULTIPART, BODY), got(`"title":"eggs","done":false,"count":5,"photo":{"contents":"AP8=","contentType":"image/png","filename":"a.png"}`))
}

// The six bodies that real clients have sent, over the wire. The first line of each file is the Content-Type.
@(test)
real_clients_fill_an_input :: proc(t: ^testing.T) {
	@(static) w: With_Keys
	start_with_keys(t, &w, new_key(), contract = contract_with_forms)
	defer stop_with_keys(&w)
	PHOTO :: `"photo":{"contents":"AA0KLS3/","contentType":"image/png","filename":"ภาพ#.png"}`
	for c in ([][3]string {
			{#load("forms/browser_multipart.txt", string), "/picture", `"title":"a \"quote\" ก","text":"one\ntwo","done":true,"count":5,` + PHOTO},
			{#load("forms/browser_fetch.txt", string), "/picture", `"title":"a \"quote\" ก","text":"one\ntwo","done":false,"count":5,` + PHOTO},
			{#load("forms/curl_f.txt", string), "/picture", `"title":"a \"quote\" ก","text":"one\ntwo","done":false,"count":5,` + PHOTO},
			{#load("forms/node_fetch.txt", string), "/picture", `"title":"a \"quote\" ก","text":"one\ntwo","done":false,"count":5,` + PHOTO},
			{#load("forms/httpx.txt", string), "/picture", `"title":"a \"quote\" ก","text":"one\ntwo","done":false,"count":5,` + PHOTO},
			{#load("forms/browser_urlencoded.txt", string), "/plain", `"title":"สวัสดี & 100%","text":"one\ntwo","done":true,"tags":["x","y z"]`},
		}) {
		content_type, _, body := strings.partition(c[0], "\n")
		answer := ask_on(w.server.endpoint.port, fmt.tprintf("POST %s\r\nContent-Type: %s\r\nContent-Length: %d\r\n\r\n%s", c[1], content_type, len(body), body))
		_, _, back := strings.partition(answer, "\r\n\r\n")
		fields, _ := strings.replace_all(c[2], "#", "" if strings.contains(body, "ภาพ.png") else ` \"1\"`, context.temp_allocator)
		want := got(fields)
		testing.expectf(t, strings.has_prefix(answer, "HTTP/1.1 200 ") && back == want, "%s\nexpected %s\ngot %s", content_type, want, answer)
	}
}

@(test)
bad_forms_are_named :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	Nested :: struct {inner: Nobody}
	nested :: proc(caps: ^Nobody, input: Nested) {}
	Raw :: struct {data: Bytes}
	raw :: proc(caps: ^Nobody, input: Raw) {}
	Whole :: struct {text: string `from:"body"`}
	whole :: proc(caps: ^Nobody, input: Whole) {}
	One :: struct {text: string}
	one :: proc(caps: ^Nobody, input: One) {}
	for c in ([]struct {
			contract: proc(app: ^App),
			problem:  string,
		} {
			{proc(app: ^App) {route(app, "POST /a", type_of(nested), nested, form = true)}, "POST /a: inner: a field of a form is one value, a runik.File, or a list of these"},
			{proc(app: ^App) {route(app, "POST /a", type_of(raw), raw, form = true)}, "POST /a: data: a field of a form is one value, a runik.File, or a list of these"},
			{proc(app: ^App) {route(app, "POST /a", type_of(whole), whole, form = true)}, "POST /a: text: a form has fields with names, so the body cannot be one value"},
			{proc(app: ^App) {route(app, "GET /a", type_of(one), one, form = true)}, "GET /a: a form comes in the body of a request, and this has none"},
			{proc(app: ^App) {route(app, "WS /a", type_of(one), one, form = true)}, "WS /a: a form comes in the body of a request, and this has none"},
		}) {
		app: App
		problem := open(&app, c.contract)
		testing.expectf(t, strings.has_suffix(problem, c.problem), "expected %q, got %q", c.problem, problem)
	}
	// What does not come in the form can be anything.
	Beside :: struct {
		fields: []Header `from:"headers"`,
		text:   string,
	}
	beside :: proc(caps: ^Nobody, input: Beside) {}
	app: App
	testing.expect_value(t, open(&app, proc(app: ^App) {route(app, "POST /a", type_of(beside), beside, form = true)}), "")
}
