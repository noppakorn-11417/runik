#+build !freestanding
package hetianxia

import "core:fmt"
import http "core:http/server"
import "core:math/rand"
import "core:net"
import "core:os"
import "core:strings"
import "core:sync"
import "core:testing"
import "core:thread"
import "core:time"

// The app under test. `Tag` rows sit inside `Item` rows, so copies have to be deep.
@(private = "file")
Item_Id :: distinct Id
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
Reads :: struct {now: Time, items: Cap(Item, Item_Id, {.Read}, Item_Error)}
@(private = "file")
Writes :: struct {now: Time, items: Cap(Item, Item_Id, {.Read, .Create, .Update, .Delete}, No_Failure)}

@(private = "file")
New_Item :: struct {name: string `rule:"min=1 max=5"`, tags: Maybe([]Tag), due: Maybe(Time), size_class: Size `json:"sizeClass" default:"small"`}
@(private = "file")
Ref :: struct {id: Item_Id}
@(private = "file")
Page :: struct {after: Maybe(Item_Id), limit: i32 `default:"100"`, newest: bool `default:"false"`, name: Maybe(string)}
@(private = "file")
Search :: struct {from: int, on: Maybe(bool), q: Maybe(string), size: Maybe(Size), since: Maybe(Time), egg: string `default:"ไข่ 1"`}

@(private = "file")
add_item :: proc(caps: ^Writes, input: New_Item) -> Item {
	return create(&caps.items, Item{name = input.name, tags = input.tags.? or_else nil, due = input.due, size_class = input.size_class})
}

@(private = "file")
get_item :: proc(caps: ^Reads, input: Ref) -> (Item, Item_Error) {
	return read(&caps.items, input.id, Gone{"gone"})
}

@(private = "file")
list_items :: proc(caps: ^Reads, page: Page) -> []Item {
	after, limit := page.after.? or_else 0, int(page.limit)
	if name, by_name := page.name.?; by_name {
		return find(&caps.items, "name", name, after = after, limit = limit, newest = page.newest)
	}
	return find(&caps.items, after = after, limit = limit, newest = page.newest)
}

@(private = "file")
drop_item :: proc(caps: ^Writes, input: Ref) {
	drop(&caps.items, input.id)
}

// Everything a turn can write, read back in the same turn.
@(private = "file")
juggle :: proc(caps: ^Writes) -> [][]Item {
	views: [dynamic][]Item
	first := create(&caps.items, Item{name = "one"})
	second := create(&caps.items, Item{name = "two"})
	append(&views, find(&caps.items))
	second.name = "deux"
	update(&caps.items, second)
	drop(&caps.items, first.id)
	drop(&caps.items, first.id)
	_, is_found := read(&caps.items, first.id)
	if is_found || exists(&caps.items, first.id) || !exists(&caps.items, second.id) {
		return nil
	}
	append(&views, find(&caps.items, newest = true))
	append(&views, find(&caps.items, "name", "deux"))
	third := create(&caps.items, Item{name = "three"})
	drop(&caps.items, third.id)
	append(&views, find(&caps.items, after = second.id))
	return views[:]
}

// Changes everything it reads and wrote, which must not reach the store.
@(private = "file")
scribble :: proc(caps: ^Writes) {
	for &item in find(&caps.items) {
		item.name = "changed"
		for &tag in item.tags {
			tag.text = "changed"
		}
	}
	tags := make([]Tag, 1)
	tags[0].text = "kept"
	create(&caps.items, Item{name = "own", tags = tags})
	tags[0].text = "changed"
}

// Writes and fails in the same breath: the failure has to win.
@(private = "file")
write_and_fail :: proc(caps: ^Writes) -> Item_Error {
	create(&caps.items, Item{name = "half"})
	return Bad_Luck{"no"}
}

