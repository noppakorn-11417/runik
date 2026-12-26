#+build !freestanding
package sandbox_test

import "../../runik"
import "../wasmtime"
import "base:runtime"
import "core:fmt"
import "core:encoding/json"
import "core:hash"
import "core:nbio"
import "core:strings"
import "core:sync"
import "core:testing"
import "core:thread"
import "core:time"

// Run with ./check, which builds this package as a module first.
HANDLERS :: #load(runik.MODULE)

@(private = "file")
expect_open :: proc(t: ^testing.T, app: ^runik.App, loc := #caller_location) {
	testing.expect_value(t, runik.open(app, contract, module = HANDLERS), "", loc)
}

@(private = "file")
ask :: proc(app: ^runik.App, way: Way, number := 5) -> runik.Outcome {
	out, _ := runik.call(app, "POST", "/wrong", fmt.tprintf(`{{"way":"%v","number":%d}}`, way, number))
	return out
}

@(private = "file")
rows :: proc(app: ^runik.App) -> int {
	out, _ := runik.call(app, "GET", "/things", "")
	return strings.count(out.response, "written first") if out.status == 200 else -1
}

// Whatever a handler does, the client gets a 500, what it wrote is gone, and the next request is fine.
@(test)
a_handler_fails_alone :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	app: runik.App
	expect_open(t, &app)
	defer runik.close(&app)

	cases := []struct {
		way:   Way,
		fault: string,
	} {
		{.index, "go_wrong: Bounds check failed: 5 is out of range 0..<1, at "},
		{.unwrap, "go_wrong: "},
		{.divide, "go_wrong: it divides by zero, in sandbox_test::go_wrong"},
		{.loop, "go_wrong: it does too much: a loop in it does not end, or it goes through far too many rows, in sandbox_test::go_wrong"},
		{.find_forever, "go_wrong: it asks more than 1000 questions"},
		{.recurse, "go_wrong: it calls itself too many times"},
		{.grow, "go_wrong: it needs more than 16 MB of memory, at "},
		{.write_forever, "go_wrong: it asks more than 1000 questions"},
		{.work_between_questions, "go_wrong: it does too much: after each answer of the database it starts again from its first line, and all its starts together take too long."},
		{.huge_answer, "go_wrong: it writes and returns more than 16 MB"},
		{.dangling, "go_wrong: the response holds a slice of the handler's own stack"},
		{.no_such_row, "go_wrong: things: it updated row 999, which is not there"},
		{.not_a_number, "go_wrong: the response holds something that could not be read back"},
		{.no_name, "go_wrong: a row of things holds something that could not be read back"},
		{.half_a_letter, "go_wrong: a row of things holds something that could not be read back"},
		{.zero_in_text, "go_wrong: the response holds something that could not be read back"},
	}
	for c, i in cases {
		testing.expect_value(t, ask(&app, .none).status, 200)
		out := ask(&app, c.way, 200 if c.way == .work_between_questions else 5)
		testing.expectf(t, out.status == 500 && strings.has_prefix(out.fault, c.fault), "%v: %d %s", c.way, out.status, out.fault)
		testing.expect_value(t, out.response, `{"error":"fault","message":"the handler failed"}`)
		testing.expect_value(t, out.writes, "")
		testing.expect_value(t, rows(&app), i + 1)
	}
}

// The caller gets to a handler in the sandbox as it is, also when it starts again, and the same as to one outside.
@(test)
a_handler_knows_its_caller :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	apps: [2]runik.App
	for &app, i in apps {
		testing.expect_value(t, runik.open(&app, contract, module = HANDLERS if i == 0 else nil), "")
	}
	defer for &app in apps {
		runik.close(&app)
	}
	who := Visitor{7, "ann \"the\" ไข่", .deep, 1_798_000_000_000_001, 0.1, true, "a"}
	nobody := Visitor{}
	SAYS :: `{{"thing":7,"name":"ann \"the\" ไข่%s","way":"deep","since":"2026-12-23T04:26:40.000001Z","ratio":0.1,"known":true,"nick":"a"}}`
	for &app in apps {
		testing.expect_value(t, ask(&app, .none).status, 200)
		out, _ := runik.call(&app, "GET", "/me", "", &who)
		testing.expect_value(t, out.status, 200)
		testing.expect_value(t, out.response, fmt.aprintf("[" + SAYS + "," + SAYS + "]", " written first", ""))
		out, _ = runik.call(&app, "GET", "/me", "", &nobody)
		testing.expectf(t, out.status == 200 && !strings.contains(out.response, "ann"), "%s", out.response)
		out, _ = runik.call(&app, "GET", "/me", "")
		testing.expect_value(t, out.status, 401)
	}
}

// What a handler tells comes out of the sandbox once and as it was when it told it, although it starts again after every
// question that it asks.
@(test)
what_is_told_is_the_same_in_the_sandbox :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	native, inside: runik.App
	testing.expect_value(t, runik.open(&native, contract), "")
	defer runik.close(&native)
	expect_open(t, &inside)
	defer runik.close(&inside)
	TOLD :: `["tell","/rooms/:room",{{"room":7,"text":"%s"%s}}]`
	ROW :: `,"thing":{{"id":%d,"name":"written first","tags":["as it was"],"last":"none"}}`
	for app in ([]^runik.App{&native, &inside}) {
		for _ in 0 ..< 2 {
			testing.expect_value(t, ask(app, .none).status, 200)
		}
		app.tries = true // so that the outcome says what was told
		out, _ := runik.call(app, "POST", "/rooms/7", `{"text":"ไข่ \"six\""}`)
		testing.expect_value(t, out.status, 204)
		testing.expect_value(t, out.fault, "")
		testing.expect_value(t, out.writes, fmt.aprintf("[" + TOLD + "," + TOLD + "," + TOLD + "," + TOLD + "]", "soon", "", `ไข่ \"six\"`, fmt.aprintf(ROW, 1), `ไข่ \"six\"`, fmt.aprintf(ROW, 2), "2 in all", ""))
	}
}

// An answer with headers is the same out of the sandbox, and stays the same when others use its memory after that. One that
// cannot stand in a header fails the turn, and what it wrote is gone.
@(test)
headers_are_the_same_in_the_sandbox :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	native, inside: runik.App
	testing.expect_value(t, runik.open(&native, contract), "")
	defer runik.close(&native)
	expect_open(t, &inside)
	defer runik.close(&inside)
	say :: proc(app: ^runik.App, path, text, name: string) -> runik.Outcome {
		out, _ := runik.call(app, "POST", path, fmt.tprintf(`{{"name":"%s"}}`, name), headers = {{"X-Text", text}})
		return out
	}
	for app in ([]^runik.App{&native, &inside}) {
		list := say(app, "/say/list", "first", "egg")
		text := say(app, "/say/text", "second", "ham")
		rest := say(app, "/say/rest", "third", "jam")
		none := say(app, "/say/nothing", "fourth", "tea")
		for text in ([]string{"a\nb", "ก", "a\r\nSet-Cookie: a=b"}) {
			for path in ([]string{"/say/list", "/say/text", "/say/rest", "/say/nothing"}) {
				out := say(app, path, text, "gone")
				testing.expectf(t, out.status == 500 && len(out.headers) == 0 && strings.contains(out.fault, "the header x-text of its answer is "), "%s with %q: %v", path, text, out)
			}
		}
		for path in ([]string{"/say/list", "/say/text", "/say/rest", "/say/nothing"}) {
			_ = say(app, path, strings.repeat("z", 100), strings.repeat("y", 300)) // these write over the memory of the others
		}
		testing.expect_value(t, list.status, 201)
		testing.expect_value(t, len(list.headers), 2)
		testing.expect_value(t, list.headers[0], [2]string{"x-text", "first of 1"})
		testing.expect(t, list.headers[1][0] == "last-modified" && strings.has_suffix(list.headers[1][1], " GMT"), list.headers[1][1])
		testing.expect(t, strings.has_prefix(list.page, `[{"id":1,"name":"egg",`) && list.content == "application/json", list.page)
		testing.expect_value(t, text.page, "ham of 2")
		testing.expect_value(t, text.content, "text/csv; charset=utf-8")
		testing.expect_value(t, text.headers[0], [2]string{"x-text", "second"})
		testing.expect_value(t, rest.page, `{"name":"jam","names":["egg","ham","jam"]}`)
		testing.expect_value(t, len(rest.headers), 2)
		testing.expect_value(t, rest.headers[0], [2]string{"x-text", "third!"})
		testing.expect_value(t, rest.headers[1], [2]string{"x-count", "3"})
		testing.expect(t, none.status == 202 && none.is_empty && none.page == "" && none.response == "", none.page)
		testing.expect_value(t, none.headers[0], [2]string{"x-text", "fourth."})
		things, _ := runik.call(app, "GET", "/things", "")
		testing.expect_value(t, strings.count(things.response, `"name":`), 8) // four, and four more
		testing.expect_value(t, strings.count(things.response, "gone"), 0)
	}
}

