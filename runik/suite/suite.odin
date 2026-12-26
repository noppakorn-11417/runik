// The tests that every adapter has to pass. They know no database: the package of an adapter runs them from
// a test of its own, where the adapter is imported, and says where its database is.
//
// Everything goes through the line that the framework and an adapter share, turns on a contract. So an adapter
// that passes these keeps what the framework promises a handler, whatever is behind it.
package suite

import runik ".."
import "core:fmt"
import "core:nbio"
import "core:strings"
import "core:sync"
import "core:testing"
import "core:thread"
import "core:time"

// ---- a contract, as the emitter would write it

Thing_Id :: distinct runik.Id
Tag_Id :: distinct runik.Id
Kind :: enum {
	plain,
	fancy,
}
Part :: struct {
	name:  string,
	count: i64,
}
// "order" is a word of SQL, and every kind of field is here once.
Thing :: struct {
	id:     Thing_Id,
	name:   string,
	kind:   Kind,
	size:   i32,
	weight: f64,
	ready:  bool,
	made:   runik.Time,
	note:   Maybe(string),
	parts:  []Part,
	top:    Part,
	order:  string `json:"sortOrder"`,
}
Tag :: struct {
	id:    Tag_Id,
	name:  string,
	thing: Thing_Id,
}

Not_Found :: distinct runik.Failure(404)
Name_Taken :: distinct runik.Failure(409)
Too_Late :: distinct runik.Failure(409)

ALL :: runik.Rights{.Read, .Create, .Update, .Delete}
Things_Caps :: struct {
	now:    runik.Time,
	things: runik.Cap(Thing, Thing_Id, ALL, Things_Error),
}
Things_Error :: union {
	Not_Found,
	Too_Late,
}
Tags_Caps :: struct {
	now:  runik.Time,
	tags: runik.Cap(Tag, Tag_Id, ALL, runik.No_Failure),
}
Rename_Caps :: struct {
	now:  runik.Time,
	tags: runik.Cap(Tag, Tag_Id, {.Read, .Update}, runik.No_Failure),
}

By_Id :: struct {
	id: Thing_Id,
}
Find :: struct {
	kind:   Maybe(Kind),
	note:   Maybe(string),
	by:     string, // "", "kind" or "note"
	after:  Thing_Id,
	limit:  int,
	newest: bool,
}
Two_Tags :: struct {
	first, second: string,
}

things_create :: proc(caps: ^Things_Caps, input: Thing) -> Thing {
	return runik.create(&caps.things, input)
}
things_read :: proc(caps: ^Things_Caps, input: By_Id) -> (Thing, Things_Error) {
	return runik.read(&caps.things, input.id, Not_Found{"no such thing"})
}
things_update :: proc(caps: ^Things_Caps, input: Thing) -> (thing: Thing, err: Things_Error) {
	runik.exists(&caps.things, input.id, Not_Found{"no such thing"}) or_return
	runik.update(&caps.things, input)
	return runik.read(&caps.things, input.id, Not_Found{"it went away"})
}
things_drop :: proc(caps: ^Things_Caps, input: By_Id) {
	runik.drop(&caps.things, input.id)
}
things_find :: proc(caps: ^Things_Caps, input: Find) -> []Thing {
	switch input.by {
	case "kind":
		return runik.find(&caps.things, "kind", input.kind.? or_else .plain, after = input.after, limit = input.limit, newest = input.newest)
	case "note":
		return runik.find(&caps.things, "note", input.note, after = input.after, limit = input.limit, newest = input.newest)
	}
	return runik.find(&caps.things, after = input.after, limit = input.limit, newest = input.newest)
}
// things_spoil makes a thing and then fails, so nothing of it may stay.
things_spoil :: proc(caps: ^Things_Caps, input: Thing) -> (thing: Thing, err: Things_Error) {
	thing = runik.create(&caps.things, input)
	return {}, Too_Late{"made, and then it failed"}
}
// things_juggle writes in every way and reads it back in the same turn.
things_juggle :: proc(caps: ^Things_Caps) -> [][]Thing {
	views: [dynamic][]Thing
	first := runik.create(&caps.things, Thing{name = "one"})
	second := runik.create(&caps.things, Thing{name = "two"})
	append(&views, runik.find(&caps.things))
	second.name = "deux"
	runik.update(&caps.things, second)
	runik.drop(&caps.things, first.id)
	runik.drop(&caps.things, first.id)
	_, is_found := runik.read(&caps.things, first.id)
	if is_found || runik.exists(&caps.things, first.id) || !runik.exists(&caps.things, second.id) {
		return nil
	}
	append(&views, runik.find(&caps.things, newest = true))
	append(&views, runik.find(&caps.things, "name", "deux"))
	third := runik.create(&caps.things, Thing{name = "three"})
	runik.drop(&caps.things, third.id)
	append(&views, runik.find(&caps.things, after = second.id))
	return views[:]
}
// things_scribble changes what it read and what it wrote, which must not reach the database.
things_scribble :: proc(caps: ^Things_Caps) {
	for &thing in runik.find(&caps.things) {
		thing.name = "changed"
		for &part in thing.parts {
			part.name = "changed"
		}
	}
	parts := make([]Part, 1)
	parts[0].name = "kept"
	runik.create(&caps.things, Thing{name = "own", parts = parts})
	parts[0].name = "changed"
}
// things_update_missing updates a row that is not there, which is a fault of the handler.
things_update_missing :: proc(caps: ^Things_Caps) {
	runik.create(&caps.things, Thing{name = "before"})
	runik.update(&caps.things, Thing{id = 99, name = "lost"})
}
tags_create :: proc(caps: ^Tags_Caps, input: Tag) -> Tag {
	return runik.create(&caps.tags, input)
}
// tags_two makes two tags. When the second name is taken, the first must not stay either.
tags_two :: proc(caps: ^Tags_Caps, input: Two_Tags) -> []Tag {
	tags := make([]Tag, 2)
	tags[0] = runik.create(&caps.tags, Tag{name = input.first})
	tags[1] = runik.create(&caps.tags, Tag{name = input.second})
	return tags
}
// tags_rename gives the first tag another name. With a name that is taken that is the fault of the operation,
// because it has no failure for that.
tags_rename :: proc(caps: ^Rename_Caps, input: Tag) {
	tag, _ := runik.read(&caps.tags, 1001) // the first tag: the ids of the second table start there
	tag.name = input.name
	runik.update(&caps.tags, tag)
}

contract :: proc(app: ^runik.App) {
	runik.table(app, "things", Thing)
	runik.index(app, Thing, "kind", "size")
	runik.table(app, "tags", Tag)
	runik.unique(app, Tag, "name", Name_Taken)
	runik.index(app, Tag, "thing")
	runik.route(app, "POST /things", type_of(things_create), things_create)
	runik.route(app, "GET /things/:id", type_of(things_read), things_read)
	runik.route(app, "PUT /things/:id", type_of(things_update), things_update)
	runik.route(app, "DELETE /things/:id", type_of(things_drop), things_drop)
	runik.route(app, "POST /things/find", type_of(things_find), things_find)
	runik.route(app, "POST /things/spoil", type_of(things_spoil), things_spoil)
	runik.route(app, "POST /things/juggle", type_of(things_juggle), things_juggle)
	runik.route(app, "POST /things/scribble", type_of(things_scribble), things_scribble)
	runik.route(app, "POST /things/missing", type_of(things_update_missing), things_update_missing)
	runik.route(app, "POST /tags", type_of(tags_create), tags_create, taken = {Name_Taken})
	runik.route(app, "POST /tags/two", type_of(tags_two), tags_two, taken = {Name_Taken})
	runik.route(app, "PATCH /tags", type_of(tags_rename), tags_rename)
}

// ---- steps

// The handler that puts a tag on a thing has a step before it, which looks for the thing, and one after it, which
// keeps a trace. Each of the three has rights that no other one has.
Trace_Id :: distinct runik.Id
Trace :: struct {
	id:        Trace_Id,
	operation: string,
	name:      string,
	thing:     Thing_Id,
}
Traced :: distinct runik.Failure(409)

// Slip is what goes wrong in a turn with steps.
Slip :: enum {
	nothing,
	fails_late, // the step after the handler fails
	traced_twice, // and here with a value that has to be unique
	handler_takes, // the handler reads with the caps of the step before it
	step_takes, // the step after the handler writes with the caps of the handler
	handler_asks, // the same two with SQL
	step_asks,
}
Put_Tag :: struct {
	id:   Thing_Id,
	name: string,
	slip: Slip,
}
Guard_Caps :: struct {
	now:    runik.Time,
	things: runik.Cap(Thing, Thing_Id, {.Read}, Guard_Error),
	sql:    runik.Sql({.Read}, Guard_Error),
}
Guard_Error :: union {
	Not_Found,
}
Tagged_Caps :: struct {
	now:   runik.Time,
	guard: Thing,
	tags:  runik.Cap(Tag, Tag_Id, {.Read, .Create}, runik.No_Failure),
	sql:   runik.Sql({.Read, .Create}, runik.No_Failure),
}
Trace_Caps :: struct {
	now:       runik.Time,
	operation: string,
	traces:    runik.Cap(Trace, Trace_Id, {.Read, .Create}, Trace_Error),
	sql:       runik.Sql({.Read, .Create}, Trace_Error),
}
Trace_Error :: union {
	Too_Late,
}
Keep_Trace :: struct {
	slip: Slip,
	tag:  Tag `from:"answer"`,
}
Look_Caps :: struct {
	now:    runik.Time,
	guard:  Thing,
	things: runik.Cap(Thing, Thing_Id, {.Read}, runik.No_Failure),
}
Seen_Caps :: struct {
	now:       runik.Time,
	operation: string,
	traces:    runik.Cap(Trace, Trace_Id, {.Create}, runik.No_Failure),
}
Left_Caps :: struct {
	now:    runik.Time,
	tags:   runik.Cap(Tag, Tag_Id, {.Read}, runik.No_Failure),
	traces: runik.Cap(Trace, Trace_Id, {.Read}, runik.No_Failure),
	sql:    runik.Sql({.Read}, runik.No_Failure),
}
Left :: struct {
	tags, traces: i64,
}

THINGS_SQL :: "select count(*) from things"
TAGS_SQL :: "select count(*) from tags"
LEFT_SQL :: "select (select count(*) from tags) tags, (select count(*) from traces) traces"

// What a step and a handler leave behind for the one after them. Outside the sandbox nothing of the framework keeps
// them from that, so it is the database that has to say no.
@(private = "file", thread_local)
left_by_guard: ^Guard_Caps
@(private = "file", thread_local)
left_by_handler: ^Tagged_Caps

