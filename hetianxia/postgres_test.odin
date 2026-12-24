#+build !freestanding
package hetianxia

import "core:fmt"
import "core:os"
import "core:strings"
import "core:testing"
import "core:thread"
import "core:time"

// These tests need a real server. ./check sets HETIANXIA_TEST_DATABASE when the one of compose.yaml is up.
// Every test has a schema of its own, so they can run side by side.

// "order" is a keyword of SQL, and every kind of column appears once.
@(private = "file")
Order_Id :: distinct Id
@(private = "file")
Order :: struct {id: Order_Id, customer: string, lines: []Order_Line, state: State, paid: bool, total: f64, placed: Time, post_code: Maybe(string) `json:"postCode"`}
@(private = "file")
Order_Line :: struct {item: string, count: int}
@(private = "file")
State :: enum {open, sent}
@(private = "file")
New_Order :: struct {customer: string `rule:"min=1"`, lines: []Order_Line, state: State, paid: bool, total: f64, placed: Time, post_code: Maybe(string) `json:"postCode"`}
@(private = "file")
Order_Ref :: struct {id: Order_Id}
@(private = "file")
Orders :: struct {now: Time, orders: Cap(Order, Order_Id, {.Read, .Create, .Update, .Delete}, No_Failure)}
@(private = "file")
Orders_Read :: struct {now: Time, orders: Cap(Order, Order_Id, {.Read}, No_Failure)}
@(private = "file")
Never :: distinct Failure(409)

@(private = "file")
add_order :: proc(caps: ^Orders, input: New_Order) -> Order {
	return create(&caps.orders, Order{0, input.customer, input.lines, input.state, input.paid, input.total, input.placed, input.post_code})
}

@(private = "file")
list_orders :: proc(caps: ^Orders_Read) -> []Order {
	return find(&caps.orders)
}

@(private = "file")
drop_order :: proc(caps: ^Orders, input: Order_Ref) {
	drop(&caps.orders, input.id)
}

@(private = "file")
refuse_order :: proc(caps: ^Orders) -> union {Never} {
	create(&caps.orders, Order{customer = "nobody"})
	return Never{"never"}
}

// One turn that adds a row, changes it and drops another.
@(private = "file")
swap_order :: proc(caps: ^Orders, input: Order_Ref) -> Order {
	order := create(&caps.orders, Order{customer = "new"})
	order.paid = true
	update(&caps.orders, order)
	drop(&caps.orders, input.id)
	return order
}

@(private = "file")
break_read :: proc(caps: ^Orders_Read) -> []Order {
	broken := make([]Order, 1)
	broken[0].lines = {{"on the stack", 1}}
	return broken
}

@(private = "file")
order_contract :: proc(app: ^App) {
	table(app, "order", Order)
	route(app, "POST /orders", type_of(add_order), add_order)
	route(app, "GET /orders", type_of(list_orders), list_orders)
	route(app, "DELETE /orders/:id", type_of(drop_order), drop_order)
	route(app, "POST /refused", type_of(refuse_order), refuse_order)
	route(app, "POST /swap/:id", type_of(swap_order), swap_order)
	route(app, "GET /broken", type_of(break_read), break_read)
}

@(private = "file")
SMALL :: `{"customer":"a","lines":[],"state":"open","paid":false,"total":0,"placed":"1970-01-01T00:00:00Z"}`
@(private = "file")
SMALL_ROW :: `"customer":"a","lines":[],"state":"open","paid":false,"total":0.0,"placed":"1970-01-01T00:00:00.000Z"}`