// A turn with steps gives the same in the sandbox, where it starts again after every question that any of them asks,
// as in this program, where none of them ever starts again.
@(test)
steps_are_the_same_in_the_sandbox :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	native_app, inside_app: runik.App
	native, inside := &native_app, &inside_app
	testing.expect_value(t, runik.open(native, contract), "")
	defer runik.close(native)
	expect_open(t, inside)
	defer runik.close(inside)
	memory: runtime.Arena // see every_word_says_the_same_in_the_sandbox
	defer runtime.arena_destroy(&memory)
	context.allocator = runtime.arena_allocator(&memory)
	who := Visitor{name = "ann"}

	// What a turn has said and answered, with N for the random number that went through all of its hands.
	around :: proc(app: ^runik.App, who: ^Visitor, number: int) -> (out: runik.Outcome, said: string) {
		out, _ = runik.call(app, "POST", "/around", fmt.aprintf(`{{"number":%d,"words":["one","two"]}}`, number), who)
		b := strings.builder_make()
		fmt.sbprintln(&b, out.status, out.response)
		rest := out.log
		for line in strings.split_lines_iterator(&rest) {
			_, _, message := strings.partition(line, ".odin:") // a line of the log says where in the handlers it comes from
			fmt.sbprintln(&b, message[strings.index_byte(message, ' ') + 1:])
		}
		said = strings.to_string(b)
		if at := strings.index(said, `"size":`); at >= 0 {
			number := said[at + len(`"size":`):]
			said, _ = strings.replace_all(said, number[:strings.index_byte(number, ',')], "N")
		}
		return
	}
	SAYS :: `200 {{"id":%d,"name":"ann, two, 1","tags":["of %d"],"size":N,"last":"none"}}
POST /around for ann, N
2 words, N
POST /around, ["one", "two"], N
`
	KEPT :: `{{"id":%d,"name":"ann, two, 1","tags":["one","two"],"last":"none"}}`
	for app in ([]^runik.App{native, inside}) {
		_, said := around(app, &who, 0)
		testing.expect_value(t, said, fmt.aprintf(SAYS, 1, 0))
		_, said = around(app, &who, REFUSES_FIRST)
		testing.expect_value(t, said, "409 {\"error\":\"refused\",\"message\":\"the first step refuses\"}\n")
		out: runik.Outcome
		out, said = around(app, &who, REFUSES_LAST)
		testing.expect_value(t, out.response, `{"error":"refused","message":"the last step refuses"}`)
		testing.expect_value(t, strings.count(said, "\n"), 4)
		// The row that the handler made is gone with it, and only its id was used.
		_, said = around(app, &who, 0)
		testing.expect_value(t, said, fmt.aprintf(SAYS, 3, 1))
		rows, _ := runik.call(app, "GET", "/things", "")
		testing.expect_value(t, rows.response, fmt.aprintf("[" + KEPT + "," + KEPT + "]", 1, 3))
	}

	// Only the sandbox survives a step that crashes, and there nothing of the turn stays either.
	out, _ := around(inside, &who, CRASHES_LAST)
	testing.expectf(t, out.status == 500 && strings.has_prefix(out.fault, "last: Bounds check failed: 3 is out of range 0..<2"), "%d %s", out.status, out.fault)
	// A handler that needs more stack than there is at first starts again with the step before it.
	DEEP :: 300
	deep, said := around(inside, &who, DEEP)
	testing.expectf(t, deep.status == 200 && strings.contains(deep.response, "ann, two, 301"), "%d %s", deep.status, deep.fault)
	testing.expect_value(t, strings.count(said, "\n"), 4)
	for &r in inside.routes {
		testing.expectf(t, (sync.atomic_load(&r.stack) == 2) == (r.pattern == "POST /around"), "%s: %v", r.pattern, r.stack)
	}
	rows, _ := runik.call(inside, "GET", "/things", "")
	testing.expect_value(t, strings.count(rows.response, `"id":`), 3)
}

// When a token is old, a step says first who that is by now, and everybody after it gets to know that one. Nobody runs
// when the step says that they are logged out.
@(test)
an_old_token_is_looked_up_in_the_sandbox :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	for module in ([][]byte{nil, HANDLERS}) {
		app: runik.App
		testing.expect_value(t, runik.open(&app, contract, module = module), "")
		defer runik.close(&app)
		memory: runtime.Arena // see every_word_says_the_same_in_the_sandbox
		defer runtime.arena_destroy(&memory)
		context.allocator = runtime.arena_allocator(&memory)
		ann, gone := Visitor{name = "ann", nick = "old"}, Visitor{name = "gone"}
		AROUND :: `{"number":0,"words":["one","two"]}`
		around :: proc(app: ^runik.App, who: ^Visitor, is_old: bool) -> runik.Outcome {
			out, _ := runik.call(app, "POST", "/around", AROUND, who, is_old)
			return out
		}
		out := around(&app, &ann, false)
		testing.expectf(t, strings.contains(out.response, `"name":"ann, two, 1"`), "%s %s", out.response, out.fault)
		out = around(&app, &ann, true)
		testing.expectf(t, strings.contains(out.response, `"name":"ann of 1, two, 1"`), "%s %s", out.response, out.fault)
		out = around(&app, &gone, true)
		testing.expect_value(t, out.response, `{"error":"refused","message":"logged out"}`)
		things, _ := runik.call(&app, "GET", "/things", "")
		testing.expect_value(t, strings.count(things.response, `"id":`), 2)
		// What it says goes into the caps as any caller does, and stays that way when the handler starts again. Only an
		// old token costs a question: that of the handler is the same as in GET /things, which needs no login.
		asked := &(^Kept)(app.held).asked
		for c in ([]struct {
				is_old:     bool,
				asks:       int,
				name, nick: string,
			}{{false, 1, `"name":"ann","way"`, `"nick":"old"`}, {true, 2, `"name":"ann of 2","way"`, `"nick":"new"`}}) {
			before := asked^
			out, _ = runik.call(&app, "GET", "/me", "", &ann, c.is_old)
			testing.expectf(t, strings.count(out.response, c.nick) == 2 && strings.contains(out.response, c.name), "%s %s", out.response, out.fault)
			testing.expect_value(t, asked^ - before, c.asks)
		}
		// A turn that starts from nothing looks again.
		(^Kept)(app.held).loses = 2
		out = around(&app, &ann, true)
		testing.expectf(t, strings.contains(out.response, `"name":"ann of 4, two, 1"`), "%s %s", out.response, out.fault)
	}
}

// A turn that needs the hash of a password lets go of everything, and starts from nothing when that is there. It gets the
// same hash in all of its starts, also when it loses against others later.
@(test)
a_turn_waits_for_a_hash_with_empty_hands :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	for module in ([][]byte{nil, HANDLERS}) {
		app: runik.App
		testing.expect_value(t, runik.open(&app, contract, module = module), "")
		defer runik.close(&app)
		memory: runtime.Arena // see every_word_says_the_same_in_the_sandbox
		defer runtime.arena_destroy(&memory)
		context.allocator = runtime.arena_allocator(&memory)
		keep :: proc(app: ^runik.App, guess: string, hashes := 0) -> runik.Outcome {
			out, _ := runik.call(app, "POST", "/passwords", fmt.aprintf(`{{"text":"eggs","guess":%q,"hashes":%d}}`, guess, hashes))
			return out
		}
		out := keep(&app, "eggs")
		testing.expectf(t, strings.has_prefix(out.response, `{"id":1,"name":"$argon2id$v=19$m=19456,t=2,p=1$`) && strings.contains(out.response, `"of 0"`), "%d %s %s", out.status, out.response, out.fault)
		out = keep(&app, "egg")
		testing.expect_value(t, out.response, `{"error":"refused","message":"wrong password"}`)
		testing.expect_value(t, (^Kept)(app.held).begun, 0)

		// Two hashes of one text have two salts. A turn that loses starts from nothing, and works out none of them again.
		(^Kept)(app.held).loses = 2
		out = keep(&app, "eggs", 7)
		testing.expectf(t, strings.contains(out.response, `"of 3"`) && strings.count(out.log, "another") == 7, "%d %s %s %s", out.status, out.response, out.fault, out.log)
		out = keep(&app, "eggs", 8)
		testing.expectf(t, out.status == 500 && strings.has_suffix(out.fault, "keep_password: it asks about passwords more than 10 times"), "%d %s", out.status, out.fault)
		testing.expect_value(t, (^Kept)(app.held).begun, 0)
	}
}

// A step can change what it was given of any JSON, as deep as it goes, and the client gets what the handler has returned.
@(test)
a_step_changes_no_answer :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	BODY :: `{"k":0,"document":{"a":["x",["y","z"],{"b":[1,2.5,null,true]}],"c":[]}}`
	for module in ([][]byte{nil, HANDLERS}) {
		app: runik.App
		testing.expect_value(t, runik.open(&app, contract, module = module), "")
		defer runik.close(&app)
		alone, _ := runik.call(&app, "POST", "/json", BODY)
		kept, _ := runik.call(&app, "POST", "/json/kept", BODY)
		testing.expect_value(t, alone.response, `{"a":[{"b":[true,null,2.5,1]},["z","y"],"x"],"c":[]}`)
		testing.expect_value(t, kept.response, alone.response)
	}
}

// A turn that lost against another one starts from nothing, and its steps with it: what they returned before may not be
// true any more.
@(test)
steps_run_again_with_their_turn :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	for module in ([][]byte{nil, HANDLERS}) {
		app: runik.App
		testing.expect_value(t, runik.open(&app, contract, module = module), "")
		defer runik.close(&app)
		(^Kept)(app.held).loses = 2
		memory: runtime.Arena // see every_word_says_the_same_in_the_sandbox
		defer runtime.arena_destroy(&memory)
		context.allocator = runtime.arena_allocator(&memory)
		who := Visitor{name = "ann"}
		out, _ := runik.call(&app, "POST", "/around", `{"number":0,"words":["one","two"]}`, &who)
		testing.expectf(t, out.status == 200 && strings.contains(out.response, `"tags":["of 2"]`), "%d %s %s", out.status, out.response, out.fault)
	}
}

@(test)
nothing_is_remembered :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	app: runik.App
	expect_open(t, &app)
	defer runik.close(&app)
	for _ in 0 ..< 3 {
		testing.expect_value(t, ask(&app, .remember).status, 200)
	}
}

// A list of single bytes goes into the sandbox the short way, like a text. What comes out is looked at like any other list.
@(test)
single_bytes_cross :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	app: runik.App
	expect_open(t, &app)
	defer runik.close(&app)
	for on in ([]string{`[true,false,true,true]`, `[]`}) {
		out, _ := runik.call(&app, "POST", "/switches", fmt.tprintf(`{{"on":%s,"lost":false}}`, on))
		testing.expect_value(t, out.response, fmt.tprintf(`[{{"on":%s,"lost":false}}]`, on))
	}
	lost, _ := runik.call(&app, "POST", "/switches", `{"on":[],"lost":true}`)
	testing.expectf(t, lost.status == 500 && strings.contains(lost.fault, "a slice of the handler's own stack"), "%d %s %s", lost.status, lost.fault, lost.response)
}