guard :: proc(caps: ^Guard_Caps, input: By_Id) -> (thing: Thing, err: Guard_Error) {
	left_by_guard = caps
	things := runik.query(&caps.sql, THINGS_SQL, i64)
	thing = runik.read(&caps.things, input.id, Not_Found{"no such thing"}) or_return
	thing.order = fmt.aprintf("one of %d", things[0])
	return
}
tagged :: proc(caps: ^Tagged_Caps, input: Put_Tag) -> Tag {
	left_by_handler = caps
	tag := runik.create(&caps.tags, Tag{name = input.name, thing = caps.guard.id})
	#partial switch input.slip {
	case .handler_takes:
		for thing in runik.find(&left_by_guard.things) {
			tag.name = thing.name
		}
	case .handler_asks:
		for things in runik.query(&caps.sql, THINGS_SQL, i64) {
			tag.name = fmt.aprint(things)
		}
	}
	return tag
}
trace :: proc(caps: ^Trace_Caps, input: Keep_Trace) -> Trace_Error {
	runik.create(&caps.traces, Trace{operation = caps.operation, name = input.tag.name, thing = input.tag.thing})
	#partial switch input.slip {
	case .fails_late:
		return Too_Late{"kept, and then the step failed"}
	case .traced_twice:
		runik.create(&caps.traces, Trace{name = input.tag.name})
	case .step_takes:
		runik.create(&left_by_handler.tags, Tag{name = "taken"})
	case .step_asks:
		runik.query(&caps.sql, TAGS_SQL, i64)
	}
	return nil
}
look :: proc(caps: ^Look_Caps, input: By_Id) -> []Thing {
	return runik.find(&caps.things, "name", caps.guard.name)
}
// seen keeps who looked at what. It returns something too, and nobody asks for that.
seen :: proc(caps: ^Seen_Caps, input: By_Id) -> Trace {
	return runik.create(&caps.traces, Trace{operation = caps.operation, name = fmt.aprintf("look %d", int(caps.now) % 1000), thing = input.id})
}
left :: proc(caps: ^Left_Caps) -> Left {
	return runik.query(&caps.sql, LEFT_SQL, Left)[0]
}

// Who is calling owns a thing, and their token says its name. When the token is old, a step reads what it is called now.
Owner :: struct {
	thing: Thing_Id,
	name:  string,
}
Owner_Caps :: struct {
	now:    runik.Time,
	things: runik.Cap(Thing, Thing_Id, {.Read}, Guard_Error),
}
Owned_By :: struct {
	thing: Thing_Id,
}
Mine_Caps :: struct {
	caller: Owner,
}
Mine_Tagged_Caps :: struct {
	caller: Owner,
	tags:   runik.Cap(Tag, Tag_Id, {.Create}, runik.No_Failure),
}

owner :: proc(caps: ^Owner_Caps, input: Owned_By) -> (owner: Owner, err: Guard_Error) {
	thing := runik.read(&caps.things, input.thing, Not_Found{"no such thing"}) or_return
	return {thing.id, thing.name}, nil
}
// mine asks the database nothing itself.
mine :: proc(caps: ^Mine_Caps) -> Owner {
	return caps.caller
}
mine_tagged :: proc(caps: ^Mine_Tagged_Caps) -> Tag {
	return runik.create(&caps.tags, Tag{name = caps.caller.name, thing = caps.caller.thing})
}

steps_contract :: proc(app: ^runik.App) {
	runik.token(app, Owner, "30d")
	runik.table(app, "things", Thing)
	runik.table(app, "tags", Tag)
	runik.unique(app, Tag, "name", Name_Taken)
	runik.table(app, "traces", Trace)
	runik.unique(app, Trace, "name", Traced)
	runik.step(app, "step guard", type_of(guard), guard)
	runik.step(app, "step trace", type_of(trace), trace, taken = {Traced})
	runik.step(app, "step seen", type_of(seen), seen, taken = {Traced})
	runik.route(app, "POST /things", type_of(things_create), things_create)
	runik.route(app, "POST /things/:id/tags", type_of(tagged), tagged, taken = {Name_Taken}, before = {"guard"}, after = {"trace"})
	runik.route(app, "GET /things/:id", type_of(look), look, before = {"guard"}, after = {"seen"})
	runik.route(app, "GET /left", type_of(left), left)
	runik.step(app, "step owner", type_of(owner), owner, every = "5m")
	runik.route(app, "GET /mine", type_of(mine), mine, takes = {.Bearer})
	runik.route(app, "POST /mine/tags", type_of(mine_tagged), mine_tagged, taken = {Name_Taken}, takes = {.Bearer})
	runik.queries(app, {
		{name = "things.sql", data = transmute([]byte)string(THINGS_SQL)},
		{name = "tags.sql", data = transmute([]byte)string(TAGS_SQL)},
		{name = "left.sql", data = transmute([]byte)string(LEFT_SQL)},
	})
}

// ---- passwords

// To log in, a handler reads who has the address, looks at the password, and keeps the login.
Person_Id :: distinct runik.Id
Person :: struct {
	id:       Person_Id,
	email:    string,
	password: runik.Password,
}
Address_Taken :: distinct runik.Failure(409)
Wrong_Password :: distinct runik.Failure(401)
With_Password :: struct {
	email, password: string,
}
Person_Name :: struct {
	id:    Person_Id,
	email: string,
}
Sign_Up_Caps :: struct {
	people:    runik.Cap(Person, Person_Id, {.Create}, runik.No_Failure),
	passwords: runik.Passwords(runik.No_Failure),
}
Log_In_Caps :: struct {
	people:    runik.Cap(Person, Person_Id, {.Read}, Log_In_Error),
	tags:      runik.Cap(Tag, Tag_Id, {.Create}, Log_In_Error),
	passwords: runik.Passwords(Log_In_Error),
}
Log_In_Error :: union {
	Wrong_Password,
}

sign_up :: proc(caps: ^Sign_Up_Caps, input: With_Password) -> Person_Name {
	person := runik.create(&caps.people, Person{email = input.email, password = runik.hash(&caps.passwords, input.password)})
	return {person.id, person.email}
}
log_in :: proc(caps: ^Log_In_Caps, input: With_Password) -> (who: Person_Name, err: Log_In_Error) {
	person: Person // stays empty when nobody has this address, and nothing fits an empty hash
	for found in runik.find(&caps.people, "email", input.email) {
		person = found
	}
	runik.fits(&caps.passwords, person.password, input.password, Wrong_Password{"wrong address or password"}) or_return
	runik.create(&caps.tags, Tag{name = person.email})
	return {person.id, person.email}, nil
}

passwords_contract :: proc(app: ^runik.App) {
	runik.table(app, "people", Person)
	runik.unique(app, Person, "email", Address_Taken)
	runik.table(app, "things", Thing)
	runik.table(app, "tags", Tag)
	runik.route(app, "POST /people", type_of(sign_up), sign_up, taken = {Address_Taken})
	runik.route(app, "POST /login", type_of(log_in), log_in)
	runik.route(app, "POST /things", type_of(things_create), things_create)
}

// ---- how the tests ask

Answer :: struct {
	status:   int,
	response: string,
	writes:   string,
	fault:    string,
}

// ask runs one turn and waits for it. Its handler runs in this program. With keep false what it changed is
// undone, as when a story says that it should have written something else.
ask :: proc(app: ^runik.App, pattern: string, input: any = nil, keep := true, caller: rawptr = nil, is_old := false) -> Answer {
	keep := keep
	t := new(runik.Turn)
	t^ = {
		app    = app,
		now    = 1_798_016_400_000_000,
		native = true,
		memory = context.allocator,
		input  = input.data,
		caller = caller,
		is_old = is_old,
		ctx    = &keep,
		judge = proc(t: ^runik.Turn) -> bool {
			return (^bool)(t.ctx)^
		},
	}
	for &r in app.routes {
		if r.pattern == pattern {
			t.route = &r
		}
	}
	fmt.assertf(t.route != nil, "no route %s", pattern)
	runik.play(t)
	// An answer of one value is text, and outside a store to try things in it has no JSON.
	return {t.out.status, t.out.page if t.out.content != "" else t.out.response, t.out.writes, t.out.fault}
}

show :: proc(a: Answer) -> string {
	if a.fault != "" {
		return fmt.aprintf("%d fault", a.status)
	}
	return fmt.aprintf("%d %s", a.status, a.response)
}

// ids lists the ids in an answer, in their order.
ids :: proc(a: Answer) -> string {
	b := strings.builder_make()
	fmt.sbprintf(&b, "%d", a.status)
	rest := a.response
	for {
		at := strings.index(rest, `{"id":`)
		if at < 0 {
			break
		}
		rest = rest[at + 6:]
		fmt.sbprintf(&b, " %s", rest[:strings.index_any(rest, ",}")])
	}
	return strings.to_string(b)
}

all :: proc(app: ^runik.App) -> string {
	return ids(ask(app, "POST /things/find", Find{limit = 100}))
}

// open_to_try opens the contract on a store to try things in, at `address`.
open_to_try :: proc(t: ^testing.T, app: ^runik.App, address: string, contract := contract, loc := #caller_location) -> bool {
	nbio.ensure_thread_event_loop()
	app.tries = true
	return testing.expect_value(t, runik.open(app, contract, address), "", loc)
}

// ---- the tests

