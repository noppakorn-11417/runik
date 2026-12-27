#+build !freestanding
package runik

import "base:runtime"
import "core:fmt"
import "core:hash"
import http "http"
import "core:math/rand"
import "core:mem"
import "core:nbio"
import "core:net"
import "core:os"
import "core:reflect"
import "core:slice"
import "core:strings"
import "core:sync"
import "core:sys/posix"
import "core:testing"
import "core:thread"
import "core:time"

// These tests need no database: an app without tables shows what happens to a request, and what a table
// does is for runik/suite, which every adapter has to pass.

@(private = "file")
Item_Id :: distinct Id
// Tags sit inside items, so copies have to be deep.
@(private = "file")
Item :: struct {id: Item_Id, name: string, tags: []Tag, due: Maybe(Time), size_class: Size `json:"sizeClass"`}
@(private = "file")
Tag :: struct {text: string}
@(private = "file")
Size :: enum {small, large}

@(private = "file")
Gone :: distinct Failure(410)
@(private = "file")
Bad_Luck :: distinct Failure(400)
@(private = "file")
Item_Error :: union {Gone, Bad_Luck}

@(private = "file")
None :: struct {now: Time}

@(private = "file")
New_Item :: struct {name: string `rule:"min=1 max=5"`, tags: Maybe([]Tag), due: Maybe(Time), size_class: Size `json:"sizeClass" default:"small"`}
@(private = "file")
Ref :: struct {id: Item_Id}
@(private = "file")
Search :: struct {from: int, on: Maybe(bool), q: Maybe(string), size: Maybe(Size), since: Maybe(Time), egg: string `default:"ไข่ 1"`}

// add_item answers with the item it would add.
@(private = "file")
add_item :: proc(caps: ^None, input: New_Item) -> Item {
	return {id = 1, name = input.name, tags = input.tags.? or_else nil, due = input.due, size_class = input.size_class}
}

@(private = "file")
get_item :: proc(caps: ^None, input: Ref) -> (Item, Item_Error) {
	if input.id != 1 {
		return {}, Gone{"gone"}
	}
	return {id = input.id, name = "first"}, nil
}

@(private = "file")
fail :: proc(caps: ^None) -> Item_Error {
	return Bad_Luck{"no"}
}

@(private = "file")
Far_Away :: struct {ratio: f64, at: Time}
@(private = "file")
beyond_json :: proc(caps: ^None, input: Ref) -> Far_Away {
	zero := 0.0
	return {1, 1 << 62} if input.id == 1 else {zero / zero, 0}
}

// The compiler does not warn about this one: the literal ends up in memory from make.
@(private = "file")
dangling :: proc(caps: ^None) -> []Item {
	items := make([]Item, 1)
	items[0].tags = {{"on the stack"}}
	return items
}

// A list of a Json can be in itself, and nothing can write that.
@(private = "file")
in_itself :: proc(caps: ^None) -> Json {
	list := make([]Json, 2)
	list[0], list[1] = list, list
	return list
}

@(private = "file")
echo_search :: proc(caps: ^None, input: Search) -> Search {
	return input
}

@(private = "file")
fixed :: proc(caps: ^None) -> Tag {
	return {"fixed"}
}

// An answer long enough to be compressed.
@(private = "file")
many_tags :: proc(caps: ^None) -> []Tag {
	tags := make([]Tag, 100)
	for &tag in tags {
		tag.text = "one of many tags"
	}
	return tags
}

@(private = "file")
what_time :: proc(caps: ^None) -> Far_Away {
	return {at = caps.now}
}

@(private = "file")
Thrown :: struct {number: int, at: Time}
@(private = "file")
throw :: proc(caps: ^None) -> Thrown {
	return {rand.int_max(max(int)), caps.now}
}

@(private = "file")
Sum_Of :: struct {a: i64 `from:"query"`, b: i64 `from:"query" default:"1"`, number: i64 `from:"body"`}
@(private = "file")
Total :: struct {sum: i64}
@(private = "file")
add_up :: proc(caps: ^None, input: Sum_Of) -> Total {
	return {input.a + input.b + input.number}
}

@(private = "file")
Said :: struct {text: string `from:"body"`}
@(private = "file")
say :: proc(caps: ^None, input: Said) -> Tag {
	return {input.text}
}

@(private = "file")
Tagged :: struct {tags: []Tag `from:"body"`}
@(private = "file")
count_tags :: proc(caps: ^None, input: Tagged) -> Total {
	return {i64(len(input.tags))}
}

@(private = "file")
Pair :: struct {a: i64, b: i64}
@(private = "file")
sum :: proc(caps: ^None, input: Pair) -> i64 {
	return input.a + input.b
}

@(private = "file")
say_again :: proc(caps: ^None, input: Said) -> string {
	return input.text
}

@(private = "file")
when_now :: proc(caps: ^None) -> Time {
	return caps.now
}

@(private = "file")
Ratio :: struct {a: f64, b: f64}
@(private = "file")
divide :: proc(caps: ^None, input: Ratio) -> f64 {
	return input.a / input.b
}

@(private = "file")
Raw :: struct {data: Bytes `from:"body"`}
@(private = "file")
echo :: proc(caps: ^None, input: Raw) -> Bytes {
	return input.data
}

@(private = "file")
Sized :: struct {name: string, size: Size `from:"query"`}
@(private = "file")
size_up :: proc(caps: ^None, input: Sized) -> Tag {
	return {fmt.aprintf("%s %v", input.name, input.size)}
}

@(private = "file")
Waits :: struct {now: Time, wait: Wait}
@(private = "file")
Pause :: struct {us: i64}
@(private = "file")
pause :: proc(caps: ^Waits, input: Pause) -> Far_Away {
	wait(&caps.wait, Time(input.us))
	return {at = caps.now}
}

@(private = "file")
test_contract :: proc(app: ^App) {
	route(app, "POST /items", type_of(add_item), add_item)
	route(app, "GET /items/:id", type_of(get_item), get_item)
	route(app, "DELETE /items/:id", type_of(get_item), get_item)
	route(app, "POST /half", type_of(fail), fail)
	route(app, "GET /beyond/:id", type_of(beyond_json), beyond_json)
	route(app, "GET /dangling", type_of(dangling), dangling)
	route(app, "GET /in-itself", type_of(in_itself), in_itself)
	route(app, "GET /search/:from", type_of(echo_search), echo_search)
	route(app, "GET /search/fixed", type_of(fixed), fixed)
	route(app, "POST /items/clear", type_of(fixed), fixed)
	route(app, "GET /now", type_of(what_time), what_time)
	route(app, "GET /throw", type_of(throw), throw)
	route(app, "POST /add", type_of(add_up), add_up)
	route(app, "POST /say", type_of(say), say)
	route(app, "PUT /tags", type_of(count_tags), count_tags)
	route(app, "POST /sized", type_of(size_up), size_up)
	route(app, "GET /sum", type_of(sum), sum)
	route(app, "POST /again", type_of(say_again), say_again)
	route(app, "GET /when", type_of(when_now), when_now)
	route(app, "GET /divide", type_of(divide), divide)
	route(app, "POST /echo", type_of(echo), echo)
	route(app, "GET /pause/:us", type_of(pause), pause)
}

@(private = "file")
expect_open :: proc(t: ^testing.T, app: ^App, contract := test_contract, loc := #caller_location) {
	testing.expect_value(t, open(app, contract), "", loc)
}

// The memory of each turn is gone before the next one starts.
@(private = "file")
expect_call :: proc(t: ^testing.T, app: ^App, request: string, status: int, response: string, loc := #caller_location) {
	memory: Memory
	defer free_memory(&memory)
	context.allocator = allocator_of(&memory)
	method, _, rest := strings.partition(request, " ")
	target, _, body := strings.partition(rest, " ")
	out, _ := call(app, method, target, body)
	testing.expect_value(t, out.status, status, loc)
	testing.expect_value(t, out.response, response, loc)
}

@(test)
requests_are_put_together_and_checked :: proc(t: ^testing.T) {
	app: App
	expect_open(t, &app)
	defer close(&app)

	// text of the URL becomes the type of its field
	expect_call(t, &app, `GET /search/3?on=true&q=a+b%26c&since=2026-12-23T16:00:00%2b07:00`, 200, `{"from":3,"on":true,"q":"a b&c","since":"2026-12-23T09:00:00.000Z","egg":"ไข่ 1"}`)
	expect_call(t, &app, `GET /search/-3?q=12&size=large&egg=`, 200, `{"from":-3,"q":"12","size":"large","egg":""}`)
	expect_call(t, &app, `GET /search/3?size=huge`, 400, `{"error":"invalid","message":"size: not one of small, large"}`)
	// a fixed segment beats a parameter, whatever the order of the routes
	expect_call(t, &app, `GET /search/fixed`, 200, `{"text":"fixed"}`)

	for text in ([]string{"x", "", "3.0", "3x", "03", "+3", "0x3", "1e2", "true", "%203"}) {
		if text != "" {
			expect_call(t, &app, fmt.tprintf("GET /search/%s", text), 400, `{"error":"invalid","message":"from: wrong type"}`)
		}
		expect_call(t, &app, fmt.tprintf("GET /search/3?on=%s", text if text != "true" else "True"), 400, `{"error":"invalid","message":"on: wrong type"}`)
	}
	expect_call(t, &app, `GET /search/3?other=1`, 400, `{"error":"invalid","message":"other: unknown field"}`)
	expect_call(t, &app, `GET /search/3?q=%zz`, 400, `{"error":"invalid","message":"the URL is not valid percent-encoding"}`)
	expect_call(t, &app, `GET /search/3?q=%ff`, 400, `{"error":"invalid","message":"q: not a text that can be stored"}`)

	// one place for every field
	expect_call(t, &app, `GET /search/3?from=3`, 400, `{"error":"invalid","message":"from: given twice"}`)
	expect_call(t, &app, `GET /search/3?q=a&q=a`, 400, `{"error":"invalid","message":"q: given twice"}`)
	expect_call(t, &app, `GET /search/3 {"q":"a"}`, 400, `{"error":"invalid","message":"this route takes no body"}`)
	expect_call(t, &app, `POST /items?name=a`, 400, `{"error":"invalid","message":"this route takes no query"}`)
	expect_call(t, &app, `POST /half {"a":1}`, 400, `{"error":"invalid","message":"a: unknown field"}`)

	expect_call(t, &app, `POST /items`, 400, `{"error":"invalid","message":"name: missing"}`)
	expect_call(t, &app, `POST /items {"name":""}`, 400, `{"error":"invalid","message":"name: min=1"}`)
	expect_call(t, &app, `POST /items {"name":"ไข่ดาว"}`, 400, `{"error":"invalid","message":"name: max=5"}`)
	expect_call(t, &app, `POST /items {"name":"a","size_class":"large"}`, 400, `{"error":"invalid","message":"size_class: unknown field"}`)
	expect_call(t, &app, `POST /items {"name":"ไข่ดา","sizeClass":"large"}`, 200, `{"id":1,"name":"ไข่ดา","tags":[],"sizeClass":"large"}`)
	for body in ([]string{`[1]`, `{"name":"a"`, `{"name":"a"} x`, `{"name":"a",}`, `{name:"a"}`, `"a"`, "\xff"}) {
		expect_call(t, &app, fmt.tprintf("POST /items %s", body), 400, `{"error":"invalid","message":"the body is not a JSON object"}`)
	}

	expect_call(t, &app, `GET /nowhere`, 404, `{"error":"not_found","message":"no such route"}`)
	expect_call(t, &app, `GET /items/`, 404, `{"error":"not_found","message":"no such route"}`)
	expect_call(t, &app, `PUT /items`, 405, `{"error":"method_not_allowed","message":"PUT"}`)
	context.allocator = context.temp_allocator
	out, _ := call(&app, "PUT", "/items/1", "")
	testing.expect_value(t, out.allow, "GET, HEAD, DELETE, OPTIONS")
	// Only the routes that fit best: GET /items/:id would take "clear" as an id, and say that it is none.
	out, _ = call(&app, "PUT", "/items/clear", "")
	testing.expect_value(t, out.allow, "POST, OPTIONS")
}

@(test)
a_body_can_be_one_value_and_a_query_comes_with_it :: proc(t: ^testing.T) {
	app: App
	expect_open(t, &app)
	defer close(&app)

	expect_call(t, &app, `POST /add?a=13&b=42 20`, 200, `{"sum":75}`)
	expect_call(t, &app, `POST /add?a=13 20`, 200, `{"sum":34}`)
	expect_call(t, &app, `POST /add?a=13&b=-42 -20`, 200, `{"sum":-49}`)
	// as strict as a part of the URL
	for body in ([]string{" 20", "20\n", "20 ", "2 0", "020", "20.0", "0x14", `"20"`, "twenty"}) {
		expect_call(t, &app, fmt.tprintf("POST /add?a=1 %s", body), 400, `{"error":"invalid","message":"number: wrong type"}`)
	}
	expect_call(t, &app, `POST /add?a=1`, 400, `{"error":"invalid","message":"number: missing"}`)
	expect_call(t, &app, `POST /add 20`, 400, `{"error":"invalid","message":"a: missing"}`)
	expect_call(t, &app, `POST /add?a=1&number=2 20`, 400, `{"error":"invalid","message":"number: this comes in the body, not in the query"}`)
	expect_call(t, &app, `POST /add?a=1&a=2 20`, 400, `{"error":"invalid","message":"a: given twice"}`)
	expect_call(t, &app, `POST /add?a=1&c=2 20`, 400, `{"error":"invalid","message":"c: unknown field"}`)

	expect_call(t, &app, `POST /say ไข่ ดาว`, 200, `{"text":"ไข่ ดาว"}`)
	expect_call(t, &app, `POST /say`, 200, `{"text":""}`)
	expect_call(t, &app, "POST /say a\xffb", 400, `{"error":"invalid","message":"text: not a text that can be stored"}`)
	expect_call(t, &app, "POST /say a\x00b", 400, `{"error":"invalid","message":"text: not a text that can be stored"}`)
	expect_call(t, &app, `POST /say?text=a b`, 400, `{"error":"invalid","message":"this route takes no query"}`)

	expect_call(t, &app, `PUT /tags [{"text":"a"},{"text":"b"}]`, 200, `{"sum":2}`)
	expect_call(t, &app, `PUT /tags []`, 200, `{"sum":0}`)
	expect_call(t, &app, `PUT /tags`, 400, `{"error":"invalid","message":"tags: missing"}`)
	expect_call(t, &app, `PUT /tags [{"text":1}]`, 400, `{"error":"invalid","message":"tags.0.text: wrong type"}`)
	expect_call(t, &app, `PUT /tags [{"text":"a"}] x`, 400, `{"error":"invalid","message":"tags: not valid JSON"}`)
	expect_call(t, &app, `PUT /tags [`, 400, `{"error":"invalid","message":"tags: not valid JSON"}`)

	// a field of the JSON object is not one of the query, and the other way round
	expect_call(t, &app, `POST /sized?size=large {"name":"a"}`, 200, `{"text":"a large"}`)
	expect_call(t, &app, `POST /sized?size=large {"name":"a","size":"small"}`, 400, `{"error":"invalid","message":"size: this comes in the query, not in the body"}`)
	expect_call(t, &app, `POST /sized?size=large&name=a`, 400, `{"error":"invalid","message":"name: this comes in the body, not in the query"}`)
	expect_call(t, &app, `POST /sized?name=a {"name":"a"}`, 400, `{"error":"invalid","message":"name: this comes in the body, not in the query"}`)
	expect_call(t, &app, `POST /sized {"name":"a","size":"small"}`, 400, `{"error":"invalid","message":"size: this comes in the query, not in the body"}`)
	expect_call(t, &app, `POST /sized {"name":"a"}`, 400, `{"error":"invalid","message":"size: missing"}`)
}

