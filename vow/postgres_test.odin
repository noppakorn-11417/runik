package vow

import "core:fmt"
import "core:os"
import "core:strings"
import "core:testing"
import "core:thread"
import "core:time"

// These tests need a real server. ./check sets VOW_TEST_DATABASE when the one of compose.yaml is up.
// Every test has a schema of its own, so they can run side by side.

// ORDER is a keyword of SQL, and every kind of column appears once.
@(private = "file")
Order :: struct {id: Id, customer: string, lines: []Order_Line, state: State, paid: bool, total: f64, note: Maybe(string)}
@(private = "file")
Order_Line :: struct {item: string, count: int}
@(private = "file")
State :: enum {open, sent}
@(private = "file")
New_Order :: struct {customer: string `rule:"required"`, lines: []Order_Line, state: State, paid: bool, total: f64, note: Maybe(string)}
@(private = "file")
Order_Ref :: struct {id: Id}

@(private = "file")
add_order :: proc(new_order: New_Order, fresh: Fresh(Order)) -> (Order, Put(Order)) {
	order := Order{fresh.id, new_order.customer, new_order.lines, new_order.state, new_order.paid, new_order.total, new_order.note}
	return order, {order}
}

@(private = "file")
list_orders :: proc(orders: Table(Order)) -> []Order {
	return all(orders)
}

@(private = "file")
drop_order :: proc(ref: Order_Ref) -> Del(Order) {
	return {ref.id}
}

@(private = "file")
refuse_order :: proc(fresh: Fresh(Order)) -> (Put(Order), union {Conflict}) {
	return {}, Conflict("never")
}

@(private = "file")
break_read :: proc(orders: Table(Order)) -> []Order {
	broken := make([]Order, 1)
	broken[0].lines = {{"on the stack", 1}}
	return broken
}

@(private = "file")
order_routes :: proc() -> [5]Route {
	return {
		route("POST /orders", add_order),
		route("GET /orders", list_orders),
		route("DELETE /orders/:id", drop_order),
		route("POST /refused", refuse_order),
		route("GET /broken", break_read),
	}
}

@(private = "file")
SMALL :: `{"customer":"a","lines":[],"state":"open","paid":false,"total":0}`

// schema_for makes an empty schema and returns the URL of a database that uses it. `admin` is a second
// connection, to look at the tables from outside or to get in the way.
@(private = "file")
schema_for :: proc(t: ^testing.T, name: string, admin: ^Database) -> (url: string, ok: bool) {
	context.allocator = context.temp_allocator
	admin.url = os.get_env("VOW_TEST_DATABASE", context.allocator)
	if admin.url == "" {
		return
	}
	testing.expect_value(t, dial(admin), "") or_return
	tell(t, admin, fmt.aprintf("set client_min_messages = warning; drop schema if exists %s cascade; create schema %s; set search_path = %s", name, name, name))
	return fmt.aprintf("%s?options=-csearch_path%%3D%s", admin.url, name), true
}

@(private = "file")
tell :: proc(t: ^testing.T, admin: ^Database, text: string, loc := #caller_location) -> string {
	context.allocator = context.temp_allocator
	rows, err := sql(admin, text)
	testing.expect_value(t, err.message, "", loc)
	if len(rows) == 0 {
		return ""
	}
	return strings.join(rows[0], " ")
}

@(private = "file")
expect_open :: proc(t: ^testing.T, app: ^App, routes: []Route, url: string, loc := #caller_location) {
	when SANITIZED {
		context.allocator = store_allocator()
	}
	testing.expect_value(t, open(app, routes, url), "", loc)
}

@(private = "file")
ask :: proc(app: ^App, method, target: string, body := "") -> (status: int, response: string) {
	memory: Memory
	defer free_memory(&memory)
	context.allocator = allocator_of(&memory)
	out, _ := call(app, method, target, body)
	return out.status, strings.clone(out.response, context.temp_allocator)
}

@(private = "file")
expect_ask :: proc(t: ^testing.T, app: ^App, method, target, body: string, status: int, response: string, loc := #caller_location) {
	got_status, got := ask(app, method, target, body)
	testing.expect_value(t, got_status, status, loc)
	testing.expect_value(t, got, response, loc)
}

@(private = "file")
state_of :: proc(app: ^App) -> string {
	context.allocator = context.temp_allocator
	return dump(app)
}