// words: every word does what it says, and every kind of value goes in and comes out as it was.
words :: proc(t: ^testing.T, address: string) {
	context.allocator = context.temp_allocator
	app: runik.App
	if !open_to_try(t, &app, address) {
		return
	}
	defer runik.close(&app)

	tea := Thing{name = `ชาเขียว "matcha" \ 'tea'`, kind = .fancy, size = -7, weight = 0.1, ready = true, made = 1_798_016_404_123_456, note = "two\nlines", parts = {{"leaf", 3}, {"ใบ", 1}}, top = {"lid", 1}, order = "first"}
	TEA :: `{"id":1,"name":"ชาเขียว \"matcha\" \\ 'tea'","kind":"fancy","size":-7,"weight":0.1,"ready":true,"made":"2026-12-23T09:00:04.123456Z","note":"two\nlines","parts":[{"name":"leaf","count":3},{"name":"ใบ","count":1}],"top":{"name":"lid","count":1},"sortOrder":"first"}`
	made := ask(&app, "POST /things", tea)
	testing.expect_value(t, show(made), "200 " + TEA)
	testing.expect_value(t, made.writes, `[["put","things",` + TEA + `]]`)
	testing.expect_value(t, show(ask(&app, "GET /things/:id", By_Id{1})), "200 " + TEA)
	testing.expect_value(t, show(ask(&app, "GET /things/:id", By_Id{9})), `404 {"error":"not_found","message":"no such thing"}`)
	testing.expect_value(t, ask(&app, "GET /things/:id", By_Id{1}).writes, "")

	// An empty text is no missing text.
	plain := Thing{name = "cup", size = 2, note = ""}
	testing.expect_value(t, show(ask(&app, "POST /things", plain)), `200 {"id":2,"name":"cup","kind":"plain","size":2,"weight":0.0,"ready":false,"made":"1970-01-01T00:00:00.000Z","note":"","parts":[],"top":{"name":"","count":0},"sortOrder":""}`)
	ask(&app, "POST /things", Thing{name = "pot", kind = .fancy, size = 5, note = "big"})
	ask(&app, "POST /things", Thing{name = "jar", size = 1})

	testing.expect_value(t, all(&app), "200 1 2 3 4")
	testing.expect_value(t, ids(ask(&app, "POST /things/find", Find{by = "kind", kind = .fancy, limit = 100})), "200 1 3")
	testing.expect_value(t, ids(ask(&app, "POST /things/find", Find{by = "note", limit = 100})), "200 4")
	testing.expect_value(t, ids(ask(&app, "POST /things/find", Find{by = "note", note = "", limit = 100})), "200 2")
	testing.expect_value(t, ids(ask(&app, "POST /things/find", Find{by = "note", note = "big", limit = 100})), "200 3")
	testing.expect_value(t, ids(ask(&app, "POST /things/find", Find{after = 1, limit = 2})), "200 2 3")
	testing.expect_value(t, ids(ask(&app, "POST /things/find", Find{newest = true, limit = 2})), "200 4 3")
	testing.expect_value(t, ids(ask(&app, "POST /things/find", Find{newest = true, after = 3, limit = 2})), "200 2 1")
	testing.expect_value(t, ids(ask(&app, "POST /things/find", Find{limit = 0})), "200")
	testing.expect_value(t, ids(ask(&app, "POST /things/find", Find{limit = -1})), "200")

	plain.id, plain.size, plain.note = 2, 3, nil
	changed := ask(&app, "PUT /things/:id", plain)
	testing.expect(t, strings.contains(changed.response, `"size":3,`), changed.response)
	testing.expect_value(t, changed.writes, `[["put","things",{"id":2,"name":"cup","kind":"plain","size":3,"weight":0.0,"ready":false,"made":"1970-01-01T00:00:00.000Z","parts":[],"top":{"name":"","count":0},"sortOrder":""}]]`)
	testing.expect_value(t, show(ask(&app, "PUT /things/:id", Thing{id = 77})), `404 {"error":"not_found","message":"no such thing"}`)
	testing.expect_value(t, ask(&app, "DELETE /things/:id", By_Id{4}).writes, `[["drop","things",4]]`)
	testing.expect_value(t, ask(&app, "DELETE /things/:id", By_Id{4}).writes, "")
	testing.expect_value(t, ids(ask(&app, "POST /things/find", Find{after = 3, limit = 100})), "200")
	testing.expect_value(t, ids(ask(&app, "POST /things", Thing{name = "tin"})), "200 5")

	// A turn sees what it wrote itself, rows that came and went inside it included.
	ROW :: `{{"id":%d,"name":"%s","kind":"plain","size":0,"weight":0.0,"ready":false,"made":"1970-01-01T00:00:00.000Z","parts":[],"top":{{"name":"","count":0}},"sortOrder":""}}`
	juggled := ask(&app, "POST /things/juggle")
	testing.expect(t, strings.has_prefix(juggled.response, `[[{"id":1,`), juggled.response)
	testing.expect(t, strings.has_suffix(juggled.response, fmt.tprintf(`],[%s],[]]`, fmt.tprintf(ROW, 7, "deux"))), juggled.response)
	testing.expect_value(t, juggled.writes, fmt.tprintf(`[["drop","things",6],["put","things",%s],["drop","things",8]]`, fmt.tprintf(ROW, 7, "deux")))
	testing.expect_value(t, all(&app), "200 1 2 3 5 7")
}

// failures: a turn that fails, or is undone, leaves nothing behind. What a handler does to its copies stays
// with the handler.
failures :: proc(t: ^testing.T, address: string) {
	context.allocator = context.temp_allocator
	app: runik.App
	if !open_to_try(t, &app, address) {
		return
	}
	defer runik.close(&app)
	ask(&app, "POST /things", Thing{name = "a", parts = {{"x", 1}}})

	testing.expect_value(t, show(ask(&app, "POST /things/spoil", Thing{name = "ghost"})), `409 {"error":"too_late","message":"made, and then it failed"}`)
	missing := ask(&app, "POST /things/missing")
	testing.expect_value(t, show(missing), "500 fault")
	testing.expect(t, strings.contains(missing.fault, "things_update_missing: things: "), missing.fault)
	testing.expect_value(t, all(&app), "200 1")
	testing.expect_value(t, ids(ask(&app, "POST /things", Thing{name = "b"})), "200 2")

	undone := ask(&app, "POST /things", Thing{name = "undone"}, keep = false)
	testing.expect_value(t, ids(undone), "200 3")
	testing.expect_value(t, all(&app), "200 1 2")
	testing.expect_value(t, ids(ask(&app, "POST /things", Thing{name = "c"})), "200 3")

	testing.expect_value(t, ask(&app, "POST /things/scribble").status, 204)
	found := ask(&app, "POST /things/find", Find{limit = 100})
	testing.expect(t, strings.contains(found.response, `"name":"a","kind":"plain","size":0,"weight":0.0,"ready":false,"made":"1970-01-01T00:00:00.000Z","parts":[{"name":"x","count":1}]`), found.response)
	testing.expect(t, strings.contains(found.response, `"name":"own","kind":"plain","size":0,"weight":0.0,"ready":false,"made":"1970-01-01T00:00:00.000Z","parts":[{"name":"kept","count":0}]`), found.response)
	testing.expect(t, !strings.contains(found.response, "changed"), found.response)
}

// unique: a value that has to be unique is refused with the failure of the contract, and then nothing of the
// turn stays. An operation that has no such failure is at fault.
unique :: proc(t: ^testing.T, address: string) {
	context.allocator = context.temp_allocator
	app: runik.App
	if !open_to_try(t, &app, address) {
		return
	}
	defer runik.close(&app)
	// In a store to try things in the ids of each table are apart, in the order of the contract.
	testing.expect_value(t, show(ask(&app, "POST /tags", Tag{name = "hot", thing = 1})), `200 {"id":1001,"name":"hot","thing":1}`)
	taken := ask(&app, "POST /tags", Tag{name = "hot", thing = 2})
	testing.expect_value(t, show(taken), `409 {"error":"name_taken","message":"this name is taken"}`)
	testing.expect_value(t, taken.writes, "")
	testing.expect_value(t, show(ask(&app, "POST /tags", Tag{name = "Hot"})), `200 {"id":1002,"name":"Hot","thing":0}`)
	testing.expect_value(t, show(ask(&app, "POST /tags/two", Two_Tags{"new", "hot"})), `409 {"error":"name_taken","message":"this name is taken"}`)
	testing.expect_value(t, show(ask(&app, "POST /tags", Tag{name = "new"})), `200 {"id":1003,"name":"new","thing":0}`)
	renamed := ask(&app, "PATCH /tags", Tag{name = "new"})
	testing.expect_value(t, show(renamed), "500 fault")
	testing.expect(t, strings.contains(renamed.fault, "the contract does not say that it can fail with name_taken"), renamed.fault)
	testing.expect_value(t, ask(&app, "PATCH /tags", Tag{name = "hot"}).status, 204)
}

// steps: the ones before and after a handler are a part of its turn, and nobody in it has the rights of another one.
steps :: proc(t: ^testing.T, address: string) {
	context.allocator = context.temp_allocator
	app: runik.App
	if !open_to_try(t, &app, address, steps_contract) {
		return
	}
	defer runik.close(&app)
	ask(&app, "POST /things", Thing{name = "cup"})
	left := 0
	expect_left :: proc(t: ^testing.T, app: ^runik.App, left: int, after: Slip, loc := #caller_location) {
		now := ask(app, "GET /left")
		testing.expectf(t, now.response == fmt.tprintf(`{{"tags":%d,"traces":%d}}`, left, left), "after %v: %s", after, now.response, loc = loc)
	}

	// The handler gets what the first step gives, and the last step what the handler gives. The client gets the latter.
	right := ask(&app, "POST /things/:id/tags", Put_Tag{1, "hot", .nothing})
	testing.expect_value(t, show(right), `200 {"id":1001,"name":"hot","thing":1}`)
	testing.expect_value(t, right.writes, `[["put","tags",{"id":1001,"name":"hot","thing":1}],["put","traces",{"id":2001,"operation":"POST /things/:id/tags","name":"hot","thing":1}]]`)
	left += 1
	expect_left(t, &app, left, .nothing)

	// A step before the handler ends the turn, and one after it takes back what the handler wrote.
	refused := ask(&app, "POST /things/:id/tags", Put_Tag{9, "lost", .nothing})
	testing.expect_value(t, show(refused), `404 {"error":"not_found","message":"no such thing"}`)
	testing.expect_value(t, refused.writes, "")
	expect_left(t, &app, left, .nothing)
	late := ask(&app, "POST /things/:id/tags", Put_Tag{1, "late", .fails_late})
	testing.expect_value(t, show(late), `409 {"error":"too_late","message":"kept, and then the step failed"}`)
	expect_left(t, &app, left, .fails_late)
	twice := ask(&app, "POST /things/:id/tags", Put_Tag{1, "twice", .traced_twice})
	testing.expect_value(t, show(twice), `409 {"error":"traced","message":"this name is taken"}`)
	expect_left(t, &app, left, .traced_twice)
	taken := ask(&app, "POST /things/:id/tags", Put_Tag{1, "hot", .nothing})
	testing.expect_value(t, show(taken), `409 {"error":"name_taken","message":"this name is taken"}`)
	expect_left(t, &app, left, .nothing)

	// What the database lets somebody do is what the contract says of who asks, and not of the turn.
	beyond := []struct {
		slip:       Slip,
		who, table: string,
	} {
		{.handler_takes, "tagged: ", "things"},
		{.step_takes, "trace: ", "tags"},
		{.handler_asks, "tagged: ", "things"},
		{.step_asks, "trace: ", "tags"},
	}
	for b in beyond {
		stopped := ask(&app, "POST /things/:id/tags", Put_Tag{1, fmt.aprint(b.slip), b.slip})
		testing.expectf(t, stopped.status == 500 && strings.has_prefix(stopped.fault, b.who) && strings.contains(stopped.fault, b.table), "%v: %d %s", b.slip, stopped.status, stopped.fault)
		expect_left(t, &app, left, b.slip)
	}

	// After a GET a step may add rows too. What it returns is for nobody.
	seen := ask(&app, "GET /things/:id", By_Id{1})
	testing.expect_value(t, ids(seen), "200 1")
	testing.expect_value(t, seen.writes, `[["put","traces",{"id":2002,"operation":"GET /things/:id","name":"look 0","thing":1}]]`)

	// A fresh token is believed, and an old one is looked up in the same turn, also when nobody else in it has a table.
	who := Owner{1, "before"}
	testing.expect_value(t, show(ask(&app, "GET /mine", caller = &who)), `200 {"thing":1,"name":"before"}`)
	testing.expect_value(t, show(ask(&app, "GET /mine", caller = &who, is_old = true)), `200 {"thing":1,"name":"cup"}`)
	testing.expect_value(t, show(ask(&app, "POST /mine/tags", caller = &who, is_old = true)), `200 {"id":1002,"name":"cup","thing":1}`)
	who.thing = 9
	for operation in ([]string{"GET /mine", "POST /mine/tags"}) {
		testing.expect_value(t, show(ask(&app, operation, caller = &who, is_old = true)), `404 {"error":"not_found","message":"no such thing"}`)
	}

	// A step can be asked by itself. Then it is its own operation.
	testing.expect_value(t, ids(ask(&app, "step guard", By_Id{1})), "200 1")
	testing.expect_value(t, ask(&app, "step guard", By_Id{9}).status, 404)
	testing.expect_value(t, ask(&app, "step trace", Keep_Trace{tag = {name = "alone"}}).writes, `[["put","traces",{"id":2003,"operation":"step trace","name":"alone","thing":0}]]`)
}

