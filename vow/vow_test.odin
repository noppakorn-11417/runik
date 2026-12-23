package vow

import "core:fmt"
import "core:os"
import "core:strings"
import "core:testing"
import "core:thread"

// The feature under test. `Tag` rows sit inside `Item` rows, so copies have to be deep.
@(private = "file")
Item :: struct {id: Id, name: string, tags: []Tag}
@(private = "file")
Tag :: struct {text: string}
@(private = "file")
New_Item :: struct {name: string `rule:"required max=5"`, tags: Maybe([]Tag), size: Maybe(int) `rule:"max=10"`}
@(private = "file")
Item_Ref :: struct {id: Id}
@(private = "file")
Order :: enum {newest, oldest}
@(private = "file")
Page :: struct {from: int, on: Maybe(bool), q: Maybe(string), order: Maybe(Order)}

@(private = "file")
add_item :: proc(item: New_Item, fresh: Fresh(Item)) -> (Item, Put(Item)) {
	added := Item{fresh.id, item.name, item.tags.? or_else nil}
	return added, {added}
}

@(private = "file")
get_item :: proc(items: Table(Item), ref: Item_Ref) -> (Item, union {Not_Found}) {
	item, found := get(items, ref.id)
	if !found {
		return {}, Not_Found("gone")
	}
	return item, nil
}

@(private = "file")
list_items :: proc(items: Table(Item)) -> []Item {
	return all(items)
}

@(private = "file")
drop_item :: proc(ref: Item_Ref) -> Del(Item) {
	return {ref.id}
}

// Effects in a slice: none, one or more.
@(private = "file")
rename_all :: proc(items: Table(Item), to: New_Item) -> ([]Put(Item), []Del(Item)) {
	renamed: [dynamic]Put(Item)
	dropped: [dynamic]Del(Item)
	for item in all(items) {
		if item.name == to.name {
			append(&dropped, Del(Item){item.id})
		} else {
			append(&renamed, Put(Item){{item.id, to.name, item.tags}})
		}
	}
	return renamed[:], dropped[:]
}

// Writes to everything it reads, which must not reach the store.
@(private = "file")
scribble :: proc(items: Table(Item)) -> int {
	for &item in all(items) {
		item.name = "changed"
		for &tag in item.tags {
			tag.text = "changed"
		}
	}
	return 1
}

@(private = "file")
echo_page :: proc(page: Page) -> Page {
	return page
}

// Puts a row and refuses in the same breath: the refusal has to win.
@(private = "file")
put_and_refuse :: proc(fresh: Fresh(Item)) -> (Put(Item), union {Conflict}) {
	return {{id = fresh.id, name = "half"}}, Conflict("no")
}

@(private = "file")
put_without_id :: proc() -> Put(Item) {
	return {{name = "lost"}}
}

// The compiler does not warn about this one: the literal ends up in memory from make.
@(private = "file")
dangling :: proc() -> []Item {
	items := make([]Item, 1)
	items[0].tags = {{"on the stack"}}
	return items
}

@(private = "file")
fixed :: proc() -> string {
	return "fixed"
}

@(private = "file")
test_routes :: proc() -> [11]Route {
	return {
		route("POST /items", add_item),
		route("GET /items/:id", get_item),
		route("GET /items", list_items),
		route("DELETE /items/:id", drop_item),
		route("GET /scribble", scribble),
		route("GET /page/:from", echo_page),
		route("GET /page/fixed", fixed),
		route("POST /half", put_and_refuse),
		route("POST /lost", put_without_id),
		route("GET /dangling", dangling),
		route("POST /rename", rename_all),
	}
}

// Under AddressSanitizer the store allocates piece by piece, so a bad copy cannot hide in a pool.
@(private = "file")
expect_open :: proc(t: ^testing.T, app: ^App, routes: []Route, path := "", loc := #caller_location) {
	when SANITIZED {
		context.allocator = store_allocator()
	}
	testing.expect_value(t, open(app, routes, path), "", loc)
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
	path := fmt.tprintf("%s/vow_test_%d_%s", dir, os.get_pid(), name)
	os.remove(path)
	return path
}

