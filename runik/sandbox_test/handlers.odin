// An app whose handler goes wrong in every way a handler can. It is built twice: as the module, and into
// the tests next to it, which ask for each way and see what is left of the app.
package sandbox_test

import "../../runik"
import "core:fmt"
import "core:log"
import "core:math/rand"
import "core:slice"

Thing :: struct {
	id:   runik.Id,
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
	work_between_questions,
	write_many,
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
	deep,
	constants,
}

Refused :: distinct runik.Failure(409)

Go_Wrong :: #type proc(caps: ^Go_Wrong_Caps, input: Go_Wrong_Request) -> ([]Thing, Go_Wrong_Error)
Go_Wrong_Caps :: struct {
	now:    runik.Time,
	things: runik.Cap(Thing, runik.Id, {.Read, .Create, .Update}, Go_Wrong_Error),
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
	things: runik.Cap(Thing, runik.Id, {.Read}, runik.No_Failure),
}

// The adapter of these tests answers all SQL alike, see rows.odin.
ECHO :: "every value that is a row"

Echo_Sql :: #type proc(caps: ^Echo_Sql_Caps, input: Thing) -> []Thing
Echo_Sql_Caps :: struct {
	now:    runik.Time,
	things: runik.Cap(Thing, runik.Id, {.Read, .Update}, runik.No_Failure),
	sql:    runik.Sql({.Read, .Update}, runik.No_Failure),
}

Throw :: #type proc(caps: ^Throw_Caps) -> Throws
Throw_Caps :: struct {
	now:    runik.Time,
	things: runik.Cap(Thing, runik.Id, {.Create}, runik.No_Failure),
}
Throws :: struct {
	before: int,
	after:  int,
}

Pause :: #type proc(caps: ^Pause_Caps, input: Pause_Request) -> Thing
Pause_Caps :: struct {
	now:    runik.Time,
	wait:   runik.Wait,
	things: runik.Cap(Thing, runik.Id, {.Create}, runik.No_Failure),
}
Pause_Request :: struct {
	us:    i64,
	late:  bool, // it waits after it wrote a row
	says:  bool, // it writes a line before and after
}

Reorder :: #type proc(caps: ^Reorder_Caps, input: Reorder_Request) -> runik.Json
Reorder_Caps :: struct {
	now: runik.Time,
}
Reorder_Request :: struct {
	k:        i64,
	document: runik.Json,
}

Switch :: #type proc(caps: ^Switch_Caps, input: Switches) -> []Switches
Switch_Caps :: struct {
	now: runik.Time,
}
Switches :: struct {
	on:   []bool,
	lost: bool, // the list that comes back is on the stack of the handler
}

switch_back :: proc(caps: ^Switch_Caps, input: Switches) -> []Switches {
	rows := make([]Switches, 1)
	rows[0] = input
	if input.lost {
		rows[0].on = {true, false, true}
	}
	return rows
}

// Visitor is who calls GET /me, with everything in it that a token can hold.
Visitor :: struct {
	thing: runik.Id,
	name:  string,
	way:   Way,
	since: runik.Time,
	ratio: f64,
	known: bool,
	nick:  Maybe(string),
}

Say_Who :: #type proc(caps: ^Say_Who_Caps) -> []Visitor
Say_Who_Caps :: struct {
	caller: Visitor,
	now:    runik.Time,
	things: runik.Cap(Thing, runik.Id, {.Read}, runik.No_Failure),
}

// say_who asks for rows first, so that it starts again with its caller.
say_who :: proc(caps: ^Say_Who_Caps) -> []Visitor {
	before := caps.caller
	for thing in runik.find(&caps.things) {
		before.name = fmt.aprintf("%s %s", before.name, thing.name)
	}
	visitors := make([]Visitor, 2)
	visitors[0], visitors[1] = before, caps.caller
	return visitors
}

// look_again says who a visitor is by now. It asks for rows too, so what runs after it starts again with what it gave.
Look_Again_Caps :: struct {
	now:    runik.Time,
	things: runik.Cap(Thing, runik.Id, {.Read}, Look_Again_Error),
}
Look_Again_Request :: struct {
	name: string,
}
Look_Again_Error :: union {
	Refused,
}