// Bytes in a row are the same in the sandbox, also when a row fills most of what a turn has. What is too much is the usual
// failure, and the next one is fine.
@(test)
bytes_in_a_row_cross :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	data := make([]byte, 17 * 1024 * 1024)
	for &b, i in data {
		b = byte(i ~ i >> 8)
	}
	for module in ([][]byte{nil, HANDLERS}) {
		app: runik.App
		testing.expect_value(t, runik.open(&app, contract, module = module), "")
		defer runik.close(&app)
		for size, i in ([]int{0, 1, 256, 10 * 1024 * 1024}) {
			kept, _ := runik.call(&app, "POST", "/photos?name=a", string(data[:size]))
			testing.expectf(t, kept.response == fmt.tprintf(`{{"id":%d,"size":%d}}`, i + 1, size), "%d %s %s", kept.status, kept.response, kept.fault)
			shown, _ := runik.call(&app, "GET", fmt.tprintf("/photos/%d", i + 1), "")
			testing.expectf(t, shown.status == 200 && shown.page == string(data[:size]), "%d bytes came back as %d: %d %s", size, len(shown.page), shown.status, shown.fault)
		}
		runik.call(&app, "POST", "/photos?name=b", string(data[:3]))
		runik.call(&app, "POST", "/photos?name=b", "")
		found, _ := runik.call(&app, "GET", "/photos?name=b", "")
		testing.expect_value(t, found.response, `[{"id":5,"name":"b","data":"AAEC","small":"AA=="},{"id":6,"name":"b","data":""}]`)
		if module == nil {
			continue
		}
		runik.call(&app, "POST", "/photos?name=a", string(data[:10 * 1024 * 1024]))
		for more in ([]runik.Outcome{first_of(runik.call(&app, "GET", "/photos?name=a", "")), first_of(runik.call(&app, "POST", "/photos?name=c", string(data)))}) {
			testing.expectf(t, more.status == 500 && strings.contains(more.fault, ": it reads more than 16 MB"), "%d %s", more.status, more.fault)
		}
		shown, _ := runik.call(&app, "GET", "/photos/3", "")
		testing.expect_value(t, len(shown.page), 256)
	}
}

// Many rows with one question are the same in the sandbox as natively, and as one by one: what the handler gets, its ids too,
// and what is kept. That is so when it starts again after each question, and when it starts from nothing.
@(test)
many_rows_cross :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	first: [2]string
	for module, m in ([][]byte{nil, nil, HANDLERS, HANDLERS}) {
		one_by_one := m % 2 == 0
		app: runik.App
		testing.expect_value(t, runik.open(&app, contract, module = module), "")
		defer runik.close(&app)
		kept := (^Kept)(app.held)
		lots :: proc(app: ^runik.App, count: int, one_by_one: bool) -> runik.Outcome {
			out, _ := runik.call(app, "POST", "/lots", fmt.tprintf(`{{"count":%d,"one_by_one":%v}}`, count, one_by_one))
			return out
		}
		said := strings.builder_make()
		for loses in ([]int{0, 2}) {
			kept.loses, kept.asked = loses, 0
			out := lots(&app, 3, one_by_one)
			fmt.sbprintln(&said, out.status, out.response, out.fault)
			testing.expect_value(t, kept.asked, (1 + loses) * (8 if one_by_one else 4))
		}
		// An empty list is no question.
		kept.asked = 0
		testing.expect_value(t, lots(&app, 0, one_by_one).response, `{"things":[],"photos":[]}`)
		testing.expect_value(t, kept.asked, 1)
		rows, _ := runik.call(&app, "GET", "/things", "")
		photos, _ := runik.call(&app, "GET", "/photos?name=2", "")
		if kept_too := fmt.tprint(rows.response, photos.response); m == 0 {
			first = {strings.to_string(said), kept_too}
			testing.expectf(t, strings.has_prefix(first[0], `200 {"things":[{"id":1,"name":"thing 3","tags":["of 0"],"size":0.0,"last":"none"},{"id":2,"name":"thing 2","tags":[],"last":"look"},{"id":3,`), "%s", first[0])
			testing.expectf(t, strings.contains(first[1], `{"id":3,"name":"the last one","tags":["of 0"],"size":2.0,"last":"none"}`), "%s", first[1])
			testing.expectf(t, strings.contains(first[1], `{"id":3,"name":"2","data":"AAL/","small":""}`), "%s", first[1])
		} else {
			testing.expect_value(t, strings.to_string(said), first[0])
			testing.expect_value(t, kept_too, first[1])
		}
		if !one_by_one {
			// They count as one of the 1,000 questions that a turn has.
			many := lots(&app, 5000, false)
			testing.expectf(t, many.status == 200 && strings.count(many.response, `"id":`) == 10_000, "%d %s", many.status, many.fault)
		}
	}
}

// A stream comes to the same in the sandbox as natively, and also when each line of it asks too much, does too much or takes too
// much memory for the first piece: nobody notices that it was made again in smaller ones. What it keeps between two pieces
// crosses in both directions.
@(test)
a_stream_is_the_same_in_the_sandbox :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	lines_of :: proc(count: int, last := "") -> string {
		b := strings.builder_make()
		for i in 0 ..< count {
			switch i % 3 {
			case 0:
				fmt.sbprintf(&b, "{{\"name\":\"line %d\",\"tags\":[\"a%d\",\"ข้าว\"],\"size\":%d.5}}\n", i, i, i)
			case 1:
				fmt.sbprintf(&b, "{{\"name\":\"line %d\",\"tags\":[]}}\n", i)
			case:
				fmt.sbprintf(&b, "{{\"name\":\"line %d\",\"tags\":[\"\"],\"size\":-1}}\n", i)
			}
		}
		strings.write_string(&b, last)
		return strings.to_string(b)
	}
	first: [3]string
	for module, m in ([][]byte{nil, HANDLERS}) {
		app: runik.App
		testing.expect_value(t, runik.open(&app, contract, module = module), "")
		defer runik.close(&app)
		kept := (^Kept)(app.held)
		said := strings.builder_make()
		for c, i in ([]struct {target, body: string, loses: int} {
				{"", "", 0},
				{"", lines_of(1), 0},
				{"", lines_of(1201), 0},
				{"", lines_of(700), 3}, // others are in the way
				{"?questions=3", lines_of(350), 0},
				{"?questions=600", lines_of(2), 0},
				{"?work=1000000", lines_of(120), 0},
				{"?memory=100000", lines_of(200), 0},
				{"", lines_of(1700, `{"name":"refused","tags":[]}`), 0},
				{"", lines_of(1700, `{"name":"no tags"}`), 0},
			}) {
			before := len(kept.tables[0])
			kept.loses = c.loses
			out, _ := runik.call(&app, "POST", strings.concatenate({"/things/bring", c.target}), c.body)
			fmt.sbprintln(&said, i, out.status, out.response, out.fault)
			if count := strings.count(c.body, "\n"); i < 8 {
				testing.expectf(t, out.status == 200 && strings.has_prefix(out.response, fmt.tprintf(`{{"count":%d,`, count)), "%s with %d lines: %d %s %s", c.target, count, out.status, out.response, out.fault)
				testing.expect_value(t, len(kept.tables[0]) - before, count + c.loses) // each time one of the others adds a row
			}
		}
		runik.call(&app, "GET", "/things/all", "")
		all, _ := runik.call(&app, "GET", "/things/all", "")
		whole, _ := runik.call(&app, "GET", "/things", "")
		testing.expectf(t, all.status == 200 && all.content == "application/jsonl", "%d %s", all.status, all.fault)
		list, _ := strings.replace_all(strings.trim_right(all.page, "\n"), "\n", ",")
		testing.expect(t, strings.concatenate({"[", list, "]"}) == whole.response || whole.status == 500) // GET /things has no limit
		// So many rows with a megabyte each do not fit into one turn.
		megabyte := strings.repeat("m", 1 << 20)
		for _ in 0 ..< 20 {
			runik.call(&app, "POST", "/photos?name=large", megabyte)
		}
		photos, _ := runik.call(&app, "GET", "/all/photos", "")
		testing.expectf(t, photos.status == 200 && strings.count(photos.page, "\n") == 20 && len(photos.page) > 20 << 20, "%d %s, %d bytes", photos.status, photos.fault, len(photos.page))
		if m == 0 {
			first = {strings.to_string(said), all.page, photos.page}
		} else {
			testing.expect_value(t, strings.to_string(said), first[0])
			testing.expect(t, all.page == first[1])
			testing.expect(t, photos.page == first[2])
		}
	}
}

@(private = "file")
first_of :: proc(out: runik.Outcome, _: ^runik.Route) -> runik.Outcome {
	return out
}

// A turn runs in the memory of the one before. It cannot tell.
@(test)
memory_is_new_for_every_turn :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	app: runik.App
	expect_open(t, &app)
	defer runik.close(&app)
	for size in ([]int{1, 5_000, 60_000, 500_000, 1_100_000, 4_000_000}) {
		for _ in 0 ..< 3 {
			testing.expect_value(t, ask(&app, .litter, size).status, 200)
			out := ask(&app, .look, size)
			testing.expectf(t, out.status == 200 && strings.contains(out.response, `"size":0.0`), "%d bytes: %s", size, out.response)
			ask(&app, .index)
		}
	}
}

@(test)
a_turn_tells_how_close_it_came :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	app: runik.App
	expect_open(t, &app)
	defer runik.close(&app)
	little, much, loop := ask(&app, .none), ask(&app, .much), ask(&app, .loop)
	testing.expectf(t, little.status == 200 && little.strain < 10, "%v", little)
	testing.expectf(t, much.status == 200 && much.strain > 50 && much.strain < 80, "%v", much)
	testing.expectf(t, loop.status == 500 && loop.strain == 100, "%v", loop)
}

// A handler starts again after each answer, and writes what it wrote before once more. Only the first time
// stays in the memory of the turn.
@(test)
a_turn_keeps_what_it_writes_once :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	app: runik.App
	expect_open(t, &app)
	defer runik.close(&app)
	taken :: proc(app: ^runik.App, rows: int) -> (status, bytes: int) {
		arena: runtime.Arena
		defer runtime.arena_destroy(&arena)
		body := fmt.tprintf(`{{"way":"write_many","number":%d}}`, rows)
		context.allocator = runtime.arena_allocator(&arena)
		out, _ := runik.call(app, "POST", "/wrong", body)
		return out.status, int(arena.total_used)
	}
	status_of_few, few := taken(&app, 20)
	status_of_many, many := taken(&app, 200)
	testing.expect_value(t, status_of_few, 200)
	testing.expect_value(t, status_of_many, 200)
	testing.expectf(t, many < 12 * few, "20 rows take %d bytes, and 200 take %d", few, many)
}