@(private = "file")
dump_of :: proc(app: ^App) -> string {
	context.allocator = context.temp_allocator
	return dump(app)
}

@(test)
requests_are_put_together_and_checked :: proc(t: ^testing.T) {
	app: App
	routes := test_routes()
	expect_open(t, &app, routes[:])
	defer close(&app)

	// text of the URL becomes the type of its field
	expect_call(t, &app, `GET /page/3?on=true&q=a+b%26c`, 200, `{"from":3,"on":true,"q":"a b&c"}`)
	expect_call(t, &app, `GET /page/-3?q=12&order=oldest&`, 200, `{"from":-3,"q":"12","order":"oldest"}`)
	expect_call(t, &app, `GET /page/3?order=loudest`, 400, `{"error":"Invalid","message":"order: not one of newest, oldest"}`)
	// a fixed segment beats a parameter, whatever the order of the routes
	expect_call(t, &app, `GET /page/fixed`, 200, `"fixed"`)

	for text in ([]string{"x", "", "3.0", "3x", "03", "+3", "0x3", "1e2", "true", "%203"}) {
		if text != "" {
			expect_call(t, &app, fmt.tprintf("GET /page/%s", text), 400, `{"error":"Invalid","message":"from: wrong type"}`)
		}
		expect_call(t, &app, fmt.tprintf("GET /page/3?on=%s", text if text != "true" else "True"), 400, `{"error":"Invalid","message":"on: wrong type"}`)
	}
	expect_call(t, &app, `GET /page/3?other=1`, 400, `{"error":"Invalid","message":"other: unknown field"}`)
	expect_call(t, &app, `GET /page/3?q=%zz`, 400, `{"error":"Invalid","message":"the URL is not valid percent-encoding"}`)
	expect_call(t, &app, `GET /page/3?q=%ff`, 400, `{"error":"Invalid","message":"q: not a text that can be stored"}`)

	// one place for every field
	expect_call(t, &app, `GET /page/3?from=3`, 400, `{"error":"Invalid","message":"from: given twice"}`)
	expect_call(t, &app, `GET /page/3?q=a&q=a`, 400, `{"error":"Invalid","message":"q: given twice"}`)
	expect_call(t, &app, `GET /page/3 {"q":"a"}`, 400, `{"error":"Invalid","message":"this route takes no body"}`)
	expect_call(t, &app, `POST /items?name=a`, 400, `{"error":"Invalid","message":"this route takes no query"}`)
	expect_call(t, &app, `POST /lost {"a":1}`, 400, `{"error":"Invalid","message":"a: unknown field"}`)

	expect_call(t, &app, `POST /items`, 400, `{"error":"Invalid","message":"name: missing"}`)
	expect_call(t, &app, `POST /items {"name":""}`, 400, `{"error":"Invalid","message":"name: required"}`)
	expect_call(t, &app, `POST /items {"name":"ไข่ดาว"}`, 400, `{"error":"Invalid","message":"name: max=5"}`)
	expect_call(t, &app, `POST /items {"name":"ไข่ดา"}`, 200, `{"id":1,"name":"ไข่ดา","tags":[]}`)
	expect_call(t, &app, `POST /items {"name":"a","size":11}`, 400, `{"error":"Invalid","message":"size: max=10"}`)
	for body in ([]string{`[1]`, `{"name":"a"`, `{"name":"a"} x`, `{"name":"a",}`, `{name:"a"}`, `"a"`, "\xff"}) {
		expect_call(t, &app, fmt.tprintf("POST /items %s", body), 400, `{"error":"Invalid","message":"the body is not a JSON object"}`)
	}

	expect_call(t, &app, `GET /nowhere`, 404, `{"error":"Not_Found","message":"no such route"}`)
	expect_call(t, &app, `GET /items/`, 404, `{"error":"Not_Found","message":"no such route"}`)
	expect_call(t, &app, `PUT /items`, 405, `{"error":"Method_Not_Allowed","message":"PUT"}`)
}