@(test)
postgres_keeps_the_state :: proc(t: ^testing.T) {
	admin: Database
	url, ok := schema_for(t, "keeps", &admin)
	if !ok {return}
	defer disconnect(&admin)
	routes := order_routes()

	first: App
	expect_open(t, &first, routes[:], url)
	expect_ask(t, &first, "POST", "/orders", `{"customer":"สมชาย O'Neil \\ \"x\"","lines":[{"item":"ไข่\tไก่","count":2},{"item":"","count":-1}],"state":"sent","paid":true,"total":0.1,"note":""}`, 200, `{"id":1,"customer":"สมชาย O'Neil \\ \"x\"","lines":[{"item":"ไข่\tไก่","count":2},{"item":"","count":-1}],"state":"sent","paid":true,"total":0.1,"note":""}`)
	expect_ask(t, &first, "POST", "/orders", SMALL, 200, `{"id":2,"customer":"a","lines":[],"state":"open","paid":false,"total":0.0}`)
	expect_ask(t, &first, "POST", "/orders", SMALL, 200, `{"id":3,"customer":"a","lines":[],"state":"open","paid":false,"total":0.0}`)
	expect_ask(t, &first, "DELETE", "/orders/3", "", 204, "")
	expect_ask(t, &first, "POST", "/refused", "", 409, `{"error":"Conflict","message":"never"}`)
	state := state_of(&first)
	close(&first)

	testing.expect_value(t, tell(t, &admin, `select customer, lines->0->>'count', state, paid, total from "order" where id = 1`), `สมชาย O'Neil \ "x" 2 sent t 0.1`)
	// No value is not the same as an empty text.
	testing.expect_value(t, tell(t, &admin, `select string_agg(coalesce('[' || note || ']', 'none'), ' ' order by id) from "order"`), "[] none")

	// Ids 3 and 4 are spent, though the tables no longer show them.
	second: App
	expect_open(t, &second, routes[:], url)
	testing.expect_value(t, state_of(&second), state)
	expect_ask(t, &second, "POST", "/orders", SMALL, 200, `{"id":5,"customer":"a","lines":[],"state":"open","paid":false,"total":0.0}`)
	close(&second)
}

@(test)
postgres_admits_one_app :: proc(t: ^testing.T) {
	admin: Database
	url, ok := schema_for(t, "admits", &admin)
	if !ok {return}
	defer disconnect(&admin)
	routes := order_routes()

	first: App
	expect_open(t, &first, routes[:], url)
	second: App
	{
		context.allocator = context.temp_allocator
		testing.expect_value(t, open(&second, routes[:], url), "another app is using this database")
		disconnect(&second.database)
	}
	close(&first)

	third: App
	expect_open(t, &third, routes[:], url)
	close(&third)
}

@(test)
postgres_refusal_changes_nothing :: proc(t: ^testing.T) {
	admin: Database
	url, ok := schema_for(t, "refusal", &admin)
	if !ok {return}
	defer disconnect(&admin)
	routes := order_routes()
	app: App
	expect_open(t, &app, routes[:], url)
	defer close(&app)
	expect_ask(t, &app, "POST", "/orders", SMALL, 200, `{"id":1,"customer":"a","lines":[],"state":"open","paid":false,"total":0.0}`)

	state := state_of(&app)
	tell(t, &admin, `alter table "order" add constraint no_b check (customer <> 'b')`)
	expect_ask(t, &app, "POST", "/orders", `{"customer":"b","lines":[],"state":"open","paid":false,"total":0}`, 503, `{"error":"Unavailable","message":"the database refused the change"}`)
	testing.expect_value(t, state_of(&app), state)
	testing.expect_value(t, tell(t, &admin, `select count(*), (select count(*) from vow_journal) from "order"`), "1 1")

	expect_ask(t, &app, "POST", "/orders", SMALL, 200, `{"id":2,"customer":"a","lines":[],"state":"open","paid":false,"total":0.0}`)
}