// passwords: in a store to try things in, the hash of a password can be read.
passwords :: proc(t: ^testing.T, address: string) {
	context.allocator = context.temp_allocator
	app: runik.App
	if !open_to_try(t, &app, address, passwords_contract) {
		return
	}
	defer runik.close(&app)
	made := ask(&app, "POST /people", With_Password{"ann@example.com", "eggs"})
	testing.expect_value(t, show(made), `200 {"id":1,"email":"ann@example.com"}`)
	testing.expect_value(t, made.writes, `[["put","people",{"id":1,"email":"ann@example.com","password":"plain:eggs"}]]`)
	testing.expect_value(t, show(ask(&app, "POST /login", With_Password{"ann@example.com", "eggs"})), `200 {"id":1,"email":"ann@example.com"}`)
	for wrong in ([]With_Password{{"ann@example.com", "egg"}, {"ann@example.com", "plain:eggs"}, {"bob@example.com", "eggs"}, {"bob@example.com", ""}}) {
		testing.expect_value(t, show(ask(&app, "POST /login", wrong)), `401 {"error":"wrong_password","message":"wrong address or password"}`)
	}
	testing.expect_value(t, ask(&app, "POST /people", With_Password{"ann@example.com", "milk"}).status, 409)
}

// ---- bytes

Photo_Id :: distinct runik.Id
Photo :: struct {
	id:    Photo_Id,
	name:  string,
	data:  runik.Bytes,
	small: Maybe(runik.Bytes) `json:"thumbNail"`,
}
Photos_Caps :: struct {
	now:    runik.Time,
	photos: runik.Cap(Photo, Photo_Id, ALL, Photos_Error),
	sql:    runik.Sql(ALL, Photos_Error),
}
Photos_Error :: union {
	Not_Found,
}
Photo_By_Id :: struct {
	id: Photo_Id,
}
Photo_Size :: struct {
	size: int,
}
Photo_Same :: struct {
	size: int,
	same: bool,
}

photos_create :: proc(caps: ^Photos_Caps, input: Photo) -> Photo {
	return runik.create(&caps.photos, input)
}
photos_read :: proc(caps: ^Photos_Caps, input: Photo_By_Id) -> (Photo, Photos_Error) {
	return runik.read(&caps.photos, input.id, Not_Found{"no such photo"})
}
photos_update :: proc(caps: ^Photos_Caps, input: Photo) {
	runik.update(&caps.photos, input)
}
photos_drop :: proc(caps: ^Photos_Caps, input: Photo_By_Id) {
	runik.drop(&caps.photos, input.id)
}
photos_named :: proc(caps: ^Photos_Caps, input: By_Name) -> []Photo {
	return runik.find(&caps.photos, "name", input.name)
}

// made_of gives so many bytes, of every kind.
made_of :: proc(size: int) -> runik.Bytes {
	data := make([]byte, size)
	for &b, i in data {
		b = byte(i ~ i >> 8)
	}
	return runik.Bytes(data)
}
is_same :: proc(a, b: runik.Bytes) -> bool {
	return string(a) == string(b)
}

// bytes_in_a_table: bytes are a column like any other, whatever is in them, and nobody finds a row by them. The texts:
//
//	ECHO     $1 as it came, and nothing else
//	DATA     the data of every photo named $1, in the order of their ids
//	SMALL    the thumbNail of every photo, in the order of their ids
//	SET      gives the photo $2 the data $1
//	MISFIT   the photos whose name is $1
bytes_in_a_table :: proc(t: ^testing.T, address: string, $ECHO, $DATA, $SMALL, $SET, $MISFIT: string) {
	context.allocator = context.temp_allocator

	echo :: proc(caps: ^Photos_Caps, input: Photo) -> (runik.Bytes, Photos_Error) {
		return runik.query_one(&caps.sql, ECHO, runik.Bytes, nil, input.data)
	}
	small :: proc(caps: ^Photos_Caps) -> []string {
		said: [dynamic]string
		for one in runik.query(&caps.sql, SMALL, Maybe(runik.Bytes)) {
			append(&said, fmt.aprintf("%d bytes", len(one.?)) if one != nil else "none")
		}
		return said[:]
	}
	set :: proc(caps: ^Photos_Caps, input: Photo) -> (Photo, Photos_Error) {
		_ = runik.execute(&caps.sql, SET, input.data, input.id)
		return runik.read(&caps.photos, input.id, Not_Found{"no such photo"})
	}
	misfit :: proc(caps: ^Photos_Caps, input: Misfit) -> []Photo_Id {
		if input.column {
			return runik.query(&caps.sql, DATA, Photo_Id, "all")
		}
		return runik.query(&caps.sql, MISFIT, Photo_Id, runik.Bytes{'a'})
	}
	// keep_large keeps so many bytes, and gets them back in every way.
	keep_large :: proc(caps: ^Photos_Caps, input: Photo_Size) -> (answer: Photo_Same, err: Photos_Error) {
		data := made_of(input.size)
		made := runik.create(&caps.photos, Photo{name = "large", data = data})
		read := runik.read(&caps.photos, made.id, Not_Found{"it is not there"}) or_return
		answer = {len(read.data), is_same(made.data, data) && is_same(read.data, data)}
		found := runik.find(&caps.photos, "name", "large")
		answer.same &&= len(found) == 1 && is_same(found[0].data, data)
		bare := runik.query(&caps.sql, DATA, runik.Bytes, "large")
		answer.same &&= len(bare) == 1 && is_same(bare[0], data)
		runik.drop(&caps.photos, made.id)
		return
	}
	contract :: proc(app: ^runik.App) {
		runik.table(app, "photos", Photo)
		runik.route(app, "POST /photos", type_of(photos_create), photos_create)
		runik.route(app, "GET /photos/:id", type_of(photos_read), photos_read)
		runik.route(app, "PUT /photos/:id", type_of(photos_update), photos_update)
		runik.route(app, "DELETE /photos/:id", type_of(photos_drop), photos_drop)
		runik.route(app, "POST /photos/named", type_of(photos_named), photos_named)
		runik.route(app, "POST /photos/echo", type_of(echo), echo)
		runik.route(app, "GET /photos/small", type_of(small), small)
		runik.route(app, "POST /photos/set", type_of(set), set)
		runik.route(app, "POST /photos/misfit", type_of(misfit), misfit)
		runik.route(app, "POST /photos/large", type_of(keep_large), keep_large)
		runik.queries(app, {
			{name = "echo.sql", data = transmute([]byte)string(ECHO)},
			{name = "data.sql", data = transmute([]byte)string(DATA)},
			{name = "small.sql", data = transmute([]byte)string(SMALL)},
			{name = "set.sql", data = transmute([]byte)string(SET)},
			{name = "misfit.sql", data = transmute([]byte)string(MISFIT)},
		})
	}
	app: runik.App
	if !open_to_try(t, &app, address, contract) {
		return
	}
	defer runik.close(&app)

	// Every byte, none and one, and a second field with none, with one and without any.
	every := made_of(256)
	inputs := []Photo{{name = "all", data = every, small = runik.Bytes{0}}, {name = "empty", data = {}, small = runik.Bytes{}}, {name = "one", data = {0xff}}}
	for &input, i in inputs {
		made := ask(&app, "POST /photos", input)
		input.id = Photo_Id(i + 1)
		text, _ := runik.to_json(input)
		testing.expect_value(t, show(made), fmt.tprintf("200 %s", text))
		testing.expect_value(t, made.writes, fmt.tprintf(`[["put","photos",%s]]`, text))
		testing.expect_value(t, show(ask(&app, "GET /photos/:id", Photo_By_Id{input.id})), fmt.tprintf("200 %s", text))
		testing.expect_value(t, show(ask(&app, "POST /photos/named", By_Name{name = input.name})), fmt.tprintf("200 [%s]", text))
		testing.expect_value(t, ask(&app, "POST /photos/echo", input).response, string(input.data))
	}
	testing.expect_value(t, show(ask(&app, "GET /photos/small")), `200 ["1 bytes","0 bytes","none"]`)

	changed := ask(&app, "PUT /photos/:id", Photo{id = 3, name = "one", data = runik.Bytes(every[:100])})
	testing.expect_value(t, changed.status, 204)
	text, _ := runik.to_json(Photo{id = 3, name = "one", data = runik.Bytes(every[:100])})
	testing.expect_value(t, changed.writes, fmt.tprintf(`[["put","photos",%s]]`, text))
	changed = ask(&app, "POST /photos/set", Photo{id = 2, data = every})
	text, _ = runik.to_json(Photo{id = 2, name = "empty", data = every, small = runik.Bytes{}})
	testing.expect_value(t, show(changed), fmt.tprintf("200 %s", text))
	testing.expect_value(t, changed.writes, fmt.tprintf(`[["put","photos",%s]]`, text))
	testing.expect_value(t, ask(&app, "DELETE /photos/:id", Photo_By_Id{2}).writes, `[["drop","photos",2]]`)

	// What does not fit is a fault, and bytes do not become text.
	for column in ([]bool{false, true}) {
		wrong := ask(&app, "POST /photos/misfit", Misfit{column})
		testing.expectf(t, wrong.status == 500 && strings.contains(wrong.fault, "gives a Bytes" if !column else "Photo_Id"), "%s", wrong.fault)
	}

	// A record brings rows with bytes, and without.
	writes := []runik.Write {
		{table = app.tables[0], id = 20, row = &Photo{id = 20, name = "new", data = every, small = runik.Bytes(every[:3])}},
		{table = app.tables[0], id = 1, row = &Photo{id = 1, name = "other", data = {}}},
	}
	testing.expect_value(t, app.adapter.trying.apply(&app, writes), "")
	for write in writes {
		text, _ = runik.to_json((^Photo)(write.row)^)
		testing.expect_value(t, show(ask(&app, "GET /photos/:id", Photo_By_Id{Photo_Id(write.id)})), fmt.tprintf("200 %s", text))
	}

	// A file can have 10 MB. What is more than a turn may read or write is the usual failure, and the next one is fine.
	LARGE :: 10 * 1024 * 1024
	testing.expect_value(t, show(ask(&app, "POST /photos/large", Photo_Size{LARGE})), fmt.tprintf(`200 {{"size":%d,"same":true}}`, LARGE))
	more := ask(&app, "POST /photos/large", Photo_Size{17 * 1024 * 1024})
	testing.expect_value(t, show(more), "500 fault")
	testing.expect_value(t, show(ask(&app, "POST /photos/large", Photo_Size{1})), `200 {"size":1,"same":true}`)
}