@(test)
an_answer_of_one_value_is_text :: proc(t: ^testing.T) {
	app: App
	expect_open(t, &app)
	defer close(&app)
	expect_text :: proc(t: ^testing.T, app: ^App, request: string, status: int, text: string, loc := #caller_location) {
		memory: Memory
		defer free_memory(&memory)
		context.allocator = allocator_of(&memory)
		method, _, rest := strings.partition(request, " ")
		target, _, body := strings.partition(rest, " ")
		out, _ := call(app, method, target, body)
		testing.expect_value(t, out.status, status, loc)
		testing.expect_value(t, out.page, text, loc)
		testing.expect_value(t, out.content, "text/plain; charset=utf-8" if status == 200 else "", loc)
	}
	expect_text(t, &app, `GET /sum?a=13&b=42`, 200, "55")
	expect_text(t, &app, `GET /sum?a=13&b=-42`, 200, "-29")
	expect_text(t, &app, `POST /again ไข่ "ดาว"`, 200, `ไข่ "ดาว"`)
	expect_text(t, &app, `POST /again`, 200, "")
	expect_text(t, &app, `GET /divide?a=1&b=4`, 200, "0.25")
	expect_text(t, &app, `GET /divide?a=0&b=0`, 500, "")
	expect_call(t, &app, `GET /sum?a=1`, 400, `{"error":"invalid","message":"b: missing"}`)

	context.allocator = context.temp_allocator
	out, _ := call(&app, "GET", "/when", "")
	text, _ := time_text(out.now)
	testing.expect_value(t, out.page, text)
	testing.expect_value(t, out.response, "") // only a store to try things in needs the JSON
}

@(test)
bytes_go_as_they_are_and_are_base64_in_json :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	app: App
	expect_open(t, &app)
	defer close(&app)

	for body in ([]string{"a\x00\xff\r\n b", "", " 20\n"}) {
		out, _ := call(&app, "POST", "/echo", body)
		testing.expect_value(t, out.status, 200)
		testing.expect_value(t, out.page, body)
		testing.expect_value(t, out.content, "application/octet-stream")
	}
	big := strings.repeat("ไข่\x00", 10_000)
	out, _ := call(&app, "POST", "/echo", big)
	testing.expect_value(t, out.page, big)

	text, ok := to_json(Bytes{0, 0xff, 'a'})
	testing.expect_value(t, ok, true)
	testing.expect_value(t, text, `"AP9h"`)
	value, problem := from_json(`"AP9h"`, type_info_of(Bytes))
	testing.expect_value(t, problem, "")
	testing.expect_value(t, string((^Bytes)(value)^), "\x00\xffa")
	for wrong in ([]string{`"AP9"`, `"AP9h="`, `"A P9h"`, `"AP*h"`, `[0,255,97]`}) {
		_, problem = from_json(wrong, type_info_of(Bytes))
		testing.expect(t, problem != "", wrong)
	}
	text, _ = to_json(Bytes{})
	testing.expect_value(t, text, `""`)
}

@(test)
a_number_is_never_another_number :: proc(t: ^testing.T) {
	app: App
	expect_open(t, &app)
	defer close(&app)
	// 1 more than 2^64 and 2^128, which would come out as item 1 if the number wrapped
	for id in ([]string{"18446744073709551617", "340282366920938463463374607431768211457", "-18446744073709551615"}) {
		expect_call(t, &app, fmt.tprintf("GET /items/%s", id), 400, `{"error":"invalid","message":"id: out of range"}`)
		expect_call(t, &app, fmt.tprintf("DELETE /items/%s", id), 400, `{"error":"invalid","message":"id: out of range"}`)
	}
	expect_call(t, &app, `GET /items/9223372036854775807`, 410, `{"error":"gone","message":"gone"}`)
	expect_call(t, &app, `GET /items/1`, 200, `{"id":1,"name":"first","tags":[],"sizeClass":"small"}`)
}

@(private = "file")
One :: struct($T: typeid) {v: T}