@(test)
others_go_on_meanwhile :: proc(t: ^testing.T) {
	Client :: struct {
		app:   ^runik.App,
		ways:  []Way,
		wrong: int,
	}
	app: runik.App
	context.allocator = runtime.heap_allocator()
	expect_open(t, &app)
	defer runik.close(&app)

	clients := [8]Client{}
	threads: [8]^thread.Thread
	for &client, i in clients {
		client = {&app, {.none, .remember} if i % 2 == 0 else {.index, .recurse, .grow, .divide}, 0}
		threads[i] = thread.create_and_start_with_data(&client, proc(data: rawptr) {
			client := (^Client)(data)
			for i in 0 ..< 40 {
				arena: runtime.Arena
				defer runtime.arena_destroy(&arena)
				context.allocator = runtime.arena_allocator(&arena)
				context.temp_allocator = context.allocator
				way := client.ways[i % len(client.ways)]
				want := 200 if way == .none || way == .remember else 500
				if ask(client.app, way).status != want || rows(client.app) < 0 {
					sync.atomic_add(&client.wrong, 1)
				}
			}
		})
	}
	for client, i in threads {
		thread.join(client)
		thread.destroy(client)
		testing.expect_value(t, clients[i].wrong, 0)
	}
	context.allocator = context.temp_allocator
	testing.expect_value(t, rows(&app), 4 * 40)
}

@(test)
every_word_says_the_same_in_the_sandbox :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	vocabulary, source := #load("../../vocabulary.txt", string), #load("words.odin", string)
	for line in strings.split_lines_iterator(&vocabulary) {
		if _, _, word := strings.partition(line, "core:"); word != "" {
			word = word[strings.last_index_byte(word, '/') + 1:]
			testing.expectf(t, strings.contains(source, fmt.tprintf("%s(", word)), "words.odin does not use %s", word)
		}
	}

	native, inside: runik.App
	testing.expect_value(t, runik.open(&native, contract), "")
	defer runik.close(&native)
	expect_open(t, &inside)
	defer runik.close(&inside)
	bodies := []string {
		`{"text":"","part":"a","reals":[],"ints":[],"small":0}`,
		`{"text":" Six EGGS and six eggs\n","part":"egg","reals":[0,-0.0,1,2.5,-2.5,3.5,0.1,1e21,1e-7,123456789.123],"ints":[7,-3,7,0,42,9223372036854775807,-9223372036854775808],"small":0.1}`,
		`{"text":"ซื้อไข่ ๖ ฟอง ซื้อนม","part":"ซื้อ","reals":[1.7976931348623157e308,5e-324,2.2250738585072014e-308,0.30000000000000004],"ints":[10,1,21,11,2,12],"small":3.4028234663852886e38}`,
		`{"text":"3.14159","part":"3","reals":[3.141592653589793],"ints":[1],"small":1e-45}`,
		`{"text":"-42","part":"-42","reals":[9007199254740993,4503599627370497.5],"ints":[-1,-2,-3],"small":16777217}`,
		`{"text":"ÀÉÎ straße İI ﬀ 🥚🥚","part":"🥚","reals":[1e300,-1e300,1e22,1e23],"ints":[100,99,98],"small":-7.5}`,
	}
	// Not the temporary allocator of the thread: core:log puts back what a line took from it, and a turn
	// that lives there would lose its log.
	memory: runtime.Arena
	defer runtime.arena_destroy(&memory)
	context.allocator = runtime.arena_allocator(&memory)
	for body in bodies {
		here, _ := runik.call(&native, "POST", "/words", body)
		there, _ := runik.call(&inside, "POST", "/words", body)
		testing.expect_value(t, here.status, 200)
		// The time is that of each call.
		if a, b := without_time(here.response), without_time(there.response); a != b {
			testing.expectf(t, false, "%s\n  here     %s\n  sandbox  %s %s", body, a, b, there.fault)
		}
		testing.expectf(t, here.log == there.log, "%s\n  logged here     %s\n  logged sandbox  %s", body, here.log, there.log)
	}
}

// A Json goes into the sandbox and comes out of it as it is, as deep as it may be, and the handler takes it
// apart with a switch.
@(test)
json_says_the_same_in_the_sandbox :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	native, inside: runik.App
	testing.expect_value(t, runik.open(&native, contract), "")
	defer runik.close(&native)
	expect_open(t, &inside)
	defer runik.close(&inside)
	deepest := fmt.tprintf(`%s{{"a":[1,2]}}%s`, strings.repeat("[", 62), strings.repeat("]", 62))
	cases := []struct {
		body, response: string,
		status:         int,
	} {
		{
			`{"k":2,"document":{"version":4,"tags":["a","b","c","d"],"orders":[{"uid":482913077,"lines":[1,2,3]},{"uid":731004512,"lines":[]}]}}`,
			`{"version":4,"tags":["b","a","d","c"],"orders":[{"uid":731004512,"lines":[]},{"uid":482913077,"lines":[2,1,3]}]}`,
			200,
		},
		{
			`{"k":999999999,"document":[null,true,false,0,-0.0,0.5,1e300,"a\u0000\ud83e\udd5a",{"":[]},[[]]]}`,
			`[{"":[]},"a\u0000🥚",1e+300,0.5,-0.0,0,false,true,null,[[]]]`,
			200,
		},
		{fmt.tprintf(`{{"k":2,"document":%s}}`, deepest), fmt.tprintf(`%s{{"a":[2,1]}}%s`, strings.repeat("[", 62), strings.repeat("]", 62)), 200},
		{fmt.tprintf(`{{"k":1,"document":[%s]}}`, deepest), `{"error":"invalid","message":"document: deeper than 64 levels of lists and objects"}`, 400},
	}
	for c in cases {
		here, _ := runik.call(&native, "POST", "/json", c.body)
		there, _ := runik.call(&inside, "POST", "/json", c.body)
		testing.expectf(t, here.status == c.status && here.response == c.response, "%.80s\n  gave %d %s", c.body, here.status, here.response)
		testing.expectf(t, there.status == here.status && there.response == here.response, "%.80s\n  gave %d %s %s in the sandbox", c.body, there.status, there.response, there.fault)
	}
}

// A handler that starts again writes each line once, and gets the same numbers every time, also when 200 of
// them wait at once.
@(test)
a_handler_that_starts_again_logs_once :: proc(t: ^testing.T) {
	native_app, inside_app: runik.App
	native, inside := &native_app, &inside_app
	testing.expect_value(t, runik.open(native, contract), "")
	defer runik.close(native)
	expect_open(t, inside)
	defer runik.close(inside)
	memory: runtime.Arena // see every_word_says_the_same_in_the_sandbox
	defer runtime.arena_destroy(&memory)
	for app in ([]^runik.App{native, inside}) {
		context.allocator = runtime.arena_allocator(&memory)
		out, _ := runik.call(app, "POST", "/throw", "")
		testing.expect_value(t, out.status, 200)
		throws: struct {
			before, after: int,
		}
		_ = json.unmarshal_string(out.response, &throws)
		lines := strings.split_lines(strings.trim_space(out.log))
		testing.expectf(t, len(lines) == 4, "%s", out.log)
		for line, i in lines {
			said := fmt.tprintf("%d writes %d", throws.before, i) if i < 3 else fmt.tprintf("%d is done", throws.before)
			testing.expectf(t, strings.has_suffix(line, said), "line %d is %q, and not about %s", i + 1, line, said)
		}
	}

	// All of them wait for their rows at once, on one thread, as on a thread of the server.
	nbio.ensure_thread_event_loop()
	turns := make([]runik.Turn, 200)
	over := 0
	for &turn, i in turns {
		turn = {
			app    = inside,
			route  = &inside.routes[4],
			now    = runik.Time(i),
			memory = runtime.arena_allocator(&memory),
			ctx    = &over,
			over   = proc(t: ^runik.Turn) {(^int)(t.ctx)^ += 1},
		}
		testing.expect_value(t, turn.route.pattern, "POST /throw")
		runik.start(&turn)
	}
	for over < len(turns) {
		nbio.tick()
	}
	for turn in turns {
		testing.expect_value(t, turn.out.status, 200)
		testing.expect_value(t, strings.count(turn.out.log, "\n"), 4)
	}
}

// Turns that wait answer when their time has passed, and not before, also when many wait at once with as many
// times. Each writes its lines once, and none waits after it asked the database.
@(test)
a_turn_waits_for_its_time :: proc(t: ^testing.T) {
	native_app, inside_app: runik.App
	native, inside := &native_app, &inside_app
	testing.expect_value(t, runik.open(native, contract), "")
	defer runik.close(native)
	expect_open(t, inside)
	defer runik.close(inside)
	memory: runtime.Arena // see every_word_says_the_same_in_the_sandbox
	defer runtime.arena_destroy(&memory)
	context.allocator = runtime.arena_allocator(&memory)
	for app in ([]^runik.App{native, inside}) {
		out, _ := runik.call(app, "POST", "/pause", `{"us":1000,"late":true,"says":false}`)
		testing.expectf(t, out.status == 500 && strings.contains(out.fault, "it waits after it has asked the database"), "%d %s", out.status, out.fault)
	}

	nbio.ensure_thread_event_loop()
	Waiting :: struct {
		turn:  runik.Turn,
		input: Pause_Request,
		since: time.Tick,
		took:  time.Duration,
	}
	waiting := make([]Waiting, 200)
	over := 0
	for &w, i in waiting {
		w.input = {us = i64(i % 32) * 500, says = i % 32 == 31}
		w.since = time.tick_now()
		w.turn = {
			app    = inside,
			route  = &inside.routes[5],
			now    = runik.Time(i),
			input  = &w.input,
			memory = runtime.arena_allocator(&memory),
			ctx    = &over,
			over   = proc(t: ^runik.Turn) {
				w := (^Waiting)(t)
				w.took = time.tick_since(w.since)
				(^int)(t.ctx)^ += 1
			},
		}
		testing.expect_value(t, w.turn.route.pattern, "POST /pause")
		runik.start(&w.turn)
	}
	for over < len(waiting) {
		nbio.tick()
	}
	for w in waiting {
		testing.expectf(t, w.turn.out.status == 200, "%d %s", w.turn.out.status, w.turn.out.fault)
		testing.expectf(t, w.took >= time.Duration(w.input.us) * time.Microsecond, "a wait of %d µs answered after %v", w.input.us, w.took)
		testing.expectf(t, strings.count(w.turn.out.log, "\n") == (2 if w.input.says else 0), "%s", w.turn.out.log)
		testing.expect_value(t, w.turn.out.response, fmt.tprintf(`{{"id":0,"name":"%d","tags":[],"last":"none"}}`, w.turn.now))
	}
}

@(private = "file")
without_time :: proc(text: string) -> string {
	b := strings.builder_make()
	for word in strings.split(text, " ") {
		is_time := len(word) == 16 && strings.trim_left(word, "0123456789") == ""
		fmt.sbprintf(&b, "%s ", "time" if is_time else word)
	}
	return strings.to_string(b)
}

@(default_calling_convention = "c", link_prefix = "wasmtime_")
foreign _ {
	wat2wasm :: proc(text: [^]byte, size: uint, out: ^wasmtime.Bytes) -> ^wasmtime.Error ---
}