@(private = "file")
update_missing :: proc(caps: ^Writes) {
	first := create(&caps.items, Item{name = "before"})
	update(&caps.items, Item{id = 99, name = "lost"})
	_ = exists(&caps.items, first.id)
	create(&caps.items, Item{name = "after"})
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

@(private = "file")
echo_search :: proc(caps: ^None, input: Search) -> Search {
	return input
}

@(private = "file")
fixed :: proc(caps: ^None) -> string {
	return "fixed"
}

@(private = "file")
what_time :: proc(caps: ^None) -> Time {
	return caps.now
}

@(private = "file")
test_contract :: proc(app: ^App) {
	table(app, "items", Item)
	route(app, "POST /items", type_of(add_item), add_item)
	route(app, "GET /items/:id", type_of(get_item), get_item)
	route(app, "GET /items", type_of(list_items), list_items)
	route(app, "DELETE /items/:id", type_of(drop_item), drop_item)
	route(app, "POST /juggle", type_of(juggle), juggle)
	route(app, "POST /scribble", type_of(scribble), scribble)
	route(app, "POST /half", type_of(write_and_fail), write_and_fail)
	route(app, "POST /missing", type_of(update_missing), update_missing)
	route(app, "GET /beyond/:id", type_of(beyond_json), beyond_json)
	route(app, "GET /dangling", type_of(dangling), dangling)
	route(app, "GET /search/:from", type_of(echo_search), echo_search)
	route(app, "GET /search/fixed", type_of(fixed), fixed)
	route(app, "GET /now", type_of(what_time), what_time)
}

// Under AddressSanitizer the store allocates piece by piece, so a bad copy cannot hide in a pool.
@(private = "file")
expect_open :: proc(t: ^testing.T, app: ^App, path := "", contract := test_contract, loc := #caller_location) {
	when SANITIZED {
		context.allocator = store_allocator()
	}
	testing.expect_value(t, open(app, contract, path), "", loc)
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

@(private = "file")
temp_path :: proc(name: string) -> string {
	dir, _ := os.temp_directory(context.temp_allocator)
	path := fmt.tprintf("%s/hetianxia_test_%d_%s", dir, os.get_pid(), name)
	os.remove(path)
	return path
}

// dump_of writes the whole state as text, to compare two states.
@(private)
dump_of :: proc(app: ^App) -> string {
	context.allocator = context.temp_allocator
	b := strings.builder_make()
	for rows in app.tables {
		fmt.sbprintf(&b, "%s next=%d\n", rows.name, i64(rows.next))
		for entry in rows.list {
			text, _ := to_json({entry.row, rows.type})
			fmt.sbprintf(&b, "  %s\n", text)
		}
	}
	return strings.to_string(b)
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
	expect_call(t, &app, `GET /search/fixed`, 200, `"fixed"`)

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
	testing.expect_value(t, out.allow, "GET, DELETE")
}

@(test)
a_number_is_never_another_number :: proc(t: ^testing.T) {
	app: App
	expect_open(t, &app)
	defer close(&app)
	expect_call(t, &app, `POST /items {"name":"first"}`, 200, `{"id":1,"name":"first","tags":[],"sizeClass":"small"}`)

	// 1 more than 2^64 and 2^128, which would come out as row 1 if the number wrapped
	for id in ([]string{"18446744073709551617", "340282366920938463463374607431768211457", "-18446744073709551615"}) {
		expect_call(t, &app, fmt.tprintf("GET /items/%s", id), 400, `{"error":"invalid","message":"id: out of range"}`)
		expect_call(t, &app, fmt.tprintf("DELETE /items/%s", id), 400, `{"error":"invalid","message":"id: out of range"}`)
	}
	expect_call(t, &app, `GET /items/9223372036854775807`, 410, `{"error":"gone","message":"gone"}`)
	expect_call(t, &app, `GET /items`, 200, `[{"id":1,"name":"first","tags":[],"sizeClass":"small"}]`)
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

@(test)
a_turn_sees_its_own_writes :: proc(t: ^testing.T) {
	app: App
	expect_open(t, &app)
	defer close(&app)
	expect_call(t, &app, `POST /items {"name":"zero"}`, 200, `{"id":1,"name":"zero","tags":[],"sizeClass":"small"}`)

	ROW :: `{{"id":%d,"name":"%s","tags":[],"sizeClass":"small"}}`
	zero, one, two, deux := fmt.tprintf(ROW, 1, "zero"), fmt.tprintf(ROW, 2, "one"), fmt.tprintf(ROW, 3, "two"), fmt.tprintf(ROW, 3, "deux")
	expect_call(t, &app, `POST /juggle`, 200, fmt.tprintf(`[[%s,%s,%s],[%s,%s],[%s],[]]`, zero, one, two, deux, zero, deux))
	expect_call(t, &app, `GET /items`, 200, fmt.tprintf(`[%s,%s]`, zero, deux))
	// Rows 2 and 4 came and went inside the turn. Their ids are spent all the same.
	expect_call(t, &app, `POST /items {"name":"five"}`, 200, fmt.tprintf(ROW, 5, "five"))
}

@(test)
pages_go_both_ways :: proc(t: ^testing.T) {
	app: App
	expect_open(t, &app)
	defer close(&app)
	names := [6]string{"a", "b", "a", "c", "a", "b"}
	for name in names {
		context.allocator = context.temp_allocator
		call(&app, "POST", "/items", fmt.tprintf(`{{"name":"%s"}}`, name))
	}
	context.allocator = context.temp_allocator
	call(&app, "DELETE", "/items/3", "")

	cases := [][2]string {
		{"", "1 2 4 5 6"},
		{"?limit=2", "1 2"},
		{"?limit=2&after=2", "4 5"},
		{"?after=3", "4 5 6"}, // row 3 is gone, the page after it is not
		{"?after=6", ""},
		{"?limit=0", ""},
		{"?limit=-1", ""},
		{"?newest=true", "6 5 4 2 1"},
		{"?newest=true&limit=2", "6 5"},
		{"?newest=true&limit=2&after=5", "4 2"},
		{"?newest=true&after=3", "2 1"},
		{"?newest=true&after=1", ""},
		{"?name=a", "1 5"},
		{"?name=b&newest=true", "6 2"},
		{"?name=b&newest=true&after=6", "2"},
		{"?name=a&limit=1&after=1", "5"},
		{"?name=x", ""},
	}
	for c in cases {
		out, _ := call(&app, "GET", fmt.tprintf("/items%s", c[0]), "")
		ids: [dynamic]string
		for part, i in strings.split(out.response, `{"id":`) {
			if i > 0 {
				append(&ids, part[:strings.index_byte(part, ',')])
			}
		}
		testing.expectf(t, strings.join(ids[:], " ") == c[1], "%s: expected %s, got %v", c[0], c[1], ids)
	}
}

@(test)
a_failed_turn_leaves_nothing :: proc(t: ^testing.T) {
	app: App
	expect_open(t, &app)
	defer close(&app)
	expect_call(t, &app, `POST /items {"name":"a","tags":[{"text":"x"}],"due":"2027-01-01T00:00:00Z"}`, 200, `{"id":1,"name":"a","tags":[{"text":"x"}],"due":"2027-01-01T00:00:00.000Z","sizeClass":"small"}`)

	before := dump_of(&app)
	expect_call(t, &app, `POST /half`, 400, `{"error":"bad_luck","message":"no"}`)
	expect_call(t, &app, `POST /missing`, 500, `{"error":"fault","message":"the handler failed"}`)
	expect_call(t, &app, `GET /dangling`, 500, `{"error":"fault","message":"the handler failed"}`)
	expect_call(t, &app, `GET /beyond/1`, 500, `{"error":"fault","message":"the handler failed"}`)
	expect_call(t, &app, `GET /beyond/2`, 500, `{"error":"fault","message":"the handler failed"}`)
	testing.expect_value(t, dump_of(&app), before)

	// What a handler does to its copies, before or after it wrote them, stays with the handler.
	expect_call(t, &app, `POST /scribble`, 204, ``)
	expect_call(t, &app, `GET /items`, 200, `[{"id":1,"name":"a","tags":[{"text":"x"}],"due":"2027-01-01T00:00:00.000Z","sizeClass":"small"},{"id":2,"name":"own","tags":[{"text":"kept"}],"sizeClass":"small"}]`)

	expect_call(t, &app, `DELETE /items/1`, 204, ``)
	expect_call(t, &app, `DELETE /items/1`, 204, ``)
	expect_call(t, &app, `GET /items/1`, 410, `{"error":"gone","message":"gone"}`)
}

@(test)
the_time_is_the_time_of_the_turn :: proc(t: ^testing.T) {
	app: App
	expect_open(t, &app)
	defer close(&app)
	context.allocator = context.temp_allocator
	before := time_now()
	out, _ := call(&app, "GET", "/now", "")
	now, problem := read_time(strings.trim(out.response, `"`))
	testing.expect_value(t, problem, "")
	testing.expectf(t, before <= now && now <= time_now(), "%v is not between %v and now", now, before)
}

@(test)
journal_restores_the_state :: proc(t: ^testing.T) {
	path := temp_path("restore")
	defer os.remove(path)

	first: App
	expect_open(t, &first, path)
	expect_call(t, &first, `POST /items {"name":"a","tags":[{"text":"tab\tand\nline"}],"due":"2027-01-01T00:00:00.123456Z","sizeClass":"large"}`, 200, `{"id":1,"name":"a","tags":[{"text":"tab\tand\nline"}],"due":"2027-01-01T00:00:00.123456Z","sizeClass":"large"}`)
	expect_call(t, &first, `POST /juggle`, 200, `[[{"id":1,"name":"a","tags":[{"text":"tab\tand\nline"}],"due":"2027-01-01T00:00:00.123456Z","sizeClass":"large"},{"id":2,"name":"one","tags":[],"sizeClass":"small"},{"id":3,"name":"two","tags":[],"sizeClass":"small"}],[{"id":3,"name":"deux","tags":[],"sizeClass":"small"},{"id":1,"name":"a","tags":[{"text":"tab\tand\nline"}],"due":"2027-01-01T00:00:00.123456Z","sizeClass":"large"}],[{"id":3,"name":"deux","tags":[],"sizeClass":"small"}],[]]`)
	expect_call(t, &first, `POST /half`, 400, `{"error":"bad_luck","message":"no"}`)
	expect_call(t, &first, `DELETE /items/3`, 204, ``)
	state := dump_of(&first)
	close(&first)

	// A machine crash leaves half a line. It must go, or the next line would join it.
	file, _ := os.open(path, {.Write, .Append})
	os.write_string(file, "2026-12-23T09:00:00Z\t-\tPOST /items\t{\"na")
	os.close(file)

	// Restoring needs the tables, not the handlers that wrote the journal.
	second: App
	expect_open(t, &second, path, proc(app: ^App) {
		table(app, "items", Item)
	})
	testing.expect_value(t, dump_of(&second), state)
	close(&second)

	third: App
	expect_open(t, &third, path)
	expect_call(t, &third, `POST /items {"name":"c"}`, 200, `{"id":5,"name":"c","tags":[],"sizeClass":"small"}`)
	state = dump_of(&third)
	close(&third)

	fourth: App
	expect_open(t, &fourth, path)
	testing.expect_value(t, dump_of(&fourth), state)
	close(&fourth)
}

@(test)
nothing_changes_when_the_journal_cannot_be_written :: proc(t: ^testing.T) {
	path := temp_path("readonly")
	defer os.remove(path)
	app: App
	expect_open(t, &app, path)
	defer close(&app)
	expect_call(t, &app, `POST /items {"name":"a"}`, 200, `{"id":1,"name":"a","tags":[],"sizeClass":"small"}`)

	writable := app.journal
	app.journal, _ = os.open(path)
	before := dump_of(&app)
	expect_call(t, &app, `POST /items {"name":"b"}`, 503, `{"error":"unavailable","message":"the journal cannot be written"}`)
	testing.expect_value(t, dump_of(&app), before)
	os.close(app.journal)

	app.journal = writable
	expect_call(t, &app, `POST /items {"name":"b"}`, 200, `{"id":2,"name":"b","tags":[],"sizeClass":"small"}`)
}

@(test)
journal_order_is_the_order_of_writes :: proc(t: ^testing.T) {
	path := temp_path("order")
	defer os.remove(path)
	app: App
	expect_open(t, &app, path)

	workers: [8]^thread.Thread
	for &worker in workers {
		worker = thread.create_and_start_with_poly_data(&app, proc(app: ^App) {
			memory: Memory
			for i in 0 ..< 200 {
				context.allocator = allocator_of(&memory)
				call(app, "POST", "/items", `{"name":"n","tags":[{"text":"t"}]}`)
				call(app, "GET", "/items/5", "")
				call(app, "DELETE", fmt.aprintf("/items/%d", i * 3), "")
				free_memory(&memory)
			}
		})
	}
	for worker in workers {
		thread.join(worker)
		thread.destroy(worker)
	}
	state := dump_of(&app)
	close(&app)

	restored: App
	expect_open(t, &restored, path)
	testing.expect_value(t, dump_of(&restored), state)
	testing.expect_value(t, rows_of(&restored, Item).next, 8 * 200 + 1)
	close(&restored)

	context.allocator = context.temp_allocator
	text, _ := os.read_entire_file(path, context.allocator)
	testing.expect_value(t, replay(test_contract, path, string(text)), 0)
}

// Turns that are saved together answer and write exactly what they do one by one.
@(test)
together_is_the_same_as_one_by_one :: proc(t: ^testing.T) {
	paths := [2]string{temp_path("alone"), temp_path("together")}
	defer for path in paths {
		os.remove(path)
	}
	alone, together: App
	expect_open(t, &alone, paths[0])
	expect_open(t, &together, paths[1])
	for _ in 0 ..< 60 {
		memory: Memory
		defer free_memory(&memory)
		context.allocator = allocator_of(&memory)
		requests := make([][3]string, 1 + rand.int_max(20))
		asked := make([]Asked, len(requests))
		waiting := make([]^Asked, len(requests))
		for &request, i in requests {
			// The last two fail in the middle of their writes, one on purpose and one by mistake.
			request = rand.choice([][3]string {
				{"POST", "/items", fmt.aprintf(`{{"name":"%c"}}`, rune('a' + rand.int_max(3)))},
				{"POST", "/items", `{"name":"a","tags":[{"text":"ไข่"}]}`},
				{"DELETE", fmt.aprintf("/items/%d", 1 + rand.int_max(200)), ""},
				{"POST", "/juggle", ""},
				{"POST", "/half", ""},
				{"POST", "/missing", ""},
			})
			asked[i], _ = read_request(&together, request.x, request.y, request.z)
			waiting[i] = &asked[i]
		}
		for len(waiting) > 0 {
			waiting = waiting[write_turns(&together, waiting):]
		}
		for request, i in requests {
			out, _ := call(&alone, request.x, request.y, request.z)
			got := asked[i].out
			testing.expectf(t, got.status == out.status && got.response == out.response && got.writes == out.writes && got.fault == out.fault, "%v\n  alone     %v\n  together  %v", request, out, got)
		}
		testing.expect_value(t, dump_of(&together), dump_of(&alone))
	}
	close(&alone)
	close(&together)

	context.allocator = context.temp_allocator
	lines: [2][]string
	for path, i in paths {
		text, _ := os.read_entire_file(path, context.allocator)
		lines[i] = strings.split_lines(string(text))
	}
	testing.expect_value(t, len(lines[0]), len(lines[1]))
	for line, i in lines[0] {
		_, _, left := strings.partition(line, "\t")
		_, _, right := strings.partition(lines[1][i], "\t")
		testing.expect_value(t, right, left)
	}
}

// Many clients at once, over HTTP. Everyone gets the answer to his own request, and every row is there once.
@(test)
many_clients_write_over_http :: proc(t: ^testing.T) {
	CLIENTS, EACH :: 12, 50
	Running :: struct {
		app:     App,
		server:  ^http.Server,
		is_open: sync.Sema,
		wrong:   int,
	}
	@(static) running: Running
	expect_open(t, &running.app)
	server := thread.create_and_start(proc() {
		problem := serve(&running.app, 0, proc(server: ^http.Server) {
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
				body := fmt.aprintf(`{{"name":"%d-%d"}}`, me, i)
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
				if !strings.has_prefix(string(answer[:got]), "HTTP/1.1 200") || !strings.contains(string(answer[:got]), fmt.aprintf(`"name":"%d-%d"`, me, i)) {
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
	rows := rows_of(&running.app, Item)
	testing.expect_value(t, len(rows.list), CLIENTS * EACH)
	testing.expect_value(t, rows.next, CLIENTS * EACH + 1)
	close(&running.app)
}

// Readers must not wait for a turn that is still writing, and must not see half of it.
@(test)
readers_do_not_see_an_unfinished_turn :: proc(t: ^testing.T) {
	Slow :: struct {now: Time, items: Cap(Item, Item_Id, {.Read, .Create}, No_Failure)}
	slow_pair :: proc(caps: ^Slow) {
		create(&caps.items, Item{name = "left"})
		time.sleep(100 * time.Millisecond)
		create(&caps.items, Item{name = "right"})
	}
	app: App
	expect_open(t, &app, contract = proc(app: ^App) {
		table(app, "items", Item)
		route(app, "POST /slow", type_of(slow_pair), slow_pair)
		route(app, "GET /items", type_of(list_items), list_items)
	})
	defer close(&app)

	writer := thread.create_and_start_with_poly_data(&app, proc(app: ^App) {
		memory: Memory
		context.allocator = allocator_of(&memory)
		defer free_memory(&memory)
		call(app, "POST", "/slow", "")
	})
	time.sleep(20 * time.Millisecond)
	start := time.tick_now()
	expect_call(t, &app, `GET /items`, 200, `[]`)
	testing.expect(t, time.tick_since(start) < 50 * time.Millisecond, "a read waited for a write")
	thread.join(writer)
	thread.destroy(writer)
	expect_call(t, &app, `GET /items`, 200, `[{"id":1,"name":"left","tags":[],"sizeClass":"small"},{"id":2,"name":"right","tags":[],"sizeClass":"small"}]`)
}

@(test)
replay_finds_the_line :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	ITEM :: `{"id":1,"name":"a","tags":[],"sizeClass":"small"}`
	NOW :: "2026-12-23T09:00:00Z"
	story :: proc(route, input, status, response, writes: string) -> string {
		return strings.join({NOW, "-", route, input, status, response, writes}, "\t")
	}
	added := story("POST /items", `{"name":"a"}`, "200", ITEM, `[["put","items",` + ITEM + `]]`)
	cases := []struct {
		text:        string,
		differences: int,
	} {
		{added, 0},
		// spaces and the order of fields do not matter, and ? leaves the writes open
		{story("POST /items", `{ "name" : "a" }`, "200", `{ "name":"a", "id":1, "sizeClass":"small", "tags":[] }`, "?"), 0},
		{strings.join({"# the turn has a time of its own", "", story("GET /now", "{}", "200", `"2026-12-23T09:00:00.000Z"`, "-")}, "\n"), 0},
		{story("POST /items", `{"name":""}`, "400", `{"error":"invalid","message":"name: min=1"}`, "-"), 0},
		{story("POST /half", "{}", "400", `{"error":"bad_luck","message":"no"}`, "-"), 0},
		{story("POST /items", `{"name":"a"}`, "200", ITEM, "-"), 1},
		{story("POST /items", `{"name":"a"}`, "200", `{"id":2,"name":"a","tags":[],"sizeClass":"small"}`, "?"), 1},
		{story("POST /items", `{"name":"a"}`, "204", "-", "?"), 1},
		// one difference does not cause the next
		{strings.join({story("POST /items", `{"name":"b"}`, "200", ITEM, `[["put","items",` + ITEM + `]]`), story("GET /items/:id", `{"id":1}`, "200", ITEM, "-")}, "\n"), 1},
		{"POST /items {}", 1},
		{strings.join({"yesterday", "-", "GET /now", "{}", "200", "-", "-"}, "\t"), 1},
		{strings.join({NOW, "7", "GET /now", "{}", "200", "-", "-"}, "\t"), 1},
		{story("GET /nowhere", "{}", "200", "-", "-"), 1},
		{story("POST /items", `{"name":"a"}`, "200", ITEM, `[["put","things",{}]]`), 1},
		{story("POST /items", `{"name":"a"}`, "200", ITEM, `[["drop","items"]]`), 1},
	}
	for c in cases {
		testing.expect_value(t, replay(test_contract, "story", c.text), c.differences)
	}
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

	cases := []struct {
		contract: proc(app: ^App),
		problem:  string,
	} {
		{proc(app: ^App) {table(app, "a", No_Id)}, "table a: its row type needs a field `id: hetianxia.Id`"},
		{proc(app: ^App) {table(app, "a", Pointer)}, "table a: next: ^int is not plain data (number, bool, string, enum, struct or slice, and Maybe of those for a field)"},
		{proc(app: ^App) {table(app, "a", Unsigned)}, "table a: count: u64 is not plain data (number, bool, string, enum, struct or slice, and Maybe of those for a field)"},
		{proc(app: ^App) {table(app, "a", Nested)}, "table a: list: Maybe(int) is not plain data (number, bool, string, enum, struct or slice, and Maybe of those for a field)"},
		{proc(app: ^App) {table(app, "a", Item); table(app, "b", Item)}, "table b: its name or row type is taken by table a"},
		{proc(app: ^App) {table(app, "a", Item); table(app, "a", Tag_Row)}, "table a: its name or row type is taken by table a"},
		{proc(app: ^App) {route(app, "GET items", type_of(fixed), fixed)}, `"GET items": a pattern looks like "GET /notes/:id"`},
		{proc(app: ^App) {route(app, "GET /a/:id", type_of(fixed), fixed)}, "GET /a/:id: the input has no field for :id"},
		{proc(app: ^App) {route(app, "GET /a", type_of(list_items), list_items)}, "GET /a: no table holds Item"},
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
	}
	context.allocator = context.temp_allocator
	for c in cases {
		app: App
		problem := open(&app, c.contract)
		testing.expectf(t, strings.has_suffix(problem, c.problem), "expected %q, got %q", c.problem, problem)
	}
}

@(test)
serve_needs_the_sandbox_or_an_explicit_no :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	// The tests have no module inside. With a port that is none, a mistake here cannot serve for ever.
	nothing :: proc(app: ^App) {}
	testing.expect(t, strings.has_prefix(serve_command(nothing, {"none"}), "this program has no sandbox"))
	testing.expect_value(t, serve_command(nothing, {"--native", "none"}), `"none" is not a port`)
}