@(test)
a_number_is_never_another_number :: proc(t: ^testing.T) {
	app: App
	routes := test_routes()
	expect_open(t, &app, routes[:])
	defer close(&app)
	expect_call(t, &app, `POST /items {"name":"first"}`, 200, `{"id":1,"name":"first","tags":[]}`)

	// 1 more than 2^64 and 2^128, which would come out as row 1 if the number wrapped
	for id in ([]string{"18446744073709551617", "340282366920938463463374607431768211457", "-18446744073709551615"}) {
		expect_call(t, &app, fmt.tprintf("GET /items/%s", id), 400, `{"error":"Invalid","message":"id: out of range"}`)
		expect_call(t, &app, fmt.tprintf("DELETE /items/%s", id), 400, `{"error":"Invalid","message":"id: out of range"}`)
	}
	expect_call(t, &app, `GET /items/9223372036854775807`, 404, `{"error":"Not_Found","message":"gone"}`)
	expect_call(t, &app, `GET /items`, 200, `[{"id":1,"name":"first","tags":[]}]`)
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
		order:  Order,
		tags:   []Tag,
		none:   []int,
		note:   Maybe(string),
		absent: Maybe(string),
	}
	SAME :: `{"small":-2147483648,"large":9223372036854775807,"least":-9223372036854775808,"byte":255,"ratio":0.1,"on":true,"text":"ไข่ 🥚 \"\\\n\u200b","order":"oldest","tags":[{"text":"a"},{"text":""}],"none":[],"note":""}`
	value, problem := from_json(SAME, type_info_of(Everything))
	testing.expect_value(t, problem, "")
	text, ok := to_json({value, typeid_of(Everything)})
	testing.expect(t, ok)
	testing.expect_value(t, text, SAME)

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
		{One(i32), `{"v":5.0}`, "v: wrong type"},
		{One(i32), `{"v":true}`, "v: wrong type"},
		{One(i32), `{"v":null}`, "v: wrong type"},
		{One(f64), `{"v":"0.5"}`, "v: wrong type"},
		{One(bool), `{"v":1}`, "v: wrong type"},
		{One(bool), `{"v":"true"}`, "v: wrong type"},
		{One(string), `{"v":3}`, "v: wrong type"},
		{One(string), `{"v":null}`, "v: wrong type"},
		{One(string), `{"v":"a\u0000"}`, "v: not a text that can be stored"},
		{One(Order), `{"v":1}`, "v: wrong type"},
		{One(Order), `{"v":"Oldest"}`, "v: not one of newest, oldest"},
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
		{One(string), "{\"v\":\"\xff\"}", "not valid JSON"},
		{One(string), `{"v":"\ud83e"}`, "v: not a text that can be stored"},
		{One(string), `{"v":"\ud83ex\udd5a"}`, "v: not a text that can be stored"},
		{One(string), `{"v":"\udd5a\ud83e"}`, "v: not a text that can be stored"},
		{One(string), `{"v":"\\ud83e \ud83e\udd5a \ufffd"}`, ""},
	}
	for c in cases {
		_, problem = from_json(c.text, type_info_of(c.type))
		testing.expectf(t, problem == c.problem, "%v %s: expected %q, got %q", c.type, c.text, c.problem, problem)
	}

	zero := 0.0
	for number in ([]f64{zero / zero, 1 / zero, -1 / zero}) {
		_, ok = to_json([]One(f64){{1}, {number}})
		testing.expectf(t, !ok, "%v was written as JSON", number)
	}
}