look_again :: proc(caps: ^Look_Again_Caps, input: Look_Again_Request) -> (visitor: Visitor, err: Look_Again_Error) {
	found := len(runik.find(&caps.things))
	if input.name == "gone" {
		return {}, Refused{"logged out"}
	}
	return {name = fmt.aprintf("%s of %d", input.name, found), nick = "new"}, nil
}

// The three that run for POST /around: a step, the handler and another step. Each has one right that the others do not
// have, asks for rows, and writes a line. All of them change what they were given, which must not reach another one.
First_Caps :: struct {
	now:       runik.Time,
	operation: string,
	caller:    Visitor,
	things:    runik.Cap(Thing, runik.Id, {.Read}, First_Error),
}
First_Request :: struct {
	number: i64,
}
First_Error :: union {
	Refused,
}
Middle_Caps :: struct {
	now:    runik.Time,
	caller: Visitor,
	first:  Thing,
	things: runik.Cap(Thing, runik.Id, {.Create}, runik.No_Failure),
}
Around_Request :: struct {
	number: i64,
	words:  []string,
}
Last_Caps :: struct {
	now:       runik.Time,
	operation: string,
	things:    runik.Cap(Thing, runik.Id, {.Read, .Update}, Last_Error),
}
Last_Request :: struct {
	words:  []string,
	thing:  Thing `from:"answer"`,
	number: i64,
}
Last_Error :: union {
	Refused,
}

// The numbers that make a turn end early.
REFUSES_FIRST :: 1
REFUSES_LAST :: 2
CRASHES_LAST :: 3

first :: proc(caps: ^First_Caps, input: First_Request) -> (thing: Thing, err: First_Error) {
	found := len(runik.find(&caps.things))
	if input.number == REFUSES_FIRST {
		return {}, Refused{"the first step refuses"}
	}
	thing = {name = caps.caller.name, size = rand.float64(), tags = make([]string, 1)}
	thing.tags[0] = fmt.aprintf("of %d", found)
	log.infof("%s for %s, %v", caps.operation, caps.caller.name, thing.size)
	return
}

middle :: proc(caps: ^Middle_Caps, input: Around_Request) -> Thing {
	input.words[0] = "changed"
	thing := caps.first
	thing.name = fmt.aprintf("%s, %s, %d", thing.name, input.words[1], dig(int(input.number)))
	thing.id = runik.create(&caps.things, thing).id
	log.infof("%d words, %v", len(input.words), thing.size)
	return thing
}

last :: proc(caps: ^Last_Caps, input: Last_Request) -> Last_Error {
	log.infof("%s, %v, %v", caps.operation, input.words, input.thing.size)
	kept, _ := runik.read(&caps.things, input.thing.id)
	input.thing.tags[0] = "changed"
	kept.size, kept.tags = nil, input.words
	runik.update(&caps.things, kept)
	switch input.number {
	case REFUSES_LAST:
		return Refused{"the last step refuses"}
	case CRASHES_LAST:
		kept.name = input.words[input.number]
	}
	return nil
}

// spoil runs after reorder and turns around what it was given, which is no concern of the client.
Spoil_Caps :: struct {
	now: runik.Time,
}
Spoil_Request :: struct {
	document: runik.Json `from:"answer"`,
}

spoil :: proc(caps: ^Spoil_Caps, input: Spoil_Request) {
	reorder_lists(input.document, 0)
}

// keep_password makes a hash, looks whether two texts fit it, and keeps it as the name of a thing. It asks for rows on
// both sides of that, so it starts again with a hash that it has already.
Keep_Password_Caps :: struct {
	things:    runik.Cap(Thing, runik.Id, {.Read, .Create}, Keep_Password_Error),
	passwords: runik.Passwords(Keep_Password_Error),
}
Keep_Password_Request :: struct {
	text, guess: string,
	hashes:      int, // more of them, for nothing
}
Keep_Password_Error :: union {
	Refused,
}

keep_password :: proc(caps: ^Keep_Password_Caps, input: Keep_Password_Request) -> (kept: Thing, err: Keep_Password_Error) {
	found := len(runik.find(&caps.things))
	hash := runik.hash(&caps.passwords, input.text)
	for _ in 0 ..< input.hashes {
		log.info("the same" if runik.hash(&caps.passwords, input.text) == hash else "another")
	}
	runik.fits(&caps.passwords, hash, input.text, Refused{"its own password does not fit"}) or_return
	runik.fits(&caps.passwords, hash, input.guess, Refused{"wrong password"}) or_return
	kept = Thing{name = string(hash), tags = make([]string, 1)}
	kept.tags[0] = fmt.aprintf("of %d", found)
	return runik.create(&caps.things, kept), nil
}

