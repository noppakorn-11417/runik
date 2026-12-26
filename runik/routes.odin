#+build !freestanding
package runik

import "base:runtime"
import "core:fmt"
import "core:math/bits"
import "core:reflect"
import "core:slice"
import "core:strings"

// What a contract has to be, checked once when the app opens.

// code_of is the name of a failure as clients see it: not_found for Not_Found.
@(private)
code_of :: proc(type: typeid) -> string {
	return strings.to_lower(type_info_of(type).variant.(^runtime.Type_Info_Named).name)
}

@(private)
complain :: proc(app: ^App, loc: runtime.Source_Code_Location, format: string, args: ..any) {
	if app.problem == "" {
		app.problem = fmt.aprintf("%v %s", loc, fmt.aprintf(format, ..args))
	}
}

@(private)
add_table :: proc(app: ^App, name: string, row_type: typeid, loc: runtime.Source_Code_Location) {
	mix_table(&app.fingerprint, name, row_type)
	type := type_info_of(row_type)
	for table in app.tables {
		if table.name == name || table.type == row_type {
			complain(app, loc, "table %s: its name or row type is taken by table %s", name, table.name)
		}
	}
	if problem := not_plain(type, .Row); problem != "" {
		complain(app, loc, "table %s: %s", name, problem)
	}
	if fields, is_struct := runtime.type_info_base(type).variant.(^runtime.Type_Info_Struct); is_struct {
		for i in 0 ..< fields.field_count {
			if fields.names[i] == "id" && is_id(fields.types[i]) {
				table := new(Table)
				table^ = {
					number = len(app.tables),
					name   = name,
					type   = row_type,
					id_at  = fields.offsets[i],
				}
				append(&app.tables, table)
				return
			}
		}
	}
	complain(app, loc, "table %s: its row type needs a field `id: runik.Id`", name)
}

// is_id takes the Id of the framework, and the Note_Id that a contract makes of it.
@(private = "file")
is_id :: proc(type: ^runtime.Type_Info) -> bool {
	named, is_named := type.variant.(^runtime.Type_Info_Named)
	return is_named && named.base.id == i64 && (named.name == "Id" || strings.has_suffix(named.name, "_Id"))
}

// add_index notes a promise about some fields of a table: rows are found by them, and when it is unique,
// their value is in one row only.
@(private)
add_index :: proc(app: ^App, row_type: typeid, names: []string, is_unique: bool, taken: typeid, status: int, loc: runtime.Source_Code_Location) {
	mix_fields(&app.fingerprint, "unique" if is_unique else "index", row_type, names)
	table := table_of(app, row_type)
	if table == nil {
		complain(app, loc, "no table holds %v, so it cannot have an index", row_type)
		return
	}
	if len(names) == 0 {
		complain(app, loc, "table %s: an index needs a field", table.name)
		return
	}
	fields := fields_of(table)
	index := Index {
		table  = table,
		fields = make([]int, len(names)),
		unique = is_unique,
		taken  = {taken, status},
	}
	for name, i in names {
		index.fields[i] = -1
		for j in 0 ..< int(fields.field_count) {
			if fields.names[j] == name {
				index.fields[i] = j
			}
		}
		if index.fields[i] < 0 {
			complain(app, loc, "table %s: %v has no field %s to put in an index", table.name, row_type, name)
			delete(index.fields)
			return
		}
		type := plain_type(fields.types[index.fields[i]])
		if type.id == Bytes {
			complain(app, loc, "table %s: %s holds bytes, and nobody looks for a row by those, so it cannot be unique or in an index", table.name, name)
		}
		#partial switch _ in runtime.type_info_base(type).variant {
		case ^runtime.Type_Info_Struct, ^runtime.Type_Info_Slice:
			complain(app, loc, "table %s: %s holds more than one value, so it cannot be in an index", table.name, name)
		}
	}
	append(&table.indexes, index)
}