@(test)
only_effects_change_state :: proc(t: ^testing.T) {
	app: App
	routes := test_routes()
	expect_open(t, &app, routes[:])
	defer close(&app)

	expect_call(t, &app, `POST /items {"name":"a","tags":[{"text":"x"}]}`, 200, `{"id":1,"name":"a","tags":[{"text":"x"}]}`)
	expect_call(t, &app, `GET /scribble`, 200, `1`)
	expect_call(t, &app, `GET /items/1`, 200, `{"id":1,"name":"a","tags":[{"text":"x"}]}`)

	before := dump_of(&app)
	expect_call(t, &app, `POST /lost`, 500, `{"error":"Fault","message":"the handler failed"}`)
	testing.expect_value(t, dump_of(&app), before)

	// A refused turn leaves no row, but the id it was given is spent.
	expect_call(t, &app, `POST /half`, 409, `{"error":"Conflict","message":"no"}`)
	expect_call(t, &app, `GET /items`, 200, `[{"id":1,"name":"a","tags":[{"text":"x"}]}]`)
	expect_call(t, &app, `POST /items {"name":"b"}`, 200, `{"id":3,"name":"b","tags":[]}`)

	expect_call(t, &app, `DELETE /items/1`, 204, ``)
	expect_call(t, &app, `DELETE /items/1`, 204, ``)
	expect_call(t, &app, `GET /items/1`, 404, `{"error":"Not_Found","message":"gone"}`)

	expect_call(t, &app, `POST /items {"name":"c","tags":[{"text":"y"}]}`, 200, `{"id":4,"name":"c","tags":[{"text":"y"}]}`)
	expect_call(t, &app, `POST /rename {"name":"b"}`, 204, ``)
	expect_call(t, &app, `GET /items`, 200, `[{"id":4,"name":"b","tags":[{"text":"y"}]}]`)
	expect_call(t, &app, `POST /rename {"name":"b"}`, 204, ``)
	before = dump_of(&app)
	expect_call(t, &app, `POST /rename {"name":"b"}`, 204, ``)
	testing.expect_value(t, dump_of(&app), before)
}

@(test)
results_cannot_point_into_the_handlers_stack :: proc(t: ^testing.T) {
	app: App
	routes := test_routes()
	expect_open(t, &app, routes[:])
	defer close(&app)
	expect_call(t, &app, `GET /dangling`, 500, `{"error":"Fault","message":"the handler failed"}`)
}

@(test)
journal_restores_the_state :: proc(t: ^testing.T) {
	path := temp_path("restore")
	defer os.remove(path)
	routes := test_routes()

	first: App
	expect_open(t, &first, routes[:], path)
	expect_call(t, &first, `POST /items {"name":"a","tags":[{"text":"tab\tand\nline"}]}`, 200, `{"id":1,"name":"a","tags":[{"text":"tab\tand\nline"}]}`)
	expect_call(t, &first, `POST /items {"name":"b"}`, 200, `{"id":2,"name":"b","tags":[]}`)
	expect_call(t, &first, `POST /half`, 409, `{"error":"Conflict","message":"no"}`)
	expect_call(t, &first, `DELETE /items/2`, 204, ``)
	state := dump_of(&first)
	close(&first)

	// A machine crash leaves half a line. It must go, or the next line would join it.
	file, _ := os.open(path, {.Write, .Append})
	os.write_string(file, "POST /items\t{\"na")
	os.close(file)

	// Restoring needs the tables, not the handlers that wrote the journal.
	readers := routes[1:4]
	second: App
	expect_open(t, &second, readers, path)
	testing.expect_value(t, dump_of(&second), state)
	close(&second)

	third: App
	expect_open(t, &third, routes[:], path)
	expect_call(t, &third, `POST /items {"name":"c"}`, 200, `{"id":4,"name":"c","tags":[]}`)
	state = dump_of(&third)
	close(&third)

	fourth: App
	expect_open(t, &fourth, routes[:], path)
	testing.expect_value(t, dump_of(&fourth), state)
	close(&fourth)
}

@(test)
nothing_changes_when_the_journal_cannot_be_written :: proc(t: ^testing.T) {
	path := temp_path("readonly")
	defer os.remove(path)
	routes := test_routes()
	app: App
	expect_open(t, &app, routes[:], path)
	defer close(&app)
	expect_call(t, &app, `POST /items {"name":"a"}`, 200, `{"id":1,"name":"a","tags":[]}`)

	writable := app.journal
	app.journal, _ = os.open(path)
	before := dump_of(&app)
	expect_call(t, &app, `POST /items {"name":"b"}`, 503, `{"error":"Unavailable","message":"the journal cannot be written"}`)
	testing.expect_value(t, dump_of(&app), before)
	os.close(app.journal)

	app.journal = writable
	expect_call(t, &app, `POST /items {"name":"b"}`, 200, `{"id":2,"name":"b","tags":[]}`)
}