// The handlers of an app cannot do any of this, because the compiler checked them. The host does not count
// on that. These modules are written by hand, and each one breaks a rule.
@(test)
a_module_is_not_trusted :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator

	// A question at 0: verb, table, id, field, limit, newest, value, used. A Finish at 256: data, failure,
	// message (address and length), frames, used. The verbs count from 0 in the order of question.odin.
	IMPORTS :: `(import "runik" "ask" (func $ask (param i32) (result i64))) (import "runik" "take" (func $take (param i32)))`
	STACK :: `(global (export "__stack_pointer") (mut i32) (i32.const 0))`
	MODULE :: `(module %s (memory (export "memory") 1) ` + STACK + `
		(func $put (param $at i32) (param $value i64) (i64.store (local.get $at) (local.get $value)))
		(func $ask_for (param $verb i64) (param $table i64) (param $value i64)
			(call $put (i32.const 0) (local.get $verb)) (call $put (i32.const 8) (local.get $table))
			(call $put (i32.const 48) (local.get $value)) (call $put (i32.const 56) (i64.const 65536)) (drop (call $ask (i32.const 0))))
		(func (export "turn")
			(call $ask_for (i64.const 6) (i64.const 0) (i64.const 0)) (call $take (i32.const 128))
			(if (i64.eq (i64.load (i32.const 128)) (i64.const -1))
				(then (call $ask_for (i64.const 10) (i64.const 0) (i64.const %d)) (return)))
			%s))`

	cases := []struct {
		turn, fault: string,
	} {
		{``, "list: it ended without an answer"},
		{`unreachable`, "list: "},
		{`(drop (call $ask (i32.const 65530)))`, "list: it points outside its memory"},
		{`(drop (call $ask (i32.const -8)))`, "list: it points outside its memory"},
		{`(call $ask_for (i64.const 77) (i64.const 0) (i64.const 0))`, "list: it asks a question that does not exist"},
		{`(call $ask_for (i64.const -1) (i64.const 0) (i64.const 0))`, "list: it asks a question that does not exist"},
		// GET /things may only read things, which is table 0.
		{`(call $ask_for (i64.const 4) (i64.const 0) (i64.const 0))`, "list: it asks to Drop table 0"},
		{`(call $ask_for (i64.const 2) (i64.const 0) (i64.const 512))`, "list: it asks to Create table 0"},
		{`(call $put (i32.const 32) (i64.const 3)) (call $ask_for (i64.const 2) (i64.const 0) (i64.const 512))`, "list: it asks to Create table 0"},
		{`(call $ask_for (i64.const 0) (i64.const 1) (i64.const 0))`, "list: it asks to Read table 1"},
		{`(call $ask_for (i64.const 0) (i64.const -1) (i64.const 0))`, "list: it asks to Read table -1"},
		// Nor may it let time pass: it has no @waits.
		{`(call $ask_for (i64.const 13) (i64.const 0) (i64.const 0))`, "list: it waits, and its operation has no @waits"},
		// Everybody may call it, so it does not get to know who does.
		{`(call $ask_for (i64.const 14) (i64.const 0) (i64.const 0))`, "list: it asks who is calling, and its caps have no caller"},
		{`(call $ask_for (i64.const 16) (i64.const 0) (i64.const 0))`, "list: it asks about a password, and its operation has no @hashes"},
		{`(call $ask_for (i64.const 17) (i64.const 0) (i64.const 0))`, "list: it asks about a password, and its operation has no @hashes"},
		// POST /rooms/:room may tell a Shout, and this one may not.
		{fmt.aprintf(`(call $put (i32.const 16) (i64.const %d)) (call $ask_for (i64.const 18) (i64.const 0) (i64.const 512))`, transmute(i64)typeid_of(Shout)), "list: it tells something that its operation has no @tells for"},
		{`(call $ask_for (i64.const 19) (i64.const 0) (i64.const 0))`, "list: it asks what came of the pieces before, and its operation has no stream"},
		{`(call $put (i32.const 24) (i64.const 99)) (call $ask_for (i64.const 1) (i64.const 0) (i64.const 0))`, "list: it looks for a field that does not exist"},
		{`(call $put (i32.const 24) (i64.const 1)) (call $put (i32.const 512) (i64.const 60000)) (call $put (i32.const 520) (i64.const 9000)) (call $ask_for (i64.const 1) (i64.const 0) (i64.const 512))`, "list: it points outside its memory"},
		// The answer to Start is 16 bytes. It has to fit, on an address a number can have.
		{`(call $ask_for (i64.const 6) (i64.const 0) (i64.const 0)) (call $take (i32.const 65528))`, "list: it wants the answer where there is no room for it"},
		{`(call $ask_for (i64.const 6) (i64.const 0) (i64.const 0)) (call $take (i32.const 129))`, "list: it wants the answer where there is no room for it"},
		{`(call $take (i32.const 128))`, "list: it takes an answer that is not there"},
		{`(call $ask_for (i64.const 0) (i64.const 0) (i64.const 0)) (call $take (i32.const 128))`, "list: it takes an answer that is not there"},
		{`(call $put (i32.const 264) (i64.const 1)) (call $ask_for (i64.const 8) (i64.const 0) (i64.const 256))`, "list: it failed in a way the contract does not have"},
		{`(call $put (i32.const 264) (i64.const -1)) (call $ask_for (i64.const 8) (i64.const 0) (i64.const 256))`, "list: it failed in a way the contract does not have"},
		// Lists of things that are longer than the memory, shorter than nothing, and longer than any memory.
		{`(call $put (i32.const 256) (i64.const 512)) (call $put (i32.const 520) (i64.const 9000)) (call $ask_for (i64.const 8) (i64.const 0) (i64.const 256))`, "list: it points outside its memory"},
		{`(call $put (i32.const 256) (i64.const 512)) (call $put (i32.const 520) (i64.const -1)) (call $ask_for (i64.const 8) (i64.const 0) (i64.const 256))`, "list: it points outside its memory"},
		{`(call $put (i32.const 256) (i64.const 512)) (call $put (i32.const 520) (i64.const 0x7fffffffffffffff)) (call $ask_for (i64.const 8) (i64.const 0) (i64.const 256))`, "list: it points outside its memory"},
		// One thing whose size, a Maybe, is neither there nor missing.
		{`(call $put (i32.const 256) (i64.const 512)) (call $put (i32.const 512) (i64.const 1024)) (call $put (i32.const 520) (i64.const 1)) (call $put (i32.const 1072) (i64.const 7)) (call $ask_for (i64.const 8) (i64.const 0) (i64.const 256))`, "list: it has a value that is neither there nor missing"},
		{`(call $ask_for (i64.const 8) (i64.const 0) (i64.const 256)) (call $ask_for (i64.const 8) (i64.const 0) (i64.const 256))`, "list: "},
	}
	print: u64
	{
		app: runik.App
		expect_open(t, &app)
		defer runik.close(&app)
		print = app.fingerprint
	}
	for c in cases {
		app: runik.App
		module := assemble(t, fmt.aprintf(MODULE, IMPORTS, i64(print), c.turn))
		testing.expect_value(t, runik.open(&app, contract, module = module), "")
		out, _ := runik.call(&app, "GET", "/things", "")
		testing.expectf(t, out.status == 500 && strings.has_prefix(out.fault, c.fault), "%s\n  gave %d %s", c.turn, out.status, out.fault)
		runik.close(&app)
	}

	// The last case finished once in good order: an empty list. A single time is an answer.
	{
		app: runik.App
		module := assemble(t, fmt.aprintf(MODULE, IMPORTS, i64(print), `(call $put (i32.const 256) (i64.const 512)) (call $put (i32.const 296) (i64.const 65536)) (call $ask_for (i64.const 8) (i64.const 0) (i64.const 256))`))
		testing.expect_value(t, runik.open(&app, contract, module = module), "")
		out, _ := runik.call(&app, "GET", "/things", "")
		testing.expect_value(t, out.response, "[]")
		runik.close(&app)
	}

	// POST /throw may create things, and nothing else. How many it wants to create is at 32, and the first lies at 512. A Thing has
	// 64 bytes, and its name in the second 16 of them.
	create_cases := []struct {
		turn, fault: string,
	} {
		{`(call $put (i32.const 32) (i64.const 0)) (call $ask_for (i64.const 2) (i64.const 0) (i64.const 512))`, "throw: it creates no row"},
		{`(call $put (i32.const 32) (i64.const -1)) (call $ask_for (i64.const 2) (i64.const 0) (i64.const 512))`, "throw: it creates no row"},
		{`(call $put (i32.const 32) (i64.const 1017)) (call $ask_for (i64.const 2) (i64.const 0) (i64.const 512))`, "throw: it points outside its memory"},
		{`(call $put (i32.const 32) (i64.const 0x7fffffffffffffff)) (call $ask_for (i64.const 2) (i64.const 0) (i64.const 512))`, "throw: it points outside its memory"},
		{`(call $put (i32.const 32) (i64.const 2)) (call $ask_for (i64.const 2) (i64.const 0) (i64.const 65472))`, "throw: it points outside its memory"},
		{`(call $put (i32.const 32) (i64.const 3)) (call $put (i32.const 648) (i64.const 60000)) (call $put (i32.const 656) (i64.const 9000)) (call $ask_for (i64.const 2) (i64.const 0) (i64.const 512))`, "throw: it points outside its memory"},
		{`(call $put (i32.const 32) (i64.const 3)) (call $ask_for (i64.const 2) (i64.const 1) (i64.const 512))`, "throw: it asks to Create table 1, which the contract does not let it"},
		{`(call $put (i32.const 32) (i64.const 3)) (call $ask_for (i64.const 2) (i64.const 7) (i64.const 512))`, "throw: it asks to Create table 7, which the contract does not let it"},
		// This one is right, and the turn goes on to its end.
		{`(call $put (i32.const 32) (i64.const 3)) (call $ask_for (i64.const 2) (i64.const 0) (i64.const 512))`, "throw: it ended without an answer"},
	}
	for c in create_cases {
		app: runik.App
		module := assemble(t, fmt.aprintf(MODULE, IMPORTS, i64(print), c.turn))
		testing.expect_value(t, runik.open(&app, contract, module = module), "")
		out, _ := runik.call(&app, "POST", "/throw", "")
		testing.expectf(t, out.status == 500 && strings.has_prefix(out.fault, c.fault), "%s\n  gave %d %s", c.turn, out.status, out.fault)
		runik.close(&app)
	}

	// What GET /photos may ask of photos, which is table 1. A Photo has its data in the field 2.
	{
		app: runik.App
		module := assemble(t, fmt.aprintf(MODULE, IMPORTS, i64(print), `(call $put (i32.const 24) (i64.const 2)) (call $ask_for (i64.const 1) (i64.const 1) (i64.const 512))`))
		testing.expect_value(t, runik.open(&app, contract, module = module), "")
		out, _ := runik.call(&app, "GET", "/photos?name=a", "")
		testing.expect_value(t, out.fault, "photos_named: it looks for rows of photos by bytes")
		runik.close(&app)
	}

	unusable := []struct {
		module, problem: string,
	} {
		{fmt.aprintf(MODULE, IMPORTS, i64(print + 1), ""), "the module in this program was built from another contract"},
		{fmt.aprintf(MODULE, IMPORTS + ` (import "runik" "open_file" (func $more))`, i64(print), ""), "unknown import"},
		{fmt.aprintf(MODULE, IMPORTS + ` (import "wasi_snapshot_preview1" "clock_time_get" (func $more))`, i64(print), ""), "unknown import"},
		{`(module (memory (export "memory") 1))`, "the sandbox does not start: the module does not export the procedure turn"},
		{`(module (func (export "turn")))`, "the sandbox does not start: the module does not export its memory"},
		{`(module (memory (export "memory") 1) (func (export "turn")))`, "the sandbox does not start: the module does not export the pointer of its stack"},
		{`(module (memory (export "memory") 1) ` + STACK + ` (func (export "turn")))`, "the sandbox does not start: it ended without an answer"},
		{`(module (memory (export "memory") 1) ` + STACK + ` (func (export "turn") (param i64)))`, "the sandbox does not start: expected 1 arguments, got 0"},
		{`(module (memory (export "memory") 1) ` + STACK + ` (func (export "turn") (result i64) (i64.const 0)))`, "the sandbox does not start: expected 1 results, got 0"},
		{`(module (memory (export "memory") 1) ` + STACK + ` (func (export "turn") (loop (br 0))))`, "the sandbox does not start: it does too much"},
		{`(module (memory (export "memory") 300) (func (export "turn")))`, "module memory does not fit"},
	}
	for c in unusable {
		app: runik.App
		problem := runik.open(&app, contract, module = assemble(t, c.module))
		testing.expectf(t, strings.has_prefix(problem, c.problem), "%s\n  gave %s", c.module, problem)
		runik.close(&app)
	}

	// A Json at 512: where its list is, how long it is, and its tag at 528, which is 5 for a list and 6 for an
	// object. Each turn hands it over as the answer to POST /json.
	FINISH :: `(call $put (i32.const 256) (i64.const 512)) (call $ask_for (i64.const 8) (i64.const 0) (i64.const 256))`
	json_cases := []struct {
		turn, fault: string,
	} {
		{`(call $put (i32.const 528) (i64.const 7))`, "reorder: it has a runik.Json that is none of its kinds"},
		{`(call $put (i32.const 528) (i64.const 255))`, "reorder: it has a runik.Json that is none of its kinds"},
		{`(call $put (i32.const 512) (i64.const 60000)) (call $put (i32.const 520) (i64.const 9000)) (call $put (i32.const 528) (i64.const 5))`, "reorder: it points outside its memory"},
		{`(call $put (i32.const 512) (i64.const 1024)) (call $put (i32.const 520) (i64.const 1)) (call $put (i32.const 528) (i64.const 6)) (call $put (i32.const 1024) (i64.const 70000)) (call $put (i32.const 1032) (i64.const 5))`, "reorder: it points outside its memory"},
		// A list that is in itself, once and twice.
		{`(call $put (i32.const 512) (i64.const 512)) (call $put (i32.const 520) (i64.const 1)) (call $put (i32.const 528) (i64.const 5))`, "reorder: it has a runik.Json deeper than 64 levels of lists and objects"},
		{`(call $put (i32.const 512) (i64.const 1024)) (call $put (i32.const 520) (i64.const 2)) (call $put (i32.const 528) (i64.const 5)) (call $put (i32.const 1024) (i64.const 1024)) (call $put (i32.const 1032) (i64.const 2)) (call $put (i32.const 1040) (i64.const 5)) (call $put (i32.const 1048) (i64.const 1024)) (call $put (i32.const 1056) (i64.const 2)) (call $put (i32.const 1064) (i64.const 5))`, "reorder: it has a runik.Json deeper than 64 levels of lists and objects"},
	}
	for c in json_cases {
		app: runik.App
		module := assemble(t, fmt.aprintf(MODULE, IMPORTS, i64(print), strings.concatenate({c.turn, " ", FINISH})))
		testing.expect_value(t, runik.open(&app, contract, module = module), "")
		out, _ := runik.call(&app, "POST", "/json", `{"k":0,"document":null}`)
		testing.expectf(t, out.status == 500 && strings.has_prefix(out.fault, c.fault), "%s\n  gave %d %s", c.turn, out.status, out.fault)
		runik.close(&app)
	}

	// What POST /rooms/7 tells has a type at 16 and lies at 512.
	for c in ([]struct {
			type:        typeid,
			turn, fault: string,
		} {
			{Thing, ``, "shout: it tells something that its operation has no @tells for"},
			{Shout, `(call $put (i32.const 520) (i64.const 65530)) (call $put (i32.const 528) (i64.const 9000))`, "shout: it points outside its memory"},
			{Shout, `(call $put (i32.const 600) (i64.const 7))`, "shout: it has a value that is neither there nor missing"},
		}) {
		app: runik.App
		module := assemble(t, fmt.aprintf(MODULE, IMPORTS, i64(print), fmt.aprintf(`(call $put (i32.const 16) (i64.const %d)) %s (call $ask_for (i64.const 18) (i64.const 0) (i64.const 512))`, transmute(i64)c.type, c.turn)))
		testing.expect_value(t, runik.open(&app, contract, module = module), "")
		out, _ := runik.call(&app, "POST", "/rooms/7", `{"text":"a"}`)
		testing.expectf(t, out.status == 500 && strings.has_prefix(out.fault, c.fault), "%s\n  gave %d %s", c.turn, out.status, out.fault)
		runik.close(&app)
	}

	app: runik.App
	testing.expect(t, runik.open(&app, contract, module = {1, 2, 3}) != "")
	runik.close(&app)
}