// add_route works out what the pattern and the types imply. The emitter refuses most mistakes this finds,
// with better words. It is here for a contract that somebody wrote by hand.
@(private)
add_route :: proc(app: ^App, route: Route) {
	r := route
	r.number = len(app.routes)
	defer append(&app.routes, r)
	mix_route(&app.fingerprint, &r)
	if r.is_step {
		if !strings.has_prefix(r.pattern, STEP) || strings.contains_any(r.pattern[len(STEP):], " /\t") || r.pattern == STEP {
			complain(app, r.loc, `%q: the pattern of a step looks like "step member"`, r.pattern)
			return
		}
		if step_named(app.routes[:], r.pattern[len(STEP):]) != nil {
			complain(app, r.loc, "%s: there is another step with this name", r.pattern)
			return
		}
	} else {
		space := strings.index_byte(r.pattern, ' ')
		if space < 1 || !strings.has_prefix(r.pattern[space + 1:], "/") {
			complain(app, r.loc, `%q: a pattern looks like "GET /notes/:id"`, r.pattern)
			return
		}
		r.method = r.pattern[:space]
		r.path = r.pattern[space + 1:]
		if r.method == "WS" {
			r.method, r.messages = "GET", true
		}
	}
	if lost := find_gifts(&r, app.routes[:]); lost != "" {
		complain(app, r.loc, "%s: the contract has no step %s above it, or its caps have no field for what that step returns", r.pattern, lost)
		return
	}
	for steps, i in ([][dynamic]string{r.before, r.after}) {
		for name, j in steps {
			step := step_named(app.routes[:], name)
			switch {
			case step == nil:
				complain(app, r.loc, "%s: the contract has no step %s above it", r.pattern, name)
				return
			case slice.contains(steps[:j], name) || i == 1 && slice.contains(r.before[:], name):
				complain(app, r.loc, "%s: it has the step %s twice", r.pattern, name)
			case step.every != "" && (i == 1 || j > 0 || r.caller == nil):
				complain(app, r.loc, "%s: its step %s looks up who is calling, so it needs a caller, and runs before all others", r.pattern, name)
			case step.caller != nil && r.caller == nil:
				complain(app, r.loc, "%s: its step %s needs a caller, and everybody may call it", r.pattern, name)
			case step.waits:
				complain(app, r.loc, "%s: its step %s waits, and only a handler may do that", r.pattern, name)
			}
			// A turn is one transaction, whoever of them asks.
			r.writes ||= step.writes
			r.stores ||= step.stores
		}
	}

	switch {
	case r.caller != nil && r.caller != app.token.type:
		complain(app, r.loc, "%s: its caller is a %v, and that is not what the tokens of this app hold: say so with runik.token", r.pattern, r.caller)
	case !r.is_step && (r.caller != nil) != (r.takes != {}):
		complain(app, r.loc, "%s: an operation that knows its caller says where the token comes from, and no other one does", r.pattern)
	case r.takes & {.None, .No_Cookie} != {}:
		complain(app, r.loc, "%s: the token of a caller comes in the header or in a cookie, and in no other way", r.pattern)
	case r.login != "" && .Cookie not_in r.takes:
		complain(app, r.loc, "%s: who has no login is sent to %s, and only an operation that takes a cookie does that", r.pattern, r.login)
	case gives_token(&r) && (r.data == nil || r.data != app.token.type):
		complain(app, r.loc, "%s: it gives out a token, so it has to return what one holds", r.pattern)
	case r.messages && (r.file != "" || r.gives != .None || r.hears != nil):
		complain(app, r.loc, "%s: the answer to a message is no page and no token, and nothing comes behind it", r.pattern)
	case r.hears != nil && (r.method != "GET" || r.file != "" || r.gives != .None || r.data == nil):
		complain(app, r.loc, "%s: somebody goes on listening after a GET, and its answer is no page and no token", r.pattern)
	case r.hears != nil && (body_kind(type_info_of(r.data)) == .Bytes || r.data == File):
		complain(app, r.loc, "%s: the first message is a text, so its answer cannot be bytes", r.pattern)
	case r.messages && (r.data == File || takes_file(&r)):
		complain(app, r.loc, "%s: a message says no type, so it is no runik.File: take runik.Bytes", r.pattern)
	case r.messages && r.data != nil && has_error(r.data):
		complain(app, r.loc, "%s: a client knows by the field `error` that a message has failed, and here the answer has one too", r.pattern)
	case r.gives == .No_Cookie && (r.data != nil || app.token.type == nil):
		complain(app, r.loc, "%s: it takes the cookie of the caller away, so it returns nothing, and the app has tokens", r.pattern)
	}
	fields := runtime.type_info_base(type_info_of(r.caps)).variant.(^runtime.Type_Info_Struct)
	of_caps: for i in 0 ..< fields.field_count {
		for gift in r.gifts {
			if gift.field == int(i) {
				continue of_caps // a step fills it in
			}
		}
		if r.is_step && r.knows_operation && fields.names[i] == "operation" {
			continue
		}
		if fields.types[i].id == Time {
			append(&r.grants, Grant{at = fields.offsets[i]})
			continue
		}
		if r.caller != nil && fields.offsets[i] == r.caller_at && fields.names[i] == "caller" {
			continue // it is another one for every turn
		}
		if r.state != nil && fields.offsets[i] == r.state_at && (fields.names[i] == "so_far" || fields.names[i] == "sent") {
			continue // and this one for every piece
		}
		if fields.types[i].id == Wait {
			append(&r.grants, Grant{at = fields.offsets[i], waits = true})
			r.waits = true
			continue
		}
		cap, is_struct := runtime.type_info_base(fields.types[i]).variant.(^runtime.Type_Info_Struct)
		if is_struct && cap.field_count == 2 && cap.names[1] == "_sql_allowed" {
			allowed := cap.types[1].variant.(^runtime.Type_Info_Array).elem.variant.(^runtime.Type_Info_Array).count
			r.sql = transmute(Rights)u8(allowed)
			append(&r.grants, Grant{at = fields.offsets[i], is_sql = true})
			continue
		}
		if is_struct && cap.field_count == 2 && cap.names[1] == "_hashes" {
			append(&r.grants, Grant{at = fields.offsets[i], hashes = true})
			r.hashes = true
			continue
		}
		if is_struct && cap.field_count == 2 && cap.names[1] == "_told" {
			append(&r.grants, Grant{at = fields.offsets[i], tells = cap.types[1].variant.(^runtime.Type_Info_Array).elem.id})
			continue
		}
		if !is_struct || cap.field_count != 4 || cap.names[3] != "_allowed" {
			complain(app, r.loc, "%s: nobody knows what to put in %v.%s", r.pattern, r.caps, fields.names[i])
			continue
		}
		row := cap.types[2].variant.(^runtime.Type_Info_Array).elem
		allowed := cap.types[3].variant.(^runtime.Type_Info_Array).elem.variant.(^runtime.Type_Info_Array).count
		table := table_of(app, row.id)
		rights := transmute(Rights)u8(allowed)
		if table == nil {
			if data := data_of(app, row.id); data != nil {
				if rights != {.Read} {
					complain(app, r.loc, "%s: nobody writes the rows of %s, which stand in data/%s.json", r.pattern, data.name, data.name)
				}
				append(&r.data_caps, Grant{at = fields.offsets[i], table = data, rights = rights})
				continue
			}
			complain(app, r.loc, "%s: no table holds %v", r.pattern, row.id)
		}
		append(&r.grants, Grant{at = fields.offsets[i], table = table, rights = rights})
		r.writes ||= rights & {.Create, .Update, .Delete} != {}
		r.stores = true
	}
	// SQL may do what the operation may do with its tables, and no more: the database holds it to that.
	tables: Rights
	for grant in r.grants {
		tables += grant.rights
	}
	if r.sql != {} && r.sql != tables {
		complain(app, r.loc, "%s: its SQL may do %v, and its tables together %v", r.pattern, r.sql, tables)
	}
	// A value that is there already ends the turn with a failure that the handler never returns. The contract
	// has to say so where a row is added, and a reader of the generated file sees it at the route.
	for grant in r.grants {
		if grant.table == nil {
			continue
		}
		for index in grant.table.indexes {
			if index.taken.type != nil && .Create in grant.rights && !slice.contains(r.taken[:], index.taken.type) {
				complain(app, r.loc, "%s: to add a row to %s can fail with %v, so the route has to name it", r.pattern, grant.table.name, index.taken.type)
			}
		}
	}

	for type in ([]typeid{r.input, r.data, r.hears}) {
		if problem := not_plain(type_info_of(type)) if type != nil else ""; problem != "" {
			complain(app, r.loc, "%s: %v: %s", r.pattern, type, problem)
		}
	}
	if (r.messages || r.hears != nil) && r.waits {
		complain(app, r.loc, "%s: an operation with a WebSocket cannot wait", r.pattern)
	}
	if app.problem == "" {
		if problem := bad_input(app, &r); problem != "" {
			complain(app, r.loc, "%s: %s", r.pattern, problem)
		} else if problem = wrong_form(&r) if r.form else ""; problem != "" {
			complain(app, r.loc, "%s: %s", r.pattern, problem)
		}
	}
	if app.problem == "" {
		if problem := note_stream(&r); problem != "" {
			complain(app, r.loc, "%s: %s", r.pattern, problem)
		}
	}
	if app.problem == "" {
		if problem := note_answer(&r); problem != "" {
			complain(app, r.loc, "%s: %s", r.pattern, problem)
		}
	}
	if app.problem == "" && r.file != "" {
		if r.shape.body == nil {
			complain(app, r.loc, "%s: it answers without anything that could go into %s", r.pattern, r.file)
		} else {
			r.page, app.problem = page_named(app, r.file, r.shape.body)
		}
	}
	if app.problem == "" {
		note_parts(&r)
		note_varies(&r)
		add_limit(app, &r)
	}
	if r.is_step {
		return
	}
	for earlier in app.routes {
		if !earlier.is_step && collide(earlier, r) {
			complain(app, r.loc, "%s matches the same requests as %s", r.pattern, earlier.pattern)
		}
	}
}