@(test)
journal_order_is_the_order_of_effects :: proc(t: ^testing.T) {
	path := temp_path("order")
	defer os.remove(path)
	routes := test_routes()
	app: App
	expect_open(t, &app, routes[:], path)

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
	expect_open(t, &restored, routes[:], path)
	testing.expect_value(t, dump_of(&restored), state)
	testing.expect_value(t, rows_of(&restored, Item).next, 8 * 200 + 1)
	close(&restored)

	replayed: App
	expect_open(t, &replayed, routes[:])
	context.allocator = context.temp_allocator
	testing.expect_value(t, replay(&replayed, path), 0)
	close(&replayed)
}

@(test)
bad_signatures_are_named :: proc(t: ^testing.T) {
	No_Id :: struct {name: string}
	Pointer :: struct {id: Id, next: ^int}
	Typo :: struct {name: string `rule:"requird"`}
	Flag :: struct {on: bool `rule:"required"`}
	Renamed :: struct {name: string `json:"title"`}
	Unsigned :: struct {id: Id, count: u64}
	Nested :: struct {id: Id, list: []Maybe(int)}
	Listed :: struct {tags: Maybe([]string)}

	fresh_only :: proc(fresh: Fresh(Item)) -> int {return 1}
	no_id :: proc(rows: Table(No_Id)) -> int {return 1}
	pointer :: proc(rows: Table(Pointer)) -> int {return 1}
	typo :: proc(request: Typo) -> int {return 1}
	flag :: proc(request: Flag) -> int {return 1}
	renamed :: proc(request: Renamed) -> int {return 1}
	unsigned :: proc(rows: Table(Unsigned)) -> int {return 1}
	nested :: proc(rows: Table(Nested)) -> int {return 1}
	listed :: proc(request: Listed) -> int {return 1}
	two_requests :: proc(a: Typo, b: Flag) -> int {return 1}
	odd_refusal :: proc() -> (int, union {int}) {return 1, nil}

	cases := []struct {
		route:   Route,
		problem: string,
	} {
		{route("GET items", fixed), `a pattern looks like "GET /notes/:id"`},
		{route("GET /a", fresh_only), "vow.Fresh(Item) needs a vow.Put(Item) among the results"},
		{route("GET /a", no_id), "row type No_Id needs a field `id: vow.Id`"},
		{route("GET /a", pointer), "Pointer: next: ^int is not plain data (number, bool, string, enum, struct or slice, and Maybe of those for a field)"},
		{route("GET /a", unsigned), "Unsigned: count: u64 is not plain data (number, bool, string, enum, struct or slice, and Maybe of those for a field)"},
		{route("GET /a", nested), "Nested: list: Maybe(int) is not plain data (number, bool, string, enum, struct or slice, and Maybe of those for a field)"},
		{route("GET /a", listed), "tags: a Maybe([]string) does not fit in a URL"},
		{route("GET /a", typo), `Typo: name: rule "requird" is not one of required, min and max`},
		{route("GET /a", flag), "Flag: on: a rule cannot apply to bool"},
		{route("GET /a", renamed), "Renamed: name: a field cannot have a json tag or using"},
		{route("GET /a", two_requests), "a handler takes at most one request struct"},
		{route("GET /a", odd_refusal), "int is not a way to refuse a request"},
		{route("GET /a/:id", fixed), "the request struct has no field for :id"},
	}
	context.allocator = context.temp_allocator
	for c in cases {
		app: App
		routes := []Route{c.route}
		problem := open(&app, routes)
		testing.expectf(t, strings.has_suffix(problem, c.problem), "expected %q, got %q", c.problem, problem)
	}

	by_name :: proc(request: struct {name: string}) -> int {return 1}
	app: App
	routes := []Route{route("GET /items/:id", get_item), route("GET /items/:name", by_name)}
	problem := open(&app, routes)
	testing.expectf(t, strings.has_suffix(problem, "it matches the same requests as GET /items/:id"), "got %q", problem)
}