// shout tells everybody who listens in a room something before and after it asks for the rows. So in the sandbox it tells
// it again each time that it starts. It changes what it has told, and nobody hears of that.
Shout :: struct {
	room:  i64,
	text:  string,
	thing: Maybe(Thing),
}
Shout_Caps :: struct {
	things: runik.Cap(Thing, runik.Id, {.Read}, runik.No_Failure),
	shout:  runik.Tell(Shout),
}
Shout_Request :: struct {
	room: i64,
	text: string,
}
Room_Caps :: struct {
	now: runik.Time,
}
Room_Request :: struct {
	room: i64,
}

shout :: proc(caps: ^Shout_Caps, input: Shout_Request) {
	runik.tell(&caps.shout, Shout{room = input.room, text = "soon"})
	for thing in runik.find(&caps.things) {
		thing := thing
		thing.tags = make([]string, 1)
		thing.tags[0] = "as it was"
		runik.tell(&caps.shout, Shout{input.room, input.text, thing})
		thing.tags[0] = "changed"
	}
	runik.tell(&caps.shout, Shout{room = input.room, text = fmt.aprint(len(runik.find(&caps.things)), "in all")})
}

listen :: proc(caps: ^Room_Caps, input: Room_Request) -> string {
	return "listen"
}

// These give back the header that they read, in each kind of answer that has one: with a list as the body, with a text, with
// all the other fields, and with nothing. They write a row and ask for all of them, so in the sandbox they start again.
Say_Caps :: struct {
	now:    runik.Time,
	things: runik.Cap(Thing, runik.Id, {.Read, .Create}, runik.No_Failure),
}
Say_Request :: struct {
	text: string `json:"x-text" from:"header"`,
	name: string,
}
Said_List :: struct {
	text:   string `json:"x-text" from:"header"`,
	at:     runik.Time `json:"last-modified" from:"header"`,
	things: []Thing `from:"body"`,
}
Said_Text :: struct {
	name: string `from:"body"`,
	text: Maybe(string) `json:"x-text" from:"header"`,
}
Said_Rest :: struct {
	name:  string,
	text:  string `json:"x-text" from:"header"`,
	count: int `json:"x-count" from:"header"`,
	names: []string,
}
Said_Nothing :: struct {
	text: string `json:"x-text" from:"header"`,
}

say_list :: proc(caps: ^Say_Caps, input: Say_Request) -> Said_List {
	runik.create(&caps.things, Thing{name = input.name})
	things := runik.find(&caps.things)
	return {fmt.aprintf("%s of %d", input.text, len(things)), caps.now, things}
}

say_text :: proc(caps: ^Say_Caps, input: Say_Request) -> Said_Text {
	runik.create(&caps.things, Thing{name = input.name})
	return {fmt.aprintf("%s of %d", input.name, len(runik.find(&caps.things))), input.text}
}

say_rest :: proc(caps: ^Say_Caps, input: Say_Request) -> (said: Said_Rest) {
	runik.create(&caps.things, Thing{name = input.name})
	things := runik.find(&caps.things)
	said = {name = input.name, text = fmt.aprintf("%s!", input.text), count = len(things), names = make([]string, len(things))}
	for thing, i in things {
		said.names[i] = thing.name
	}
	return
}

say_nothing :: proc(caps: ^Say_Caps, input: Say_Request) -> Said_Nothing {
	runik.create(&caps.things, Thing{name = input.name})
	return {fmt.aprintf("%s.", input.text)}
}

// A photo is a row with bytes in it, and a turn has no room for two of the largest.
Photo_Id :: distinct runik.Id
Photo :: struct {
	id:    Photo_Id,
	name:  string,
	data:  runik.Bytes,
	small: Maybe(runik.Bytes),
}
Photos_Caps :: struct {
	photos: runik.Cap(Photo, Photo_Id, {.Read, .Create}, Photos_Error),
}
Photos_Error :: union {
	Refused,
}
Keep_Photo_Request :: struct {
	name: string `from:"query"`,
	data: runik.Bytes `from:"body"`,
}
Photo_Kept :: struct {
	id:   Photo_Id,
	size: int,
}
Show_Photo_Request :: struct {
	id: Photo_Id,
}