// The program says which step runs now and what it may do, and a module cannot go another way. These are written by
// hand, as in a_module_is_not_trusted, and answer POST /around: a step that may read, a handler that may create, and a
// step that may read and update.
@(test)
a_module_cannot_leave_its_step :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	// $n counts the starts of the module, because nobody wipes a global.
	MODULE :: `(module (import "runik" "ask" (func $ask (param i32) (result i64))) (import "runik" "take" (func $take (param i32)))
		(memory (export "memory") 1) (global (export "__stack_pointer") (mut i32) (i32.const 0)) (global $n (mut i64) (i64.const 0))
		(func $put (param $at i32) (param $value i64) (i64.store (local.get $at) (local.get $value)))
		(func $ask_for (param $verb i64) (param $value i64)
			(call $put (i32.const 0) (local.get $verb)) (call $put (i32.const 48) (local.get $value)) (call $put (i32.const 56) (i64.const 65536)) (drop (call $ask (i32.const 0))))
		(func $finish (param $failure i64)
			(call $put (i32.const 256) (i64.const 512)) (call $put (i32.const 264) (local.get $failure)) (call $put (i32.const 296) (i64.const 65536))
			(call $ask_for (i64.const 8) (i64.const 256)))
		(func (export "turn")
			(call $ask_for (i64.const 6) (i64.const 0)) (call $take (i32.const 128))
			(if (i64.eq (i64.load (i32.const 128)) (i64.const -1))
				(then (call $ask_for (i64.const 10) (i64.const %d)) (return)))
			(global.set $n (i64.add (global.get $n) (i64.const 1)))
			%s))`
	print: u64
	{
		app: runik.App
		expect_open(t, &app)
		print = app.fingerprint
		runik.close(&app)
	}
	READ :: `(call $ask_for (i64.const 0) (i64.const 0)) `
	CREATE :: `(call $ask_for (i64.const 2) (i64.const 512)) `
	UPDATE :: `(call $ask_for (i64.const 3) (i64.const 512)) `
	START :: `(call $ask_for (i64.const 6) (i64.const 0)) `
	CALLER :: `(call $ask_for (i64.const 14) (i64.const 0)) `
	GIFT :: `(call $ask_for (i64.const 15) (i64.const 0)) ` // the one at $limit, which is 0 at first
	LIMIT_1 :: `(call $put (i32.const 32) (i64.const 1)) `
	LIMIT_BELOW :: `(call $put (i32.const 32) (i64.const -1)) `
	NEXT :: `(call $finish (i64.const 0)) `
	READ_AT_FIRST :: `(if (i64.eq (global.get $n) (i64.const 1)) (then ` + READ + `)) `
	READ_LATER :: `(if (i64.gt_u (global.get $n) (i64.const 1)) (then ` + READ + `)) `
	NO_GIFT :: "it asks for what a step before it has returned, and there is no such step"
	SOMETHING_ELSE :: "it asked something else when it started again"
	cases := []struct {
		turn, fault: string,
	} {
		{``, "first: it ended without an answer"},
		{CREATE, "first: it asks to Create table 0, which the contract does not let it"},
		{UPDATE, "first: it asks to Update table 0, which the contract does not let it"},
		{GIFT, "first: " + NO_GIFT},
		// To ask where it is does not take it any further.
		{START + START + START + CREATE, "first: it asks to Create table 0"},
		{NEXT, "middle: it ended without an answer"},
		{NEXT + READ, "middle: it asks to Read table 0, which the contract does not let it"},
		{NEXT + UPDATE, "middle: it asks to Update table 0, which the contract does not let it"},
		{NEXT + LIMIT_1 + GIFT, "middle: " + NO_GIFT},
		{NEXT + LIMIT_BELOW + GIFT, "middle: " + NO_GIFT},
		{NEXT + NEXT, "last: it ended without an answer"},
		{NEXT + NEXT + CREATE, "last: it asks to Create table 0, which the contract does not let it"},
		{NEXT + NEXT + CALLER, "last: it asks who is calling, and its caps have no caller"},
		{NEXT + NEXT + GIFT, "last: " + NO_GIFT},
		{NEXT + NEXT + NEXT + READ, "last: it asks for something outside its turn"},
		{NEXT + NEXT + NEXT + NEXT, "last: it asks for something outside its turn"},
		// Each has failures of its own, and the handler has none.
		{`(call $finish (i64.const 2))`, "first: it failed in a way the contract does not have"},
		{NEXT + `(call $finish (i64.const 1))`, "middle: it failed in a way the contract does not have"},
		// When it starts again each of them has to ask what it asked, and nobody else may get the answer.
		{READ_AT_FIRST + NEXT + NEXT + NEXT, "first: " + SOMETHING_ELSE},
		{NEXT + NEXT + READ_AT_FIRST + NEXT, "last: " + SOMETHING_ELSE},
		{READ_LATER + NEXT + NEXT + READ + NEXT, "first: " + SOMETHING_ELSE},
	}
	ask :: proc(t: ^testing.T, print: u64, turn: string) -> runik.Outcome {
		app: runik.App
		testing.expect_value(t, runik.open(&app, contract, module = assemble(t, fmt.aprintf(MODULE, i64(print), turn))), "")
		defer runik.close(&app)
		who := Visitor{name = "ann"}
		out, _ := runik.call(&app, "POST", "/around", `{"number":0,"words":["one"]}`, &who)
		return out
	}
	for c in cases {
		out := ask(t, print, c.turn)
		testing.expectf(t, out.status == 500 && strings.has_prefix(out.fault, c.fault), "%s\n  gave %d %s", c.turn, out.status, out.fault)
	}
	// This one does everything right, and so does one whose first step refuses.
	right := ask(t, print, CALLER + READ + READ + NEXT + GIFT + CALLER + LIMIT_1 + CREATE + NEXT + READ + NEXT)
	testing.expectf(t, right.response == `{"id":0,"name":"","tags":[],"last":"none"}`, "%d %s %s", right.status, right.response, right.fault)
	refused := ask(t, print, READ + `(call $finish (i64.const 1))`)
	testing.expectf(t, refused.status == 409, "%d %s", refused.status, refused.fault)
}

