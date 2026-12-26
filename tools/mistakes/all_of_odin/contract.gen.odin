// Not generated: this app only exists for the test of tools/mistakes. Its handlers use all of Odin that the
// lint allows, so every mistake is made at least once, and ./check sees whether each compiles.
package all_of_odin

import "../../../runik"

Kind :: enum {
	tea,
	milk,
	bread,
}

Item_Id :: distinct runik.Id

Item :: struct {
	id:    Item_Id,
	kind:  Kind,
	name:  string,
	count: i32,
	price: f64,
	until: Maybe(runik.Time),
	open:  bool,
}

Crate_Id :: distinct runik.Id

Crate :: struct {
	id:    Crate_Id,
	name:  string,
	label: Maybe(runik.Bytes),
}

Not_Found :: distinct runik.Failure(404)
Closed :: distinct runik.Failure(409)

Items :: #type proc(caps: ^Items_Caps, input: Items_Request) -> ([]Item, Items_Error)
Items_Caps :: struct {
	now:   runik.Time,
	items: runik.Cap(Item, Item_Id, {.Read, .Create, .Update, .Delete}, Items_Error),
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
	now: runik.Time,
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
	now:   runik.Time,
	items: runik.Cap(Item, Item_Id, {.Read}, Merge_Error),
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
	dice:  []int,
	pick:  string,
}
Merge_Error :: union {
	Not_Found,
	Closed,
}

Sum :: #type proc(caps: ^Sum_Caps, input: Sum_Request) -> Sum_Answer
Sum_Caps :: struct {
	now: runik.Time,
}
Sum_Request :: struct {
	count: int,
}
Sum_Answer :: struct {
	sum: int,
}

Cheap :: #type proc(caps: ^Cheap_Caps, input: Cheap_Request) -> []string
Cheap_Caps :: struct {
	now:   runik.Time,
	items: runik.Cap(Item, Item_Id, {.Read}, runik.No_Failure),
	sql:   runik.Sql({.Read}, runik.No_Failure),
}
Cheap_Request :: struct {
	below: f64,
	limit: i32,
}

Count :: #type proc(caps: ^Count_Caps, input: Count_Request) -> Count_Answer
Count_Caps :: struct {
	now:   runik.Time,
	items: runik.Cap(Item, Item_Id, {.Read}, runik.No_Failure),
	sql:   runik.Sql({.Read}, runik.No_Failure),
}
Count_Request :: struct {
	upto: i64,
}
Count_Answer :: struct {
	count: i64,
}

Crates :: #type proc(caps: ^Crates_Caps, input: Crates_Request) -> []Crate
Crates_Caps :: struct {
	now:    runik.Time,
	crates: runik.Cap(Crate, Crate_Id, {.Create}, runik.No_Failure),
}
Crates_Request :: struct {
	names: []string,
	label: Maybe(runik.Bytes),
}

// The steps around Count: one that some story notices, and one that none can.
Few :: #type proc(caps: ^Few_Caps, input: Count_Request) -> Few_Error
Few_Caps :: struct {
	now:       runik.Time,
	operation: string,
}
Few_Error :: union {
	Closed,
}

Told :: #type proc(caps: ^Told_Caps, input: Told_Request)
Told_Caps :: struct {
	now:       runik.Time,
	operation: string,
}
Told_Request :: struct {
	answer: Count_Answer `from:"answer"`,
}

contract :: proc(app: ^runik.App) {
	runik.table(app, "items", Item)
	runik.table(app, "crates", Crate)
	runik.step(app, "step few", Few, few)
	runik.step(app, "step told", Told, told)
	runik.route(app, "POST /items", Items, items)
	runik.route(app, "POST /numbers", Numbers, numbers)
	runik.route(app, "POST /merge", Merge, merge)
	runik.route(app, "GET /sum/:count", Sum, sum)
	runik.route(app, "GET /cheap", Cheap, cheap)
	runik.route(app, "POST /crates", Crates, crates)
	runik.route(app, "GET /count/:upto", Count, count, before = {"few"}, after = {"told"})
	runik.queries(app, #load_directory("queries"))
}

main :: proc() {
	runik.run(contract)
}

when ODIN_OS == .Freestanding {
	@(export)
	turn :: proc "c" () {
		runik.run(contract)
	}
}