keep_photo :: proc(caps: ^Photos_Caps, input: Keep_Photo_Request) -> Photo_Kept {
	photo := Photo{name = input.name, data = input.data}
	if len(input.data) > 0 {
		photo.small = runik.Bytes(input.data[:1])
	}
	kept := runik.create(&caps.photos, photo)
	return {kept.id, len(kept.data)}
}

show_photo :: proc(caps: ^Photos_Caps, input: Show_Photo_Request) -> (runik.Bytes, Photos_Error) {
	photo, err := runik.read(&caps.photos, input.id, Refused{"no such photo"})
	return photo.data, err
}

photos_named :: proc(caps: ^Photos_Caps, input: Look_Again_Request) -> []Photo {
	return runik.find(&caps.photos, "name", input.name)
}

// make_lots makes things and photos, with one question for all of each or with one for each of them. It asks before, between and
// after that, so in the sandbox it starts again with some of its rows made already.
Make_Lots_Caps :: struct {
	things: runik.Cap(Thing, runik.Id, {.Read, .Create, .Update}, runik.No_Failure),
	photos: runik.Cap(Photo, Photo_Id, {.Create}, runik.No_Failure),
}
Make_Lots_Request :: struct {
	count:      int,
	one_by_one: bool,
}
Lots :: struct {
	things: []Thing,
	photos: []Photo,
}

make_lots :: proc(caps: ^Make_Lots_Caps, input: Make_Lots_Request) -> (lots: Lots) {
	found := len(runik.find(&caps.things, limit = 10))
	lots = {make([]Thing, input.count), make([]Photo, input.count)}
	for &thing, i in lots.things {
		thing = {id = 99, name = fmt.aprintf("thing %d", input.count - i), last = .look if i == 1 else .none}
		if i % 2 == 0 {
			thing.size, thing.tags = f64(i), make([]string, 1)
			thing.tags[0] = fmt.aprintf("of %d", found)
		}
	}
	for &photo, i in lots.photos {
		photo.name = fmt.aprint(i)
		if i % 2 == 0 {
			photo.data, photo.small = make(runik.Bytes, 3), runik.Bytes{}
			photo.data[1], photo.data[2] = byte(i), 0xff
		}
	}
	if input.one_by_one {
		for &thing in lots.things {
			thing = runik.create(&caps.things, thing)
		}
		for &photo in lots.photos {
			photo = runik.create(&caps.photos, photo)
		}
	} else {
		runik.create_many(&caps.things, lots.things)
		runik.create_many(&caps.photos, lots.photos)
	}
	if input.count > 0 {
		last := lots.things[input.count - 1]
		last.name = "the last one"
		runik.update(&caps.things, last)
	}
	return
}

// bring makes a thing of each line that comes, and all_things gives them back. Between two pieces it keeps something of every
// kind. The query says what it wastes for each line: questions, work or memory.
New_Thing :: struct {
	name: string,
	tags: []string,
	size: Maybe(f64),
}
Brought :: struct {
	count:   int,
	tags:    [][]string, // of the last two
	largest: Maybe(f64),
	last:    New_Thing,
}
Bring_Caps :: struct {
	now:    runik.Time,
	so_far: Brought,
	things: runik.Cap(Thing, runik.Id, {.Read, .Create}, Go_Wrong_Error),
}
Bring_Request :: struct {
	questions: int `from:"query" default:"0"`,
	work:      int `from:"query" default:"0"`,
	memory:    int `from:"query" default:"0"`,
	lines:     []New_Thing `from:"stream"`,
}

bring :: proc(caps: ^Bring_Caps, input: Bring_Request) -> (brought: Brought, err: Go_Wrong_Error) {
	brought = caps.so_far
	things := make([]Thing, len(input.lines))
	tags := slice.clone_to_dynamic(brought.tags)
	for line, i in input.lines {
		if line.name == "refused" {
			return {}, Refused{"not this one"}
		}
		things[i] = {name = line.name, tags = line.tags, size = line.size}
		append(&tags, line.tags)
		if size, is_there := line.size.?; is_there {
			brought.largest = max(size, brought.largest.? or_else size)
		}
		brought.last = line
		wasted := make([]u8, max(input.memory, 1))
		for k in 0 ..< input.work {
			wasted[k % len(wasted)] ~= u8(k)
		}
		if input.work > 0 && wasted[0] == 1 {
			brought.count += 1000
		}
	}
	brought.tags = tags[max(0, len(tags) - 2):]
	brought.count += len(things)
	if input.questions == 0 {
		runik.create_many(&caps.things, things)
		return
	}
	for thing in things {
		made := runik.create(&caps.things, thing)
		for _ in 1 ..< input.questions {
			_ = runik.exists(&caps.things, made.id)
		}
	}
	return
}