@(test)
postgres_lost_connection :: proc(t: ^testing.T) {
	admin: Database
	url, ok := schema_for(t, "lost", &admin)
	if !ok {return}
	defer disconnect(&admin)
	routes := order_routes()
	app: App
	expect_open(t, &app, routes[:], url)
	defer close(&app)
	expect_ask(t, &app, "POST", "/orders", SMALL, 200, `{"id":1,"customer":"a","lines":[],"state":"open","paid":false,"total":0.0}`)

	// The worst case is a commit whose answer got lost: the tables hold a row that memory never saw.
	// The next id must not be the id of that row.
	tell(t, &admin, `
		insert into "order" values (2, 'committed, answer lost', '[]', 'open', false, 0);
		select pg_terminate_backend(pid) from pg_locks where locktype = 'advisory' and granted and objid = (hashtextextended('vow lost', 0) & 4294967295)::bigint::oid`)

	expect_ask(t, &app, "POST", "/orders", SMALL, 503, `{"error":"Unavailable","message":"the database did not answer, so the change may not be saved"}`)
	status, _ := ask(&app, "GET", "/orders")
	testing.expect_value(t, status, 200)

	expect_ask(t, &app, "POST", "/orders", SMALL, 200, `{"id":3,"customer":"a","lines":[],"state":"open","paid":false,"total":0.0}`)
	_, orders := ask(&app, "GET", "/orders")
	testing.expect(t, strings.contains(orders, "committed, answer lost"), orders)
	testing.expect_value(t, tell(t, &admin, `select count(*) from "order"`), "3")
}

@(test)
postgres_does_not_hold_up_readers :: proc(t: ^testing.T) {
	admin: Database
	url, ok := schema_for(t, "readers", &admin)
	if !ok {return}
	defer disconnect(&admin)
	routes := order_routes()
	app: App
	expect_open(t, &app, routes[:], url)
	defer close(&app)

	tell(t, &admin, `begin; lock table "order" in access exclusive mode`)
	writer := thread.create_and_start_with_poly_data(&app, proc(app: ^App) {
		ask(app, "POST", "/orders", SMALL)
	})
	time.sleep(50 * time.Millisecond)
	start := time.tick_now()
	for _ in 0 ..< 100 {
		expect_ask(t, &app, "GET", "/orders", "", 200, "[]")
	}
	testing.expect(t, time.tick_since(start) < 200 * time.Millisecond, "a read waited for a write that waits for the database")

	tell(t, &admin, "commit")
	thread.join(writer)
	thread.destroy(writer)
	expect_ask(t, &app, "GET", "/orders", "", 200, `[{"id":1,"customer":"a","lines":[],"state":"open","paid":false,"total":0.0}]`)
}

@(test)
postgres_survives_many_writers :: proc(t: ^testing.T) {
	admin: Database
	url, ok := schema_for(t, "writers", &admin)
	if !ok {return}
	defer disconnect(&admin)
	routes := order_routes()
	app: App
	expect_open(t, &app, routes[:], url)

	workers: [8]^thread.Thread
	for &worker in workers {
		worker = thread.create_and_start_with_poly_data(&app, proc(app: ^App) {
			for i in 0 ..< 40 {
				ask(app, "POST", "/orders", `{"customer":"n","lines":[{"item":"x","count":1}],"state":"open","paid":false,"total":1}`)
				ask(app, "GET", "/orders")
				ask(app, "DELETE", fmt.tprintf("/orders/%d", i * 3))
			}
			free_all(context.temp_allocator)
		})
	}
	for worker in workers {
		thread.join(worker)
		thread.destroy(worker)
	}
	state := state_of(&app)
	close(&app)

	again: App
	expect_open(t, &again, routes[:], url)
	testing.expect_value(t, state_of(&again), state)
	testing.expect_value(t, rows_of(&again, Order).next, 8 * 40 + 1)
	close(&again)
}

@(test)
postgres_journal_replays :: proc(t: ^testing.T) {
	admin: Database
	url, ok := schema_for(t, "replays", &admin)
	if !ok {return}
	defer disconnect(&admin)
	routes := order_routes()
	app: App
	expect_open(t, &app, routes[:], url)
	ask(&app, "POST", "/orders", `{"customer":"tab\tand\nline","lines":[{"item":"x","count":1}],"state":"open","paid":false,"total":1}`)
	ask(&app, "GET", "/orders")
	ask(&app, "POST", "/refused")
	ask(&app, "DELETE", "/orders/1")
	ask(&app, "GET", "/broken")
	close(&app)

	// Reads stay out of the database, except the one that failed.
	testing.expect_value(t, tell(t, &admin, "select string_agg(split_part(line, E'\\t', 1) || ' ' || split_part(line, E'\\t', 4), ', ' order by n) from vow_journal"), "POST /orders 200, POST /refused 409, DELETE /orders/:id 204, GET /broken 500")

	dir, _ := os.temp_directory(context.temp_allocator)
	path := fmt.tprintf("%s/vow_test_%d_replays", dir, os.get_pid())
	defer os.remove(path)
	lines := tell(t, &admin, "select string_agg(line || E'\\n', '' order by n) from vow_journal where line not like 'GET%'")
	testing.expect_value(t, os.write_entire_file(path, lines), nil)

	replayed: App
	expect_open(t, &replayed, routes[:], "")
	context.allocator = context.temp_allocator
	testing.expect_value(t, replay(&replayed, path), 0)
	close(&replayed)
}