@(private = "file")
takes_file :: proc(r: ^Route) -> bool {
	fields, is_struct := runtime.type_info_base(request_type(r)).variant.(^runtime.Type_Info_Struct)
	if !is_struct {
		return false
	}
	for type in fields.types[:fields.field_count] {
		if plain_type(type).id == File {
			return true
		}
	}
	return false
}

// has_error tells whether an answer has a field that is called `error`, as a failure has.
@(private = "file")
has_error :: proc(data: typeid) -> bool {
	fields, is_struct := runtime.type_info_base(type_info_of(data)).variant.(^runtime.Type_Info_Struct)
	return is_struct && field_named(fields, "error") >= 0
}

// order_parts writes down what a turn of every operation runs, and where each step gets its input from. It points at
// the routes, so it comes after the last one.
@(private)
order_parts :: proc(app: ^App) {
	find_look_up(app)
	look_up := app.token.look_up
	for &r in app.routes {
		order := make([dynamic]Part, 0, 1 + len(r.before) + 1 + len(r.after))
		is_always_looked_up := false
		if look_up != nil && r.caller != nil && !r.is_step {
			append(&order, part_of(app, &r, look_up, AS_CALLER))
		}
		for name, i in r.before {
			if step := step_named(app.routes[:], name); step == look_up {
				is_always_looked_up = true
			} else {
				append(&order, part_of(app, &r, step, i))
			}
		}
		append(&order, part_of(app, &r, &r, len(r.before) if len(r.after) > 0 else FOR_NOBODY))
		for name in r.after {
			append(&order, part_of(app, &r, step_named(app.routes[:], name), FOR_NOBODY))
		}
		r.order, r.when_old = order[:], order[:]
		r.to_stay = order[:len(order) - len(r.after)]
		if order[0].keeps != AS_CALLER || is_always_looked_up {
			continue
		}
		r.order = order[1:]
		switch {
		case gives_token(&r):
			complain(app, r.loc, "%s: it gives a token to somebody who has one, so %s has to run before it. Otherwise a token could be made fresh for ever", r.pattern, look_up.pattern)
		case r.waits && look_up.stores:
			complain(app, r.loc, "%s: it waits, and %s may have to ask the database before it does", r.pattern, look_up.pattern)
		}
	}
}