// ---- many rows with one question

// Mixed has every kind of column, once for a value that is always there and once for one that may be missing.
Mixed_Id :: distinct runik.Id
Mixed :: struct {
	id:           Mixed_Id,
	name:         string `json:"fullName"`,
	thing:        Thing_Id,
	big:          i64,
	size:         i32,
	tiny:         i8,
	wide:         u32,
	single:       f32,
	double:       f64,
	ready:        bool,
	kind:         Kind,
	made:         runik.Time,
	password:     runik.Password,
	data:         runik.Bytes,
	parts:        []Part,
	top:          Part,
	order:        Maybe(string),
	may_thing:    Maybe(Thing_Id),
	may_big:      Maybe(i64),
	may_size:     Maybe(i32),
	may_tiny:     Maybe(i8),
	may_wide:     Maybe(u32),
	may_single:   Maybe(f32),
	may_double:   Maybe(f64),
	may_ready:    Maybe(bool),
	may_kind:     Maybe(Kind),
	may_made:     Maybe(runik.Time),
	may_password: Maybe(runik.Password),
	may_data:     Maybe(runik.Bytes),
	may_parts:    Maybe([]Part),
	may_top:      Maybe(Part),
}

// A Mark has nothing but its id.
Mark_Id :: distinct runik.Id
Mark :: struct {
	id: Mark_Id,
}

How :: enum {
	one_by_one,
	many,
}
Mixed_Caps :: struct {
	now:   runik.Time,
	mixed: runik.Cap(Mixed, Mixed_Id, ALL, runik.No_Failure),
}
Mixed_Request :: struct {
	how:   How,
	spoil: bool, // the last row holds what nobody could read back
}
Marks_Caps :: struct {
	now:   runik.Time,
	marks: runik.Cap(Mark, Mark_Id, {.Create}, runik.No_Failure),
}
Tags_Request :: struct {
	how:   How,
	names: []string,
}
Many_Request :: struct {
	rows: int,
}

// mixed_rows gives a full row, an empty one, one with the ends of what each kind holds, and one where only every other field
// that may be missing is there.
mixed_rows :: proc() -> []Mixed {
	rows := make([]Mixed, 4)
	parts := make([]Part, 2)
	parts[0], parts[1] = {"leaf", 3}, {`ใบ "{}", \ NULL`, -1}
	data := made_of(256)
	rows[0] = {
		name = `ชา, {"matcha"} \ 'tea' NULL`, thing = 7, big = 1 << 40, size = -70_000, tiny = -7, wide = 70_000, single = 0.1, double = 0.1, ready = true, kind = .fancy, made = 1_798_016_404_123_456, password = "plain:eggs", data = data, parts = parts, top = parts[0],
		order = "first", may_thing = Thing_Id(8), may_big = i64(-5), may_size = i32(5), may_tiny = i8(6), may_wide = u32(7), may_single = f32(2.5), may_double = 1e300, may_ready = true, may_kind = Kind.fancy, may_made = runik.Time(1), may_password = runik.Password("plain:milk"), may_data = data, may_parts = parts, may_top = parts[1],
	}
	rows[2] = {
		name = "\n\t", thing = max(Thing_Id), big = min(i64), size = max(i32), tiny = min(i8), wide = max(u32), single = max(f32), double = 5e-324, made = -62_135_596_800_000_000, password = "", data = runik.Bytes(data[255:]), parts = parts[:1],
		order = "", may_thing = Thing_Id(0), may_big = max(i64), may_size = min(i32), may_tiny = i8(0), may_wide = u32(0), may_single = f32(0), may_double = 0.0, may_ready = false, may_kind = Kind.plain, may_made = runik.Time(253_402_300_799_999_999), may_password = runik.Password(""), may_data = runik.Bytes{}, may_parts = []Part{}, may_top = Part{},
	}
	rows[3] = {
		name = "half", order = "x", may_big = i64(1), may_tiny = i8(1), may_single = f32(1), may_ready = true, may_made = runik.Time(1), may_data = runik.Bytes(data[:1]), may_top = parts[0],
	}
	return rows
}

mixed_create :: proc(caps: ^Mixed_Caps, input: Mixed_Request) -> []Mixed_Id {
	rows := mixed_rows()
	if input.spoil {
		rows[3].may_kind = Kind(77)
	}
	switch input.how {
	case .many:
		runik.create_many(&caps.mixed, rows)
	case .one_by_one:
		for &row in rows {
			row = runik.create(&caps.mixed, row)
		}
	}
	ids := make([]Mixed_Id, len(rows))
	for row, i in rows {
		ids[i] = row.id
	}
	return ids
}
// mixed_again writes every row as it was read, so what the turn wrote says what the handler got.
mixed_again :: proc(caps: ^Mixed_Caps) {
	for row in runik.find(&caps.mixed) {
		runik.update(&caps.mixed, row)
	}
}
// mixed_all says what every row holds, as text: no answer can have the hash of a password.
mixed_all :: proc(caps: ^Mixed_Caps) -> string {
	return fmt.aprint(runik.find(&caps.mixed))
}
marks_create :: proc(caps: ^Marks_Caps, input: Many_Request) -> []Mark {
	marks := make([]Mark, input.rows)
	runik.create_many(&caps.marks, marks)
	return marks
}
tags_create_many :: proc(caps: ^Tags_Caps, input: Tags_Request) -> []Tag {
	tags := make([]Tag, len(input.names))
	for name, i in input.names {
		tags[i] = {id = 5, name = name} // the id does not matter
	}
	switch input.how {
	case .many:
		runik.create_many(&caps.tags, tags)
	case .one_by_one:
		for &tag in tags {
			tag = runik.create(&caps.tags, tag)
		}
	}
	return tags
}
tags_all :: proc(caps: ^Tags_Caps) -> []Tag {
	return runik.find(&caps.tags)
}
// tags_ordered makes many tags, whose names go down, and looks whether each has the id that its place in the list says. Lists
// without anything in them are no questions, or these would be too many.
tags_ordered :: proc(caps: ^Tags_Caps, input: Many_Request) -> bool {
	for _ in 0 ..< 2000 {
		runik.create_many(&caps.tags, nil)
	}
	tags := make([]Tag, input.rows)
	for &tag, i in tags {
		tag.name, tag.thing = fmt.aprintf("%5d", input.rows - i), Thing_Id(i)
	}
	runik.create_many(&caps.tags, tags)
	found := runik.find(&caps.tags, after = tags[0].id - 1)
	if len(found) != len(tags) {
		return false
	}
	for tag, i in tags {
		if tag.id != tags[0].id + Tag_Id(i) || found[i] != tag {
			return false
		}
	}
	tags[1].name = "another"
	runik.update(&caps.tags, tags[1])
	changed, _ := runik.read(&caps.tags, tags[0].id + 1)
	return changed == tags[1]
}

many_contract :: proc(app: ^runik.App) {
	runik.table(app, "mixed", Mixed)
	runik.table(app, "tags", Tag)
	runik.unique(app, Tag, "name", Name_Taken)
	runik.table(app, "marks", Mark)
	runik.route(app, "POST /mixed", type_of(mixed_create), mixed_create)
	runik.route(app, "PUT /mixed", type_of(mixed_again), mixed_again)
	runik.route(app, "POST /marks", type_of(marks_create), marks_create)
	runik.route(app, "POST /tags", type_of(tags_create_many), tags_create_many, taken = {Name_Taken})
	runik.route(app, "POST /tags/ordered", type_of(tags_ordered), tags_ordered, taken = {Name_Taken})
	runik.route(app, "GET /tags", type_of(tags_all), tags_all, taken = {Name_Taken})
}

// many_rows: rows that are made with one question are what they would be when each is made with its own: their ids, what is in
// them, what the turn says that it wrote, and what happens when a value is there already.
many_rows :: proc(t: ^testing.T, address: string) {
	context.allocator = context.temp_allocator
	app: runik.App
	if !open_to_try(t, &app, address, many_contract) {
		return
	}
	defer runik.close(&app)

	rows := mixed_rows()
	wanted := strings.builder_make()
	for &row, i in rows {
		row.id = Mixed_Id(i + 1)
		text, ok := runik.to_json(row)
		testing.expect(t, ok, "a row of the test cannot be written")
		fmt.sbprintf(&wanted, `%s["put","mixed",%s]`, "[" if i == 0 else ",", text)
	}
	strings.write_byte(&wanted, ']')
	for how in How {
		testing.expect_value(t, app.adapter.trying.empty(&app), "")
		undone := ask(&app, "POST /mixed", Mixed_Request{how = how}, keep = false)
		testing.expect_value(t, show(undone), "200 [1,2,3,4]")
		spoiled := ask(&app, "POST /mixed", Mixed_Request{how = how, spoil = true})
		testing.expectf(t, spoiled.status == 500 && strings.contains(spoiled.fault, "a row of mixed holds something that could not be read back"), "%v: %s", how, spoiled.fault)
		made := ask(&app, "POST /mixed", Mixed_Request{how = how})
		testing.expect_value(t, show(made), "200 [1,2,3,4]")
		testing.expect_value(t, made.writes, strings.to_string(wanted))
		testing.expect_value(t, ask(&app, "PUT /mixed").writes, strings.to_string(wanted))
	}

	// The ids go in the order of the list, and a value that is there already takes all of the turn back.
	for how in How {
		testing.expect_value(t, app.adapter.trying.empty(&app), "")
		TAKEN :: `409 {"error":"name_taken","message":"this name is taken"}`
		ROWS :: `[{"id":1001,"name":"b","thing":0},{"id":1002,"name":"a","thing":0}]`
		made := ask(&app, "POST /tags", Tags_Request{how, {"b", "a"}})
		testing.expect_value(t, show(made), "200 " + ROWS)
		testing.expect_value(t, made.writes, `[["put","tags",{"id":1001,"name":"b","thing":0}],["put","tags",{"id":1002,"name":"a","thing":0}]]`)
		for names in ([][]string{{"c", "a"}, {"d", "e", "d"}}) {
			taken := ask(&app, "POST /tags", Tags_Request{how, names})
			testing.expect_value(t, show(taken), TAKEN)
			testing.expect_value(t, taken.writes, "")
			testing.expect_value(t, show(ask(&app, "GET /tags")), "200 " + ROWS)
		}
		nothing := ask(&app, "POST /tags", Tags_Request{how, {}})
		testing.expect_value(t, show(nothing), "200 []")
		testing.expect_value(t, nothing.writes, "")
		testing.expect_value(t, show(ask(&app, "POST /tags", Tags_Request{how, {"c"}})), `200 [{"id":1003,"name":"c","thing":0}]`)
	}
	testing.expect_value(t, show(ask(&app, "POST /tags/ordered", Many_Request{5000})), "200 true")
	testing.expect_value(t, show(ask(&app, "POST /marks", Many_Request{3})), `200 [{"id":2001},{"id":2002},{"id":2003}]`)
	testing.expect_value(t, show(ask(&app, "POST /marks", Many_Request{1})), `200 [{"id":2004}]`)
}