// schema_for makes an empty schema and returns the URL of a database that uses it. `admin` is a second
// connection, to look at the tables from outside or to get in the way. It holds a lock until it closes, so
// a second ./check on this machine waits for its turn.
@(private = "file")
schema_for :: proc(t: ^testing.T, name: string, admin: ^Database) -> (url: string, ok: bool) {
	context.allocator = context.temp_allocator
	admin.url = os.get_env("HETIANXIA_TEST_DATABASE", context.allocator)
	if admin.url == "" {
		return
	}
	testing.expect_value(t, dial(admin), "") or_return
	tell(t, admin, fmt.aprintf("select pg_advisory_lock(hashtextextended('test %s', 0))", name))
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
expect_open :: proc(t: ^testing.T, app: ^App, url: string, contract := order_contract, loc := #caller_location) {
	when SANITIZED {
		context.allocator = store_allocator()
	}
	testing.expect_value(t, open(app, contract, url), "", loc)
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

@(test)
postgres_keeps_the_state :: proc(t: ^testing.T) {
	admin: Database
	url, ok := schema_for(t, "keeps", &admin)
	if !ok {return}
	defer disconnect(&admin)

	first: App
	expect_open(t, &first, url)
	expect_ask(t, &first, "POST", "/orders", `{"customer":"สมชาย O'Neil \\ \"x\"","lines":[{"item":"ไข่\tไก่","count":2},{"item":"","count":-1}],"state":"sent","paid":true,"total":0.1,"placed":"2026-12-23T09:00:00.123456Z","postCode":""}`, 200, `{"id":1,"customer":"สมชาย O'Neil \\ \"x\"","lines":[{"item":"ไข่\tไก่","count":2},{"item":"","count":-1}],"state":"sent","paid":true,"total":0.1,"placed":"2026-12-23T09:00:00.123456Z","postCode":""}`)
	expect_ask(t, &first, "POST", "/orders", SMALL, 200, `{"id":2,` + SMALL_ROW)
	expect_ask(t, &first, "POST", "/orders", SMALL, 200, `{"id":3,` + SMALL_ROW)
	expect_ask(t, &first, "DELETE", "/orders/3", "", 204, "")
	expect_ask(t, &first, "POST", "/refused", "", 409, `{"error":"never","message":"never"}`)
	expect_ask(t, &first, "POST", "/swap/2", "", 200, `{"id":4,"customer":"new","lines":[],"state":"open","paid":true,"total":0.0,"placed":"1970-01-01T00:00:00.000Z"}`)
	expect_ask(t, &first, "DELETE", "/orders/4", "", 204, "")
	state := dump_of(&first)
	close(&first)

	testing.expect_value(t, tell(t, &admin, `select customer, lines->0->>'count', state, paid, total, placed from "order" where id = 1`), `สมชาย O'Neil \ "x" 2 sent t 0.1 2026-12-23 09:00:00.123456+00`)
	// No value is not the same as an empty text.
	testing.expect_value(t, tell(t, &admin, `select "postCode" = '', (select count(*) from "order") from "order"`), "t 1")

	// Ids 2 to 4 are spent, though the tables no longer show them.
	second: App
	expect_open(t, &second, url)
	testing.expect_value(t, dump_of(&second), state)
	expect_ask(t, &second, "POST", "/orders", SMALL, 200, `{"id":5,` + SMALL_ROW)
	close(&second)
}

@(test)
postgres_admits_one_app :: proc(t: ^testing.T) {
	admin: Database
	url, ok := schema_for(t, "admits", &admin)
	if !ok {return}
	defer disconnect(&admin)

	first: App
	expect_open(t, &first, url)
	second: App
	{
		context.allocator = context.temp_allocator
		testing.expect_value(t, open(&second, order_contract, url), "another app is using this database")
		disconnect(&second.database)
	}
	close(&first)

	third: App
	expect_open(t, &third, url)
	close(&third)

	// The server frees the lock of an app a moment after the app has ended. Here that moment is long.
	tell(t, &admin, "select pg_advisory_lock(hashtextextended('hetianxia admits', 0))")
	freeing := thread.create_and_start_with_data(&admin, proc(admin: rawptr) {
		context.allocator = context.temp_allocator
		time.sleep(300 * time.Millisecond)
		sql((^Database)(admin), "select pg_advisory_unlock(hashtextextended('hetianxia admits', 0))")
	})
	defer thread.destroy(freeing)
	fourth: App
	expect_open(t, &fourth, url)
	close(&fourth)
}

@(test)
postgres_refusal_changes_nothing :: proc(t: ^testing.T) {
	admin: Database
	url, ok := schema_for(t, "refusal", &admin)
	if !ok {return}
	defer disconnect(&admin)
	app: App
	expect_open(t, &app, url)
	defer close(&app)
	expect_ask(t, &app, "POST", "/orders", SMALL, 200, `{"id":1,` + SMALL_ROW)

	state := dump_of(&app)
	tell(t, &admin, `alter table "order" add constraint no_b check (customer <> 'b')`)
	expect_ask(t, &app, "POST", "/orders", `{"customer":"b","lines":[],"state":"open","paid":false,"total":0,"placed":"1970-01-01T00:00:00Z"}`, 503, `{"error":"unavailable","message":"the database refused the change"}`)
	testing.expect_value(t, dump_of(&app), state)
	testing.expect_value(t, tell(t, &admin, `select count(*), (select count(*) from hetianxia_journal) from "order"`), "1 1")

	expect_ask(t, &app, "POST", "/orders", SMALL, 200, `{"id":2,` + SMALL_ROW)
}

@(test)
postgres_saves_turns_together :: proc(t: ^testing.T) {
	admin: Database
	url, ok := schema_for(t, "together", &admin)
	if !ok {return}
	defer disconnect(&admin)
	app: App
	expect_open(t, &app, url)
	defer close(&app)

	expect_all :: proc(t: ^testing.T, app: ^App, requests: [][2]string, statuses: []int, loc := #caller_location) {
		memory: Memory
		defer free_memory(&memory)
		context.allocator = allocator_of(&memory)
		asked := make([]Asked, len(requests))
		waiting := make([]^Asked, len(requests))
		for request, i in requests {
			method, _, target := strings.partition(request.x, " ")
			asked[i], _ = read_request(app, method, target, request.y)
			waiting[i] = &asked[i]
		}
		testing.expect_value(t, write_turns(app, waiting), len(requests), loc)
		for one, i in asked {
			testing.expect_value(t, one.out.status, statuses[i], loc)
		}
	}
	B :: `{"customer":"b","lines":[],"state":"open","paid":false,"total":0,"placed":"1970-01-01T00:00:00Z"}`

	// The fourth one changes and drops rows that the first ones only just made.
	expect_all(t, &app, {{"POST /orders", SMALL}, {"POST /refused", ""}, {"POST /orders", B}, {"POST /swap/1", ""}, {"POST /orders", SMALL}}, {200, 409, 200, 200, 200})
	testing.expect_value(t, tell(t, &admin, `select string_agg(id || customer, ' ' order by id), count(distinct xmin::text) from "order"`), "2b 3new 4a 1")
	testing.expect_value(t, tell(t, &admin, `select count(*), count(distinct xmin::text), min(xmin::text) = (select min(xmin::text) from "order") from hetianxia_journal`), "5 1 t")

	// Only the one that Postgres refuses fails, and the next one gets its id.
	tell(t, &admin, `alter table "order" add constraint no_b check (customer <> 'b') not valid`)
	expect_all(t, &app, {{"POST /orders", SMALL}, {"POST /orders", B}, {"POST /orders", SMALL}}, {200, 503, 200})
	testing.expect_value(t, tell(t, &admin, `select string_agg(id || customer, ' ' order by id) from "order"`), "2b 3new 4a 5a 6a")

	state := dump_of(&app)
	tell(t, &admin, `select pg_terminate_backend(pid) from pg_locks where locktype = 'advisory' and granted and objid = (hashtextextended('hetianxia together', 0) & 4294967295)::bigint::oid`)
	expect_all(t, &app, {{"POST /orders", SMALL}, {"DELETE /orders/2", ""}}, {503, 503})
	testing.expect_value(t, dump_of(&app), state)
	expect_all(t, &app, {{"DELETE /orders/2", ""}, {"POST /orders", SMALL}}, {204, 200})
	testing.expect_value(t, tell(t, &admin, `select string_agg(id || customer, ' ' order by id) from "order"`), "3new 4a 5a 6a 7a")
}

@(test)
postgres_lost_connection :: proc(t: ^testing.T) {
	admin: Database
	url, ok := schema_for(t, "lost", &admin)
	if !ok {return}
	defer disconnect(&admin)
	app: App
	expect_open(t, &app, url)
	defer close(&app)
	expect_ask(t, &app, "POST", "/orders", SMALL, 200, `{"id":1,` + SMALL_ROW)

	// The worst case is a commit whose answer got lost: the tables hold a row that memory never saw.
	// The next id must not be the id of that row.
	tell(t, &admin, `
		insert into "order" values (2, 'committed, answer lost', '[]', 'open', false, 0, 'epoch');
		select pg_terminate_backend(pid) from pg_locks where locktype = 'advisory' and granted and objid = (hashtextextended('hetianxia lost', 0) & 4294967295)::bigint::oid`)

	expect_ask(t, &app, "POST", "/orders", SMALL, 503, `{"error":"unavailable","message":"the database did not answer, so the change may not be saved"}`)
	status, _ := ask(&app, "GET", "/orders")
	testing.expect_value(t, status, 200)

	expect_ask(t, &app, "POST", "/orders", SMALL, 200, `{"id":3,` + SMALL_ROW)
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
	app: App
	expect_open(t, &app, url)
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
	expect_ask(t, &app, "GET", "/orders", "", 200, `[{"id":1,` + SMALL_ROW + `]`)
}

@(test)
postgres_survives_many_writers :: proc(t: ^testing.T) {
	admin: Database
	url, ok := schema_for(t, "writers", &admin)
	if !ok {return}
	defer disconnect(&admin)
	app: App
	expect_open(t, &app, url)

	workers: [8]^thread.Thread
	for &worker in workers {
		worker = thread.create_and_start_with_poly_data(&app, proc(app: ^App) {
			for i in 0 ..< 40 {
				ask(app, "POST", "/orders", `{"customer":"n","lines":[{"item":"x","count":1}],"state":"open","paid":false,"total":1,"placed":"1970-01-01T00:00:00Z"}`)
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
	state := dump_of(&app)
	close(&app)

	again: App
	expect_open(t, &again, url)
	testing.expect_value(t, dump_of(&again), state)
	testing.expect_value(t, rows_of(&again, Order).next, 8 * 40 + 1)
	close(&again)
}

@(test)
postgres_journal_replays :: proc(t: ^testing.T) {
	admin: Database
	url, ok := schema_for(t, "replays", &admin)
	if !ok {return}
	defer disconnect(&admin)
	app: App
	expect_open(t, &app, url)
	ask(&app, "POST", "/orders", `{"customer":"tab\tand\nline","lines":[{"item":"x","count":1}],"state":"open","paid":false,"total":1,"placed":"1970-01-01T00:00:00Z"}`)
	ask(&app, "GET", "/orders")
	ask(&app, "POST", "/refused")
	ask(&app, "DELETE", "/orders/1")
	ask(&app, "GET", "/broken")
	close(&app)

	// Reads stay out of the database, except the one that failed.
	testing.expect_value(t, tell(t, &admin, "select string_agg(split_part(line, E'\\t', 3) || ' ' || split_part(line, E'\\t', 5), ', ' order by n) from hetianxia_journal"), "POST /orders 200, POST /refused 409, DELETE /orders/:id 204, GET /broken 500")

	context.allocator = context.temp_allocator
	lines := tell(t, &admin, "select string_agg(line, E'\\n' order by n) from hetianxia_journal where line not like '%GET /broken%'")
	testing.expect_value(t, replay(order_contract, "hetianxia_journal", lines), 0)
}

@(test)
postgres_follows_the_row_type :: proc(t: ^testing.T) {
	admin: Database
	url, ok := schema_for(t, "follows", &admin)
	if !ok {return}
	defer disconnect(&admin)
	things :: proc($Thing: typeid) -> proc(app: ^App) {
		return proc(app: ^App) {
			table(app, "thing", Thing)
		}
	}
	{
		Thing :: struct {id: Id, name: string}
		app: App
		expect_open(t, &app, url, things(Thing))
		close(&app)
		tell(t, &admin, `insert into thing values (7, 'old')`)
	}
	{
		// New optional fields become columns, and a field that turns optional loosens its column.
		Thing :: struct {id: Id, name: Maybe(string), tags: Maybe([]string), state: Maybe(State), at: Maybe(Time)}
		app: App
		expect_open(t, &app, url, things(Thing))
		testing.expect_value(t, dump_of(&app), "thing next=8\n  {\"id\":7,\"name\":\"old\"}\n")
		close(&app)
		tell(t, &admin, `insert into thing values (8, null, '["x"]', 'sent', '2026-12-23 16:00:00.5+07')`)

		again: App
		expect_open(t, &again, url, things(Thing))
		testing.expect_value(t, dump_of(&again), "thing next=9\n  {\"id\":7,\"name\":\"old\"}\n  {\"id\":8,\"tags\":[\"x\"],\"state\":\"sent\",\"at\":\"2026-12-23T09:00:00.500Z\"}\n")
		close(&again)
	}

	context.allocator = context.temp_allocator
	expect_refused :: proc(t: ^testing.T, url: string, contract: proc(app: ^App), problem: string, loc := #caller_location) {
		app: App
		testing.expect_value(t, open(&app, contract, url), problem, loc)
		disconnect(&app.database)
	}
	{
		// A field that is gone may have left data behind.
		Thing :: struct {id: Id, title: Maybe(string), tags: Maybe([]string), state: Maybe(State), at: Maybe(Time)}
		expect_refused(t, url, things(Thing), `table "thing" has a column name that Thing does not: rename or drop the column, or put the field back`)
	}
	{
		Thing :: struct {id: Id, name: Maybe(int), tags: Maybe([]string), state: Maybe(State), at: Maybe(Time)}
		expect_refused(t, url, things(Thing), `column name of table "thing" is text, but Maybe(int) needs bigint`)
	}
	{
		// The rows that are there have no value for these.
		Thing :: struct {id: Id, name: Maybe(string), tags: []string, state: Maybe(State), at: Maybe(Time)}
		expect_refused(t, url, things(Thing), `column tags of table "thing" may be empty, but []string needs a value: fill the empty rows and set the column to not null`)
	}
	{
		Thing :: struct {id: Id, name: Maybe(string), tags: Maybe([]string), state: Maybe(State), at: Maybe(Time), size: i32}
		expect_refused(t, url, things(Thing), `ERROR:  column "size" of relation "thing" contains null values. Make the new field a Maybe(T), or give the rows a value first`)
	}
	testing.expect_value(t, tell(t, &admin, "select string_agg(id || ' ' || coalesce(name, '-'), ', ' order by id) from thing"), "7 old, 8 -")
}
