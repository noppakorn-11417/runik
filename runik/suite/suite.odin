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
	tag, _ := runik.read(&caps.tags, 1)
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

// ---- how the tests ask

Answer :: struct {
	status:   int,
	response: string,
	writes:   string,
	fault:    string,
}

// ask runs one turn and waits for it. Its handler runs in this program. With keep false what it changed is
// undone, as when a story says that it should have written something else.
ask :: proc(app: ^runik.App, pattern: string, input: any = nil, keep := true) -> Answer {
	keep := keep
	t := new(runik.Turn)
	t^ = {
		app    = app,
		now    = 1_798_016_400_000_000,
		native = true,
		memory = context.allocator,
		input  = input.data,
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
	return {t.out.status, t.out.response, t.out.writes, t.out.fault}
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
open_to_try :: proc(t: ^testing.T, app: ^runik.App, address: string, loc := #caller_location) -> bool {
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
	testing.expect_value(t, show(ask(&app, "POST /tags", Tag{name = "hot", thing = 1})), `200 {"id":1,"name":"hot","thing":1}`)
	taken := ask(&app, "POST /tags", Tag{name = "hot", thing = 2})
	testing.expect_value(t, show(taken), `409 {"error":"name_taken","message":"this name is taken"}`)
	testing.expect_value(t, taken.writes, "")
	testing.expect_value(t, show(ask(&app, "POST /tags", Tag{name = "Hot"})), `200 {"id":2,"name":"Hot","thing":0}`)
	testing.expect_value(t, show(ask(&app, "POST /tags/two", Two_Tags{"new", "hot"})), `409 {"error":"name_taken","message":"this name is taken"}`)
	testing.expect_value(t, show(ask(&app, "POST /tags", Tag{name = "new"})), `200 {"id":3,"name":"new","thing":0}`)
	renamed := ask(&app, "PATCH /tags", Tag{name = "new"})
	testing.expect_value(t, show(renamed), "500 fault")
	testing.expect(t, strings.contains(renamed.fault, "the contract does not say that it can fail with name_taken"), renamed.fault)
	testing.expect_value(t, ask(&app, "PATCH /tags", Tag{name = "hot"}).status, 204)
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
	testing.expect_value(t, show(ask(&app, "POST /tags", Tag{name = "late"})), `200 {"id":31,"name":"late","thing":0}`)

	testing.expect_value(t, app.adapter.trying.empty(&app), "")
	testing.expect_value(t, all(&app), "200")
	testing.expect_value(t, ids(ask(&app, "POST /things", Thing{name = "again"})), "200 1")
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
