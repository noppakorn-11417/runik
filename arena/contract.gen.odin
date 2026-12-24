// Generated from contract.tsp. Do not edit: change contract.tsp and run ./generate.
package arena

import "../runik"

Item_Id :: distinct runik.Id
Fortune_Id :: distinct runik.Id

Item :: struct {
	id:           Item_Id,
	name:         string,
	category:     string,
	price:        i32,
	quantity:     i32,
	active:       bool,
	tags:         []string,
	rating_score: i32,
	rating_count: i32,
}

Fortune :: struct {
	id:      Fortune_Id,
	message: string,
}

Rating :: struct {
	score: i32,
	count: i32,
}

// An item as a client gets it: what the table has in two columns is one thing here.
Item_View :: struct {
	id:       Item_Id,
	name:     string,
	category: string,
	price:    i32,
	quantity: i32,
	active:   bool,
	tags:     []string,
	rating:   Rating,
}

Items :: struct {
	items: []Item_View,
	count: i32,
}

Fortune_Page :: struct {
	fortunes: []Fortune,
}

Delayed :: struct {
	ms: i32,
}

// GET /async-db
// Items with a price from min to max. There are never more than 50, and never less than 1 is asked for.
Arena_Items :: #type proc(caps: ^Arena_Items_Caps, input: Arena_Items_Request) -> Items
Arena_Items_Caps :: struct {
	now:   runik.Time,
	items: runik.Cap(Item, Item_Id, {.Read}, runik.No_Failure),
	sql:   runik.Sql({.Read}, runik.No_Failure),
}
Arena_Items_Request :: struct {
	min:   i32 `default:"10"`,
	max:   i32 `default:"50"`,
	limit: i32 `default:"50"`,
}

// GET /fortunes
// All fortunes and one that is added here, sorted by their bytes, as a page.
Arena_Fortunes :: #type proc(caps: ^Arena_Fortunes_Caps) -> Fortune_Page
Arena_Fortunes_Caps :: struct {
	now:     runik.Time,
	fortune: runik.Cap(Fortune, Fortune_Id, {.Read}, runik.No_Failure),
	sql:     runik.Sql({.Read}, runik.No_Failure),
}

// GET /delay/:ms
// Answers with ms after that many milliseconds. Nobody waits on a thread meanwhile.
Arena_Delay :: #type proc(caps: ^Arena_Delay_Caps, input: Arena_Delay_Request) -> Delayed
Arena_Delay_Caps :: struct {
	now:  runik.Time,
	wait: runik.Wait,
}
Arena_Delay_Request :: struct {
	ms: i32 `rule:"min=0 max=60000"`,
}

// POST /json
// Any JSON, with every list in it turned around, and then its last k elements moved to the front: k = 1 makes
// [a, b, c, d] into [a, d, c, b].
Arena_Reorder :: #type proc(caps: ^Arena_Reorder_Caps, input: Arena_Reorder_Request) -> runik.Json
Arena_Reorder_Caps :: struct {
	now: runik.Time,
}
Arena_Reorder_Request :: struct {
	k:        i64 `from:"query" rule:"min=0"`,
	document: runik.Json `from:"body"`,
}

contract :: proc(app: ^runik.App) {
	runik.pages(app, #load_directory("pages"))
	runik.table(app, "items", Item)
	runik.table(app, "fortune", Fortune)
	runik.route(app, "GET /async-db", Arena_Items, arena_items)
	runik.route(app, "GET /fortunes", Arena_Fortunes, arena_fortunes, page = "pages/fortunes.html")
	runik.route(app, "GET /delay/:ms", Arena_Delay, arena_delay)
	runik.route(app, "POST /json", Arena_Reorder, arena_reorder)
	runik.queries(app, #load_directory("queries"))
}

main :: proc() {
	runik.run(contract)
}

// The sandbox starts here instead.
when ODIN_OS == .Freestanding {
	@(export)
	turn :: proc "c" () {
		runik.run(contract)
	}
}