All_Things_Caps :: struct {
	sent:   runik.Sent(Thing),
	things: runik.Cap(Thing, runik.Id, {.Read}, runik.No_Failure),
}
all_things :: proc(caps: ^All_Things_Caps) -> []Thing {
	return runik.find(&caps.things, after = caps.sent.last.id, limit = caps.sent.room)
}

All_Photos_Caps :: struct {
	sent:   runik.Sent(Photo),
	photos: runik.Cap(Photo, Photo_Id, {.Read}, runik.No_Failure),
}
all_photos :: proc(caps: ^All_Photos_Caps) -> []Photo {
	return runik.find(&caps.photos, after = caps.sent.last.id, limit = caps.sent.room)
}

contract :: proc(app: ^runik.App) {
	runik.token(app, Visitor, "30d")
	runik.table(app, "things", Thing)
	runik.table(app, "photos", Photo)
	runik.route(app, "GET /things", List, list)
	runik.route(app, "POST /wrong", Go_Wrong, go_wrong)
	runik.route(app, "POST /words", Use_Words, use_words)
	runik.route(app, "POST /sql", Echo_Sql, echo_sql)
	runik.route(app, "POST /throw", Throw, throw)
	runik.route(app, "POST /pause", Pause, pause)
	runik.route(app, "POST /json", Reorder, reorder)
	runik.route(app, "GET /me", Say_Who, say_who, takes = {.Bearer})
	runik.route(app, "POST /switches", Switch, switch_back)
	runik.step(app, "step lookAgain", type_of(look_again), look_again, every = "5m")
	runik.step(app, "step first", type_of(first), first)
	runik.step(app, "step last", type_of(last), last)
	runik.route(app, "POST /around", type_of(middle), middle, takes = {.Bearer}, before = {"first"}, after = {"last"})
	runik.step(app, "step spoil", type_of(spoil), spoil)
	runik.route(app, "POST /json/kept", Reorder, reorder, after = {"spoil"})
	runik.route(app, "POST /passwords", type_of(keep_password), keep_password)
	runik.route(app, "GET /rooms/:room", type_of(listen), listen, hears = {Shout})
	runik.route(app, "POST /rooms/:room", type_of(shout), shout)
	runik.route(app, "POST /say/list", type_of(say_list), say_list, status = 201)
	runik.route(app, "POST /say/text", type_of(say_text), say_text, content = "text/csv; charset=utf-8")
	runik.route(app, "POST /say/rest", type_of(say_rest), say_rest)
	runik.route(app, "POST /say/nothing", type_of(say_nothing), say_nothing, status = 202)
	runik.route(app, "POST /lots", type_of(make_lots), make_lots)
	runik.route(app, "POST /photos", type_of(keep_photo), keep_photo)
	runik.route(app, "GET /photos/:id", type_of(show_photo), show_photo)
	runik.route(app, "GET /photos", type_of(photos_named), photos_named)
	runik.route(app, "POST /things/bring", type_of(bring), bring, max_size = 1 << 30)
	runik.route(app, "GET /things/all", type_of(all_things), all_things)
	runik.route(app, "GET /all/photos", type_of(all_photos), all_photos)
	runik.queries(app, {{name = "echo.sql", data = transmute([]byte)string(ECHO)}})
}

// echo_sql gives SQL values of every kind, and returns the rows that come back.
echo_sql :: proc(caps: ^Echo_Sql_Caps, input: Thing) -> []Thing {
	counted := runik.execute(&caps.sql, ECHO, input, input.name, input.tags, input.size, input.last)
	found := runik.query(&caps.sql, ECHO, Thing, i64(counted), input)
	one: Thing
	one, _ = runik.query_one(&caps.sql, ECHO, Thing, nil, input)
	one.size = f64(counted)
	things := make([]Thing, len(found) + 1)
	copy(things, found)
	things[len(found)] = one
	return things
}

when ODIN_OS == .Freestanding {
	@(export)
	turn :: proc "c" () {
		runik.run(contract)
	}
}