// tables_are_found_again opens an app a second time, on the tables that it has made itself. They have a column of every type, and
// its rows are what they were.
tables_are_found_again :: proc(t: ^testing.T, address: string) {
	context.allocator = context.temp_allocator
	nbio.ensure_thread_event_loop()
	said: [2]string
	for &rows, i in said {
		app: runik.App
		problem := runik.open(&app, proc(app: ^runik.App) {
			many_contract(app)
			runik.route(app, "GET /mixed", type_of(mixed_all), mixed_all)
		}, address)
		if !testing.expectf(t, problem == "", "the app opens for time %d: %s", i + 1, problem) {
			return
		}
		if i == 0 {
			made := ask(&app, "POST /mixed", Mixed_Request{how = .many})
			for tries := 0; made.status != 200 && tries < 20; tries += 1 {
				made = ask(&app, "POST /mixed", Mixed_Request{how = .many}) // a busy machine takes longer than a change may, and nothing is saved
			}
			testing.expectf(t, made.status == 200, "%s %s", show(made), made.fault)
		}
		rows = show(ask(&app, "GET /mixed"))
		runik.close(&app)
	}
	testing.expectf(t, said[0] == said[1] && strings.contains(said[0], "leaf"), "the first time\n%s\nand then\n%s", said[0], said[1])
}

// many_rows_at_once: several threads make rows with one question for a few of them, and each turn changes a row that all of them
// change. So turns are in each other's way, and start again when their rows are made already. `address` is a database of its own.
many_rows_at_once :: proc(t: ^testing.T, address: string) {
	THREADS, EACH, ROWS :: 6, 15, 3
	context.allocator = context.temp_allocator
	make_some :: proc(caps: ^Tags_Caps, input: Tag) -> []Tag {
		hot, _ := runik.read(&caps.tags, 1)
		tags := make([]Tag, ROWS)
		for &tag, i in tags {
			tag = {name = fmt.aprintf("%s %d", input.name, i), thing = Thing_Id(ROWS - i)}
		}
		runik.create_many(&caps.tags, tags[:ROWS - 1])
		hot.thing += 1
		runik.update(&caps.tags, hot)
		runik.create_many(&caps.tags, tags[ROWS - 1:])
		return tags
	}
	contract :: proc(app: ^runik.App) {
		runik.table(app, "tags", Tag)
		runik.unique(app, Tag, "name", Name_Taken)
		runik.route(app, "POST /tags", type_of(tags_create_many), tags_create_many, taken = {Name_Taken})
		runik.route(app, "POST /some", type_of(make_some), make_some, taken = {Name_Taken})
		runik.route(app, "GET /tags", type_of(tags_all), tags_all, taken = {Name_Taken})
	}
	Shared :: struct {
		app:  runik.App,
		lock: sync.Mutex,
		next: int,
		said: strings.Builder, // every answer, one behind the other
	}
	shared: Shared
	strings.builder_init(&shared.said)
	nbio.ensure_thread_event_loop()
	if !testing.expect_value(t, runik.open(&shared.app, contract, address), "") {
		return
	}
	defer runik.close(&shared.app)
	testing.expect_value(t, show(ask(&shared.app, "POST /tags", Tags_Request{.many, {"hot"}})), `200 [{"id":1,"name":"hot","thing":0}]`)
	workers: [THREADS]^thread.Thread
	for &worker in workers {
		worker = thread.create_and_start_with_poly_data(&shared, proc(shared: ^Shared) {
			nbio.ensure_thread_event_loop()
			for _ in 0 ..< EACH {
				context.allocator = context.temp_allocator
				answer := ask(&shared.app, "POST /some", Tag{name = fmt.tprintf("%d", sync.atomic_add(&shared.next, 1))})
				sync.guard(&shared.lock)
				fmt.sbprintln(&shared.said, show(answer), answer.fault)
				free_all(context.temp_allocator)
			}
		})
	}
	for worker in workers {
		thread.join(worker)
		thread.destroy(worker)
	}
	context.allocator = context.temp_allocator
	// Every row is there once, and is the one that its turn has answered with.
	found := ask(&shared.app, "GET /tags").response
	testing.expect_value(t, strings.count(found, `"id":`), THREADS * EACH * ROWS + 1)
	testing.expect(t, strings.contains(found, fmt.tprintf(`{{"id":1,"name":"hot","thing":%d}}`, THREADS * EACH)), "a change of the one row that all of them change is lost")
	said := strings.to_string(shared.said)
	testing.expect_value(t, strings.count(said, "\n200 ") + int(strings.has_prefix(said, "200 ")), THREADS * EACH)
	for line in strings.split_lines_iterator(&said) {
		rows := strings.trim_space(line)
		rows = rows[strings.index_byte(rows, '[') + 1:len(rows) - 1]
		for row in strings.split(rows, "},{") {
			testing.expectf(t, strings.contains(found, strings.trim(row, "{}")), "%s was answered, and is not there", row)
		}
	}
}

Line_Id :: distinct runik.Id
Line :: struct {
	id:   Line_Id,
	name: string,
	text: string,
}
Sum_Id :: distinct runik.Id
Sum :: struct {
	id:    Sum_Id,
	lines: i64,
}
New_Line :: struct {
	name: string,
	size: int,
}
Lines_In_Caps :: struct {
	now:    runik.Time,
	so_far: i64,
	lines:  runik.Cap(Line, Line_Id, {.Read, .Create}, runik.No_Failure),
	sums:   runik.Cap(Sum, Sum_Id, {.Read, .Create, .Update}, runik.No_Failure),
}
Lines_In :: struct {
	one_by_one: bool `from:"query" default:"false"`,
	lines:      []New_Line `from:"stream"`,
}
Lines_Out_Caps :: struct {
	now:   runik.Time,
	sent:  runik.Sent(Line),
	lines: runik.Cap(Line, Line_Id, {.Read}, runik.No_Failure),
}
Lines_Out :: struct {
	name: string,
}

// lines_in keeps the lines that come, and counts all that ever came in a row that every piece changes. One by one it asks four
// questions for each line, which is too much for the first piece of a long body.
lines_in :: proc(caps: ^Lines_In_Caps, input: Lines_In) -> i64 {
	if len(input.lines) == 0 {
		return caps.so_far
	}
	lines := make([]Line, len(input.lines))
	for line, i in input.lines {
		lines[i] = {name = line.name, text = strings.repeat("x", line.size)}
	}
	sum, is_there := runik.read(&caps.sums, 1)
	if !is_there {
		sum = runik.create(&caps.sums, Sum{})
	}
	if input.one_by_one {
		for line in lines {
			made := runik.create(&caps.lines, line)
			for k in 0 ..< Line_Id(3) {
				_ = runik.exists(&caps.lines, made.id + k)
			}
		}
	} else {
		runik.create_many(&caps.lines, lines)
	}
	sum.lines += i64(len(lines))
	runik.update(&caps.sums, sum)
	return caps.so_far + i64(len(lines))
}

lines_out :: proc(caps: ^Lines_Out_Caps, input: Lines_Out) -> []Line {
	return runik.find(&caps.lines, "name", input.name, after = caps.sent.last.id, limit = caps.sent.room)
}

lines_contract :: proc(app: ^runik.App) {
	runik.table(app, "lines", Line)
	runik.index(app, Line, "name")
	runik.table(app, "sums", Sum)
	runik.route(app, "POST /lines", type_of(lines_in), lines_in, max_size = 1 << 30)
	runik.route(app, "GET /lines", type_of(lines_out), lines_out)
	runik.route(app, "GET /sums", type_of(all_sums), all_sums)
}

All_Sums_Caps :: struct {
	sums: runik.Cap(Sum, Sum_Id, {.Read}, runik.No_Failure),
}
all_sums :: proc(caps: ^All_Sums_Caps) -> []Sum {
	return runik.find(&caps.sums)
}

// streams: what comes as a stream goes out as one, whatever the size of its rows and whichever of them come first. A piece that
// is more than a turn may read is made again with fewer. And streams that all change one row lose none of their pieces.
// `address` is a database of its own.
streams :: proc(t: ^testing.T, address: string) {
	THREADS, EACH :: 5, 1300
	context.allocator = context.temp_allocator
	Shared :: struct {
		app:   runik.App,
		next:  int,
		wrong: int,
	}
	shared: Shared
	nbio.ensure_thread_event_loop()
	if !testing.expect_value(t, runik.open(&shared.app, lines_contract, address), "") {
		return
	}
	defer runik.close(&shared.app)
	app := &shared.app
	body_of :: proc(name: string, sizes: ..[2]int) -> string {
		b := strings.builder_make()
		for size in sizes {
			for _ in 0 ..< size[1] {
				fmt.sbprintf(&b, "{{\"name\":\"%s\",\"size\":%d}}\n", name, size[0])
			}
		}
		return strings.to_string(b)
	}

	SMALL, MIDDLE, LARGE :: [2]int{60, 300}, [2]int{4000, 150}, [2]int{3_000_000, 7}
	for order, i in ([][3][2]int{{SMALL, MIDDLE, LARGE}, {MIDDLE, LARGE, SMALL}, {LARGE, SMALL, MIDDLE}}) {
		name := fmt.aprint(i)
		for size in order {
			for from := 0; from < size[1]; {
				count := min(size[1] - from, 5 if size == LARGE else max(int)) // one turn cannot make seven of them
				in_, _ := runik.call(app, "POST", "/lines", body_of(name, {size[0], count}))
				testing.expectf(t, in_.page == fmt.tprint(count), "%d %s", in_.status, in_.fault)
				from += count
			}
		}
		out, _ := runik.call(app, "GET", fmt.tprintf("/lines?name=%s", name), "")
		testing.expectf(t, out.status == 200, "%d %s", out.status, out.fault)
		rest := out.page
		for size in order {
			for k in 0 ..< size[1] {
				line, _ := strings.split_iterator(&rest, "\n")
				if !testing.expectf(t, len(line) - len(line[:strings.index(line, `"text":"`)]) == size[0] + len(`"text":""}`), "row %d of %v came with %d bytes", k, size, len(line)) {
					break
				}
			}
		}
		testing.expect_value(t, rest, "")
	}
	many, _ := runik.call(app, "POST", "/lines?one_by_one=true", body_of("one by one", {3, 700}))
	testing.expectf(t, many.page == "700", "%d %s", many.status, many.fault)
	none, _ := runik.call(app, "POST", "/lines", "")
	testing.expectf(t, none.page == "0", "%d %s", none.status, none.fault)

	workers: [THREADS]^thread.Thread
	for &worker in workers {
		worker = thread.create_and_start_with_poly_data(&shared, proc(shared: ^Shared) {
			nbio.ensure_thread_event_loop()
			context.allocator = context.temp_allocator
			name := fmt.aprintf("worker %d", sync.atomic_add(&shared.next, 1))
			out, _ := runik.call(&shared.app, "POST", "/lines", body_of(name, {5, EACH}))
			again, _ := runik.call(&shared.app, "GET", strings.concatenate({"/lines?name=", strings.join(strings.split(name, " "), "+")}), "")
			if out.page != fmt.tprint(EACH) || strings.count(again.page, "\n") != EACH {
				sync.atomic_add(&shared.wrong, 1)
				fmt.eprintln(name, out.status, out.page, out.fault, strings.count(again.page, "\n"))
			}
			free_all(context.temp_allocator)
		})
	}
	for worker in workers {
		thread.join(worker)
		thread.destroy(worker)
	}
	testing.expect_value(t, shared.wrong, 0)
	last, _ := runik.call(app, "POST", "/lines", body_of("last", {1, 1}))
	testing.expect_value(t, last.page, "1")
	testing.expect_value(t, show(ask(app, "GET /sums")), fmt.tprintf(`200 [{{"id":1,"lines":%d}}]`, 3 * 457 + 700 + THREADS * EACH + 1))
}