// find_rooms looks for each thing that somebody may tell where it is heard, and by whom. It points at the routes too.
@(private)
find_rooms :: proc(app: ^App) {
	hears :: proc(app: ^App, type: typeid) -> (at: ^Route) {
		for &r in app.routes {
			if r.hears == type {
				return &r
			}
		}
		return nil
	}
	for &r in app.routes {
		for &grant in r.grants {
			if grant.tells == nil {
				continue
			}
			if grant.at_room = hears(app, grant.tells); grant.at_room == nil {
				complain(app, r.loc, "%s: nobody can hear a %v: no operation has it in `hears`", r.pattern, grant.tells)
			}
			tells_at_get := !r.is_step && r.method == "GET" && !r.messages
			if tells_at_get || r.is_look_up {
				complain(app, r.loc, "%s: it only reads, so it tells nobody anything", r.pattern)
			}
		}
		if r.is_step || r.method == "GET" && !r.messages {
			for steps in ([][dynamic]string{r.before, r.after}) {
				for name in steps {
					for grant in step_named(app.routes[:], name).grants {
						if grant.tells != nil {
							complain(app, r.loc, "%s: any page can send a GET, so nothing is told at one, and its step %s does", r.pattern, name)
						}
					}
				}
			}
		}
		if r.hears == nil {
			continue
		}
		if hears(app, r.hears) != &r {
			complain(app, r.loc, "%s: a %v is heard at %s already", r.pattern, r.hears, hears(app, r.hears).pattern)
		}
		room := make([dynamic]Room_Field)
		told, is_struct := runtime.type_info_base(type_info_of(r.hears)).variant.(^runtime.Type_Info_Struct)
		if !is_struct {
			complain(app, r.loc, "%s: what comes behind its answer is a struct, and %v is none", r.pattern, r.hears)
			continue
		}
		for part in r.parts {
			if !strings.has_prefix(part, ":") {
				continue
			}
			input := runtime.type_info_base(type_info_of(r.input)).variant.(^runtime.Type_Info_Struct)
			i, j := field_named(input, part[1:]), field_named(told, part[1:])
			if j < 0 || told.types[j] != input.types[i] {
				complain(app, r.loc, "%s: who hears a %v stands in the path, and it has no field %s of the type that this has there", r.pattern, r.hears, part[1:])
				continue
			}
			append(&room, Room_Field{input.offsets[i], told.offsets[j], input.types[i]})
		}
		r.room = room[:]
	}
}

