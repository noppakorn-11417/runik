// An app whose handler goes wrong in every way a handler can. It is built twice: as the module, and into
// the tests next to it, which ask for each way and see what is left of the app.
package sandbox_test

import "../../hetianxia"

Thing :: struct {
	id:   hetianxia.Id,
	name: string,
	tags: []string,
	size: Maybe(f64),
	last: Way,
}

Way :: enum {
	none,
	index,
	unwrap,
	divide,
	loop,
	find_forever,
	recurse,
	grow,
	write_forever,
	huge_answer,
	dangling,
	no_such_row,
	not_a_number,
	no_name,
	half_a_letter,
	zero_in_text,
	remember,
	much,
	litter,
	look,
}

Refused :: distinct hetianxia.Failure(409)

Go_Wrong :: #type proc(caps: ^Go_Wrong_Caps, input: Go_Wrong_Request) -> ([]Thing, Go_Wrong_Error)
Go_Wrong_Caps :: struct {
	now:    hetianxia.Time,
	things: hetianxia.Cap(Thing, hetianxia.Id, {.Read, .Create, .Update}, Go_Wrong_Error),
}
Go_Wrong_Request :: struct {
	way:    Way,
	number: int,
}
Go_Wrong_Error :: union {
	Refused,
}

List :: #type proc(caps: ^List_Caps) -> []Thing
List_Caps :: struct {
	things: hetianxia.Cap(Thing, hetianxia.Id, {.Read}, hetianxia.No_Failure),
}

contract :: proc(app: ^hetianxia.App) {
	hetianxia.table(app, "things", Thing)
	hetianxia.route(app, "GET /things", List, list)
	hetianxia.route(app, "POST /wrong", Go_Wrong, go_wrong)
	hetianxia.route(app, "POST /words", Use_Words, use_words)
}

when ODIN_OS == .Freestanding {
	@(export)
	turn :: proc "c" () {
		hetianxia.run(contract)
	}
}

list :: proc(caps: ^List_Caps) -> []Thing {
	return hetianxia.find(&caps.things)
}

remembered: int

go_wrong :: proc(caps: ^Go_Wrong_Caps, input: Go_Wrong_Request) -> (answer: []Thing, error: Go_Wrong_Error) {
	// This row is only there if the turn succeeds.
	thing := hetianxia.create(&caps.things, Thing{name = "written first"})
	things := make([]Thing, 1)

	switch input.way {
	case .none:
		things[0] = thing
	case .index:
		things[input.number] = thing
	case .unwrap:
		thing.size = 1 + thing.size.?
	case .divide:
		thing.size = f64(input.number / (input.number - input.number))
		things[0] = thing
	case .loop:
		for {
			remembered += 1
		}
	case .find_forever:
		for {
			remembered += len(hetianxia.find(&caps.things, "name", "nobody has this name"))
		}
	case .recurse:
		things[0].size = f64(recurse(input.number, {}))
	case .grow:
		list: [dynamic]int
		for {
			append(&list, len(list))
		}
	case .write_forever:
		for {
			thing.name = "written again"
			hetianxia.update(&caps.things, thing)
		}
	case .huge_answer:
		text := make([]byte, 1024 * 1024)
		for &c in text {
			c = 'a'
		}
		things = make([]Thing, 100)
		for &t in things {
			t.name = string(text)
		}
	case .dangling:
		things[0].tags = {"a", "b"}
	case .no_such_row:
		hetianxia.update(&caps.things, Thing{id = 999})
	case .not_a_number:
		zero := f64(input.number - input.number)
		things[0].size = zero / zero
	case .no_name:
		thing.last = Way(input.number * 100)
		hetianxia.update(&caps.things, thing)
	case .half_a_letter:
		thing.name = "ไข่"[:4]
		hetianxia.update(&caps.things, thing)
	case .zero_in_text:
		things[0].name = string(make([]byte, 2))
	case .remember:
		remembered += 1
		if remembered > 1 {
			return nil, Refused{"this is not the first time"}
		}
		things[0] = thing
	case .much:
		// Nothing is wrong with this one, but it uses more than half of the memory.
		_ = make([]byte, 9 * 1024 * 1024)
		things[0] = thing
	case .litter:
		// Leaves something in all the memory it gets, and deep in the stack.
		for &c in make([]byte, input.number) {
			c = 0xaa
		}
		things[0].size = f64(dig(200))
	case .look:
		// New memory is zero, whatever the turn before did.
		found := 0
		for c in make([]byte, input.number) {
			found += int(c)
		}
		things[0].size = f64(found)
	}
	return things, nil
}

@(private)
dig :: proc(depth: int) -> int {
	hole: [8]int
	hole[depth % 8] = -1
	return (dig(depth - 1) if depth > 0 else 0) + hole[(depth + 1) % 8] + 1
}

@(private)
recurse :: proc(depth: int, over: [8]int) -> int {
	mine := over
	mine[depth % 8] += 1
	return recurse(depth + 1, mine) + mine[0]
}