// many_logins: many who log in at once wait for the hashes of their passwords, and nobody else waits for them, not even
// who writes. `address` is a database of its own, which keeps its rows. Each of the `logins` has a thread of its own here,
// and with that a connection to the database, so there can be no more than it allows.
many_logins :: proc(t: ^testing.T, address: string, logins: int) {
	WRITES :: 20
	context.allocator = context.temp_allocator
	Shared :: struct {
		app:   runik.App,
		over:  int, // of the logins
		lock:  sync.Mutex,
		wrong: strings.Builder, // every answer that is another one than it should be
	}
	shared: Shared
	strings.builder_init(&shared.wrong)
	// With AddressSanitizer on a busy machine a hash takes more than a second. Whoever would wait longer than this for the
	// ninety before them gets a 503, which is right, but not what this is about.
	shared.app.patience = 10 * time.Minute
	nbio.ensure_thread_event_loop()
	if !testing.expect_value(t, runik.open(&shared.app, passwords_contract, address), "") {
		return
	}
	defer runik.close(&shared.app)
	made := ask(&shared.app, "POST /people", With_Password{"ann@example.com", "eggs"})
	testing.expect_value(t, made.status, 200)
	clients := make([]^thread.Thread, logins)
	for &client, i in clients {
		client = thread.create_and_start_with_poly_data2(&shared, i, proc(shared: ^Shared, i: int) {
			nbio.ensure_thread_event_loop()
			context.allocator = context.temp_allocator
			// Every fourth has a wrong password, and the next one an address that nobody has.
			who := With_Password{"ann@example.com", "eggs"}
			switch i % 4 {
			case 0:
				who.password = "milk"
			case 1:
				who.email = "bob@example.com"
			}
			answer := ask(&shared.app, "POST /login", who)
			for tries := 0; answer.status == 503 && tries < 100; tries += 1 {
				answer = ask(&shared.app, "POST /login", who) // on a busy machine a turn may hold the database for too long
			}
			if answer.status != (401 if i % 4 < 2 else 200) {
				sync.guard(&shared.lock)
				fmt.sbprintln(&shared.wrong, i, show(answer), answer.fault)
			}
			sync.atomic_add(&shared.over, 1)
			free_all(context.temp_allocator)
		})
	}
	for sync.atomic_load(&shared.over) == 0 {
		time.sleep(time.Millisecond) // until they are on their way
	}
	written := 0
	for written < WRITES && sync.atomic_load(&shared.over) < logins {
		written += int(ask(&shared.app, "POST /things", Thing{name = "meanwhile"}).status == 200)
	}
	testing.expectf(t, written == WRITES, "only %d of %d writes were done before the last login was", written, WRITES)
	for client in clients {
		thread.join(client)
		thread.destroy(client)
	}
	testing.expect_value(t, strings.to_string(shared.wrong), "")
}

// record: a record says what rows became, and the database takes it without a handler. empty starts again.
record :: proc(t: ^testing.T, address: string) {
	context.allocator = context.temp_allocator
	app: runik.App
	if !open_to_try(t, &app, address) {
		return
	}
	defer runik.close(&app)
	ask(&app, "POST /things", Thing{name = "first"})
	ask(&app, "POST /things", Thing{name = "second"})
	writes := []runik.Write {
		{table = app.tables[0], id = 20, row = &Thing{id = 20, name = "from a record", kind = .fancy, parts = {{"a", 1}}}},
		{table = app.tables[0], id = 2},
		{table = app.tables[1], id = 30},
	}
	testing.expect_value(t, app.adapter.trying.apply(&app, writes), "")
	testing.expect_value(t, all(&app), "200 1 20")
	testing.expect_value(t, show(ask(&app, "GET /things/:id", By_Id{20})), `200 {"id":20,"name":"from a record","kind":"fancy","size":0,"weight":0.0,"ready":false,"made":"1970-01-01T00:00:00.000Z","parts":[{"name":"a","count":1}],"top":{"name":"","count":0},"sortOrder":""}`)
	testing.expect_value(t, ids(ask(&app, "POST /things", Thing{name = "after"})), "200 21")
	// Below where the ids of tags start, an id that was written does not move the next one.
	testing.expect_value(t, show(ask(&app, "POST /tags", Tag{name = "late"})), `200 {"id":1001,"name":"late","thing":0}`)
	testing.expect_value(t, app.adapter.trying.apply(&app, {{table = app.tables[1], id = 1500}}), "")
	testing.expect_value(t, show(ask(&app, "POST /tags", Tag{name = "later"})), `200 {"id":1501,"name":"later","thing":0}`)

	testing.expect_value(t, app.adapter.trying.empty(&app), "")
	testing.expect_value(t, all(&app), "200")
	testing.expect_value(t, ids(ask(&app, "POST /things", Thing{name = "again"})), "200 1")
	testing.expect_value(t, show(ask(&app, "POST /tags", Tag{name = "again"})), `200 {"id":1001,"name":"again","thing":0}`)
}

// many_at_once: many turns on several threads write the same table at the same time, and all of them change
// one row. Every one is answered, nothing is lost, and no id is given twice. `address` is a database of its
// own, which keeps its rows.
many_at_once :: proc(t: ^testing.T, address: string) {
	THREADS, EACH :: 8, 40
	context.allocator = context.temp_allocator
	Shared :: struct {
		app:   runik.App,
		lock:  sync.Mutex,
		wrong: strings.Builder, // every answer that is not 200
	}
	shared: Shared
	strings.builder_init(&shared.wrong)
	nbio.ensure_thread_event_loop()
	if !testing.expect_value(t, runik.open(&shared.app, contract, address), "") {
		return
	}
	testing.expect_value(t, ids(ask(&shared.app, "POST /things", Thing{name = "hot"})), "200 1")
	workers: [THREADS]^thread.Thread
	for &worker in workers {
		worker = thread.create_and_start_with_poly_data(&shared, proc(shared: ^Shared) {
			nbio.ensure_thread_event_loop()
			for i in 0 ..< EACH {
				context.allocator = context.temp_allocator
				made := ask(&shared.app, "POST /things", Thing{name = fmt.tprintf("thing %d", i)})
				hot := ask(&shared.app, "PUT /things/:id", Thing{id = 1, name = "hot", size = i32(i)})
				for answer in ([]Answer{made, hot}) {
					if answer.status != 200 {
						sync.guard(&shared.lock)
						fmt.sbprintln(&shared.wrong, show(answer), answer.fault)
					}
				}
				free_all(context.temp_allocator)
			}
		})
	}
	for worker in workers {
		thread.join(worker)
		thread.destroy(worker)
	}
	testing.expect_value(t, strings.to_string(shared.wrong), "")
	context.allocator = context.temp_allocator
	// A turn that starts again because of another one may have used up an id, so ids can be skipped.
	made := ask(&shared.app, "POST /things", Thing{name = "last"})
	testing.expect_value(t, made.status, 200)
	found := ask(&shared.app, "POST /things/find", Find{limit = 1000})
	testing.expect_value(t, strings.count(found.response, `{"id":`), THREADS * EACH + 2)
	testing.expect_value(t, strings.count(found.response, `"name":"hot"`), 1)
	runik.close(&shared.app)
}

// ---- SQL
//
// SQL is not the same on every database, so the package of an adapter hands its texts to `queries`. Each
// text says what it has to do, and the handlers below are the same for every adapter.

Echo :: struct {
	name:   string,
	kind:   Kind,
	size:   i32,
	weight: f64,
	ready:  bool,
	made:   runik.Time,
	note:   Maybe(string),
	parts:  []Part,
	top:    Part,
	ids:    []Thing_Id,
	words:  []string,
}
By_Name :: struct {
	name: string,
	must: bool, // a missing row is a fault of the handler, and not a failure
}
Grow :: struct {
	by:   i64,
	kind: Kind,
	fail: bool, // fails after the change
}
Count :: struct {
	changed: i64,
}
Thing_Note :: struct {
	note: Maybe(string),
}
Small :: struct {
	id:   Thing_Id,
	size: i64,
}
Misfit :: struct {
	column: bool, // a column has no field, or else a value does not fit its parameter
}

Sql_Caps :: struct {
	now:    runik.Time,
	things: runik.Cap(Thing, Thing_Id, ALL, Things_Error),
	tags:   runik.Cap(Tag, Tag_Id, ALL, Things_Error),
	sql:    runik.Sql(ALL, Things_Error),
}
Peek_Caps :: struct {
	now:    runik.Time,
	things: runik.Cap(Thing, Thing_Id, {.Read}, runik.No_Failure),
	sql:    runik.Sql({.Read}, runik.No_Failure),
}
Spoil_Caps :: struct {
	now:    runik.Time,
	things: runik.Cap(Thing, Thing_Id, {.Update}, runik.No_Failure),
	tags:   runik.Cap(Tag, Tag_Id, {.Read}, runik.No_Failure),
	sql:    runik.Sql({.Read, .Update}, runik.No_Failure),
}