// find_look_up finds the step that looks up again who is calling. It only reads, and it returns what a token holds.
@(private = "file")
find_look_up :: proc(app: ^App) {
	for &r in app.routes {
		if r.every == "" {
			continue
		}
		every, ok := read_duration(r.every)
		switch {
		case app.token.look_up != nil:
			complain(app, r.loc, "%s: %s looks up already who is calling", r.pattern, app.token.look_up.pattern)
		case app.token.type == nil || r.data != app.token.type || r.caller != nil:
			complain(app, r.loc, "%s: it says who is calling, so it returns what the tokens of this app hold, and has no caller itself", r.pattern)
		case r.writes:
			complain(app, r.loc, "%s: it looks up who is calling, so it may only read", r.pattern)
		case !ok && r.every != "0s":
			complain(app, r.loc, "%s: %q is not how old a token may get, which looks like 5m, 90s or 0s", r.pattern, r.every)
		}
		app.token.look_up, app.token.every = &r, every
	}
}

// part_of finds every field of the input of a step, by its name and its type: in the input of the operation, in what its
// handler answers, or in the token of the caller.
@(private = "file")
part_of :: proc(app: ^App, r, step: ^Route, keeps: int) -> Part {
	part := Part {
		route = step,
		keeps = keeps,
	}
	if step == r {
		return part
	}
	fields := runtime.type_info_base(request_type(step)).variant.(^runtime.Type_Info_Struct)
	given := runtime.type_info_base(type_info_of(app.token.type) if keeps == AS_CALLER else request_type(r)).variant.(^runtime.Type_Info_Struct)
	is_after := slice.contains(r.after[:], step.pattern[len(STEP):])
	part.feeds = make([]Feed, fields.field_count)
	for &f, i in part.feeds {
		f = {to = fields.offsets[i], size = fields.types[i].size, source = .Token if keeps == AS_CALLER else .Input}
		if step.fields[i].place == "answer" {
			f.source, f.from = .Answer, r.shape.at
			if !is_after || r.shape.is_rest || r.shape.body == nil || r.shape.body.id != fields.types[i].id {
				complain(app, r.loc, "%s: %s wants its answer as a %v, and that is not what it has when the step runs", r.pattern, step.pattern, fields.types[i].id)
			}
			continue
		}
		at := field_named(given, step.fields[i].name)
		if at < 0 || given.types[at].id != fields.types[i].id {
			complain(app, r.loc, "%s: %s wants a %s, and %s has none, or one of another type", r.pattern, step.pattern, step.fields[i].name, "the token" if keeps == AS_CALLER else "its input")
			continue
		}
		f.from = given.offsets[at]
	}
	return part
}

