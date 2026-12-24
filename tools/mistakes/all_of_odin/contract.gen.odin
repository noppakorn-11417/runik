// Not generated: this app only exists for the test of tools/mistakes. Its handlers use all of Odin that the
// lint allows, so every mistake is made at least once, and ./check sees whether each compiles.
package all_of_odin

import "../../../hetianxia"

Kind :: enum {
	tea,
	milk,
	bread,
}

Item_Id :: distinct hetianxia.Id

Item :: struct {
	id:    Item_Id,
	kind:  Kind,
	name:  string,
	count: i32,
	price: f64,
	until: Maybe(hetianxia.Time),
	open:  bool,
}

Not_Found :: distinct hetianxia.Failure(404)
Closed :: distinct hetianxia.Failure(409)

Items :: #type proc(caps: ^Items_Caps, input: Items_Request) -> ([]Item, Items_Error)
Items_Caps :: struct {
	now:   hetianxia.Time,
	items: hetianxia.Cap(Item, Item_Id, {.Read, .Create, .Update, .Delete}, Items_Error),
}
Items_Request :: struct {
	id:    Item_Id,
	kind:  Maybe(Kind),
	names: []string,
	limit: Maybe(i32),
	open:  Maybe(bool),
	after: Maybe(Item_Id),
}
Items_Error :: union {
	Not_Found,
	Closed,
}

Numbers :: #type proc(caps: ^Numbers_Caps, input: Numbers_Request) -> Numbers_Answer
Numbers_Caps :: struct {
	now: hetianxia.Time,
}
Numbers_Request :: struct {
	small:  i8,
	size:   u32,
	price:  f64,
	texts:  []string,
	matrix_: [][]i32 `json:"matrix"`,
}
Numbers_Answer :: struct {
	small:  i8,
	size:   u32,
	price:  f64,
	parsed: []int,
	sum:    i32,
	text:   string,
}

Merge :: #type proc(caps: ^Merge_Caps, input: Merge_Request) -> (Merge_Answer, Merge_Error)
Merge_Caps :: struct {
	now:   hetianxia.Time,
	items: hetianxia.Cap(Item, Item_Id, {.Read}, Merge_Error),
}
Merge_Request :: struct {
	id:     Item_Id,
	others: []Item_Id,
	notes:  []string,
	names:  []string,
}
Merge_Answer :: struct {
	name:  string,
	sums:  []int,
	notes: int,
	words: int,
}
Merge_Error :: union {
	Not_Found,
	Closed,
}

Sum :: #type proc(caps: ^Sum_Caps, input: Sum_Request) -> Sum_Answer
Sum_Caps :: struct {
	now: hetianxia.Time,
}
Sum_Request :: struct {
	count: int,
}
Sum_Answer :: struct {
	sum: int,
}

contract :: proc(app: ^hetianxia.App) {
	hetianxia.table(app, "items", Item)
	hetianxia.route(app, "POST /items", Items, items)
	hetianxia.route(app, "POST /numbers", Numbers, numbers)
	hetianxia.route(app, "POST /merge", Merge, merge)
	hetianxia.route(app, "GET /sum/:count", Sum, sum)
}

main :: proc() {
	hetianxia.run(contract)
}

when ODIN_OS == .Freestanding {
	@(export)
	turn :: proc "c" () {
		hetianxia.run(contract)
	}
}