@(test)
json_holds_exactly_what_the_type_says :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator

	Everything :: struct {
		small:  i32,
		large:  i64,
		least:  i64,
		byte:   u8,
		ratio:  f64,
		on:     bool,
		text:   string,
		size:   Size,
		tags:   []Tag,
		none:   []int,
		note:   Maybe(string),
		absent: Maybe(string),
		at:     Time,
	}
	SAME :: `{"small":-2147483648,"large":9223372036854775807,"least":-9223372036854775808,"byte":255,"ratio":0.1,"on":true,"text":"ไข่ 🥚 \"\\\n\u200b","size":"large","tags":[{"text":"a"},{"text":""}],"none":[],"note":"","at":"0001-01-01T00:00:00.000Z"}`
	value, problem := from_json(SAME, type_info_of(Everything))
	testing.expect_value(t, problem, "")
	text, ok := to_json({value, typeid_of(Everything)})
	testing.expect(t, ok)
	testing.expect_value(t, text, SAME)

	NO_TIME :: "v: not a time such as 2026-12-23T09:00:00Z, with at most 6 digits after the second"
	cases := []struct {
		type:          typeid,
		text, problem: string,
	} {
		{One(i32), `{"v":2147483648}`, "v: out of range"},
		{One(i32), `{"v":-2147483649}`, "v: out of range"},
		{One(i64), `{"v":9223372036854775808}`, "v: out of range"},
		{One(i64), `{"v":20936681835963875328}`, "v: out of range"},
		{One(i64), `{"v":340282366920938463463374607431768211457}`, "v: out of range"},
		{One(u8), `{"v":256}`, "v: out of range"},
		{One(u8), `{"v":-1}`, "v: out of range"},
		{One(f64), `{"v":1e400}`, "v: out of range"},
		{One(f32), `{"v":-1e39}`, "v: out of range"},
		{One(i32), `{"v":"3"}`, "v: wrong type"},
		{One(i32), `{"v":5.5}`, "v: wrong type"},
		{One(i32), `{"v":5e-1}`, "v: wrong type"},
		{One(i32), `{"v":1.25e1}`, "v: wrong type"},
		{One(i32), `{"v":2147483648.0}`, "v: out of range"},
		{One(i64), `{"v":1e400}`, "v: out of range"},
		{One(i64), `{"v":1e99999999999999999999}`, "v: wrong type"},
		{One(i32), `{"v":true}`, "v: wrong type"},
		{One(i32), `{"v":null}`, "v: wrong type"},
		{One(f64), `{"v":"0.5"}`, "v: wrong type"},
		{One(bool), `{"v":1}`, "v: wrong type"},
		{One(bool), `{"v":"true"}`, "v: wrong type"},
		{One(string), `{"v":3}`, "v: wrong type"},
		{One(string), `{"v":null}`, "v: wrong type"},
		{One(string), `{"v":"a\u0000"}`, "v: not a text that can be stored"},
		{One(string), `{"v":"\ud83e"}`, "v: not a text that can be stored"},
		{One(string), `{"v":"\ud83ex\udd5a"}`, "v: not a text that can be stored"},
		{One(string), `{"v":"\udd5a\ud83e"}`, "v: not a text that can be stored"},
		{One(string), `{"v":"\\ud83e \ud83e\udd5a \ufffd"}`, ""},
		{One(Size), `{"v":1}`, "v: wrong type"},
		{One(Size), `{"v":"Large"}`, "v: not one of small, large"},
		{One(Maybe(i32)), `{"v":null}`, "v: wrong type"},
		{One([]Tag), `{"v":{}}`, "v: wrong type"},
		{One([]Tag), `{"v":[null]}`, "v.0: wrong type"},
		{One([]Tag), `{"v":[{"text":"a"},{}]}`, "v.1.text: missing"},
		{One([]Tag), `{"v":[{"text":"a","text":"b"}]}`, "v.0.text: given twice"},
		{One([]Tag), `{"v":[{"text":"a","size":1}]}`, "v.0.size: unknown field"},
		{One(One(int)), `{"v":[1]}`, "v: wrong type"},
		{One(int), `{}`, "v: missing"},
		{One(int), ``, "not valid JSON"},
		{One(int), `{"v":01}`, "not valid JSON"},
		{One(int), "{\"v\":1}\x00", "not valid JSON"},
		{One(string), "{\"v\":\"\xff\"}", "not valid JSON"},
		// Whether it is JSON at all comes first, also when a type was wrong long before.
		{One(int), `{"v":1}x`, "not valid JSON"},
		{One(int), `{"v":1`, "not valid JSON"},
		{One(int), `{"v":1,}`, "not valid JSON"},
		{One(int), `{,"v":1}`, "not valid JSON"},
		{One(int), `{"v" 1}`, "not valid JSON"},
		{One(int), `{"v":}`, "not valid JSON"},
		{One(int), `{"v":1 "w":2}`, "not valid JSON"},
		{One(int), `{"v":1,,"w":2}`, "not valid JSON"},
		{One(int), `{v:1}`, "not valid JSON"},
		{One(int), `{"v":-}`, "not valid JSON"},
		{One(int), `{"v":+1}`, "not valid JSON"},
		{One(int), `{"v":1.}`, "not valid JSON"},
		{One(int), `{"v":1e}`, "not valid JSON"},
		{One(f64), `{"v":.5}`, "not valid JSON"},
		{One(f64), `{"v":NaN}`, "not valid JSON"},
		{One(bool), `{"v":truex}`, "not valid JSON"},
		{One(bool), `{"v":tru}`, "not valid JSON"},
		{One(string), `{"v":"a}`, "not valid JSON"},
		{One(string), `{"v":"\q"}`, "not valid JSON"},
		{One(string), `{"v":"\u12"}`, "not valid JSON"},
		{One(string), `{"v":"\`, "not valid JSON"},
		{One(string), "{\"v\":\"a\nb\"}", "not valid JSON"},
		{One([]Tag), `{"v":[{"text":"a"} {"text":"b"}]}`, "not valid JSON"},
		{One([]Tag), `{"v":[{"text":"a"},]}`, "not valid JSON"},
		{One([]Tag), `{"v":[,]}`, "not valid JSON"},
		{One([]Tag), `{"v":[{"text":"a"}}`, "not valid JSON"},
		{One([]Tag), `{"v":[{"text":1},{"text":"b"]}`, "not valid JSON"},
		{One([]Tag), `{"v":[{"text":"a"},{"text":1}]}`, "v.1.text: wrong type"},
		{One([]Tag), " {\r\n\t\"v\" : [ ] }\n", ""},
		{One(int), `{"\u0076":1}`, ""},
		{One(int), "\ufeff{\"v\":1}", ""}, // some programs put this in front, to say that the text is UTF-8
		{One(Time), `{"v":1798016400}`, "v: wrong type"},
		{One(Time), `{"v":"2026-12-23"}`, NO_TIME},
		{One(Time), `{"v":"2026-12-23T09:00:00"}`, NO_TIME},
		{One(Time), `{"v":"2026-12-23 09:00:00Z"}`, NO_TIME},
		{One(Time), `{"v":"2026-12-23T09:00:00.Z"}`, NO_TIME},
		{One(Time), `{"v":"2026-12-23T09:00:00.1234567Z"}`, NO_TIME},
		{One(Time), `{"v":"2026-12-23T09:00:00+7"}`, NO_TIME},
		{One(Time), `{"v":"2026-12-23T09:00:00Zz"}`, NO_TIME},
		{One(Time), `{"v":"2026-02-29T00:00:00Z"}`, "v: no such time"},
		{One(Time), `{"v":"2026-12-23T24:00:00Z"}`, "v: no such time"},
		{One(Time), `{"v":"0001-01-01T00:00:00+00:01"}`, "v: no such time"},
	}
	for c in cases {
		_, problem = from_json(c.text, type_info_of(c.type))
		testing.expectf(t, problem == c.problem, "%v %s: expected %q, got %q", c.type, c.text, c.problem, problem)
	}

	// JSON has one kind of number, so these are integers.
	wholes := [][2]string {
		{"5.0", "5"},
		{"-5.00", "-5"},
		{"1e2", "100"},
		{"1.50E+1", "15"},
		{"1200e-2", "12"},
		{"0.0", "0"},
		{"-0.0e5", "0"},
		{"0e-9", "0"},
		{"0.5e1", "5"},
		{"9.223372036854775807e18", "9223372036854775807"},
	}
	for pair in wholes {
		number, number_problem := from_json(fmt.tprintf(`{{"v":%s}}`, pair[0]), type_info_of(One(i64)))
		again, _ := to_json({number, typeid_of(One(i64))})
		testing.expectf(t, number_problem == "" && again == fmt.tprintf(`{{"v":%s}}`, pair[1]), "%s came back as %s %s", pair[0], again, number_problem)
	}

	times := [][2]string {
		{"2026-12-23T09:00:00Z", "2026-12-23T09:00:00.000Z"},
		{"2026-12-23T09:00:00.5Z", "2026-12-23T09:00:00.500Z"},
		{"2026-12-23T09:00:00.125z", "2026-12-23T09:00:00.125Z"},
		{"2026-12-23t09:00:00.123456000Z", "2026-12-23T09:00:00.123456Z"},
		{"2026-12-23T09:00:00.000001Z", "2026-12-23T09:00:00.000001Z"},
		{"2026-12-24T01:30:00+16:30", "2026-12-23T09:00:00.000Z"},
		{"2026-12-22T23:00:00.1-10:00", "2026-12-23T09:00:00.100Z"},
		{"1969-12-31T23:59:59.999999Z", "1969-12-31T23:59:59.999999Z"},
		{"2024-02-29T23:59:59Z", "2024-02-29T23:59:59.000Z"},
		{"9999-12-31T23:59:59.999999Z", "9999-12-31T23:59:59.999999Z"},
	}
	for pair in times {
		moment, time_problem := read_time(pair[0])
		again, _ := time_text(moment)
		testing.expectf(t, time_problem == "" && again == pair[1], "%s came back as %s %s", pair[0], again, time_problem)
	}
	epoch, _ := read_time("2026-12-23T09:00:00Z")
	testing.expect_value(t, i64(epoch), 1798016400000000)

	// Nothing is written that could not be read back.
	zero := 0.0
	for number in ([]f64{zero / zero, 1 / zero, -1 / zero}) {
		_, ok = to_json([]One(f64){{1}, {number}})
		testing.expectf(t, !ok, "%v was written as JSON", number)
	}
	for broken in ([]string{"\x00", "a\x00", "ก"[:1], "ไข่"[:4], "\xff"}) {
		_, ok = to_json([]One(string){{"a"}, {broken}})
		testing.expectf(t, !ok, "%q was written as JSON", broken)
	}
	for size in ([]Size{Size(2), Size(-1)}) {
		_, ok = to_json([]One(Size){{.small}, {size}})
		testing.expectf(t, !ok, "%v was written as JSON", size)
	}
	// An answer to a client has no choice.
	testing.expect_value(t, refuse(400, "invalid", "ก"[:1]).response, `{"error":"invalid","message":"�"}`)
}

// A Json is what was sent: every kind of value as it came, the same doubles and texts, and members in their order.
@(test)
json_is_what_was_sent :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator

	SAME :: `{"v":{"b":[1,-2,0,9223372036854775807,-9223372036854775808,0.5,-0.0,2.0,1e+21,3.25e-07,5e-324,1.7976931348623157e+308,0.30000000000000004],"a":[true,false,null,"","a\u0000b",{},[],[[{}]]],"":{"\u0000":"ไข่ 🥚 \"\\\n","Name":1,"name":2,"name":3}}}`
	value, problem := from_json(SAME, type_info_of(One(Json)))
	testing.expect_value(t, problem, "")
	text, ok := to_json({value, typeid_of(One(Json))})
	testing.expect(t, ok)
	testing.expect_value(t, text, SAME)
	kinds := (^One(Json))(value).v.([]Json_Member)[0].value.([]Json)
	// The sandbox finds the kind of a Json in one byte.
	for &kind in slice.concatenate([][]Json{kinds, (^One(Json))(value).v.([]Json_Member)[1].value.([]Json)}) {
		testing.expect_value(t, (^u8)(uintptr(&kind) + JSON_TAG_AT)^, u8(reflect.get_union_variant_raw_tag(kind)))
	}
	one, is_integer := kinds[0].(i64)
	two, is_fraction := kinds[7].(f64)
	testing.expectf(t, is_integer && one == 1 && is_fraction && two == 2, "%v", kinds)

	deepest := fmt.tprintf(`{{"v":%s1%s}}`, strings.repeat(`[{"a":`, JSON_DEPTH / 2), strings.repeat("}]", JSON_DEPTH / 2))
	cases := []struct {
		text, problem: string,
	} {
		{deepest, ""},
		{strings.concatenate({deepest[:6], "[", deepest[6:len(deepest) - 1], "]}"}), "v: " + TOO_DEEP},
		{strings.concatenate({`{"v":`, strings.repeat("[", 100), strings.repeat("]", 100), "}"}), "v: " + TOO_DEEP},
		// core, which says whether a text is JSON at all, gives up after 128 levels.
		{strings.concatenate({`{"v":`, strings.repeat("[", 100_000), strings.repeat("]", 100_000), "}"}), NOT_JSON},
		{strings.concatenate({`{"v":`, strings.repeat("[", 100_000)}), NOT_JSON},
		{`{"v":9223372036854775808}`, "v: out of range"},
		{`{"v":-9223372036854775809}`, "v: out of range"},
		{`{"v":[123456789012345678901234567890]}`, "v: out of range"},
		{`{"v":1e400}`, "v: out of range"},
		{`{"v":{"a":-1e400}}`, "v: out of range"},
		{`{"v":1e-400}`, ""},
		{`{"v":["\ud83e"]}`, "v: not a text that can be stored"},
		{`{"v":{"\udd5a":1}}`, "v: not a text that can be stored"},
		{`{"v":"\ud83e\udd5a\u0000"}`, ""},
		{`{"v":[1,]}`, NOT_JSON},
		{`{"v":[1 2]}`, NOT_JSON},
		{`{"v":{"a":1,}}`, NOT_JSON},
		{`{"v":{"a"}}`, NOT_JSON},
		{`{"v":{1:2}}`, NOT_JSON},
		{`{"v":nul}`, NOT_JSON},
		{`{"v":nulll}`, NOT_JSON},
		{`{"v":[01]}`, NOT_JSON},
		{`{"v":[-]}`, NOT_JSON},
		{`{"v":["a\x"]}`, NOT_JSON},
		{"{\"v\":[\"\xff\"]}", NOT_JSON},
		{`{"v":[}`, NOT_JSON},
		{`{"v":]}`, NOT_JSON},
	}
	for c in cases {
		_, problem = from_json(c.text, type_info_of(One(Json)))
		testing.expectf(t, problem == c.problem, "%.80s: expected %q, got %q", c.text, c.problem, problem)
	}

	// Every double comes back as itself, and as a double.
	generator := rand.create(1)
	context.random_generator = runtime.default_random_generator(&generator)
	for _ in 0 ..< 100_000 {
		number := transmute(f64)rand.uint64()
		if number != number || number - number != 0 {
			continue
		}
		written, _ := to_json(One(Json){number})
		read, read_problem := from_json(written, type_info_of(One(Json)))
		again, is_double := (^One(Json))(read).v.(f64)
		if read_problem != "" || !is_double || transmute(u64)again != transmute(u64)number {
			testing.expectf(t, false, "%v was written as %s, and read back as %v %s", number, written, (^One(Json))(read).v, read_problem)
			break
		}
	}

	// Nothing is written that could not be read back, and a list in itself ends.
	zero := 0.0
	deep: Json = i64(1)
	for _ in 0 ..< JSON_DEPTH {
		around := make([]Json, 1)
		around[0] = deep
		deep = around
	}
	_, ok = to_json(One(Json){deep})
	testing.expect(t, ok)
	in_itself := make([]Json, 2)
	in_itself[0], in_itself[1] = i64(1), in_itself
	wide := make([]Json, 100_000)
	wide[len(wide) - 1] = wide
	for wrong in ([]Json{zero / zero, 1.0 / zero, "ก"[:1], []Json_Member{{"\xff", nil}}, slice.clone([]Json{deep}), in_itself, wide}) {
		_, ok = to_json(One(Json){wrong})
		testing.expectf(t, !ok, "%.80v was written as JSON", wrong)
	}
}

// A handler that breaks a rule of the framework gets a 500, and so does one that fails in a way of its own.
@(test)
columns_find_their_fields :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	Price :: struct {amount: i64, unit: string}
	Row :: struct {id: Item_Id, name: string, price: Price, price_per: string}
	for c in ([]struct {names: []string, problem: string} {
			{{"id", "name", "price", "price_per"}, ""},
			{{"price_unit", "name", "price_amount", "id", "price_per"}, ""},
			{{"id", "name", "price_amount", "price_per"}, "it gives no column for the field price.unit of Row"},
			{{"id", "name", "price_per"}, "it gives no column for the field price of Row"},
			{{"id", "id"}, "it gives the column id twice"},
			{{"price", "price_unit"}, "its columns price and price_unit go into the same field of Row"},
			{{"id", "price_total"}, "it gives the column price_total, and Row has no field for it"},
		}) {
		fit := fit_columns(c.names, type_info_of(Row))
		testing.expect_value(t, fit.problem, c.problem)
		if c.problem == "" {
			for name, i in c.names {
				at := offset_of(Row, price) + offset_of(Price, unit) if name == "price_unit" else offset_of(Row, price) if name == "price" || name == "price_amount" else offset_of(Row, price_per) if name == "price_per" else fit.places[i].at
				testing.expect_value(t, fit.places[i].at, at)
			}
		}
	}
}

@(test)
a_handler_that_breaks_a_rule_fails :: proc(t: ^testing.T) {
	app: App
	expect_open(t, &app)
	defer close(&app)
	expect_call(t, &app, `POST /half`, 400, `{"error":"bad_luck","message":"no"}`)
	for request in ([]string{`GET /dangling`, `GET /beyond/1`, `GET /beyond/2`, `GET /in-itself`}) {
		context.allocator = context.temp_allocator
		method, _, target := strings.partition(request, " ")
		out, _ := call(&app, method, target, "")
		testing.expect_value(t, out.status, 500)
		testing.expect_value(t, out.response, `{"error":"fault","message":"the handler failed"}`)
		testing.expectf(t, strings.contains(out.fault, "holds"), "%s: %s", request, out.fault)
	}
}

@(test)
the_time_is_the_time_of_the_turn :: proc(t: ^testing.T) {
	app: App
	expect_open(t, &app)
	defer close(&app)
	context.allocator = context.temp_allocator
	before := time_now()
	out, _ := call(&app, "GET", "/now", "")
	value, problem := from_json(out.response, type_info_of(Far_Away))
	testing.expect_value(t, problem, "")
	now := (^Far_Away)(value).at
	testing.expectf(t, before <= now && now <= time_now(), "%v is not between %v and now", now, before)
}

// Many clients at once, over HTTP. Everyone gets the answer to his own request.
@(test)
many_clients_over_http :: proc(t: ^testing.T) {
	CLIENTS, EACH :: 12, 50
	Running :: struct {
		app:     App,
		server:  ^http.Server,
		is_open: sync.Sema,
		wrong:   int,
	}
	@(static) running: Running
	expect_open(t, &running.app)
	running.app.quiet = true // a line for each of 600 requests would hide what a failing test says
	server := thread.create_and_start(proc() {
		problem := serve(&running.app, nil, 0, proc(server: ^http.Server) {
			running.server = server
			sync.post(&running.is_open)
		})
		fmt.assertf(problem == "", "%s", problem)
	})
	sync.wait(&running.is_open)

	clients: [CLIENTS]^thread.Thread
	for &client, i in clients {
		client = thread.create_and_start_with_poly_data(i, proc(me: int) {
			defer free_all(context.temp_allocator)
			context.allocator = context.temp_allocator
			socket, err := net.dial_tcp(net.IP4_Loopback, running.server.endpoint.port)
			fmt.assertf(err == nil, "%v", err)
			defer net.close(socket)
			for i in 0 ..< EACH {
				body := fmt.aprintf(`{{"name":"%d-%d"}}`, me % 10, i % 10)
				net.send_tcp(socket, transmute([]byte)fmt.aprintf("POST /items HTTP/1.1\r\nHost: x\r\nContent-Length: %d\r\n\r\n%s", len(body), body))
				answer: [1024]byte
				got := 0
				for !strings.has_suffix(string(answer[:got]), "}") {
					n, recv_err := net.recv_tcp(socket, answer[got:])
					if n == 0 || recv_err != nil {
						break
					}
					got += n
				}
				if !strings.has_prefix(string(answer[:got]), "HTTP/1.1 200") || !strings.contains(string(answer[:got]), fmt.aprintf(`"name":"%d-%d"`, me % 10, i % 10)) {
					sync.atomic_add(&running.wrong, 1)
				}
			}
		})
	}
	for client in clients {
		thread.join(client)
		thread.destroy(client)
	}
	http.shutdown_async(running.server)
	thread.join(server)
	thread.destroy(server)
	testing.expect_value(t, running.wrong, 0)
	close(&running.app)
}

// With an address the app answers there, and only an address is taken for one.
@(test)
another_address :: proc(t: ^testing.T) {
	Running :: struct {
		app:     App,
		server:  ^http.Server,
		is_open: sync.Sema,
	}
	@(static) running: Running
	expect_open(t, &running.app)
	server := thread.create_and_start(proc() {
		problem := serve(&running.app, net.IP6_Loopback, 0, proc(server: ^http.Server) {
			running.server = server
			sync.post(&running.is_open)
		})
		fmt.assertf(problem == "", "%s", problem)
	})
	sync.wait(&running.is_open)

	socket, err := net.dial_tcp(net.IP6_Loopback, running.server.endpoint.port)
	testing.expect_value(t, err, nil)
	net.send_tcp(socket, transmute([]byte)string("GET /search/fixed HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n"))
	answer: [1024]byte
	got := 0
	for {
		n, recv_err := net.recv_tcp(socket, answer[got:])
		if n == 0 || recv_err != nil {
			break
		}
		got += n
	}
	net.close(socket)
	testing.expectf(t, strings.has_prefix(string(answer[:got]), "HTTP/1.1 200"), "on ::1 it answers %q", answer[:got])
	http.shutdown_async(running.server)
	thread.join(server)
	thread.destroy(server)
	close(&running.app)

	context.allocator = context.temp_allocator
	for wrong in ([]string{"localhost", "127.0.0.1:80", "[::1]", "[::1]:80", "1.2.3"}) {
		testing.expect_value(t, serve_command(test_contract, {address = wrong}), fmt.aprintf("%q is not an address, such as 0.0.0.0 or ::1", wrong))
	}
	testing.expect_value(t, serve_command(test_contract, {record = "record.tsv", address = "0.0.0.0"}), "--record stays on 127.0.0.1, because it writes down what clients send: leave out --address")
}

// RFC 9112 says that a Host has to be there once and has to be one, and that a client of another version is told so.
@(test)
what_the_standard_refuses_is_refused :: proc(t: ^testing.T) {
	Running :: struct {
		app:     App,
		server:  ^http.Server,
		is_open: sync.Sema,
	}
	@(static) running: Running
	expect_open(t, &running.app)
	server := thread.create_and_start(proc() {
		problem := serve(&running.app, nil, 0, proc(server: ^http.Server) {
			running.server = server
			sync.post(&running.is_open)
		})
		fmt.assertf(problem == "", "%s", problem)
	})
	sync.wait(&running.is_open)
	for c in ([][2]string {
		{"GET /search/fixed HTTP/1.1\r\nHost: example.com:8080\r\n", "200"},
		{"GET /search/fixed HTTP/1.1\r\nHost: [::1]:8080\r\n", "200"},
		{"GET /search/fixed HTTP/1.1\r\nHost: xn--12c1fe0br.com\r\n", "200"},
		{"GET /search/fixed HTTP/1.1\r\nHost: \r\n", "200"},
		{"GET /search/fixed HTTP/1.1\r\n", "400"},
		{"GET /search/fixed HTTP/1.1\r\nHost: a\r\nHost: a\r\n", "400"},
		{"GET /search/fixed HTTP/1.1\r\nHost: a, b\r\n", "400"},
		{"GET /search/fixed HTTP/1.1\r\nHost: a b\r\n", "400"},
		{"GET /search/fixed HTTP/1.1\r\nHost: user@example.com\r\n", "400"},
		{"GET /search/fixed HTTP/1.1\r\nHost: example.com/path\r\n", "400"},
		{"BREW /search/fixed HTTP/1.1\r\nHost: a\r\n", "501"},
		{"PRI * HTTP/2.0\r\n", "505"},
	}) {
		answer := exchange(running.server.endpoint.port, fmt.tprintf("%sConnection: close\r\n\r\n", c[0]))
		testing.expectf(t, strings.has_prefix(answer, fmt.tprintf("HTTP/1.1 %s ", c[1])), "%q has to give %s, and gives %q", c[0], c[1], answer[:min(len(answer), 40)])
	}
	http.shutdown_async(running.server)
	thread.join(server)
	thread.destroy(server)
	close(&running.app)
}

// Where clients make the server say something, it says it once in ten seconds, and how often it would have.
@(test)
the_server_does_not_repeat_itself :: proc(t: ^testing.T) {
	here, there := #location(), #location()
	there.line += 1
	at :: proc(seconds: i64) -> time.Tick {
		return {1e9 * (100 + seconds)}
	}
	said :: proc(place: runtime.Source_Code_Location, now: time.Tick) -> [2]int {
		more, is_time := may_speak(place, now)
		return {int(is_time), more}
	}
	testing.expect_value(t, said(here, at(0)), [2]int{1, 0})
	for _ in 0 ..< 1000 {
		testing.expect_value(t, said(here, at(1)), [2]int{0, 0})
	}
	testing.expect_value(t, said(there, at(2)), [2]int{1, 0})
	testing.expect_value(t, said(there, at(11)), [2]int{0, 0})
	testing.expect_value(t, said(here, at(11)), [2]int{1, 1000})
	testing.expect_value(t, said(here, at(22)), [2]int{1, 0})
	// There is room for eight places. The one that was quiet for the longest makes room for the next.
	for i in 0 ..< i32(7) {
		other := here
		other.line += 10 + i
		testing.expect_value(t, said(other, at(23)), [2]int{1, 0})
	}
	testing.expect_value(t, said(here, at(24)), [2]int{0, 0})
}

// What a lot of requests are the reason for comes once in ten seconds as well, and says how many there were.
@(test)
a_flood_does_not_fill_the_log :: proc(t: ^testing.T) {
	said, another: Last_Said
	may :: proc(said: ^Last_Said, milliseconds: i64) -> [2]int {
		more, is_time := may_say(said, {1e9 + 1e6 * milliseconds})
		return {int(is_time), more}
	}
	testing.expect_value(t, may(&said, 0), [2]int{1, 0})
	for i in 0 ..< i64(1000) {
		testing.expect_value(t, may(&said, i), [2]int{0, 0})
	}
	testing.expect_value(t, may(&another, 1000), [2]int{1, 0})
	testing.expect_value(t, may(&said, 9_999), [2]int{0, 0})
	testing.expect_value(t, may(&said, 10_000), [2]int{1, 1001})
	testing.expect_value(t, may(&said, 10_001), [2]int{0, 0})
	testing.expect_value(t, may(&said, 90_000), [2]int{1, 1})
}

// The requests of a thread hold as much memory as they may and no more, 64 MB here, and large ones half of that. Whoever
// goes beyond hears 503, everybody else is answered, and when the large requests are over there is room again. A body
// is one piece of memory, however it comes: a body in chunks of one byte took fifty times its size.
@(test)
clients_cannot_take_all_the_memory :: proc(t: ^testing.T) {
	Running :: struct {
		server:  ^http.Server,
		is_open: sync.Sema,
	}
	@(static) running: Running
	thread_of_server := thread.create_and_start(proc() {
		server := http.server_make({port = 0, thread_count = 1, memory = 64 * mem.Megabyte, handlers = {http.body_parser, http.handler(nil, proc(_: rawptr, ctx: ^http.Ctx) {
			pieces, size := 0, 0
			for iterator := http.body_parser_iterator(ctx); true; {
				piece, _ := http.body_parser_iter(&iterator) or_break
				pieces, size = pieces + 1, size + len(piece)
			}
			http.respond_plain(ctx, fmt.tprintf("%d pieces of %d", pieces, size))
		})}}, runtime.heap_allocator())
		defer http.server_destroy(&server)
		running.server = &server
		defer running.server = nil
		err := http.listen(&server)
		fmt.assertf(err == nil, "%v", err)
		sync.post(&running.is_open)
		serve_err := http.serve(&server)
		fmt.assertf(serve_err == nil, "%v", serve_err)
	})
	sync.wait(&running.is_open)
	port := running.server.endpoint.port
	defer {
		http.shutdown_async(running.server)
		thread.join(thread_of_server)
		thread.destroy(thread_of_server)
	}

	LARGE :: 10 * mem.Megabyte
	small := "POST / HTTP/1.1\r\nHost: x\r\nConnection: close\r\nTransfer-Encoding: chunked\r\n\r\n%s0\r\n\r\n"
	testing.expect(t, strings.has_suffix(exchange(port, fmt.tprintf(small, strings.repeat("1\r\nA\r\n", 5000, context.temp_allocator))), "1 pieces of 5000"))

	body := make([]byte, LARGE, runtime.heap_allocator())
	defer delete(body, runtime.heap_allocator())
	hold :: proc(port: int, body: []byte) -> net.TCP_Socket { // sends all of a body but its last byte
		socket, err := net.dial_tcp(net.IP4_Loopback, port)
		fmt.assertf(err == nil, "%v", err)
		net.send_tcp(socket, transmute([]byte)fmt.tprintf("POST / HTTP/1.1\r\nHost: x\r\nConnection: close\r\nContent-Length: %d\r\n\r\n", len(body)))
		net.send_tcp(socket, body[1:])
		return socket
	}
	holding: [dynamic; 7]net.TCP_Socket
	for _ in 0 ..< 7 {
		append(&holding, hold(port, body))
	}
	testing.expect(t, strings.has_suffix(exchange(port, fmt.tprintf(small, "1\r\nA\r\n")), "1 pieces of 1"), "a small request has to be answered while there is no room for large ones")
	answered := 0
	for socket in holding {
		net.send_tcp(socket, body[:1])
		answer := rest_of(socket)
		answered += int(strings.has_suffix(answer, fmt.tprintf(" of %d", LARGE)))
		testing.expectf(t, strings.has_prefix(answer, "HTTP/1.1 200 ") || strings.has_prefix(answer, "HTTP/1.1 503 "), "%q", answer)
	}
	testing.expectf(t, answered >= 1 && answered <= 4, "%d bodies of 10 MB had room, and large ones get half of 64 MB", answered)
	again := hold(port, body)
	net.send_tcp(again, body[:1])
	testing.expect(t, strings.has_prefix(rest_of(again), "HTTP/1.1 200 "), "there has to be room again")
}

// A connection takes memory too, so a thread has no more of them than fit. The others are closed at once.
@(test)
connections_do_not_take_all_the_memory :: proc(t: ^testing.T) {
	Running :: struct {
		server:  ^http.Server,
		is_open: sync.Sema,
	}
	@(static) running: Running
	thread_of_server := thread.create_and_start(proc() {
		server := http.server_make({port = 0, thread_count = 1, memory = mem.Megabyte, handlers = {http.handler(nil, proc(_: rawptr, ctx: ^http.Ctx) {
			http.respond_plain(ctx, "here")
		})}}, runtime.heap_allocator())
		defer http.server_destroy(&server)
		running.server = &server
		defer running.server = nil
		err := http.listen(&server)
		fmt.assertf(err == nil, "%v", err)
		sync.post(&running.is_open)
		serve_err := http.serve(&server)
		fmt.assertf(serve_err == nil, "%v", serve_err)
	})
	sync.wait(&running.is_open)
	port := running.server.endpoint.port
	defer {
		http.shutdown_async(running.server)
		thread.join(thread_of_server)
		thread.destroy(thread_of_server)
	}

	REQUEST :: "GET / HTTP/1.1\r\nHost: x\r\n\r\n"
	clients: [dynamic; 200]net.TCP_Socket
	answered := 0
	for _ in 0 ..< 200 {
		socket, err := net.dial_tcp(net.IP4_Loopback, port)
		fmt.assertf(err == nil, "%v", err)
		append(&clients, socket)
		answer: [512]byte
		_, _ = net.send_tcp(socket, transmute([]byte)string(REQUEST))
		n, _ := net.recv_tcp(socket, answer[:])
		answered += int(n > 0)
	}
	testing.expectf(t, answered > 100 && answered < 140, "%d of 200 clients were answered, and 1 MB has room for 128", answered)
	for socket in clients {
		net.close(socket)
	}
	for try in 0 ..< 100 { // it takes a moment to hear that they are gone
		if strings.has_suffix(exchange(port, "GET / HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n"), "here") {
			break
		}
		testing.expect(t, try < 99, "there has to be room again")
		time.sleep(20 * time.Millisecond)
	}
}

// With so many clients a thread takes in all that wait at the door at once, ends with them without waiting for their end,
// and has more to start in a round than fits into the ring of io_uring. Each of them gets its answers, whole and in order.
@(test)
many_clients_on_one_thread :: proc(t: ^testing.T) {
	files: posix.rlimit
	posix.getrlimit(.NOFILE, &files)
	if files.rlim_cur < 8192 {
		files.rlim_cur = min(8192, files.rlim_max)
		posix.setrlimit(.NOFILE, &files)
	}

	Running :: struct {
		server:  ^http.Server,
		is_open: sync.Sema,
	}
	@(static) running: Running
	thread_of_server := thread.create_and_start(proc() {
		server := http.server_make({port = 0, thread_count = 1, handlers = {http.body_parser, http.handler(nil, proc(_: rawptr, ctx: ^http.Ctx) {
			if ctx.req.line.target == "/slow" {
				time.sleep(200 * time.Millisecond) // and nobody is let in meanwhile
			}
			http.respond_plain(ctx, fmt.tprintf("%s was here", ctx.req.line.target))
		})}}, runtime.heap_allocator())
		defer http.server_destroy(&server)
		running.server = &server
		defer running.server = nil
		err := http.listen(&server)
		fmt.assertf(err == nil, "%v", err)
		sync.post(&running.is_open)
		serve_err := http.serve(&server)
		fmt.assertf(serve_err == nil, "%v", serve_err)
	})
	sync.wait(&running.is_open)
	port := running.server.endpoint.port
	defer {
		http.shutdown_async(running.server)
		thread.join(thread_of_server)
		thread.destroy(thread_of_server)
	}

	CLIENTS :: 1500
	clients: [dynamic; CLIENTS]net.TCP_Socket
	slow: net.TCP_Socket
	for i in 0 ..< CLIENTS {
		socket, err := net.dial_tcp(net.IP4_Loopback, port)
		fmt.assertf(err == nil, "%v", err)
		append(&clients, socket)
		if i == CLIENTS - 400 { // the others wait at the door
			slow, err = net.dial_tcp(net.IP4_Loopback, port)
			fmt.assertf(err == nil, "%v", err)
			net.send_tcp(slow, transmute([]byte)string("GET /slow HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n"))
		}
	}
	testing.expect(t, strings.has_suffix(rest_of(slow), "/slow was here"))
	// All of them ask at once, for two answers on one connection. The header of the first one comes in two pieces, and is
	// longer than what a waiting connection has room for.
	pad := strings.repeat("p", 3000, context.temp_allocator)
	for socket, i in clients {
		net.send_tcp(socket, transmute([]byte)fmt.tprintf("GET /%d/first HTTP/1.1\r\nHost: x\r\nX-Pad: %s", i, pad))
	}
	for socket, i in clients {
		net.send_tcp(socket, transmute([]byte)fmt.tprintf("\r\n\r\nGET /%d/second HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n", i))
	}
	wrong := 0
	for socket, i in clients {
		answers := rest_of(socket)
		first := strings.index(answers, fmt.tprintf("/%d/first was here", i))
		wrong += int(first < 0 || !strings.has_suffix(answers[max(first, 0):], fmt.tprintf("/%d/second was here", i)))
	}
	testing.expectf(t, wrong == 0, "%d of %d clients did not get their two answers", wrong, CLIENTS)
}

// Linux says that there is room for more only when a third of its buffer is free. On a slow line that takes longer than a client has
// for the next piece. So before the server blames somebody it asks how much they have confirmed meanwhile, whatever it sends and
// from where. Who confirms nothing has as much time as without that, and no more.
@(test)
who_takes_slowly_is_served :: proc(t: ^testing.T) {
	SIZE :: 20_000_000 // more than the buffers of the system take
	PIECE :: 1000
	Running :: struct {
		server:    ^http.Server,
		is_open:   sync.Sema,
		is_over:   sync.Sema, // an answer
		body:      []byte,
		path:      string, // of a file with the same
		file:      ^os.File, // that is open for an answer
		looks:     int, // atomic: how often the server has asked
		confirmed: int, // atomic
		more:      int, // atomic: so many bytes of it with each look
	}
	@(static) running: Running
	running = {body = make([]byte, SIZE)}
	defer delete(running.body)
	for &b, i in running.body {
		b = u8('a' + i % 26 + i / PIECE % 2)
	}
	path := fmt.tprintf("%s/runik-slow-%d", os.temp_directory(context.temp_allocator) or_else "/tmp", os.get_pid())
	testing.expect_value(t, os.write_entire_file(path, running.body), nil)
	defer os.remove(path)
	running.path = path

	send_pieces :: proc(ctx: ^http.Ctx, err: http.Send_Error) {
		at := http.context_get(ctx, int)
		if err != nil {
			return
		}
		if at^ == SIZE {
			http.respond(ctx)
			return
		}
		at^ += PIECE
		http.send(ctx, {running.body[at^ - PIECE:][:PIECE]}, send_pieces)
	}
	thread_of_server := thread.create_and_start(proc() {
		server := http.server_make({
			port = 0,
			thread_count = 1,
			response_limits = {min = 200 * time.Millisecond, min_rate = 1000, rate_add = time.Millisecond}, // a look each 50 ms
			confirmed_by_client = proc(_: nbio.TCP_Socket) -> int {
				sync.atomic_add(&running.looks, 1)
				return sync.atomic_add(&running.confirmed, sync.atomic_load(&running.more)) + 1000
			},
			handlers = {http.handler(nil, proc(_: rawptr, ctx: ^http.Ctx) {
				http.response_defer(ctx, &running, proc(_: ^http.Ctx, running: ^Running) {
					os.close(running.file)
					running.file = nil
					sync.post(&running.is_over)
				})
				switch ctx.req.line.target {
				case "/memory":
					http.respond_bytes(ctx, running.body)
				case "/pieces":
					http.set_content_length_header(ctx, SIZE)
					http.context_add(ctx, int(0))
					send_pieces(ctx, nil)
				case "/file":
					err: os.Error
					running.file, err = os.open(running.path)
					fmt.assertf(err == nil && http.respond_file(ctx, running.file) == nil, "%v", err)
				}
			})},
		}, runtime.heap_allocator())
		defer http.server_destroy(&server)
		running.server = &server
		defer running.server = nil
		err := http.listen(&server)
		fmt.assertf(err == nil, "%v", err)
		sync.post(&running.is_open)
		serve_err := http.serve(&server)
		fmt.assertf(serve_err == nil, "%v", serve_err)
	})
	sync.wait(&running.is_open)
	defer {
		http.shutdown_async(running.server)
		thread.join(thread_of_server)
		thread.destroy(thread_of_server)
	}

	for way in ([]string{"/memory", "/pieces", "/file"}) {
		ask :: proc(way: string) -> net.TCP_Socket {
			sync.atomic_store(&running.looks, 0)
			socket, err := net.dial_tcp(net.IP4_Loopback, running.server.endpoint.port)
			fmt.assertf(err == nil, "%v", err)
			net.send_tcp(socket, transmute([]byte)fmt.tprintf("GET %s HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n", way))
			return socket
		}
		// Somebody who confirms nothing has four looks after the last bytes that the kernel took, and a fifth when a moment is left.
		// This one takes nothing out of its socket for a longer time, and the kernel says that they have confirmed a lot. A machine that is too busy to look for 200 ms ends
		// that as well, so it has more than one try.
		sync.atomic_store(&running.more, 1 << 30)
		looks: int
		for _ in 0 ..< 10 {
			slow := ask(way)
			is_over := false
			for looks = 0; looks < 12 && !is_over; looks = sync.atomic_load(&running.looks) {
				is_over = sync.wait_with_timeout(&running.is_over, 10 * time.Millisecond)
			}
			if is_over {
				net.close(slow)
				continue
			}
			_, _, body := strings.partition(rest_of(slow), "\r\n\r\n")
			testing.expectf(t, body == string(running.body), "%s: %d bytes have come, and they are not those that were sent", way, len(body))
			sync.wait(&running.is_over)
			break
		}
		testing.expectf(t, looks >= 12, "%s: the server has looked %d times, and then its patience was over", way, looks)

		sync.atomic_store(&running.more, 0)
		gone := ask(way)
		testing.expectf(t, sync.wait_with_timeout(&running.is_over, 20 * time.Second), "%s: somebody who takes nothing is still served", way)
		net.close(gone)
	}
}

// Whoever waits for a socket and closes it leaves something for the event loop to take back. On macOS a server ended when
// there was much of that at once, as when many clients run out of time together.
@(test)
closed_sockets_do_not_end_the_server :: proc(t: ^testing.T) {
	SOCKETS :: 200
	Running :: struct {
		server:  ^http.Server,
		is_open: sync.Sema,
		sockets: [SOCKETS]net.UDP_Socket,
		waits:   [SOCKETS]^nbio.Operation,
	}
	@(static) running: Running
	thread_of_server := thread.create_and_start(proc() {
		server := http.server_make({port = 0, thread_count = 1, handlers = {http.body_parser, http.handler(nil, proc(_: rawptr, ctx: ^http.Ctx) {
			for &socket, i in running.sockets {
				switch ctx.req.line.target {
				case "/wait":
					err: net.Network_Error
					socket, err = net.make_bound_udp_socket(net.IP4_Loopback, 0)
					fmt.assertf(err == nil, "%v", err)
					running.waits[i] = nbio.poll(socket, {.Receive}, proc(_: ^nbio.Operation) {})
				case "/close":
					nbio.remove(running.waits[i])
					net.close(socket)
				}
			}
			http.respond_plain(ctx, "here")
		})}}, runtime.heap_allocator())
		defer http.server_destroy(&server)
		running.server = &server
		defer running.server = nil
		err := http.listen(&server)
		fmt.assertf(err == nil, "%v", err)
		sync.post(&running.is_open)
		serve_err := http.serve(&server)
		fmt.assertf(serve_err == nil, "the server ended: %v", serve_err)
	})
	sync.wait(&running.is_open)
	port := running.server.endpoint.port
	for path in ([]string{"/wait", "/", "/close", "/", "/"}) {
		answer := ask_on(port, fmt.tprintf("GET %s", path))
		testing.expectf(t, strings.has_suffix(answer, "here"), "%s: %q", path, answer)
	}
	http.shutdown_async(running.server)
	thread.join(thread_of_server)
	thread.destroy(thread_of_server)
}

// With --https the same threads answer HTTPS on a second port, with the same handlers. The certificate is made
// here by the openssl command, and so is the client.
@(test)
https_next_to_http :: proc(t: ^testing.T) {
	Running :: struct {
		app:     App,
		server:  ^http.Server,
		is_open: sync.Sema,
		https:   Https,
	}
	@(static) running: Running
	context.allocator = context.temp_allocator
	dir, err := os.make_directory_temp("", "runik-https-*", context.allocator)
	testing.expect_value(t, err, nil)
	defer os.remove_all(dir)
	running.https = {0, fmt.aprintf("%s/server.crt", dir), fmt.aprintf("%s/server.key", dir)}
	state, _, stderr, made := os.process_exec({command = {"openssl", "req", "-x509", "-newkey", "rsa:2048", "-nodes", "-days", "1", "-subj", "/CN=localhost", "-keyout", running.https.key, "-out", running.https.certificate}}, context.allocator)
	if !testing.expectf(t, made == nil && state.exit_code == 0, "openssl cannot make a certificate: %v %s", made, stderr) {
		return
	}
	expect_open(t, &running.app)
	running.app.quiet = true
	server := thread.create_and_start(proc() {
		problem := serve(&running.app, nil, 0, proc(server: ^http.Server) {
			running.server = server
			sync.post(&running.is_open)
		}, running.https)
		fmt.assertf(problem == "", "%s", problem)
	})
	sync.wait(&running.is_open)

	port := running.server.tls_endpoint.port
	testing.expect(t, port != 0 && port != running.server.endpoint.port, "there is no second port")
	request := `printf 'GET /search/fixed HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n' | openssl s_client -quiet -connect 127.0.0.1:%d 2>/dev/null`
	_, stdout, _, _ := os.process_exec({command = {"sh", "-c", fmt.aprintf(request, port)}}, context.allocator)
	testing.expectf(t, strings.has_prefix(string(stdout), "HTTP/1.1 200"), "over HTTPS it answers %q", stdout)

	// A new pair in the files, written as a person does: the next handshakes get it, without a restart.
	renew := fmt.aprintf(`openssl req -x509 -newkey rsa:2048 -nodes -days 1 -subj /CN=renewed -keyout %[0]s/new.key -out %[0]s/new.crt 2>/dev/null && mv %[0]s/new.crt %[0]s/server.crt && mv %[0]s/new.key %[0]s/server.key`, dir)
	_, _, _, _ = os.process_exec({command = {"sh", "-c", renew}}, context.allocator)
	subject := ""
	for _ in 0 ..< 100 {
		ask := fmt.aprintf("openssl s_client -connect 127.0.0.1:%d </dev/null 2>/dev/null | openssl x509 -noout -subject", port)
		_, said, _, _ := os.process_exec({command = {"sh", "-c", ask}}, context.allocator)
		if subject = strings.trim_space(string(said)); strings.contains(subject, "renewed") {
			break
		}
		time.sleep(100 * time.Millisecond)
	}
	testing.expectf(t, strings.contains(subject, "renewed"), "the new certificate is not taken over: %q", subject)
	http.shutdown_async(running.server)
	thread.join(server)
	thread.destroy(server)
	close(&running.app)

	testing.expect_value(t, serve_command(test_contract, {https = "8443"}), "--https needs --certificate <file> and --key <file>: a certificate with its chain, and its key, both PEM files")
	testing.expect_value(t, serve_command(test_contract, {https = "8443", certificate = "server.crt"}), "--https needs --key <file> as well: the key of the certificate, as a PEM file")
	testing.expect_value(t, serve_command(test_contract, {https = "8443", key = "server.key"}), "--https needs --certificate <file> as well: the certificate of the key, with its chain, as a PEM file")
	testing.expect_value(t, serve_command(test_contract, {certificate = "server.crt", key = "server.key"}), "--certificate and --key are for --https <port>, which is missing")
	testing.expect_value(t, serve_command(test_contract, {https = "8080", certificate = "server.crt", key = "server.key"}), "HTTP and HTTPS cannot both be on port 8080")
	testing.expect_value(t, serve_command(test_contract, {https = "four", certificate = "server.crt", key = "server.key"}), `"four" is not a port`)
}

// ask_on sends a request on a connection of its own to the server at this port of 127.0.0.1, and gives the
// whole answer. The request is the first line without the version, and then the lines of the header.
@(private)
ask_on :: proc(port: int, request: string) -> string {
	line, _, more := strings.partition(request, "\r\n")
	return exchange(port, fmt.tprintf("%s HTTP/1.1\r\nHost: x\r\nConnection: close\r\n%s%s\r\n", line, more, "\r\n" if more != "" else ""))
}

// exchange sends these bytes on a connection of its own, and gives what comes until the server closes it.
@(private)
exchange :: proc(port: int, bytes: string) -> string {
	socket, err := net.dial_tcp(net.IP4_Loopback, port)
	fmt.assertf(err == nil, "%v", err)
	net.send_tcp(socket, transmute([]byte)bytes)
	return rest_of(socket)
}

// rest_of gives what comes on a connection until the server closes it, and closes it too.
@(private)
rest_of :: proc(socket: net.TCP_Socket) -> string {
	defer net.close(socket)
	answer := make([dynamic]byte, context.temp_allocator)
	room: [1024]byte
	for {
		n, recv_err := net.recv_tcp(socket, room[:])
		if n == 0 || recv_err != nil {
			break
		}
		append(&answer, ..room[:n])
	}
	return string(answer[:])
}

@(private)
header :: proc(answer, name: string) -> string {
	head, _, _ := strings.partition(answer, "\r\n\r\n")
	at := strings.index(head, fmt.tprintf("\r\n%s: ", name))
	if at < 0 {
		return ""
	}
	value := head[at + len(name) + 4:]
	return value[:strings.index(value, "\r\n")] if strings.contains(value, "\r\n") else value
}

// A file of web comes with its type and ETag, and a browser that has it hears 304. Nothing else is a file.
@(test)
files_of_web :: proc(t: ^testing.T) {
	Running :: struct {
		app:     App,
		server:  ^http.Server,
		is_open: sync.Sema,
	}
	@(static) running: Running
	expect_open(t, &running.app, proc(app: ^App) {
		test_contract(app)
		web(app, "web", {{"index.html", transmute([]byte)string("<p>hello</p>")}, {".DS_Store", {1, 2}}, {"logo.svg", transmute([]byte)string("<svg/>")}})
		web(app, "web/css", {{"site.css", transmute([]byte)string("p {}")}, {"long.css", #load("turn.odin")}})
		route(app, "GET /many", type_of(many_tags), many_tags)
	})
	server := thread.create_and_start(proc() {
		problem := serve(&running.app, nil, 0, proc(server: ^http.Server) {
			running.server = server
			sync.post(&running.is_open)
		})
		fmt.assertf(problem == "", "%s", problem)
	})
	sync.wait(&running.is_open)
	ask :: proc(request: string) -> string {
		return ask_on(running.server.endpoint.port, request)
	}

	index := ask("GET /")
	testing.expect(t, strings.has_prefix(index, "HTTP/1.1 200"), index)
	testing.expect(t, strings.has_suffix(index, "<p>hello</p>"), index)
	testing.expect_value(t, header(index, "Content-Type"), "text/html; charset=utf-8")
	etag := header(index, "ETag")
	testing.expect_value(t, header(ask("GET /index.html"), "ETag"), etag)
	again := ask(fmt.tprintf("GET /\r\nIf-None-Match: %s", etag))
	testing.expect(t, strings.has_prefix(again, "HTTP/1.1 304") && strings.has_suffix(again, "\r\n\r\n"), again)
	testing.expect(t, strings.has_prefix(ask("GET /index.html?v=2\r\nIf-None-Match: \"0000000000000000\""), "HTTP/1.1 200"))
	head := ask("HEAD /logo.svg")
	testing.expect_value(t, header(head, "Content-Type"), "image/svg+xml")
	testing.expect(t, strings.has_suffix(head, "\r\n\r\n"), head)
	testing.expect_value(t, header(ask("GET /css/site.css"), "Content-Type"), "text/css; charset=utf-8")
	testing.expect_value(t, header(ask("GET /css/site.css"), "Cache-Control"), "no-cache")
	for nothing in ([]string{"GET /.DS_Store", "GET /../runik/web.odin", "GET /%2e%2e/runik/web.odin", "GET /css/../index.html", "GET /css", "POST /index.html", "GET //index.html"}) {
		answer := ask(nothing)
		testing.expectf(t, strings.has_prefix(answer, "HTTP/1.1 404"), "%s answers %q", nothing, answer)
	}
	// The operations stay where they are.
	testing.expect(t, strings.has_prefix(ask("GET /search/fixed"), "HTTP/1.1 200"))
	// Nothing is compressed without serve --compress.
	for path in ([]string{"/many", "/css/long.css"}) {
		answer := ask(fmt.tprintf("GET %s\r\nAccept-Encoding: gzip, br", path))
		testing.expectf(t, header(answer, "Content-Encoding") == "" && header(answer, "Vary") == "", "%s answers %q", path, answer)
	}

	http.shutdown_async(running.server)
	thread.join(server)
	thread.destroy(server)
	close(&running.app)
	free_all(context.temp_allocator)
}

// A file and an operation cannot have the same path.
@(test)
a_file_in_the_way :: proc(t: ^testing.T) {
	app: App
	defer close(&app)
	testing.expect_value(t, open(&app, proc(app: ^App) {
		test_contract(app)
		web(app, "web/items", {{"7", transmute([]byte)string("seven")}})
	}), "web/items/7:1: GET /items/:id has the same path as this file, so one of the two has to move")
	other: App
	defer close(&other)
	testing.expect_value(t, open(&other, proc(app: ^App) {
		web(app, "web", {{"index.html", nil}})
		route(app, "GET /", type_of(fixed), fixed)
	}), "web/index.html:1: GET / has the same path as this file, so one of the two has to move")
}

@(test)
replay_finds_the_line :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	ITEM :: `{"id":1,"name":"a","tags":[],"sizeClass":"small"}`
	NOW :: "2026-12-23T09:00:00Z"
	story :: proc(route, input, status, response, writes: string) -> string {
		return strings.join({NOW, "-", route, input, status, response, writes}, "\t")
	}
	cases := []struct {
		text:        string,
		differences: int,
	} {
		{story("POST /items", `{"name":"a"}`, "200", ITEM, "-"), 0},
		// spaces and the order of fields do not matter, and ? leaves the writes open
		{story("POST /items", `{ "name" : "a" }`, "200", `{ "name":"a", "id":1, "sizeClass":"small", "tags":[] }`, "?"), 0},
		{strings.join({"# the turn has a time of its own", "", story("GET /now", "{}", "200", `{"ratio":0,"at":"2026-12-23T09:00:00.000Z"}`, "-")}, "\n"), 0},
		{story("POST /items", `{"name":""}`, "400", `{"error":"invalid","message":"name: min=1"}`, "-"), 0},
		{story("POST /half", "{}", "400", `{"error":"bad_luck","message":"no"}`, "-"), 0},
		{story("POST /items", `{"name":"a"}`, "200", `{"id":2,"name":"a","tags":[],"sizeClass":"small"}`, "?"), 1},
		{story("POST /items", `{"name":"a"}`, "204", "-", "?"), 1},
		// one difference does not cause the next
		{strings.join({story("POST /items", `{"name":"b"}`, "200", ITEM, "-"), story("GET /items/:id", `{"id":1}`, "200", `{"id":1,"name":"first","tags":[],"sizeClass":"small"}`, "-")}, "\n"), 1},
		{"POST /items {}", 1},
		{strings.join({"yesterday", "-", "GET /now", "{}", "200", "-", "-"}, "\t"), 1},
		{strings.join({NOW, "7", "GET /now", "{}", "200", "-", "-"}, "\t"), 1},
		{story("GET /nowhere", "{}", "200", "-", "-"), 1},
		{story("POST /items", `{"name":"a"}`, "200", ITEM, `[["put","things",{}]]`), 1},
		{story("POST /items", `{"name":"a"}`, "200", ITEM, `[["drop","items"]]`), 1},
	}
	app: App
	testing.expect_value(t, open_to_try(&app, test_contract, nil), "")
	defer close(&app)
	for c in cases {
		testing.expect_value(t, replay(&app, "story", c.text), c.differences)
	}
}

// Rows of @data can have bytes, which their file has in base64.
@(test)
bytes_in_a_file_of_data :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	Stamp :: struct {id: Id, data: Bytes, small: Maybe(Bytes)}
	Stamps :: struct {stamps: Cap(Stamp, Id, {.Read}, No_Failure)}
	stamps :: proc($TEXT: string) -> proc(app: ^App) {
		return proc(app: ^App) {
			list :: proc(caps: ^Stamps) -> []Stamp {return find(&caps.stamps)}
			data(app, "stamps", Stamp)
			data_rows(app, Stamp, TEXT)
			route(app, "GET /stamps", type_of(list), list)
		}
	}
	ROWS :: `[{"id":1,"data":"AP9h"},{"id":7,"data":"","small":"AA=="}]`
	app, wrong: App
	testing.expect_value(t, open(&app, stamps(ROWS)), "")
	defer close(&app)
	out, _ := call(&app, "GET", "/stamps", "")
	testing.expect_value(t, out.response, ROWS)
	testing.expect_value(t, open(&wrong, stamps(`[{"id":1,"data":"\\x00ff"}]`)), "data/stamps.json: 0.data: not base64")
	close(&wrong)
}

@(test)
bad_contracts_are_named :: proc(t: ^testing.T) {
	No_Id :: struct {name: string}
	Pointer :: struct {id: Id, next: ^int}
	Unsigned :: struct {id: Id, count: u64}
	Nested :: struct {id: Id, list: []Maybe(int)}
	Typo :: struct {name: string `rule:"mni=1"`}
	Flag :: struct {on: bool `rule:"min=1"`}
	Unknown :: struct {size: Size `default:"huge"`}
	Both :: struct {size: Maybe(Size) `default:"small"`}
	Listed :: struct {tags: Maybe([]string)}
	Odd :: struct {now: Time, speed: int}
	Other :: struct {now: Time, things: Cap(Tag_Row, Id, {.Read}, No_Failure)}
	Tag_Row :: struct {id: Id, text: string}
	Adds :: struct {now: Time, items: Cap(Item, Item_Id, {.Create}, No_Failure)}
	Taken :: distinct Failure(409)
	Any_Row :: struct {id: Id, extra: Json}
	Stored :: struct {id: Id, name: string, data: Bytes, small: Maybe(Bytes)}
	Pieces :: struct {id: Id, pieces: []Bytes}
	Wrapped :: struct {id: Id, top: struct {data: Bytes}}
	Known :: struct {now: Time, caller: Who}
	Who :: struct {user: i64}
	Waits :: struct {now: Time, wait: Wait}
	Judged :: struct {item: Item `from:"answer"`}
	Deep :: struct {a, b, c, d, e, f, g, h, i, j, k, l, m, n, o, p, q: int}

	cases := []struct {
		contract: proc(app: ^App),
		problem:  string,
	} {
		{proc(app: ^App) {table(app, "a", No_Id)}, "table a: its row type needs a field `id: runik.Id`"},
		{proc(app: ^App) {table(app, "a", Pointer)}, "table a: next: ^int is not plain data (number, bool, string, enum, struct, slice or runik.Json, and Maybe of those for a field)"},
		{proc(app: ^App) {table(app, "a", Unsigned)}, "table a: count: u64 is not plain data (number, bool, string, enum, struct, slice or runik.Json, and Maybe of those for a field)"},
		{proc(app: ^App) {table(app, "a", Nested)}, "table a: list: Maybe(int) is not plain data (number, bool, string, enum, struct, slice or runik.Json, and Maybe of those for a field)"},
		{proc(app: ^App) {table(app, "a", Any_Row)}, "table a: extra: runik.Json cannot be in a table or go to SQL yet"},
		{proc(app: ^App) {
			h :: proc(caps: ^None, input: One(Json)) {}
			route(app, "GET /a", type_of(h), h)
		}, "GET /a: v: a runik.Json does not fit in a URL"},
		{proc(app: ^App) {table(app, "a", Item); table(app, "b", Item)}, "table b: its name or row type is taken by table a"},
		{proc(app: ^App) {table(app, "a", Item); table(app, "a", Tag_Row)}, "table a: its name or row type is taken by table a"},
		{proc(app: ^App) {route(app, "GET items", type_of(fixed), fixed)}, `"GET items": a pattern looks like "GET /notes/:id"`},
		{proc(app: ^App) {route(app, "GET /a/:id", type_of(fixed), fixed)}, "GET /a/:id: the input has no field for :id"},
		{proc(app: ^App) {
			h :: proc(caps: ^Adds) {}
			route(app, "POST /a", type_of(h), h)
		}, "POST /a: no table holds Item"},
		{proc(app: ^App) {index(app, Item, "name")}, "no table holds Item, so it cannot have an index"},
		{proc(app: ^App) {table(app, "a", Item); index(app, Item, "colour")}, "table a: Item has no field colour to put in an index"},
		{proc(app: ^App) {table(app, "a", Item); index(app, Item, "tags")}, "table a: tags holds more than one value, so it cannot be in an index"},
		{proc(app: ^App) {table(app, "a", Stored); index(app, Stored, "name", "data")}, "table a: data holds bytes, and nobody looks for a row by those, so it cannot be unique or in an index"},
		{proc(app: ^App) {table(app, "a", Stored); unique(app, Stored, "small")}, "table a: small holds bytes, and nobody looks for a row by those, so it cannot be unique or in an index"},
		{proc(app: ^App) {table(app, "a", Pieces)}, "table a: pieces: a database keeps runik.Bytes in a column of their own, and not inside of a list or a struct, which it keeps as JSON"},
		{proc(app: ^App) {table(app, "a", Wrapped)}, "table a: top: data: a database keeps runik.Bytes in a column of their own, and not inside of a list or a struct, which it keeps as JSON"},
		{proc(app: ^App) {
			h :: proc(caps: ^Adds) {}
			table(app, "items", Item)
			unique(app, Item, "name", Taken)
			route(app, "POST /a", type_of(h), h)
		}, "POST /a: to add a row to items can fail with Taken, so the route has to name it"},
		// Tables need a database, and this program has none.
		{proc(app: ^App) {table(app, "items", Item)}, `the contract has tables, and the app has no database: name one in contract.tsp, as in @database("...")`},
		{proc(app: ^App) {
			h :: proc(caps: ^None, input: Typo) {}
			route(app, "GET /a", type_of(h), h)
		}, `GET /a: name: rule "mni" is neither min nor max`},
		{proc(app: ^App) {
			h :: proc(caps: ^None, input: Flag) {}
			route(app, "GET /a", type_of(h), h)
		}, "GET /a: on: a rule cannot apply to bool"},
		{proc(app: ^App) {
			h :: proc(caps: ^None, input: Unknown) {}
			route(app, "GET /a", type_of(h), h)
		}, `GET /a: size: default "huge": not one of small, large`},
		{proc(app: ^App) {
			h :: proc(caps: ^None, input: Both) {}
			route(app, "GET /a", type_of(h), h)
		}, "GET /a: size: a field with a default is always there, so it is no Maybe"},
		{proc(app: ^App) {
			h :: proc(caps: ^None, input: Listed) {}
			route(app, "GET /a", type_of(h), h)
		}, "GET /a: tags: a Maybe([]string) does not fit in a URL"},
		{proc(app: ^App) {
			h :: proc(caps: ^Odd) {}
			route(app, "GET /a", type_of(h), h)
		}, "GET /a: nobody knows what to put in Odd.speed"},
		{proc(app: ^App) {
			h :: proc(caps: ^Other) {}
			table(app, "items", Item)
			route(app, "GET /a", type_of(h), h)
		}, "GET /a: no table holds Tag_Row"},
		{proc(app: ^App) {
			route(app, "GET /search/:from", type_of(echo_search), echo_search)
			route(app, "GET /search/:id", type_of(beyond_json), beyond_json)
		}, "GET /search/:id matches the same requests as GET /search/:from"},
		{proc(app: ^App) {
			s :: proc(caps: ^None) {}
			step(app, "first", type_of(s), s)
		}, `"first": the pattern of a step looks like "step member"`},
		{proc(app: ^App) {
			s :: proc(caps: ^None) {}
			step(app, "step first", type_of(s), s)
			step(app, "step first", type_of(s), s)
		}, "step first: there is another step with this name"},
		{proc(app: ^App) {
			h :: proc(caps: ^None) {}
			route(app, "GET /a", type_of(h), h, after = {"first"})
		}, "GET /a: the contract has no step first above it"},
		{proc(app: ^App) {
			s :: proc(caps: ^None) -> Item {return {}}
			h :: proc(caps: ^None) {}
			step(app, "step first", type_of(s), s)
			route(app, "GET /a", type_of(h), h, before = {"first"})
		}, "GET /a: the contract has no step first above it, or its caps have no field for what that step returns"},
		{proc(app: ^App) {
			s :: proc(caps: ^None) {}
			step(app, "step first", type_of(s), s)
			route(app, "GET /a", type_of(s), s, before = {"first"}, after = {"first"})
		}, "GET /a: it has the step first twice"},
		{proc(app: ^App) {
			s :: proc(caps: ^None, input: One(Id)) {}
			h :: proc(caps: ^None, input: One(i64)) {}
			step(app, "step first", type_of(s), s)
			route(app, "GET /a", type_of(h), h, before = {"first"})
		}, "GET /a: step first wants a v, and its input has none, or one of another type"},
		{proc(app: ^App) {
			s :: proc(caps: ^None, input: Judged) {}
			h :: proc(caps: ^None) -> Item {return {}}
			step(app, "step first", type_of(s), s)
			route(app, "GET /a", type_of(h), h, before = {"first"})
		}, "GET /a: step first wants its answer as a Item, and that is not what it has when the step runs"},
		{proc(app: ^App) {
			s :: proc(caps: ^Waits) {}
			h :: proc(caps: ^None) {}
			step(app, "step first", type_of(s), s)
			route(app, "GET /a", type_of(h), h, before = {"first"})
		}, "GET /a: its step first waits, and only a handler may do that"},
		{proc(app: ^App) {
			s :: proc(caps: ^Known) {}
			h :: proc(caps: ^None) {}
			token(app, Who, "30d")
			step(app, "step first", type_of(s), s)
			route(app, "GET /a", type_of(h), h, after = {"first"})
		}, "GET /a: its step first needs a caller, and everybody may call it"},
		{proc(app: ^App) {
			h :: proc(caps: ^None, input: Deep) {}
			route(app, "GET /:a/:b/:c/:d/:e/:f/:g/:h/:i/:j/:k/:l/:m/:n/:o/:p/:q", type_of(h), h)
		}, "GET /:a/:b/:c/:d/:e/:f/:g/:h/:i/:j/:k/:l/:m/:n/:o/:p/:q: a path has at most 16 parameters"},
		// The router was made before somebody added the last route.
		{proc(app: ^App) {
			nowhere :: proc "contextless" (target: string, method: Method, found: ^Found) -> int {return -1}
			app.router = {find = nowhere, routes = hash.fnv64a(transmute([]byte)string("GET /a\n"))}
			route(app, "GET /a", type_of(fixed), fixed)
			route(app, "GET /b", type_of(fixed), fixed)
		}, "this router is for other routes than the contract has: run ./generate"},
	}
	context.allocator = context.temp_allocator
	for c in cases {
		app: App
		problem := open(&app, c.contract)
		testing.expectf(t, strings.has_suffix(problem, c.problem), "expected %q, got %q", c.problem, problem)
	}
}

// No request gets to a step. What it returns is in the field with its name, which Odin spells in its own way.
@(test)
a_step_has_no_address :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	Step_Caps :: struct {now: Time, operation: string}
	Caps :: struct {now: Time, the_last_one: string, first: string}
	first :: proc(caps: ^Step_Caps) -> string {return fmt.aprintf("first of %s", caps.operation)}
	last :: proc(caps: ^Step_Caps, input: One(int)) -> string {return fmt.aprintf("last of %d", input.v)}
	both :: proc(caps: ^Caps, input: One(int)) -> string {return fmt.aprintf("%s, %s", caps.first, caps.the_last_one)}
	app: App
	testing.expect_value(t, open(&app, proc(app: ^App) {
		step(app, "step theLastOne", type_of(last), last)
		step(app, "step first", type_of(first), first)
		route(app, "GET /both/:v", type_of(both), both, before = {"first", "theLastOne"})
	}), "")
	defer close(&app)
	out, _ := call(&app, "GET", "/both/7", "")
	testing.expect_value(t, out.page, "first of GET /both/:v, last of 7")
	for request in ([][2]string{{"step", "first"}, {"GET", "first"}, {"", ""}, {"GET", ""}, {"GET", "/first"}, {"GET", "/-/first"}, {"GET", "step first"}}) {
		out, _ = call(&app, request[0], request[1], "")
		testing.expectf(t, out.status == 404, "%v gives %d %s", request, out.status, out.allow)
	}
}

@(test)
serve_needs_the_sandbox_or_an_explicit_no :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	// The tests have no module inside. With a port that is none, a mistake here cannot serve for ever.
	nothing :: proc(app: ^App) {}
	testing.expect(t, strings.has_prefix(serve_command(nothing, {}), "this program has no sandbox"))
	testing.expect_value(t, serve_command(nothing, {argument = "none", native = true}), `"none" is not a port`)
}

// An app that opened without its database answers what needs none, and says why it cannot do the rest.
@(test)
an_app_without_its_database :: proc(t: ^testing.T) {
	contract :: proc(app: ^App) {
		Caps :: struct {now: Time, items: Cap(Item, Item_Id, {.Read}, No_Failure)}
		all :: proc(caps: ^Caps) -> []Item {
			return find(&caps.items)
		}
		table(app, "items", Item)
		route(app, "GET /items", type_of(all), all)
		route(app, "GET /fixed", type_of(fixed), fixed)
	}
	app := App {
		no_database = true,
	}
	expect_open(t, &app, contract)
	defer close(&app)
	expect_call(t, &app, "GET /fixed", 200, `{"text":"fixed"}`)
	expect_call(t, &app, "GET /items", 503, `{"error":"unavailable","message":"the app runs without its database"}`)
	context.allocator = context.temp_allocator
	testing.expect_value(t, serve_command(contract, {record = "record.tsv", no_database = true}), "--record starts from rows, which --no-database does without: leave out one of them")
}

// The core knows no database: not in an import, not in a name, not in a comment. A database is a folder
// below this one, and this test reads every file of this folder, and of the sandbox.
@(test)
the_core_names_no_database :: proc(t: ^testing.T) {
	// Put together here, so that this file does not name one either.
	words := []string{"post" + "gres", "sql" + "ite", "lib" + "pq", "pg" + "_", "my" + "sql", "mari" + "adb", "ora" + "cle"}
	files := 0
	for dir in ([]string{#directory, #directory + "wasmtime/"}) {
		infos, err := os.read_all_directory_by_path(dir, context.allocator)
		testing.expectf(t, err == nil, "cannot read %s: %v", dir, err)
		defer os.file_info_slice_delete(infos, context.allocator)
		for info in infos {
			if !strings.has_suffix(info.name, ".odin") {
				continue
			}
			data, read_err := os.read_entire_file(info.fullpath, context.allocator)
			testing.expectf(t, read_err == nil, "cannot read %s: %v", info.fullpath, read_err)
			defer delete(data)
			files += 1
			text := string(data)
			for line, number in strings.split_lines(text, context.temp_allocator) {
				lower := strings.to_lower(line, context.temp_allocator)
				for word in words {
					testing.expectf(t, !strings.contains(lower, word), "%s:%d names a database (%s): %s", info.name, number + 1, word, strings.trim_space(line))
				}
			}
		}
	}
	testing.expectf(t, files >= 15, "only %d files were read, so this test looked in the wrong place", files)
}

// The numbers of a live request come from a seed of the machine. Who knows the request and its time cannot
// work them out: not the way a story does, and not with a hash of the two.
@(test)
nobody_can_work_out_a_random_number :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	app: App
	expect_open(t, &app)
	defer close(&app)
	seen := make(map[int]bool)
	for _ in 0 ..< 1000 {
		out, r := call(&app, "GET", "/throw", "")
		value, problem := from_json(out.response, type_info_of(Thrown))
		testing.expect_value(t, problem, "")
		thrown := (^Thrown)(value)^
		testing.expectf(t, !seen[thrown.number], "%d came twice", thrown.number)
		seen[thrown.number] = true

		as_a_story := Turn{app = &app, route = r, now = thrown.at, at = "a story", memory = context.allocator}
		as_a_story.input = new_value(request_type(r))
		chance := runtime_state_of(seed_of(&as_a_story)^)
		now := thrown.at
		hashed := hash.fnv64a(transmute([]byte)r.pattern, hash.fnv64a(([^]byte)(&now)[:size_of(now)]))
		guesses := []int{rand.int_max(max(int), chance), rand.int_max(max(int), runtime_state_of(hashed))}
		for guess in guesses {
			testing.expectf(t, guess != thrown.number, "%d can be worked out from the time %v", thrown.number, thrown.at)
		}
	}
	testing.expect_value(t, len(seen), 1000)
}

@(private = "file")
runtime_state_of :: proc(seed: $T) -> runtime.Random_Generator {
	seed := seed
	state := new(runtime.Default_Random_State)
	generator := runtime.default_random_generator(state)
	runtime.random_generator_reset_bytes(generator, ([^]byte)(&seed)[:size_of(seed)])
	return generator
}

// A record has the seed of a turn that took a number. A line without one, as in a story or an older record,
// gets the same seed from what it says every time.
@(test)
a_record_keeps_the_seed :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	app: App
	testing.expect_value(t, open_to_try(&app, test_contract, nil), "")
	defer close(&app)
	answer_to :: proc(app: ^App, line: string) -> (got, record: string) {
		told, problem := read_told(app, line)
		fmt.assertf(problem == "", "%s", problem)
		turn: ^Turn
		turn, got = retell(app, &told, "a line")
		return got, line_of(turn, turn.route, told.line.input)
	}
	story := "2026-12-23T09:00:00Z\t-\tGET /throw\t{}\t200\t-\t-"
	first, record := answer_to(&app, story)
	columns := strings.split(record, "\t")
	testing.expect_value(t, len(columns), 8)
	again, _ := answer_to(&app, story)
	from_record, _ := answer_to(&app, record)
	testing.expect_value(t, again, first)
	testing.expect_value(t, from_record, first)
	// The same line with the seed of another turn gets another number.
	columns[7] = strings.repeat("ab", 32)
	other, _ := answer_to(&app, strings.join(columns, "\t"))
	testing.expect(t, other != first)
	columns[7] = "ab"
	_, problem := read_line(strings.join(columns, "\t"))
	testing.expect_value(t, problem, "the eighth column is the seed of the random numbers of the turn: 64 hex digits")
}

// An answer of 500 says which request it was, as its lines on stderr do. Other answers do not.
@(test)
a_failure_names_its_request :: proc(t: ^testing.T) {
	Running :: struct {
		app:     App,
		server:  ^http.Server,
		is_open: sync.Sema,
	}
	@(static) running: Running
	expect_open(t, &running.app)
	running.app.quiet = true
	server := thread.create_and_start(proc() {
		problem := serve(&running.app, nil, 0, proc(server: ^http.Server) {
			running.server = server
			sync.post(&running.is_open)
		})
		fmt.assertf(problem == "", "%s", problem)
	})
	sync.wait(&running.is_open)
	context.allocator = context.temp_allocator
	ask :: proc(path: string) -> string {
		socket, err := net.dial_tcp(net.IP4_Loopback, running.server.endpoint.port)
		fmt.assertf(err == nil, "%v", err)
		defer net.close(socket)
		net.send_tcp(socket, transmute([]byte)fmt.aprintf("GET %s HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n", path))
		answer: [dynamic]byte
		room: [1024]byte
		for {
			n, recv_err := net.recv_tcp(socket, room[:])
			if n == 0 || recv_err != nil {
				break
			}
			append(&answer, ..room[:n])
		}
		return string(answer[:])
	}
	failed, fine := ask("/dangling"), ask("/items/1")
	http.shutdown_async(running.server)
	thread.join(server)
	thread.destroy(server)
	close(&running.app)

	_, _, id := strings.partition(failed, "X-Request-Id: ")
	id, _, _ = strings.partition(id, "\r\n")
	name, _, thread_and_number := strings.partition(id, "-")
	number := strings.trim_left(thread_and_number, "abcdefghijklmnopqrstuvwxyz")
	is_shaped := len(name) == 3 && len(number) < len(thread_and_number) && number != "" && strings.trim_left(number, "0123456789") == ""
	testing.expectf(t, strings.has_prefix(failed, "HTTP/1.1 500") && is_shaped, "%s", failed)
	testing.expectf(t, strings.has_prefix(fine, "HTTP/1.1 200") && !strings.contains(fine, "X-Request-Id"), "%s", fine)
}

// A handler that waits answers when the whole time has passed, and not before. The time of its turn stays what
// it was. A story does not wait.
@(test)
a_wait_lets_time_pass :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	app: App
	expect_open(t, &app)
	defer close(&app)
	for us in ([]i64{0, 1, 999, 20_000}) {
		since := time.tick_now()
		out, _ := call(&app, "GET", fmt.tprintf("/pause/%d", us), "")
		took := time.tick_since(since)
		testing.expect_value(t, out.status, 200)
		testing.expectf(t, took >= time.Duration(us) * time.Microsecond, "a wait of %d µs answered after %v", us, took)
		value, problem := from_json(out.response, type_info_of(Far_Away))
		testing.expect_value(t, problem, "")
		testing.expect_value(t, (^Far_Away)(value).at, out.now)
	}
	for us in ([]i64{-1, 60_000_001}) {
		out, _ := call(&app, "GET", fmt.tprintf("/pause/%d", us), "")
		testing.expect_value(t, out.status, 500)
		testing.expectf(t, strings.contains(out.fault, "a wait is from 0 to a minute"), "%s", out.fault)
	}

	trying: App
	testing.expect_value(t, open_to_try(&trying, test_contract, nil), "")
	defer close(&trying)
	since := time.tick_now()
	story := "2026-12-23T09:00:00Z\t-\tGET /pause/:us\t{\"us\":60000000}\t200\t{\"ratio\":0,\"at\":\"2026-12-23T09:00:00.000Z\"}\t-"
	testing.expect_value(t, replay(&trying, "story", story), 0)
	testing.expectf(t, time.tick_since(since) < 10 * time.Second, "a story waited %v", time.tick_since(since))
}

// decoded is what brotli or gzip had compressed, and what the server would have sent without them.
@(private = "file")
decoded :: proc(coding: string, data: string) -> string {
	out := make([]byte, 4 * mem.Megabyte, context.temp_allocator) // more than any answer of these tests
	size := uint(len(out))
	switch coding {
	case "br":
		if BrotliDecoderDecompress(len(data), raw_data(data), &size, raw_data(out)) != 1 || size == len(out) {
			return "not brotli"
		}
	case "gzip":
		decompressor := libdeflate_alloc_decompressor()
		defer libdeflate_free_decompressor(decompressor)
		if libdeflate_gzip_decompress(decompressor, raw_data(data), len(data), raw_data(out), len(out), &size) != 0 {
			return "not gzip"
		}
	case:
		return data
	}
	return string(out[:size])
}

// With serve --compress an answer goes out as brotli or gzip, as Accept-Encoding says, and is the same answer once
// decompressed. A short one goes out as it is.
@(test)
answers_go_out_as_the_client_takes_them :: proc(t: ^testing.T) {
	Running :: struct {
		app:     App,
		server:  ^http.Server,
		is_open: sync.Sema,
	}
	@(static) running: Running
	running.app.compress = true
	expect_open(t, &running.app, proc(app: ^App) {
		test_contract(app)
		route(app, "GET /many", type_of(many_tags), many_tags)
	})
	running.app.quiet = true
	server := thread.create_and_start(proc() {
		problem := serve(&running.app, nil, 0, proc(server: ^http.Server) {
			running.server = server
			sync.post(&running.is_open)
		})
		fmt.assertf(problem == "", "%s", problem)
	})
	sync.wait(&running.is_open)
	port := running.server.endpoint.port

	plain := ask_on(port, "GET /many")
	_, _, whole := strings.partition(plain, "\r\n\r\n")
	testing.expectf(t, len(whole) > SHORTEST_COMPRESSED && strings.has_prefix(whole, `[{"text":"one of many tags"},`), "%s", plain)
	testing.expect_value(t, header(plain, "Content-Encoding"), "")
	testing.expect_value(t, header(plain, "Vary"), "Accept-Encoding")
	Case :: struct {
		accept, coding: string,
	}
	for c in ([]Case {
			{"gzip", "gzip"},
			{"br", "br"},
			{"gzip, br", "br"},
			{"gzip, deflate, br, zstd", "br"}, // a browser
			{"*", "br"},
			{"x-gzip", "gzip"},
			{"BR;Q=0.5 , GZIP", "gzip"},
			{"br ; q=0.8,gzip;q=0.801", "gzip"},
			{"br;q=0, *", "gzip"},
			{"gzip;q=0.5\r\nAccept-Encoding: br;q=0.6", "br"}, // in two lines
			{"identity", ""},
			{"", ""},
			{"compress, deflate", ""},
			{"gzip;q=0, br;q=0", ""},
			{"*;q=0", ""},
			{"gzip;q=0.5, identity", ""},
			{"gzip;q=1.5, br;q=0.0001, br;q=x", ""}, // weights that cannot be read
		}) {
		answer := ask_on(port, fmt.tprintf("GET /many\r\nAccept-Encoding: %s", c.accept))
		_, _, body := strings.partition(answer, "\r\n\r\n")
		coding := header(answer, "Content-Encoding")
		testing.expectf(t, coding == c.coding, "Accept-Encoding: %s gets %q", c.accept, coding)
		testing.expectf(t, decoded(coding, body) == whole, "Accept-Encoding: %s gets another answer", c.accept)
		testing.expect_value(t, header(answer, "Content-Length"), fmt.tprint(len(body)))
		testing.expect_value(t, header(answer, "Vary"), "Accept-Encoding")
	}
	// A HEAD says how long the GET is.
	get, head := ask_on(port, "GET /many\r\nAccept-Encoding: br"), ask_on(port, "HEAD /many\r\nAccept-Encoding: br")
	testing.expect_value(t, header(head, "Content-Encoding"), "br")
	testing.expect_value(t, header(head, "Content-Length"), header(get, "Content-Length"))
	testing.expect(t, strings.has_suffix(head, "\r\n\r\n"), head)
	short := ask_on(port, "GET /search/fixed\r\nAccept-Encoding: br")
	testing.expectf(t, strings.has_suffix(short, `{"text":"fixed"}`) && header(short, "Content-Encoding") == "" && header(short, "Vary") == "", "%s", short)

	http.shutdown_async(running.server)
	thread.join(server)
	thread.destroy(server)
	close(&running.app)
	free_all(context.temp_allocator)
}

// With serve --compress a file of web that is text goes out as brotli or gzip, each with an ETag of its own. A
// picture and a short file go out as they are.
@(test)
files_of_web_go_out_compressed :: proc(t: ^testing.T) {
	Running :: struct {
		app:     App,
		server:  ^http.Server,
		is_open: sync.Sema,
	}
	@(static) running: Running
	running.app.compress = true
	expect_open(t, &running.app, proc(app: ^App) {
		web(app, "web", {{"index.html", #load("turn.odin")}, {"photo.png", #load("turn.odin")}, {"site.css", transmute([]byte)string("p {}")}})
	})
	running.app.quiet = true
	server := thread.create_and_start(proc() {
		problem := serve(&running.app, nil, 0, proc(server: ^http.Server) {
			running.server = server
			sync.post(&running.is_open)
		})
		fmt.assertf(problem == "", "%s", problem)
	})
	sync.wait(&running.is_open)
	port := running.server.endpoint.port
	page := string(#load("turn.odin"))

	etags: [Coding]string
	bodies: [Coding]string
	for coding in Coding {
		answer := ask_on(port, fmt.tprintf("GET /\r\nAccept-Encoding: %s", CODING_NAMES[coding]))
		_, _, bodies[coding] = strings.partition(answer, "\r\n\r\n")
		etags[coding] = header(answer, "ETag")
		testing.expect_value(t, header(answer, "Content-Encoding"), CODING_NAMES[coding] if coding != .identity else "")
		testing.expect_value(t, header(answer, "Vary"), "Accept-Encoding")
		testing.expect_value(t, header(answer, "Content-Type"), "text/html; charset=utf-8")
		testing.expectf(t, decoded(CODING_NAMES[coding], bodies[coding]) == page, "%v is another file", coding)
	}
	testing.expectf(t, len(bodies[.br]) < len(bodies[.gzip]) && len(bodies[.gzip]) < len(page) / 2, "brotli %d, gzip %d, file %d bytes", len(bodies[.br]), len(bodies[.gzip]), len(page))
	testing.expect_value(t, etags[.br], fmt.tprintf("%s-br\"", etags[.identity][:len(etags[.identity]) - 1]))
	testing.expect_value(t, etags[.gzip], fmt.tprintf("%s-gzip\"", etags[.identity][:len(etags[.identity]) - 1]))

	// A browser that has the file as brotli hears 304 while it takes brotli, and gets gzip when it takes only that.
	again := ask_on(port, fmt.tprintf("GET /\r\nAccept-Encoding: br\r\nIf-None-Match: %s", etags[.br]))
	testing.expectf(t, strings.has_prefix(again, "HTTP/1.1 304") && header(again, "ETag") == etags[.br] && header(again, "Vary") == "Accept-Encoding", "%s", again)
	other := ask_on(port, fmt.tprintf("GET /\r\nAccept-Encoding: gzip\r\nIf-None-Match: %s", etags[.br]))
	testing.expectf(t, strings.has_prefix(other, "HTTP/1.1 200") && header(other, "ETag") == etags[.gzip], "%s", other)
	// HEAD and Range are about the bytes that go out.
	head := ask_on(port, "HEAD /index.html\r\nAccept-Encoding: br")
	testing.expect_value(t, header(head, "Content-Length"), fmt.tprint(len(bodies[.br])))
	part := ask_on(port, "GET /\r\nAccept-Encoding: br\r\nRange: bytes=0-9")
	testing.expectf(t, strings.has_prefix(part, "HTTP/1.1 206") && strings.has_suffix(part, bodies[.br][:10]), "%s", part)

	for path in ([]string{"/photo.png", "/site.css"}) {
		answer := ask_on(port, fmt.tprintf("GET %s\r\nAccept-Encoding: br", path))
		testing.expectf(t, header(answer, "Content-Encoding") == "" && header(answer, "Vary") == "", "%s answers %q", path, answer)
	}

	http.shutdown_async(running.server)
	thread.join(server)
	thread.destroy(server)
	close(&running.app)
	free_all(context.temp_allocator)
}

// The region of brotli holds what it needs for the largest answer, and an encoder without the memory or the room
// that it needs says so, and then the answer goes out as it was.
@(test)
an_encoder_that_fails_says_so :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	body := strings.repeat(`{"id":1,"text":"one of many tags"},`, 64 * 1024, context.temp_allocator) // 2.2 MB
	out := make([]byte, len(body), context.temp_allocator)
	for coding in ([]Coding{.br, .gzip}) {
		size := encode(coding, transmute([]byte)body, out)
		testing.expectf(t, size > 0 && decoded(CODING_NAMES[coding], string(out[:size])) == body, "%v gives %d bytes", coding, size)
		testing.expect_value(t, encode(coding, transmute([]byte)body, out[:16]), 0)
	}
	forget_encoders()
	encoders.region = make([]byte, 64 * 1024, context.temp_allocator)
	testing.expect_value(t, encode(.br, transmute([]byte)body, out), 0)
	encoders.region = nil
	forget_encoders()
}

// A server may end faster than whoever told it to is back. Its event loop is there until they are.
@(test)
a_server_ends_after_who_told_it_to :: proc(t: ^testing.T) {
	Running :: struct {
		server:  ^http.Server,
		is_open: sync.Sema,
	}
	@(static) running: Running
	for _ in 0 ..< 50 {
		thread_of_server := thread.create_and_start(proc() {
			server := http.server_make({port = 0, thread_count = 1, handlers = {http.handler_404}}, runtime.heap_allocator())
			defer http.server_destroy(&server)
			running.server = &server
			defer running.server = nil
			err := http.listen(&server)
			fmt.assertf(err == nil, "%v", err)
			sync.post(&running.is_open)
			serve_err := http.serve(&server)
			fmt.assertf(serve_err == nil, "%v", serve_err)
		})
		sync.wait(&running.is_open)
		testing.expect(t, http.shutdown_async(running.server))
		thread.join(thread_of_server)
		thread.destroy(thread_of_server)
	}
}

// RFC 9112 3.2.2: a server accepts the absolute-form of a target, takes the host from it instead of Host,
// and turns an empty path into "/".
@(test)
absolute_form_target_replaces_host :: proc(t: ^testing.T) {
	Running :: struct {
		server:  ^http.Server,
		is_open: sync.Sema,
	}
	@(static) running: Running
	thread_of_server := thread.create_and_start(proc() {
		server := http.server_make({port = 0, thread_count = 1, handlers = {http.handler(nil, proc(_: rawptr, ctx: ^http.Ctx) {
			host, _ := http.headers_get(ctx.req.headers, .Host)
			http.respond_plain(ctx, fmt.tprintf("%s|%s", host, ctx.req.line.target))
		})}}, runtime.heap_allocator())
		defer http.server_destroy(&server)
		running.server = &server
		defer running.server = nil
		err := http.listen(&server)
		fmt.assertf(err == nil, "%v", err)
		sync.post(&running.is_open)
		serve_err := http.serve(&server)
		fmt.assertf(serve_err == nil, "%v", serve_err)
	})
	sync.wait(&running.is_open)
	port := running.server.endpoint.port
	defer {
		http.shutdown_async(running.server)
		thread.join(thread_of_server)
		thread.destroy(thread_of_server)
		free_all(context.temp_allocator)
	}

	Case :: struct {
		raw, status, body: string,
	}
	for c in ([]Case {
			{"GET http://other:8080/hello?x=1 HTTP/1.1\r\nHost: ignored\r\nConnection: close\r\n\r\n", "HTTP/1.1 200", "other:8080|/hello?x=1"},
			{"GET HTTPS://other/hello HTTP/1.1\r\nHost: ignored\r\nConnection: close\r\n\r\n", "HTTP/1.1 200", "other|/hello"},
			{"GET http://other HTTP/1.1\r\nHost: ignored\r\nConnection: close\r\n\r\n", "HTTP/1.1 200", "other|/"},
			{"GET http://other?x=1 HTTP/1.1\r\nHost: ignored\r\nConnection: close\r\n\r\n", "HTTP/1.1 200", "other|/?x=1"},
			{"GET http://other/path HTTP/1.0\r\nConnection: close\r\n\r\n", "HTTP/1.1 200", "other|/path"},
			{"GET http:///path HTTP/1.1\r\nHost: a\r\nConnection: close\r\n\r\n", "HTTP/1.1 400", ""},
			{"GET http://u@a/path HTTP/1.1\r\nHost: a\r\nConnection: close\r\n\r\n", "HTTP/1.1 400", ""},
			{"GET http://a/path HTTP/1.1\r\nConnection: close\r\n\r\n", "HTTP/1.1 400", ""},
		}) {
		answer := exchange(port, c.raw)
		_, _, body := strings.partition(answer, "\r\n\r\n")
		testing.expectf(t, strings.has_prefix(answer, c.status), "%q got %q", c.raw, answer)
		if c.body != "" {
			testing.expectf(t, body == c.body, "%q body got %q, want %q", c.raw, body, c.body)
		}
	}
}

// RFC 9112 3.2: an invalid Host, including a port that is not digits up to 65535 (or empty), gets a 400.
@(test)
host_port_must_be_valid :: proc(t: ^testing.T) {
	Running :: struct {
		server:  ^http.Server,
		is_open: sync.Sema,
	}
	@(static) running: Running
	thread_of_server := thread.create_and_start(proc() {
		server := http.server_make({port = 0, thread_count = 1, handlers = {http.handler(nil, proc(_: rawptr, ctx: ^http.Ctx) {
			http.respond_plain(ctx, "ok")
		})}}, runtime.heap_allocator())
		defer http.server_destroy(&server)
		running.server = &server
		defer running.server = nil
		err := http.listen(&server)
		fmt.assertf(err == nil, "%v", err)
		sync.post(&running.is_open)
		serve_err := http.serve(&server)
		fmt.assertf(serve_err == nil, "%v", serve_err)
	})
	sync.wait(&running.is_open)
	port := running.server.endpoint.port
	defer {
		http.shutdown_async(running.server)
		thread.join(thread_of_server)
		thread.destroy(thread_of_server)
		free_all(context.temp_allocator)
	}

	for host in ([]string{"a", "a:80", "a:0", "a:65535", "a:", "[::1]", "[::1]:8080", "[::1]:", ""}) {
		answer := exchange(port, fmt.tprintf("GET / HTTP/1.1\r\nHost: %s\r\nConnection: close\r\n\r\n", host))
		testing.expectf(t, strings.has_prefix(answer, "HTTP/1.1 200"), "Host %q got %q", host, answer)
	}
	for host in ([]string{"a:b", "a:99999999", "a:65536", "a:99999999999999999999999999", "a:80:80", ":80", ":", "[::1]:b", "[::1]:99999", "[::1", "[]", "[::1]extra", "a[1]"}) {
		answer := exchange(port, fmt.tprintf("GET / HTTP/1.1\r\nHost: %s\r\nConnection: close\r\n\r\n", host))
		testing.expectf(t, strings.has_prefix(answer, "HTTP/1.1 400"), "Host %q got %q", host, answer)
	}
	bad_target := exchange(port, "GET http://a:99999/ HTTP/1.1\r\nHost: a\r\nConnection: close\r\n\r\n")
	testing.expectf(t, strings.has_prefix(bad_target, "HTTP/1.1 400"), "absolute-form bad port got %q", bad_target)
}

// A chunked body at the limit gets the same answer whether it comes together with the head or in the next packet.
// Only the data counts against body_limits.max_size, while non-data framing has an excess limit of its own (16 KB).
@(test)
chunked_body_limit_does_not_depend_on_packets :: proc(t: ^testing.T) {
	LIMIT :: 64 * mem.Kilobyte
	Running :: struct {
		server:  ^http.Server,
		is_open: sync.Sema,
	}
	@(static) running: Running
	thread_of_server := thread.create_and_start(proc() {
		server := http.server_make({
			port         = 0,
			thread_count = 1,
			body_limits  = {max_size = LIMIT},
			handlers     = {http.body_parser, http.handler(nil, proc(_: rawptr, ctx: ^http.Ctx) {
				body, ok := http.body_parser_collect(ctx)
				http.respond_plain(ctx, fmt.tprintf("%v %d", ok, len(body)))
			})},
		}, runtime.heap_allocator())
		defer http.server_destroy(&server)
		running.server = &server
		defer running.server = nil
		err := http.listen(&server)
		fmt.assertf(err == nil, "%v", err)
		sync.post(&running.is_open)
		serve_err := http.serve(&server)
		fmt.assertf(serve_err == nil, "%v", serve_err)
	})
	sync.wait(&running.is_open)
	port := running.server.endpoint.port
	defer {
		http.shutdown_async(running.server)
		thread.join(thread_of_server)
		thread.destroy(thread_of_server)
		free_all(context.temp_allocator)
	}

	send_chunked :: proc(port: int, head, body: string, apart: bool) -> string {
		socket, err := net.dial_tcp(net.IP4_Loopback, port)
		fmt.assertf(err == nil, "%v", err)
		if apart {
			net.send_tcp(socket, transmute([]byte)head)
			time.sleep(20 * time.Millisecond)
			net.send_tcp(socket, transmute([]byte)body)
		} else {
			net.send_tcp(socket, transmute([]byte)strings.concatenate({head, body}, context.temp_allocator))
		}
		return rest_of(socket)
	}

	head := "POST / HTTP/1.1\r\nHost: a\r\nTransfer-Encoding: chunked\r\nConnection: close\r\n\r\n"
	// Exact limit in one chunk: 200 both ways.
	exact := fmt.tprintf("%x\r\n%s\r\n0\r\n\r\n", LIMIT, strings.repeat("x", LIMIT, context.temp_allocator))
	for apart in ([]bool{false, true}) {
		answer := send_chunked(port, head, exact, apart)
		testing.expectf(t, strings.has_prefix(answer, "HTTP/1.1 200") && strings.has_suffix(answer, fmt.tprintf("true %d", LIMIT)), "exact limit (apart=%v) got %q", apart, answer)
	}
	// One byte over the limit: 413 both ways.
	over := fmt.tprintf("%x\r\n%s\r\n0\r\n\r\n", LIMIT + 1, strings.repeat("x", LIMIT + 1, context.temp_allocator))
	for apart in ([]bool{false, true}) {
		answer := send_chunked(port, head, over, apart)
		testing.expectf(t, strings.has_prefix(answer, "HTTP/1.1 413"), "over limit (apart=%v) got %q", apart, answer)
	}
	// Many chunks totalling near the limit: 200 both ways.
	many_b := strings.builder_make(context.temp_allocator)
	for _ in 0 ..< 1000 {
		fmt.sbprintf(&many_b, "%x\r\n%s\r\n", 64, strings.repeat("x", 64, context.temp_allocator))
	}
	strings.write_string(&many_b, "0\r\n\r\n")
	many := strings.to_string(many_b)
	for apart in ([]bool{false, true}) {
		answer := send_chunked(port, head, many, apart)
		testing.expectf(t, strings.has_prefix(answer, "HTTP/1.1 200") && strings.has_suffix(answer, "true 64000"), "many chunks (apart=%v) got %q", apart, answer)
	}
	// Framing overhead far beyond what a normal sender needs (> 16 KB excess): 413 both ways.
	ext_b := strings.builder_make(context.temp_allocator)
	ext := strings.repeat("a", 3500, context.temp_allocator)
	for _ in 0 ..< 6 {
		fmt.sbprintf(&ext_b, "1;%s\r\nx\r\n", ext)
	}
	strings.write_string(&ext_b, "0\r\n\r\n")
	excessive := strings.to_string(ext_b)
	for apart in ([]bool{false, true}) {
		answer := send_chunked(port, head, excessive, apart)
		testing.expectf(t, strings.has_prefix(answer, "HTTP/1.1 413"), "excessive framing (apart=%v) got %q", apart, answer)
	}
}

// The data of many chunks is moved together when they come at once. So what a body means must not depend on how it comes: whole,
// byte by byte, or cut anywhere. That holds for the wrong ones as well, and for the request behind it.
@(test)
chunks_mean_the_same_however_they_come :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	Running :: struct {
		server:  ^http.Server,
		is_open: sync.Sema,
	}
	@(static) running: Running
	thread_of_server := thread.create_and_start(proc() {
		server := http.server_make({
			port         = 0,
			thread_count = 1,
			body_limits  = {max_size = 3000},
			handlers     = {http.body_parser, http.handler(nil, proc(_: rawptr, ctx: ^http.Ctx) {
				body, _ := http.body_parser_collect(ctx)
				http.respond_plain(ctx, fmt.tprintf("<%s>", body))
			})},
		}, runtime.heap_allocator())
		defer http.server_destroy(&server)
		running.server = &server
		defer running.server = nil
		err := http.listen(&server)
		fmt.assertf(err == nil, "%v", err)
		sync.post(&running.is_open)
		serve_err := http.serve(&server)
		fmt.assertf(serve_err == nil, "%v", serve_err)
	})
	sync.wait(&running.is_open)
	port := running.server.endpoint.port
	defer {
		http.shutdown_async(running.server)
		thread.join(thread_of_server)
		thread.destroy(thread_of_server)
	}

	small, plain: strings.Builder
	for i in 0 ..< 300 {
		n := 1 + i % 3
		fmt.sbprintf(&small, "%x\r\n", n)
		for j in 0 ..< n {
			letter := byte('a' + (i + j) % 26)
			strings.write_byte(&small, letter)
			strings.write_byte(&plain, letter)
		}
		strings.write_string(&small, "\r\n")
	}
	long := strings.repeat("0123456789abcdef!", 61) // 1,037 bytes, more than a copy byte by byte
	Case :: struct {
		chunks: string,
		want:   string, // what comes back in <>, or the status of a refusal
	}
	cases := []Case {
		{fmt.tprintf("%s0\r\n\r\n", strings.to_string(small)), strings.to_string(plain)},
		{fmt.tprintf("1\r\na\r\n40D\r\n%s\r\n2\r\nbc\r\n40d\r\n%s\r\n0\r\n\r\n", long, long), fmt.tprintf("a%sbc%s", long, long)},
		{"0003\r\nabc\r\n0000000000002\r\nde\r\n1\r\nf\r\n000\r\n\r\n", "abcdef"},
		{"3;name=value\r\nabc\r\n1 ;x\r\nd\r\n1\r\ne\r\n0;last\r\nX-Sum: 5\r\n\r\n", "abcde"},
		{"4\r\n\r\n1\r\r\n2\r\n\r\n\r\n0\r\n\r\n", "\r\n1\r\r\n"}, // data that looks like what comes between
		{"1\r\nab\r\n1\r\nc\r\n0\r\n\r\n", "400"},
		{"1\r\naXX1\r\nb\r\n0\r\n\r\n", "400"},
		{"1\r\na\n\r1\r\nb\r\n0\r\n\r\n", "400"},
		{"1\r\na\r\n1XXb\r\n0\r\n\r\n", "400"},
		{"1\r\na\r\n1\rXb\r\n0\r\n\r\n", "400"},
		{"1\r\na1\r\nb\r\n0\r\n\r\n", "400"},
		{"1\r\na\n1\r\nb\r\n0\r\n\r\n", "400"},
		{"1\r\na\r\n1\nb\r\n0\r\n\r\n", "400"},
		{"1\r\na\r\ng\r\nb\r\n0\r\n\r\n", "400"},
		{"1\r\na\r\n\r\nb\r\n0\r\n\r\n", "400"},
		{"1\r\na\r\n-1\r\nb\r\n0\r\n\r\n", "400"},
		{"1\r\na\r\n0x1\r\nb\r\n0\r\n\r\n", "400"},
		{"1\r\na\r\nffffffffffffffffff\r\nb\r\n0\r\n\r\n", "400"},
		{"1\r\na\r\nffffffff\r\nb\r\n0\r\n\r\n", "413"},
		{fmt.tprintf("40d\r\n%s\r\n40d\r\n%s\r\n40d\r\n%s\r\n0\r\n\r\n", long, long, long), "413"},
	}
	for c in cases {
		request := fmt.tprintf("POST / HTTP/1.1\r\nHost: a\r\nTransfer-Encoding: chunked\r\n\r\n%sGET /next HTTP/1.1\r\nHost: a\r\nConnection: close\r\n\r\n", c.chunks)
		for way in 0 ..< 5 {
			socket, err := net.dial_tcp(net.IP4_Loopback, port)
			fmt.assertf(err == nil, "%v", err)
			for rest := request; len(rest) > 0; {
				n := len(rest)
				switch way {
				case 0:
				case 1: n = 1
				case:   n = min(n, 1 + rand.int_max(len(request) / 3))
				}
				if _, send_err := net.send_tcp(socket, transmute([]byte)rest[:n]); send_err != nil {
					break // it was refused already
				}
				rest = rest[n:]
			}
			answer := rest_of(socket)
			if len(c.want) == 3 {
				testing.expectf(t, strings.has_prefix(answer, fmt.tprintf("HTTP/1.1 %s ", c.want)), "way %d: %q got %q and not %s", way, c.chunks[:min(60, len(c.chunks))], answer[:min(60, len(answer))], c.want)
			} else {
				both := strings.contains(answer, fmt.tprintf("\r\n\r\n<%s>", c.want)) && strings.has_suffix(answer, "\r\n\r\n<>")
				testing.expectf(t, both, "way %d: %q got %q", way, c.chunks[:min(60, len(c.chunks))], answer)
			}
		}
	}
}

// With many threads several sockets listen on a port, and Linux lets any number of them. So a second server has to find out by
// itself that there is one already, or the two would share the clients and nobody would hear of it.
@(test)
two_servers_never_share_a_port :: proc(t: ^testing.T) {
	line := []http.Handler{http.handler_404}
	first := http.server_make({port = 0, thread_count = 20, handlers = line})
	defer http.server_destroy(&first)
	testing.expect_value(t, http.listen(&first), nil)
	for threads in ([]int{1, 20}) {
		second := http.server_make({port = first.endpoint.port, thread_count = threads, handlers = line})
		defer http.server_destroy(&second)
		testing.expectf(t, http.listen(&second) != nil, "a second server with %d threads listens on port %d as well", threads, first.endpoint.port)
	}
	http.server_destroy(&first)
	again := http.server_make({port = 0, thread_count = 20, handlers = line})
	defer http.server_destroy(&again)
	testing.expect_value(t, http.listen(&again), nil)
}

// A thread may end as soon as its turn is over, and whoever let the turn go on may still be waking the event loop of
// that thread. So play comes back when that is done too. Without it this test does not get far: a loop that is gone
// cannot be woken, and that ends the program.
@(test)
a_thread_ends_with_its_turn :: proc(t: ^testing.T) {
	Shared :: struct {
		app:   App,
		lock:  sync.Mutex,
		ends:  [dynamic]^Turn, // turns that wait for their end
		came:  sync.Sema,
		right: int,
	}
	@(static) shared: Shared
	shared = {}
	shared.ends.allocator = runtime.heap_allocator() // each turn has memory of its own
	defer delete(shared.ends)
	testing.expect_value(t, open(&shared.app, proc(app: ^App) {
		empty :: proc(caps: ^None) {}
		route(app, "GET /empty", type_of(empty), empty)
	}), "")
	defer close(&shared.app)
	// A database that ends every turn on another thread, as one does that has a thread for all changes.
	database := Adapter {
		begin  = proc(t: ^Turn) -> Step {return .Done},
		finish = proc(t: ^Turn, keep: bool) -> Step {
			{
				sync.guard(&shared.lock)
				append(&shared.ends, t)
			}
			sync.post(&shared.came)
			return .Waits
		},
	}
	shared.app.adapter, shared.app.routes[0].stores = &database, true
	defer shared.app.adapter = nil
	writers: [8]^thread.Thread
	for &writer in writers {
		writer = thread.create_and_start(proc() {
			for {
				sync.wait(&shared.came)
				turn: ^Turn
				{
					sync.guard(&shared.lock)
					if len(shared.ends) == 0 {
						return
					}
					turn = pop(&shared.ends)
				}
				went_on_there(turn, .Done)
			}
		})
	}
	ROUNDS :: 1000
	clients: [16]^thread.Thread
	for _ in 0 ..< ROUNDS {
		for &client in clients {
			client = thread.create_and_start(proc() {
				nbio.ensure_thread_event_loop()
				turn := Turn {
					app    = &shared.app,
					route  = &shared.app.routes[0],
					memory = context.temp_allocator,
				}
				play(&turn)
				sync.atomic_add(&shared.right, int(turn.out.status == 204))
				free_all(context.temp_allocator)
			})
		}
		for client in clients {
			thread.join(client)
			thread.destroy(client)
		}
	}
	for _ in writers {
		sync.post(&shared.came)
	}
	for writer in writers {
		thread.join(writer)
		thread.destroy(writer)
	}
	testing.expect_value(t, shared.right, ROUNDS * len(clients))
}
