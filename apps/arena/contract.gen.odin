// Generated from contract.tsp. Do not edit: change contract.tsp and run ./generate.
package arena

import "../../runik"

Item_Id :: distinct runik.Id
Fortune_Id :: distinct runik.Id
Offer_Id :: distinct runik.Id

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

// An item of data/dataset.json. The three there are examples: `serve --data <folder>` reads the real ones.
Offer :: struct {
	id:       Offer_Id,
	name:     string,
	category: string,
	price:    i32,
	quantity: i32,
	active:   bool,
	tags:     []string,
	rating:   Rating,
}

Priced :: struct {
	id:       Offer_Id,
	name:     string,
	category: string,
	price:    i32,
	quantity: i32,
	active:   bool,
	tags:     []string,
	rating:   Rating,
	// Its price, times how many there are, times m.
	total:    i64,
}

Prices :: struct {
	items: []Priced,
	count: i32,
}

// GET /baseline11
// The sum of two numbers.
Arena_Sum :: #type proc(caps: ^Arena_Sum_Caps, input: Arena_Sum_Request) -> i64
Arena_Sum_Caps :: struct {
	now: runik.Time,
}
Arena_Sum_Request :: struct {
	a: i64,
	b: i64,
}

// POST /baseline11
// The sum of two numbers and the one in the body.
Arena_Add :: #type proc(caps: ^Arena_Add_Caps, input: Arena_Add_Request) -> i64
Arena_Add_Caps :: struct {
	now: runik.Time,
}
Arena_Add_Request :: struct {
	a:      i64 `from:"query"`,
	b:      i64 `from:"query"`,
	number: i64 `from:"body"`,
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
Arena_Delay :: #type proc(caps: ^Arena_Delay_Caps, input: Arena_Delay_Request) -> i32
Arena_Delay_Caps :: struct {
	now:  runik.Time,
	wait: runik.Wait,
}
Arena_Delay_Request :: struct {
	ms: i32 `rule:"min=0 max=60000"`,
}

// GET /json/:count
// The first items of the dataset, and what they cost.
Arena_Prices :: #type proc(caps: ^Arena_Prices_Caps, input: Arena_Prices_Request) -> Prices
Arena_Prices_Caps :: struct {
	now:     runik.Time,
	dataset: runik.Cap(Offer, Offer_Id, {.Read}, runik.No_Failure),
}
Arena_Prices_Request :: struct {
	count: i32 `rule:"min=0 max=50"`,
	m:     i64,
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

// POST /echo
// Sends back what came.
Arena_Echo :: #type proc(caps: ^Arena_Echo_Caps, input: Arena_Echo_Request) -> runik.Bytes
Arena_Echo_Caps :: struct {
	now: runik.Time,
}
Arena_Echo_Request :: struct {
	data: runik.Bytes `from:"body"`,
}

// WS /ws
// Sends back every message, text as text and bytes as bytes.
Arena_Ws :: #type proc(caps: ^Arena_Ws_Caps, input: Arena_Ws_Request) -> runik.Bytes
Arena_Ws_Caps :: struct {
	now: runik.Time,
}
Arena_Ws_Request :: struct {
	message: runik.Bytes `from:"body"`,
}

// GET /spec
// A text that is always the same.
Spec_Hello :: #type proc(caps: ^Spec_Hello_Caps) -> string
Spec_Hello_Caps :: struct {
	now: runik.Time,
}

// POST /spec
// Sends back what came.
Spec_Echo :: #type proc(caps: ^Spec_Echo_Caps, input: Spec_Echo_Request) -> runik.Bytes
Spec_Echo_Caps :: struct {
	now: runik.Time,
}
Spec_Echo_Request :: struct {
	data: runik.Bytes `from:"body"`,
}

// GET /spec/headers
// Every header of the request, one on each line.
// It gets all headers of the request but those with a login, so no cache keeps its answer for anybody else.
Spec_Headers :: #type proc(caps: ^Spec_Headers_Caps, input: Spec_Headers_Request) -> string
Spec_Headers_Caps :: struct {
	now: runik.Time,
}
Spec_Headers_Request :: struct {
	fields: []runik.Header `from:"headers"`,
}

// POST /spec/headers
// The same for a request with a body, at which nobody looks.
// It gets all headers of the request but those with a login, so no cache keeps its answer for anybody else.
Spec_Headers_And_Body :: #type proc(caps: ^Spec_Headers_And_Body_Caps, input: Spec_Headers_And_Body_Request) -> string
Spec_Headers_And_Body_Caps :: struct {
	now: runik.Time,
}
Spec_Headers_And_Body_Request :: struct {
	fields: []runik.Header `from:"headers"`,
	data:   runik.Bytes `from:"body"`,
}

contract :: proc(app: ^runik.App) {
	runik.pages(app, #load_directory("pages"))
	runik.table(app, "items", Item)
	runik.table(app, "fortune", Fortune)
	runik.data(app, "dataset", Offer)
	runik.route(app, "GET /baseline11", Arena_Sum, arena_sum)
	runik.route(app, "POST /baseline11", Arena_Add, arena_add)
	runik.route(app, "GET /async-db", Arena_Items, arena_items)
	runik.route(app, "GET /fortunes", Arena_Fortunes, arena_fortunes, page = "pages/fortunes.html")
	runik.route(app, "GET /delay/:ms", Arena_Delay, arena_delay)
	runik.route(app, "GET /json/:count", Arena_Prices, arena_prices)
	runik.route(app, "POST /json", Arena_Reorder, arena_reorder)
	runik.route(app, "POST /echo", Arena_Echo, arena_echo)
	runik.route(app, "WS /ws", Arena_Ws, arena_ws)
	runik.route(app, "GET /spec", Spec_Hello, spec_hello)
	runik.route(app, "POST /spec", Spec_Echo, spec_echo)
	runik.route(app, "GET /spec/headers", Spec_Headers, spec_headers)
	runik.route(app, "POST /spec/headers", Spec_Headers_And_Body, spec_headers_and_body)
	runik.queries(app, #load_directory("queries"))
	when ODIN_OS != .Freestanding {
		runik.data_rows(app, Offer, #load("data/dataset.json", string))
	}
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
