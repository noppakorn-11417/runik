// Generated from contract.tsp. Do not edit: change contract.tsp and run ./generate.
package hello

import "../runik"

Item_Id :: distinct runik.Id

Greeting :: struct {
	text: string,
	at:   runik.Time,
}

Total :: struct {
	sum:   i64,
	count: i32,
}

// The items on offer. They stand in data/dataset.json, and nobody writes them.
Item :: struct {
	id:       Item_Id,
	name:     string,
	category: string,
	price:    i32,
	quantity: i32,
	active:   bool,
	tags:     []string,
	rating:   Rating,
}

Rating :: struct {
	score: i32,
	count: i32,
}

// An item as it is offered: with its total for a number of each.
Offer :: struct {
	id:       Item_Id,
	name:     string,
	category: string,
	price:    i32,
	quantity: i32,
	active:   bool,
	tags:     []string,
	rating:   Rating,
	total:    i64,
}

Listing :: struct {
	items: []Offer,
	count: i32,
}

Too_Loud :: distinct runik.Failure(422)

// GET /hello
// Greets somebody, or the world. A name in capitals is too loud.
Hello_Greet :: #type proc(caps: ^Hello_Greet_Caps, input: Hello_Greet_Request) -> (Greeting, Hello_Greet_Error)
Hello_Greet_Caps :: struct {
	now: runik.Time,
}
Hello_Greet_Request :: struct {
	name: string `rule:"max=40" default:"world"`,
}
Hello_Greet_Error :: union {Too_Loud}

// POST /hello/sum
// Adds up what it is given.
Hello_Sum :: #type proc(caps: ^Hello_Sum_Caps, input: Hello_Sum_Request) -> Total
Hello_Sum_Caps :: struct {
	now: runik.Time,
}
Hello_Sum_Request :: struct {
	numbers: []i64 `rule:"max=100"`,
}

// GET /json/:count
// The first items, each with what `m` of it would cost.
Items_Items :: #type proc(caps: ^Items_Items_Caps, input: Items_Items_Request) -> Listing
Items_Items_Caps :: struct {
	now:     runik.Time,
	dataset: runik.Cap(Item, Item_Id, {.Read}, runik.No_Failure),
}
Items_Items_Request :: struct {
	count: i32 `rule:"min=0 max=1000"`,
	m:     i64 `default:"1"`,
}

contract :: proc(app: ^runik.App) {
	runik.data(app, "dataset", Item)
	runik.route(app, "GET /hello", Hello_Greet, hello_greet)
	runik.route(app, "POST /hello/sum", Hello_Sum, hello_sum)
	runik.route(app, "GET /json/:count", Items_Items, items_items)
	when ODIN_OS != .Freestanding {
		runik.data_rows(app, Item, #load("data/dataset.json", string))
		runik.web(app, "web", #load_directory("web"))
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