@(private = "file")
bad_input :: proc(app: ^App, r: ^Route) -> (problem: string) {
	fields, is_struct := runtime.type_info_base(request_type(r)).variant.(^runtime.Type_Info_Struct)
	if !is_struct {
		return "the input is a struct"
	}
	if problem = bad_rule(request_type(r)); problem != "" {
		return
	}
	path, params := r.path, 0
	for segment in strings.split_iterator(&path, "/") {
		if !strings.has_prefix(segment, ":") {
			continue
		}
		if field_named(fields, segment[1:]) < 0 {
			return fmt.aprintf("the input has no field for %s", segment)
		}
		params += 1
	}
	if params > MOST_PARAMS {
		return fmt.aprintf("a path has at most %d parameters", MOST_PARAMS)
	}
	for i in 0 ..< int(fields.field_count) {
		if place_of(fields, i) == "headers" {
			switch {
			case fields.types[i].id != []Header:
				return fmt.aprintf("%s: all headers of a request are a []runik.Header", fields.names[i])
			case r.is_step || r.messages || r.hears != nil:
				return fmt.aprintf("%s: only an operation that answers a request gets all headers of it", fields.names[i])
			}
			continue
		}
		if place_of(fields, i) == "header" {
			if problem = wrong_input_header(app, r, json_name(fields, i), fields.types[i]); problem != "" {
				return fmt.aprintf("%s: %s", json_name(fields, i), problem)
			}
			continue
		}
		#partial switch _ in runtime.type_info_base(plain_type(fields.types[i])).variant {
		case ^runtime.Type_Info_Struct, ^runtime.Type_Info_Slice, ^runtime.Type_Info_Union:
			if !has_body(r) || in_path(r, json_name(fields, i)) {
				return fmt.aprintf("%s: a %s does not fit in a URL", fields.names[i], type_text(fields.types[i]))
			}
		}
	}
	return ""
}

@(private)
has_body :: proc(r: ^Route) -> bool {
	return r.messages || r.method != "GET" && r.method != "DELETE" && r.method != "HEAD"
}

@(private)
in_path :: proc(r: ^Route, name: string) -> bool {
	path := r.path
	for segment in strings.split_iterator(&path, "/") {
		if strings.has_prefix(segment, ":") && segment[1:] == name {
			return true
		}
	}
	return false
}

// collide tells whether two routes match the same requests, whatever their parameters are called.
@(private)
collide :: proc(a, b: Route) -> bool {
	if a.method != b.method || strings.count(a.path, "/") != strings.count(b.path, "/") {
		return false
	}
	lefts, rights := a.path, b.path
	for left in strings.split_iterator(&lefts, "/") {
		right, _ := strings.split_iterator(&rights, "/")
		if left != right && !(strings.has_prefix(left, ":") && strings.has_prefix(right, ":")) {
			return false
		}
	}
	// The loop does not come to an empty part at the end, as in / and /notes/. Then the other has to end there too.
	return rights == ""
}

// Kept says where a database has a value.
@(private)
Kept :: enum u8 {
	Nowhere,
	Row, // of a table or of SQL: each of its fields is a column
	Column,
	Json, // inside of a column with a list or a struct
}