list :: proc(caps: ^List_Caps) -> []Thing {
	return runik.find(&caps.things)
}

remembered: int

go_wrong :: proc(caps: ^Go_Wrong_Caps, input: Go_Wrong_Request) -> (answer: []Thing, error: Go_Wrong_Error) {
	// This row is only there if the turn succeeds.
	thing := runik.create(&caps.things, Thing{name = "written first"})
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
			remembered += len(runik.find(&caps.things, "name", "nobody has this name"))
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
			runik.update(&caps.things, thing)
		}
	case .work_between_questions:
		// No start of this one does much. All of them together do.
		for _ in 0 ..< input.number {
			for i in 0 ..< 50_000 {
				remembered ~= i * remembered + 1
			}
			remembered += len(runik.find(&caps.things, "name", "nobody has this name"))
		}
		things[0].size = f64(remembered)
	case .write_many:
		text := make([]byte, 20 * 1024)
		for &c in text {
			c = 'a'
		}
		thing.name = string(text)
		for i in 0 ..< input.number {
			thing.size = f64(i)
			runik.update(&caps.things, thing)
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
		runik.update(&caps.things, Thing{id = 999})
	case .not_a_number:
		zero := f64(input.number - input.number)
		things[0].size = zero / zero
	case .no_name:
		thing.last = Way(input.number * 100)
		runik.update(&caps.things, thing)
	case .half_a_letter:
		thing.name = "ไข่"[:4]
		runik.update(&caps.things, thing)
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
	case .deep:
		// So deep that it needs more stack than a turn starts with, and down there it asks a question.
		log.infof("goes %d deep", input.number)
		things[0] = thing
		things[0].size = f64(dig_and_ask(caps, input.number))
	case .constants:
		// What a handler gets of a constant is a copy. It may change that, and the constant stays.
		days := DAYS
		days[0] = "sun"
		slice.sort(days)
		things[0] = thing
		things[0].name = days[0]
		things[0].tags = slice.clone(DAYS)
	}
	return things, nil
}

@(private)
DAYS :: []string{"mon", "tue", "wed"}

@(private)
dig_and_ask :: proc(caps: ^Go_Wrong_Caps, depth: int) -> int {
	hole: [8]int
	hole[depth % 8] = depth
	if depth == 0 {
		return len(runik.find(&caps.things, "name", "nobody has this name"))
	}
	return dig_and_ask(caps, depth - 1) + hole[(depth + 3) % 8] + 1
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

// throw writes a line before every question and after the last, and takes a number before the first and after
// the last. In the sandbox it starts again after every question, and a row with another number in it would
// be another question.
throw :: proc(caps: ^Throw_Caps) -> (throws: Throws) {
	throws.before = rand.int_max(max(int))
	for i in 0 ..< 3 {
		log.infof("%d writes %d", throws.before, i)
		runik.create(&caps.things, Thing{name = fmt.aprint(throws.before)})
	}
	throws.after = rand.int_max(max(int))
	log.warnf("%d is done", throws.before)
	return
}

// pause lets time pass.
pause :: proc(caps: ^Pause_Caps, input: Pause_Request) -> Thing {
	if input.says {
		log.infof("waits %d", input.us)
	}
	if input.late {
		runik.create(&caps.things, Thing{name = "before the wait"})
	}
	runik.wait(&caps.wait, runik.Time(input.us))
	if input.says {
		log.infof("waited %d", input.us)
	}
	return {name = fmt.aprint(caps.now)}
}

// reorder turns every list of a document around, and then moves its last k elements to the front, as
// https://http-arena.com wants it: [a, b, c, d] becomes [a, d, c, b] for k = 1.
reorder :: proc(caps: ^Reorder_Caps, input: Reorder_Request) -> runik.Json {
	reorder_lists(input.document, int(input.k))
	return input.document
}

// Turning a list around and moving its last k to the front is the same as turning its first k around, and
// the rest.
reorder_lists :: proc(value: runik.Json, k: int) {
	switch v in value {
	case []runik.Json:
		if len(v) > 0 {
			slice.reverse(v[:k % len(v)])
			slice.reverse(v[k % len(v):])
		}
		for element in v {
			reorder_lists(element, k)
		}
	case []runik.Json_Member:
		for member in v {
			reorder_lists(member.value, k)
		}
	case bool, i64, f64, string:
	}
}