@(test)
postgres_follows_the_row_type :: proc(t: ^testing.T) {
	admin: Database
	url, ok := schema_for(t, "follows", &admin)
	if !ok {return}
	defer disconnect(&admin)
	{
		Thing :: struct {id: Id, name: string}
		list :: proc(things: Table(Thing)) -> []Thing {return all(things)}
		app: App
		routes := []Route{route("GET /things", list)}
		expect_open(t, &app, routes, url)
		close(&app)
		tell(t, &admin, `insert into thing values (7, 'old')`)
	}
	{
		// New optional fields become columns, and a field that turns optional loosens its column.
		Thing :: struct {id: Id, name: Maybe(string), tags: Maybe([]string), state: Maybe(State), weight: Maybe(f64)}
		list :: proc(things: Table(Thing)) -> []Thing {return all(things)}
		app: App
		routes := []Route{route("GET /things", list)}
		expect_open(t, &app, routes, url)
		expect_ask(t, &app, "GET", "/things", "", 200, `[{"id":7,"name":"old"}]`)
		close(&app)
		tell(t, &admin, `insert into thing values (8, null, '["x"]', 'sent', 0.5)`)
	}
	{
		Thing :: struct {id: Id, name: Maybe(string), tags: Maybe([]string), state: Maybe(State), weight: Maybe(f64)}
		list :: proc(things: Table(Thing)) -> []Thing {return all(things)}
		app: App
		routes := []Route{route("GET /things", list)}
		expect_open(t, &app, routes, url)
		expect_ask(t, &app, "GET", "/things", "", 200, `[{"id":7,"name":"old"},{"id":8,"tags":["x"],"state":"sent","weight":0.5}]`)
		close(&app)
	}

	context.allocator = context.temp_allocator
	expect_refused :: proc(t: ^testing.T, url: string, list: $H, problem: string, loc := #caller_location) {
		app: App
		routes := []Route{route("GET /things", list)}
		testing.expect_value(t, open(&app, routes, url), problem, loc)
		disconnect(&app.database)
	}
	{
		// A field that is gone may have left data behind.
		Thing :: struct {id: Id, title: Maybe(string), tags: Maybe([]string), state: Maybe(State), weight: Maybe(f64)}
		list :: proc(things: Table(Thing)) -> []Thing {return all(things)}
		expect_refused(t, url, list, `table "thing" has a column name that Thing does not: rename or drop the column, or put the field back`)
	}
	{
		Thing :: struct {id: Id, name: Maybe(int), tags: Maybe([]string), state: Maybe(State), weight: Maybe(f64)}
		list :: proc(things: Table(Thing)) -> []Thing {return all(things)}
		expect_refused(t, url, list, `column name of table "thing" is text, but Maybe(int) needs bigint`)
	}
	{
		// The rows that are there have no value for these.
		Thing :: struct {id: Id, name: Maybe(string), tags: []string, state: Maybe(State), weight: Maybe(f64)}
		list :: proc(things: Table(Thing)) -> []Thing {return all(things)}
		expect_refused(t, url, list, `column tags of table "thing" may be empty, but []string needs a value: fill the empty rows and set the column to not null`)
	}
	{
		Thing :: struct {id: Id, name: Maybe(string), tags: Maybe([]string), state: Maybe(State), weight: Maybe(f64), size: i32}
		list :: proc(things: Table(Thing)) -> []Thing {return all(things)}
		expect_refused(t, url, list, `ERROR:  column "size" of relation "thing" contains null values. Make the new field a Maybe(T), or give the rows a value first`)
	}
	testing.expect_value(t, tell(t, &admin, "select string_agg(id || ' ' || coalesce(name, '-'), ', ' order by id) from thing"), "7 old, 8 -")
}