// queries: SQL gives rows, one row, none, or how many rows it changed, and every kind of value goes in and
// comes out as it was. A change shows in what the turn wrote, and a turn that fails takes it back. SQL stays
// inside the rights of its operation, and what does not fit is the fault of the handler. The texts:
//
//	ECHO     $1 to $11 as the columns name, kind, size, weight, ready, made, note, parts, top, ids and words.
//	         parts and top are JSON, ids a list of numbers and words a list of texts
//	KIND     every column of the things of kind $1, the highest id first
//	ONE      every column of the things named $1
//	GROW     adds $1 to the size of every thing of kind $2
//	PUT_TAG  makes a tag named $1 for thing $2, or gives the tag of that name to the thing, and returns it
//	IDS      the id of every thing, in order
//	NOTES    the note of every thing, in the order of their ids
//	PEEK     the id of every thing, and the number of tags as size
//	SPOIL    removes the tags of thing $1
//	BROKEN   fails when it runs, as when it divides by zero
queries :: proc(t: ^testing.T, address: string, $ECHO, $KIND, $ONE, $GROW, $PUT_TAG, $IDS, $NOTES, $PEEK, $SPOIL, $BROKEN: string) {
	context.allocator = context.temp_allocator

	echo :: proc(caps: ^Sql_Caps, input: Echo) -> (Echo, Things_Error) {
		return runik.query_one(&caps.sql, ECHO, Echo, Not_Found{"nothing came back"}, input.name, input.kind, input.size, input.weight, input.ready, input.made, input.note, input.parts, input.top, input.ids, input.words)
	}
	of_kind :: proc(caps: ^Sql_Caps, input: Find) -> []Thing {
		return runik.query(&caps.sql, KIND, Thing, input.kind.? or_else .plain)
	}
	one :: proc(caps: ^Sql_Caps, input: By_Name) -> (Thing, Things_Error) {
		otherwise: Things_Error = Not_Found{"no such thing"}
		if input.must {
			otherwise = nil
		}
		return runik.query_one(&caps.sql, ONE, Thing, otherwise, input.name)
	}
	grow :: proc(caps: ^Sql_Caps, input: Grow) -> (Count, Things_Error) {
		changed := runik.execute(&caps.sql, GROW, input.by, input.kind)
		if input.fail {
			return {}, Too_Late{"grown, and then it failed"}
		}
		return {i64(changed)}, nil
	}
	put_tag :: proc(caps: ^Sql_Caps, input: Tag) -> (tag: Tag, err: Things_Error) {
		return runik.query_one(&caps.sql, PUT_TAG, Tag, nil, input.name, input.thing)
	}
	every_id :: proc(caps: ^Sql_Caps) -> []Thing_Id {
		return runik.query(&caps.sql, IDS, Thing_Id)
	}
	notes :: proc(caps: ^Sql_Caps) -> []Thing_Note {
		found: [dynamic]Thing_Note
		for note in runik.query(&caps.sql, NOTES, Maybe(string)) {
			append(&found, Thing_Note{note})
		}
		return found[:]
	}
	broken :: proc(caps: ^Sql_Caps, input: Thing) -> Thing {
		made := runik.create(&caps.things, input)
		_ = runik.execute(&caps.sql, BROKEN)
		return made
	}
	misfit :: proc(caps: ^Sql_Caps, input: Misfit) -> []Thing {
		if input.column {
			return runik.query(&caps.sql, IDS, Thing)
		}
		return runik.query(&caps.sql, KIND, Thing, i64(7))
	}
	peek :: proc(caps: ^Peek_Caps) -> []Small {
		return runik.query(&caps.sql, PEEK, Small)
	}
	spoil :: proc(caps: ^Spoil_Caps, input: By_Id) -> Count {
		return {i64(runik.execute(&caps.sql, SPOIL, input.id))}
	}
	contract :: proc(app: ^runik.App) {
		runik.table(app, "things", Thing)
		runik.table(app, "tags", Tag)
		runik.unique(app, Tag, "name", Name_Taken)
		runik.route(app, "POST /things", type_of(things_create), things_create)
		runik.route(app, "POST /echo", type_of(echo), echo, taken = {Name_Taken})
		runik.route(app, "POST /kind", type_of(of_kind), of_kind, taken = {Name_Taken})
		runik.route(app, "POST /one", type_of(one), one, taken = {Name_Taken})
		runik.route(app, "POST /grow", type_of(grow), grow, taken = {Name_Taken})
		runik.route(app, "POST /tag", type_of(put_tag), put_tag, taken = {Name_Taken})
		runik.route(app, "GET /ids", type_of(every_id), every_id, taken = {Name_Taken})
		runik.route(app, "GET /notes", type_of(notes), notes, taken = {Name_Taken})
		runik.route(app, "POST /broken", type_of(broken), broken, taken = {Name_Taken})
		runik.route(app, "POST /misfit", type_of(misfit), misfit, taken = {Name_Taken})
		runik.route(app, "GET /peek", type_of(peek), peek)
		runik.route(app, "POST /spoil", type_of(spoil), spoil)
		runik.queries(app, {
			{name = "echo.sql", data = transmute([]byte)string(ECHO)},
			{name = "kind.sql", data = transmute([]byte)string(KIND)},
			{name = "one.sql", data = transmute([]byte)string(ONE)},
			{name = "grow.sql", data = transmute([]byte)string(GROW)},
			{name = "put_tag.sql", data = transmute([]byte)string(PUT_TAG)},
			{name = "ids.sql", data = transmute([]byte)string(IDS)},
			{name = "notes.sql", data = transmute([]byte)string(NOTES)},
			{name = "peek.sql", data = transmute([]byte)string(PEEK)},
			{name = "spoil.sql", data = transmute([]byte)string(SPOIL)},
			{name = "broken.sql", data = transmute([]byte)string(BROKEN)},
		})
	}

	nbio.ensure_thread_event_loop()
	app: runik.App
	app.tries = true
	if !testing.expect_value(t, runik.open(&app, contract, address), "") {
		return
	}
	defer runik.close(&app)
	fault :: proc(t: ^testing.T, a: Answer, words: string, loc := #caller_location) {
		testing.expect_value(t, a.status, 500, loc)
		testing.expect(t, strings.contains(a.fault, words), a.fault, loc = loc)
	}

	// Every kind of value, there and missing.
	full := Echo{name = `ชา "tea" \`, kind = .fancy, size = -7, weight = 0.25, ready = true, made = 1_798_016_404_123_456, note = "two\nlines", parts = {{"leaf", 3}, {"ใบ", 1}}, top = {"lid", 1}, ids = {1, 1001, -4}, words = {"a", "", "ข"}}
	FULL :: `{"name":"ชา \"tea\" \\","kind":"fancy","size":-7,"weight":0.25,"ready":true,"made":"2026-12-23T09:00:04.123456Z","note":"two\nlines","parts":[{"name":"leaf","count":3},{"name":"ใบ","count":1}],"top":{"name":"lid","count":1},"ids":[1,1001,-4],"words":["a","","ข"]}`
	testing.expect_value(t, show(ask(&app, "POST /echo", full)), "200 " + FULL)
	testing.expect_value(t, show(ask(&app, "POST /echo", Echo{})), `200 {"name":"","kind":"plain","size":0,"weight":0.0,"ready":false,"made":"1970-01-01T00:00:00.000Z","parts":[],"top":{"name":"","count":0},"ids":[],"words":[]}`)

	ask(&app, "POST /things", Thing{name = "a", kind = .fancy, size = 1})
	ask(&app, "POST /things", Thing{name = "b", size = 2, note = "n"})
	ask(&app, "POST /things", Thing{name = "c", kind = .fancy, size = 3})

	// Rows, a plain type as the row, and a Maybe.
	testing.expect_value(t, ids(ask(&app, "POST /kind", Find{kind = .fancy})), "200 3 1")
	testing.expect_value(t, ids(ask(&app, "POST /kind", Find{kind = .plain})), "200 2")
	testing.expect_value(t, show(ask(&app, "GET /ids")), "200 [1,2,3]")
	testing.expect_value(t, show(ask(&app, "GET /notes")), `200 [{},{"note":"n"},{}]`)

	// One row, none, and more than one.
	testing.expect_value(t, ids(ask(&app, "POST /one", By_Name{name = "b"})), "200 2")
	testing.expect_value(t, show(ask(&app, "POST /one", By_Name{name = "z"})), `404 {"error":"not_found","message":"no such thing"}`)
	fault(t, ask(&app, "POST /one", By_Name{name = "z", must = true}), "queries/one.sql gives no row")
	ask(&app, "POST /things", Thing{name = "b"})
	fault(t, ask(&app, "POST /one", By_Name{name = "b"}), "queries/one.sql gives 2 rows")

	// A change says how many rows it changed, and the turn says which.
	grown := ask(&app, "POST /grow", Grow{by = 10, kind = .fancy})
	testing.expect_value(t, show(grown), `200 {"changed":2}`)
	testing.expect_value(t, ids(Answer{response = grown.writes}), "0 1 3")
	testing.expect(t, strings.contains(grown.writes, `"size":11,`) && strings.contains(grown.writes, `"size":13,`), grown.writes)
	testing.expect_value(t, show(ask(&app, "POST /grow", Grow{by = 1, kind = .fancy, fail = true})), `409 {"error":"too_late","message":"grown, and then it failed"}`)
	testing.expect_value(t, ask(&app, "POST /grow", Grow{by = 0, kind = .plain}).response, `{"changed":2}`)
	testing.expect(t, strings.contains(ask(&app, "POST /kind", Find{kind = .fancy}).response, `"size":13,`), "a change of a turn that failed stayed")

	// A row that is there already is changed, and one that is not is made.
	testing.expect_value(t, show(ask(&app, "POST /tag", Tag{name = "hot", thing = 1})), `200 {"id":1001,"name":"hot","thing":1}`)
	moved := ask(&app, "POST /tag", Tag{name = "hot", thing = 3})
	testing.expect_value(t, show(moved), `200 {"id":1001,"name":"hot","thing":3}`)
	testing.expect_value(t, moved.writes, `[["put","tags",{"id":1001,"name":"hot","thing":3}]]`)

	// What fails takes the whole turn with it, and so does what does not fit.
	fault(t, ask(&app, "POST /broken", Thing{name = "ghost"}), "broken: queries/broken.sql: ")
	fault(t, ask(&app, "POST /misfit", Misfit{column = true}), "queries/ids.sql: it gives no column for the field name of Thing")
	fault(t, ask(&app, "POST /misfit", Misfit{}), "queries/kind.sql: $1: ")
	testing.expect_value(t, show(ask(&app, "GET /ids")), "200 [1,2,3,4]")

	// The database holds SQL to the rights of its operation.
	fault(t, ask(&app, "GET /peek"), "peek: queries/peek.sql:")
	fault(t, ask(&app, "POST /spoil", By_Id{3}), "spoil: queries/spoil.sql:")
	testing.expect_value(t, ask(&app, "POST /tag", Tag{name = "hot", thing = 3}).status, 200)
}