// not_plain says why values of a type cannot be copied and written as JSON, or why a database cannot have them there.
@(private)
not_plain :: proc(type: ^runtime.Type_Info, kept := Kept.Nowhere) -> (problem: string) {
	is_stored := kept != .Nowhere
	if type.id == Json {
		return "runik.Json cannot be in a table or go to SQL yet" if is_stored else ""
	}
	if type.id == Password {
		return "" if is_stored else "the hash of a password stays in its table"
	}
	if type.id == Bytes {
		return "a database keeps runik.Bytes in a column of their own, and not inside of a list or a struct, which it keeps as JSON" if kept == .Json else ""
	}
	#partial switch t in runtime.type_info_base(type).variant {
	case ^runtime.Type_Info_Integer:
		// A database counts in 64 bits with a sign, so nothing would hold every u64.
		if type.size <= (8 if t.signed else 4) && t.endianness == .Platform {
			return ""
		}
	case ^runtime.Type_Info_Float:
		if type.size >= 4 && t.endianness == .Platform {
			return ""
		}
	case ^runtime.Type_Info_Boolean, ^runtime.Type_Info_Enum:
		return ""
	case ^runtime.Type_Info_String:
		if !t.is_cstring && t.encoding == .UTF_8 {
			return ""
		}
	case ^runtime.Type_Info_Slice:
		return not_plain(t.elem, .Json if is_stored else .Nowhere)
	case ^runtime.Type_Info_Struct:
		if .raw_union not_in t.flags {
			inside := Kept.Column if kept == .Row else .Json if is_stored else .Nowhere
			for i in 0 ..< t.field_count {
				if .Using in t.field_flags[i] {
					return fmt.aprintf("%s: a field cannot have using", t.names[i])
				}
				field := t.types[i]
				if u, is_union := runtime.type_info_base(field).variant.(^runtime.Type_Info_Union); is_union && len(u.variants) == 1 {
					field = u.variants[0]
				}
				if problem = not_plain(field, inside); problem != "" {
					return fmt.aprintf("%s: %s", t.names[i], problem)
				}
			}
			return ""
		}
	}
	return fmt.aprintf("%s is not plain data (number, bool, string, enum, struct, slice or runik.Json, and Maybe of those for a field)", type_text(type))
}

// not_plain_alone is not_plain for a value of SQL, a row or a parameter, which is a column. It may be a Maybe too.
@(private)
not_plain_alone :: proc(type: ^runtime.Type_Info, kept: Kept) -> (problem: string) {
	return not_plain(plain_type(type), kept)
}

// json_name is what a field is called outside: postCode for post_code with the tag json:"postCode".
json_name :: proc(t: ^runtime.Type_Info_Struct, #any_int i: int) -> string {
	if t.tags[i] != "" {
		if name := reflect.struct_tag_get(reflect.Struct_Tag(t.tags[i]), "json"); name != "" {
			return name
		}
	}
	return t.names[i]
}

// note_parts reads the path and the tags of the input once, so that no request does.
@(private = "file")
note_parts :: proc(r: ^Route) {
	if !r.is_step {
		r.parts = strings.split(r.path, "/")
	}
	for part in r.parts {
		r.params = r.params << 1 | u64(strings.has_prefix(part, ":"))
	}
	r.whole = -1
	if r.input == nil {
		return
	}
	type := type_info_of(r.input)
	fields := runtime.type_info_base(type).variant.(^runtime.Type_Info_Struct)
	r.fields = make([]Input_Field, fields.field_count)
	for &field, i in r.fields {
		field = {json_name(fields, i), place_of(fields, i)}
		if field.place == "body" && r.whole < 0 {
			r.whole = i
		}
		r.asks ||= field.place == "query"
		r.reads ||= field.place == "header" || field.place == "headers"
	}
	r.ruled = has_rule(type)
	r.from_path = make([]Param, bits.count_ones(r.params))
	k := 0
	for part in r.parts {
		if strings.has_prefix(part, ":") {
			i := field_named(fields, part[1:])
			r.from_path[k] = {i, 1, 0}
			integer, is_integer := runtime.type_info_base(fields.types[i]).variant.(^runtime.Type_Info_Integer)
			if is_integer && fields.types[i].id != Time {
				unused := uint(64 - 8 * fields.types[i].size)
				r.from_path[k].least = min(i64) >> unused if integer.signed else 0
				r.from_path[k].most = max(i64) >> unused if integer.signed else i64(max(u64) >> unused)
			}
			k += 1
		}
	}
}

@(private)
field_named :: proc(t: ^runtime.Type_Info_Struct, name: string) -> int {
	for i in 0 ..< int(t.field_count) {
		if json_name(t, i) == name {
			return i
		}
	}
	return -1
}