@(private = "file")
assemble :: proc(t: ^testing.T, text: string) -> []byte {
	bytes: wasmtime.Bytes
	if error := wat2wasm(raw_data(text), len(text), &bytes); error != nil {
		message: wasmtime.Bytes
		wasmtime.error_message(error, &message)
		testing.expectf(t, false, "%s\n%s", string(message.data[:message.size]), text)
	}
	return bytes.data[:bytes.size]
}

// A handler that writes or looks for something else when it starts again is at fault, whatever it changed.
@(test)
a_question_stays_the_same :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	// As in a_module_is_not_trusted, with a number that the memory does not wipe: 0 in the first run, then 1.
	// The question is at 0, with its limit at 32, newest at 40 and value at 48. A Thing is at 512, with its size
	// at 552 and whether it has one at 560, and its last at 568.
	MODULE :: `(module (import "runik" "ask" (func $ask (param i32) (result i64))) (import "runik" "take" (func $take (param i32)))
		(memory (export "memory") 1) (global (export "__stack_pointer") (mut i32) (i32.const 0)) (global $n (mut i64) (i64.const 0))
		(func $put (param $at i32) (param $value i64) (i64.store (local.get $at) (local.get $value)))
		(func $ask_for (param $verb i64) (param $value i64)
			(call $put (i32.const 0) (local.get $verb)) (call $put (i32.const 48) (local.get $value)) (call $put (i32.const 56) (i64.const 65536)) (drop (call $ask (i32.const 0))))
		(func (export "turn")
			(call $ask_for (i64.const 6) (i64.const 0)) (call $take (i32.const 128))
			(if (i64.eq (i64.load (i32.const 128)) (i64.const -1))
				(then (call $ask_for (i64.const 10) (i64.const %d)) (return)))
			(call $put (i32.const 24) (i64.const -1)) (call $put (i32.const 32) (i64.const 9))
			%s
			(global.set $n (i64.add (global.get $n) (i64.const 1)))
			(if (i64.le_u (global.get $n) (i64.const %d)) (then (call $ask_for (i64.const %d) (i64.const 512))))
			(call $put (i32.const 256) (i64.const 600)) (call $put (i32.const 296) (i64.const 65536))
			(call $ask_for (i64.const 8) (i64.const 256))))`
	print: u64
	{
		app: runik.App
		expect_open(t, &app)
		print = app.fingerprint
		runik.close(&app)
	}
	FIND :: 1
	CREATE :: 2
	WAIT :: 13
	// It tells a Shout, which is at 1024, and then asks for rows.
	TELL :: `(call $put (i32.const 16) (i64.const %d)) %s (call $ask_for (i64.const 18) (i64.const 1024))`
	shout := transmute(i64)typeid_of(Shout)
	cases := []struct {
		verb:    int,
		changes: string,
		starts:  int, // so many of them ask, and those after them do not
		same:    bool,
	} {
		{CREATE, ``, 9, true},
		{CREATE, `(call $put (i32.const 568) (global.get $n))`, 9, false},
		{CREATE, `(call $put (i32.const 552) (global.get $n)) (call $put (i32.const 560) (i64.const 1))`, 9, false},
		// The database gives the id of a new row, so what stands there does not count.
		{CREATE, `(call $put (i32.const 512) (global.get $n))`, 9, true},
		// It creates 9 things, and all of them count: this is the last of the second, and the id of the second.
		{CREATE, `(call $put (i32.const 632) (global.get $n))`, 9, false},
		{CREATE, `(call $put (i32.const 576) (global.get $n))`, 9, true},
		{CREATE, `(call $put (i32.const 32) (i64.add (global.get $n) (i64.const 1)))`, 9, false},
		{CREATE, ``, 1, false},
		{FIND, ``, 9, true},
		{FIND, `(call $put (i32.const 32) (global.get $n))`, 9, false},
		{FIND, `(call $put (i32.const 40) (global.get $n))`, 9, false},
		{FIND, `(call $put (i32.const 24) (i64.const 4)) (call $put (i32.const 512) (global.get $n))`, 9, false},
		// The time of a wait is in its limit.
		{WAIT, ``, 9, true},
		{WAIT, `(call $put (i32.const 32) (i64.add (global.get $n) (i64.const 1)))`, 9, false},
		{FIND, fmt.aprintf(TELL, shout, ``), 9, true},
		{FIND, fmt.aprintf(TELL, shout, `(call $put (i32.const 1024) (global.get $n))`), 9, false},
	}
	for c in cases {
		app: runik.App
		testing.expect_value(t, runik.open(&app, contract, module = assemble(t, fmt.aprintf(MODULE, i64(print), c.changes, c.starts, c.verb))), "")
		path, body := "/wrong", `{"way":"none","number":0}`
		if c.verb == WAIT {
			path, body = "/pause", `{"us":0,"late":false,"says":false}`
		} else if strings.contains(c.changes, "(i64.const 18)") {
			path, body = "/rooms/7", `{"text":"a"}`
		}
		out, _ := runik.call(&app, "POST", path, body)
		if c.same {
			testing.expectf(t, out.status < 300, "%d %s\n  gave %d %s", c.verb, c.changes, out.status, out.fault)
		} else {
			testing.expectf(t, strings.contains(out.fault, ": it asked something else when it started again"), "%d %s\n  gave %d %s %s", c.verb, c.changes, out.status, out.fault, out.response)
		}
		runik.close(&app)
	}
}

// SQL gives the same in the sandbox as natively: every kind of value goes out, and rows come back.
@(test)
sql_is_the_same_in_the_sandbox :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	THING :: `{"id":4,"name":"ไข่","tags":["a",""],"size":2.5,"last":"look"}`
	answers: [2]string
	for module, i in ([][]byte{nil, HANDLERS}) {
		app: runik.App
		testing.expect_value(t, runik.open(&app, contract, module = module), "")
		out, _ := runik.call(&app, "POST", "/sql", THING)
		testing.expect_value(t, out.fault, "")
		answers[i] = out.response
		runik.close(&app)
	}
	testing.expect_value(t, answers[0], `[{"id":4,"name":"ไข่","tags":["a",""],"size":2.5,"last":"look"},{"id":4,"name":"ไข่","tags":["a",""],"size":5.0,"last":"look"}]`)
	testing.expect_value(t, answers[1], answers[0])
}

