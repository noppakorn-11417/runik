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

contract :: proc(app: ^runik.App) {
	runik.pages(app, #load_directory("pages"))
	runik.table(app, "items", Item)
	runik.table(app, "fortune", Fortune)
	runik.route(app, "GET /async-db", Arena_Items, arena_items)
	runik.route(app, "GET /fortunes", Arena_Fortunes, arena_fortunes, page = "pages/fortunes.html")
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