// A question with SQL from a module is checked like every other: what it points at, and every type it names.
// A handler that asks something else when it starts again is at fault.
@(test)
sql_from_a_module_is_not_trusted :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	IMPORTS :: `(import "runik" "ask" (func $ask (param i32) (result i64))) (import "runik" "take" (func $take (param i32)))`
	// As in a_module_is_not_trusted, with a counter that the memory does not wipe. The Sql_Question is at 1024:
	// query, row, values (address and length), wants, used. Its one value is described at 1100: type, address.
	MODULE :: `(module %s (memory (export "memory") 1) (global (export "__stack_pointer") (mut i32) (i32.const 0)) (global $n (mut i64) (i64.const 0))
		(func $put (param $at i32) (param $value i64) (i64.store (local.get $at) (local.get $value)))
		(func $ask_for (param $verb i64) (param $table i64) (param $value i64)
			(call $put (i32.const 0) (local.get $verb)) (call $put (i32.const 8) (local.get $table))
			(call $put (i32.const 48) (local.get $value)) (call $put (i32.const 56) (i64.const 65536)) (drop (call $ask (i32.const 0))))
		(func $ask_sql (param $query i64) (param $row i64) (param $values i64) (param $count i64) (param $wants i64) (param $type i64) (param $at i64)
			(call $put (i32.const 1024) (local.get $query)) (call $put (i32.const 1032) (local.get $row))
			(call $put (i32.const 1040) (local.get $values)) (call $put (i32.const 1048) (local.get $count))
			(call $put (i32.const 1056) (local.get $wants)) (call $put (i32.const 1064) (i64.const 65536))
			(call $put (i32.const 1100) (local.get $type)) (call $put (i32.const 1108) (local.get $at))
			(call $put (i32.const 1200) (global.get $n)) (global.set $n (i64.add (global.get $n) (i64.const 1)))
			(call $ask_for (i64.const 5) (i64.const 0) (i64.const 1024)))
		(func (export "turn")
			(call $ask_for (i64.const 6) (i64.const 0) (i64.const 0)) (call $take (i32.const 128))
			(if (i64.eq (i64.load (i32.const 128)) (i64.const -1))
				(then (call $ask_for (i64.const 10) (i64.const 0) (i64.const %d)) (return)))
			%s))`
	print: u64
	{
		app: runik.App
		expect_open(t, &app)
		print = app.fingerprint
		runik.close(&app)
	}
	echo := i64(hash.fnv64a(transmute([]byte)string(ECHO)))
	thing, number, pointer := transmute(i64)typeid_of(Thing), transmute(i64)typeid_of(i64), transmute(i64)typeid_of(rawptr)
	sql :: proc(query, row, values, count, wants, type, at: i64) -> string {
		return fmt.aprintf("(call $ask_sql (i64.const %d) (i64.const %d) (i64.const %d) (i64.const %d) (i64.const %d) (i64.const %d) (i64.const %d))", query, row, values, count, wants, type, at)
	}
	cases := []struct {
		target, turn, fault: string,
	} {
		{"/sql", `(call $ask_for (i64.const 5) (i64.const 0) (i64.const 65530))`, "echo_sql: it points outside its memory"},
		{"/sql", sql(echo, thing, 60000, 9000, 0, number, 1200), "echo_sql: it points outside its memory"},
		{"/sql", sql(echo, thing, 1100, 1, 0, number, 70000), "echo_sql: it points outside its memory"},
		{"/sql", sql(echo, thing, 1100, 1, 9, number, 1200), "echo_sql: it wants something of SQL that does not exist"},
		{"/sql", sql(echo, 12345, 1100, 1, 0, number, 1200), "echo_sql: it wants the rows of SQL in a type that cannot cross"},
		{"/sql", sql(echo, pointer, 1100, 1, 0, number, 1200), "echo_sql: it wants the rows of SQL in a type that cannot cross"},
		{"/sql", sql(echo, thing, 1100, 1, 3, number, 1200), "echo_sql: it wants the rows of SQL in a type that cannot cross"},
		{"/sql", sql(echo, thing, 1100, 1, 0, pointer, 1200), "echo_sql: it gives SQL a value $1 of a type that cannot cross"},
		{"/sql", sql(echo + 1, thing, 1100, 1, 0, number, 1200), "echo_sql: it runs SQL that is not a file in the folder queries of this app"},
		{"/things", sql(echo, thing, 1100, 1, 0, number, 1200), "list: it runs queries/echo.sql, and its operation has no SQL"},
		// The first time it gives 0, and when it starts again after the answer, 1.
		{"/sql", sql(echo, thing, 1100, 1, 0, number, 1200), "echo_sql: it asked something else when it started again"},
		// It asks the same, and wants the rows that are there in another type: a text would point anywhere.
		{
			"/sql",
			fmt.aprintf("(if (i64.eqz (global.get $n)) (then %s) (else %s))", sql(echo, number, 1100, 1, 0, number, 1300), sql(echo, transmute(i64)typeid_of(string), 1100, 1, 0, number, 1300)),
			"echo_sql: it asked something else when it started again",
		},
	}
	for c in cases {
		app: runik.App
		module := assemble(t, fmt.aprintf(MODULE, IMPORTS, i64(print), c.turn))
		testing.expect_value(t, runik.open(&app, contract, module = module), "")
		out, _ := runik.call(&app, "POST" if c.target == "/sql" else "GET", c.target, `{"id":1,"name":"","tags":[],"last":"none"}` if c.target == "/sql" else "")
		testing.expectf(t, out.status == 500 && strings.has_prefix(out.fault, c.fault), "%s\n  gave %d %s", c.turn, out.status, out.fault)
		runik.close(&app)
	}
}

// A handler that needs more stack than a turn starts with runs again with more, and its operation keeps that. Nobody can
// tell: it wrote one row and one line of log, it did the work of one run, and a recursion that never ends fails as it
// always did.
@(test)
a_deep_handler_runs_again_with_more_of_the_stack :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	SHALLOW :: 5 // more than the first size
	DEEP :: 300 // more than the second, less than all of it
	deep_turn :: proc(app: ^runik.App) -> runik.Turn {
		nbio.ensure_thread_event_loop()
		turn := runik.Turn {
			app    = app,
			route  = &app.routes[1],
			now    = runik.Time(1),
			input  = &Go_Wrong_Request{.deep, DEEP},
			memory = context.allocator,
		}
		runik.play(&turn)
		return turn
	}

	app: runik.App
	expect_open(t, &app)
	defer runik.close(&app)
	wrong := &app.routes[1]
	testing.expect_value(t, wrong.pattern, "POST /wrong")
	shallow := ask(&app, .deep, SHALLOW)
	testing.expectf(t, shallow.status == 200 && wrong.stack == 1, "%d %s, %d", shallow.status, shallow.fault, wrong.stack)
	first := deep_turn(&app)
	testing.expectf(t, first.out.status == 200 && wrong.stack == 2, "%d %s, %d", first.out.status, first.out.fault, wrong.stack)
	testing.expect_value(t, strings.count(first.out.log, "\n"), 1)
	testing.expect_value(t, rows(&app), 2)
	again := deep_turn(&app)
	testing.expect_value(t, again.out.status, 200)
	testing.expect_value(t, again.work, first.work)
	testing.expectf(t, strings.contains(first.out.response, `"size":300.0`), "%s", first.out.response)

	failed := 0
	for _ in 0 ..< 1000 {
		if ask(&app, .deep, DEEP).status != 200 {
			failed += 1
		}
	}
	testing.expect_value(t, failed, 0)
	testing.expect_value(t, ask(&app, .deep, SHALLOW).status, 200)
	testing.expect_value(t, rows(&app), 1004)

	endless: runik.App
	expect_open(t, &endless)
	defer runik.close(&endless)
	for _ in 0 ..< 3 {
		out := ask(&endless, .recurse)
		testing.expectf(t, out.status == 500 && strings.has_prefix(out.fault, "go_wrong: it calls itself too many times"), "%d %s", out.status, out.fault)
		testing.expect_value(t, endless.routes[1].stack, 1) // what it needs down to its first question
	}
	testing.expect_value(t, ask(&endless, .deep, 20).status, 200)
}

// A handler can change what it got of a constant, because that is a copy: the constant is the same next time.
@(test)
a_constant_stays :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	app: runik.App
	expect_open(t, &app)
	defer runik.close(&app)
	for _ in 0 ..< 3 {
		out := ask(&app, .constants)
		testing.expectf(t, out.status == 200 && strings.contains(out.response, `"name":"sun","tags":["mon","tue","wed"]`), "%d %s %s", out.status, out.fault, out.response)
	}
}

// A turn changes nothing but its stack and its own memory, so nothing is copied back after it. When a handler writes into a
// variable of the app all the same, the page of that is copied from then on, and no other.
@(test)
nothing_is_copied_after_a_turn :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	app: runik.App
	expect_open(t, &app)
	defer runik.close(&app)
	copied :: proc(app: ^runik.App) -> (n: int) {
		for room in app.sandbox.idle {
			n += room.count if room != nil else 0
		}
		return
	}
	for way in ([]Way{.none, .much, .litter, .deep, .constants}) {
		testing.expect_value(t, ask(&app, way).status, 200)
		testing.expectf(t, copied(&app) == 0, "%v: %d pages are copied back after every turn", way, copied(&app))
	}
	for _ in 0 ..< 3 {
		ask(&app, .remember)
	}
	testing.expect_value(t, copied(&app), 1)
}

// The processor keeps the constants of a module read-only, so they are not copied after every turn. A module made
// by hand writes into them all the same, with a store of its own and with the copies that wasmtime does: that turn
// fails, and the program and the next turn go on as if it had not been.
@(test)
a_write_into_the_constants_does_not_stay :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	// As in a_module_is_not_trusted. Its data begins at 16384 with 16 KB of constants, all 1, so that a page of
	// every system is among them. POST /wrong, the operation 1, writes there; every turn first looks whether they
	// are still 1, and answers with an empty list.
	MODULE :: `(module (import "runik" "ask" (func $ask (param i32) (result i64))) (import "runik" "take" (func $take (param i32)))
		(memory (export "memory") 1) (global (export "__stack_pointer") (mut i32) (i32.const 0))
		(data $.rodata (i32.const 16384) "%s")
		(func $put (param $at i32) (param $value i64) (i64.store (local.get $at) (local.get $value)))
		(func $ask_for (param $verb i64) (param $value i64)
			(call $put (i32.const 0) (local.get $verb)) (call $put (i32.const 48) (local.get $value)) (call $put (i32.const 56) (i64.const 65536)) (drop (call $ask (i32.const 0))))
		(func (export "turn")
			(call $ask_for (i64.const 6) (i64.const 0)) (call $take (i32.const 128))
			(if (i64.eq (i64.load (i32.const 128)) (i64.const -1))
				(then (call $put (i32.const 32) (i64.const 16384)) (call $ask_for (i64.const 10) (i64.const %d)) (return)))
			(if (i64.ne (i64.load (i32.const %d)) (i64.const 0x0101010101010101)) (then unreachable))
			(if (i64.eq (i64.load (i32.const 128)) (i64.const 1)) (then %s))
			(call $put (i32.const 256) (i64.const 512)) (call $put (i32.const 296) (i64.const 65536))
			(call $ask_for (i64.const 8) (i64.const 256))))`
	print: u64
	{
		app: runik.App
		expect_open(t, &app)
		print = app.fingerprint
		runik.close(&app)
	}
	ones := strings.repeat(`\01`, 16 * 1024)
	writes := []struct {
		way:  string,
		look:  int, // what the next turn looks at
	} {
		{`(i32.store8 (i32.const 20000) (i32.const 2))`, 20000 - 20000 % 8},
		{`(memory.copy (i32.const 16384) (i32.const 40000) (i32.const 16384))`, 32760},
		{`(memory.fill (i32.const 30000) (i32.const 7) (i32.const 100))`, 30000 - 30000 % 8},
	}
	for write in writes {
		app: runik.App
		module := assemble(t, fmt.aprintf(MODULE, ones, i64(print), write.look, write.way))
		testing.expect_value(t, runik.open(&app, contract, module = module), "")
		for _ in 0 ..< 3 {
			wrote, _ := runik.call(&app, "POST", "/wrong", `{"way":"none","number":0}`)
			testing.expectf(t, wrote.status == 500 && wrote.fault == "go_wrong: it writes into the constants of its module", "%s\n  gave %d %s", write.way, wrote.status, wrote.fault)
			for _ in 0 ..< 2 {
				read, _ := runik.call(&app, "GET", "/things", "")
				testing.expectf(t, read.status == 200 && read.response == "[]", "after %s\n  gave %d %s", write.way, read.status, read.fault)
			}
		}
		runik.close(&app)
	}
}
