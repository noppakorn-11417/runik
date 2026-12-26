// What the generated file of an app uses. A handler mentions none of these names.
//
// An app has two halves with the same handlers in them: the program that serves it, and the module that
// runs in its sandbox, built for freestanding_wasm64p32. This file, words.odin and question.odin are in
// both. guest.odin is only in the module, and every other file only in the program.
//
// Nothing in this package knows a database. The rows are with the adapter that the app has picked: see
// adapter.odin.
package runik

import "base:intrinsics"
import "base:runtime"
import "core:slice"
import "core:strings"

// Failure is one way an operation can fail. The type carries the status and its name is the error code:
// `Not_Found :: distinct runik.Failure(404)` answers 404 with {"error":"not_found","message":"..."}.
Failure :: struct($Status: int) {
	message: string,
}

Right :: enum u8 {
	Read,
	Create,
	Update,
	Delete,
}
Rights :: distinct bit_set[Right;u8]

// Cap is what an operation may do with one table. Key is the type of its ids, and Error has every way the
// operation can fail. Using a right that is not Allowed does not compile.
Cap :: struct($Row, $Key: typeid, $Allowed: Rights, $Error: typeid) where intrinsics.type_field_type(Row, "id") == Key {
	_turn:    ^Turn,
	_table:   ^Table,
	// These hold no data. They put the parameters where type info shows them.
	_row:     [0]Row,
	_allowed: [0][transmute(u8)Allowed]byte,
}

// Sql is what an operation may do with all of its tables together, in the SQL of its database. Error has
// every way the operation can fail. The database holds a query to the rights of each table.
Sql :: struct($Allowed: Rights, $Error: typeid) {
	_turn:        ^Turn,
	// This holds no data. It puts the rights where type info shows them.
	_sql_allowed: [0][transmute(u8)Allowed]byte,
}

// Wait is how an operation with @waits lets time pass. Without it, runik.wait does not compile.
Wait :: struct {
	_turn: ^Turn,
}

// Passwords is how an operation with @hashes makes and checks the hash of a password. Without it, runik.hash and
// runik.fits do not compile.
Passwords :: struct($Error: typeid) {
	_turn:   ^Turn,
	// This holds no data. It is how the framework knows this one.
	_hashes: [0]byte,
}

// Tell is how an operation with @tells tells something to whoever listens. Without it, runik.tell does not compile.
Tell :: struct($What: typeid) {
	_turn: ^Turn,
	// This holds no data. It puts the type where type info shows it.
	_told: [0]What,
}

// Sent is what an answer that goes out piece by piece has come to, for the handler that makes the next piece of it.
Sent :: struct($Row: typeid) {
	count: i64, // of the rows that went out, or of the bytes
	room:  int, // so many rows have room in the next piece, or so many bytes. The framework follows the size of the rows
	last:  Row, // of them. The empty one before anything went out, and always when they are bytes
}

// No_Failure is the Error of an operation that has no way to fail.
No_Failure :: union {}

// token says what the token of a caller holds, and for how long one is good: "30d". A handler finds what was in it in
// `caps.caller`, and sees no token: see token.odin.
token :: proc(app: ^App, $Caller: typeid, life: string, loc := #caller_location) {
	add_token(app, Caller, life, loc)
}

// Carrier is how a token travels.
Carrier :: enum u8 {
	None,
	Bearer, // in the header Authorization, and as an answer it is a text
	Cookie, // in a cookie, and as an answer the client gets a new one, see cookie.odin
	No_Cookie, // only as an answer: the cookie of the client is taken away
}
Carriers :: distinct bit_set[Carrier;u8]

// table ties a row type to the name of its table.
table :: proc(app: ^App, name: string, $Row: typeid, loc := #caller_location) {
	add_table(app, name, Row, loc)
}

// data ties a row type to rows that nobody writes, in data/<name>.json of the app. The framework answers them
// itself, and no database sees them: see data.odin.
data :: proc(app: ^App, name: string, $Row: typeid, loc := #caller_location) {
	add_data(app, name, Row, loc)
}

// index says that rows of a table are looked for by these fields, in this order. The database keeps them
// sorted that way.
index :: proc(app: ^App, $Row: typeid, fields: ..string, loc := #caller_location) {
	add_index(app, Row, fields, false, nil, 0, loc)
}

// unique says that no two rows have the same value in a field. A turn that would break this answers with
// the failure `Taken`, and its handler does not have to know. Without a failure no operation is meant to
// run into it, and one that does is at fault.
unique :: proc {
	unique_or_taken,
	unique_or_fault,
}

@(private)
unique_or_taken :: proc(app: ^App, $Row: typeid, $field: string, $Taken: typeid/Failure($Status), loc := #caller_location) where intrinsics.type_has_field(Row, field) {
	add_index(app, Row, {field}, true, Taken, Status, loc)
}

@(private)
unique_or_fault :: proc(app: ^App, $Row: typeid, $field: string, loc := #caller_location) where intrinsics.type_has_field(Row, field) {
	add_index(app, Row, {field}, true, nil, 0, loc)
}

// At_Most is how often somebody may ask an operation: so many times in this time, as in "1m", with the same value in this
// field of the input. One more gets a 429, see limit.odin.
At_Most :: struct {
	times:  int,
	window: string,
	field:  string,
}

// route ties an operation to its handler. H is the type of the operation, so a handler that does not fit
// its contract does not compile. `taken` are the failures of `unique` that the operation may answer with, and
// `page` is the file of the HTML that its answer goes into. `takes` is where the token of the caller comes from: only an
// operation whose caps have a `caller` needs one, and everybody may call the others. `login` is the page where a browser
// without one is sent to when it asks for a page. With `gives` the client gets what the handler returns as a token. With
// `hears` a client can go on listening after the answer, and this is the type of all that comes behind it.
// `before` and `after` are the steps around the handler, by their names in the contract and in the order in which they
// run. What the client gets besides the body and is the same every time stands here too: the `status`, the headers in `says`,
// and with `content` the type of a text or of bytes. With `form` it also takes what a form of HTML sends. `max_size` is how many
// bytes a body may have, when it is not the usual number. See stream.odin for one that comes piece by piece.
route :: proc(app: ^App, pattern: string, $H: typeid, handler: H, taken: []typeid = nil, form := false, max_size := 0, status := 0, says: [][2]string = nil, content := "", page := "", takes := Carriers{}, login := "", gives := Carrier.None, hears: []typeid = nil, before: []string = nil, after: []string = nil, at_most := At_Most{}, name := #caller_expression(handler), loc := #caller_location) where intrinsics.type_is_proc(H) {
	r := route_of(H, handler, taken)
	r.pattern, r.name, r.loc = pattern, name, loc
	r.file, r.takes, r.login, r.gives, r.at_most = page, takes, login, gives, at_most
	r.status, r.content, r.says, r.form, r.max_size = status, content, slice.clone(says), form, max_size
	for type in hears {
		r.hears = type // there is one at most
	}
	for step in before {
		append(&r.before, step)
	}
	for step in after {
		append(&r.after, step)
	}
	add_route(app, r)
}

// step ties a step to its handler. A step is an operation without an address: it runs before or after the handlers of
// the operations that name it, as a part of their turn and with rights of its own. `pattern` is what a story calls it,
// as in "step member". What it returns is in the caps of the handler, in the field with its name.
//
// The one with `every`, such as "5m", looks up again who is calling. Its input comes from the token of the caller, and
// what it returns is the caller from then on. It runs before everything else when the token is older than that, and
// whatever its age is where an operation names it in `before`.
step :: proc(app: ^App, pattern: string, $H: typeid, handler: H, taken: []typeid = nil, every := "", name := #caller_expression(handler), loc := #caller_location) where intrinsics.type_is_proc(H) {
	r := route_of(H, handler, taken)
	r.pattern, r.name, r.loc = pattern, name, loc
	r.is_step, r.every, r.is_look_up = true, every, every != ""
	add_route(app, r)
}

// route_of is what the type of a handler says.
@(private)
route_of :: proc($H: typeid, handler: H, taken: []typeid) -> Route {
	N :: intrinsics.type_proc_parameter_count(H)
	M :: intrinsics.type_proc_return_count(H)
	#assert(N == 1 || N == 2, "a handler takes its caps, and its input when there is any")
	#assert(M <= 2, "a handler returns data, an error, both or nothing")
	Caps :: intrinsics.type_elem_type(intrinsics.type_proc_parameter_type(H, 0))
	r := Route {
		handler = rawptr(handler),
		caps    = Caps,
	}
	when intrinsics.type_has_field(Caps, "caller") {
		r.caller = intrinsics.type_field_type(Caps, "caller")
		r.caller_at = offset_of_by_string(Caps, "caller")
	}
	when intrinsics.type_has_field(Caps, "operation") {
		r.knows_operation = intrinsics.type_field_type(Caps, "operation") == string
		r.operation_at = offset_of_by_string(Caps, "operation")
	}
	when intrinsics.type_has_field(Caps, "so_far") {
		r.state = intrinsics.type_field_type(Caps, "so_far")
		r.state_at = offset_of_by_string(Caps, "so_far")
	} else when intrinsics.type_has_field(Caps, "sent") {
		#assert(intrinsics.type_is_specialization_of(intrinsics.type_field_type(Caps, "sent"), Sent), "caps.sent is a runik.Sent, for an answer that goes out piece by piece")
		r.state = intrinsics.type_field_type(Caps, "sent")
		r.state_at = offset_of_by_string(Caps, "sent")
	}
	for type in taken {
		append(&r.taken, type)
	}
	when N == 2 {
		r.input = intrinsics.type_proc_parameter_type(H, 1)
	}
	when M == 2 {
		r.data = intrinsics.type_proc_return_type(H, 0)
		add_failures(&r, intrinsics.type_proc_return_type(H, 1), 0)
	} else when M == 1 {
		// The failures are a union. Json is one too, and it is an answer.
		when intrinsics.type_is_union(intrinsics.type_proc_return_type(H, 0)) && intrinsics.type_proc_return_type(H, 0) != Json {
			add_failures(&r, intrinsics.type_proc_return_type(H, 0), 0)
		} else {
			r.data = intrinsics.type_proc_return_type(H, 0)
		}
	}
	r.call = proc(t: ^Turn, handler, caps, input: rawptr) {
		handler := (H)(handler)
		caps := (intrinsics.type_proc_parameter_type(H, 0))(caps)
		// The results reach `finish` as `any` values, so one line covers all of them.
		when N == 2 && M > 0 {
			finish(t, handler(caps, (^intrinsics.type_proc_parameter_type(H, 1))(input)^))
		} else when N == 2 {
			handler(caps, (^intrinsics.type_proc_parameter_type(H, 1))(input)^)
			finish(t)
		} else when M > 0 {
			finish(t, handler(caps))
		} else {
			handler(caps)
			finish(t)
		}
	}
	return r
}

// step_named finds a step by its name in the contract. A contract has its steps before the operations that name them.
@(private)
step_named :: proc(routes: []$R, name: string) -> ^R {
	for &r in routes {
		if r.is_step && strings.has_prefix(r.pattern, STEP) && r.pattern[len(STEP):] == name {
			return &r
		}
	}
	return nil
}

@(private)
STEP :: "step "

// find_gifts finds the fields of the caps of an operation that the steps before it fill in. `lost` names a step that is
// not there, or one that gives something that the caps have no field for.
@(private)
find_gifts :: proc(r: ^Route, routes: []$R) -> (lost: string) {
	// The contract says sessionOf, and Odin session_of.
	is_same :: proc(field, step: string) -> bool {
		i := 0
		for c in transmute([]byte)field {
			if c == '_' {
				continue
			}
			for i < len(step) && step[i] == '_' {
				i += 1
			}
			if i == len(step) || c | 0x20 != step[i] | 0x20 {
				return false
			}
			i += 1
		}
		return i == len(step)
	}
	fields := runtime.type_info_base(type_info_of(r.caps)).variant.(^runtime.Type_Info_Struct)
	next: for name, i in r.before {
		step := step_named(routes, name)
		if step == nil {
			return name
		}
		if step.data == nil || step.is_look_up {
			continue
		}
		for j in 0 ..< fields.field_count {
			if fields.types[j].id == step.data && is_same(fields.names[j], name) {
				append(&r.gifts, Gift{i, int(j)})
				continue next
			}
		}
		return name
	}
	return ""
}

// A Route is an operation: its handler and everything its type says.
Route :: struct {
	number:   int, // of the operation in the contract, from 0
	pattern:  string, // "GET /notes/:id", also the name of the operation in a story
	method:   string,
	messages: bool, // "WS /echo": its address is a WebSocket, and every message a turn of it. The method is the one of the request that asks for that
	path:     string,
	name:     string, // of the handler
	handler:  rawptr,
	call:     proc(t: ^Turn, handler, caps, input: rawptr),
	is_step:  bool, // it has no address, and runs before or after the operations that name it
	before:   [dynamic]string, // the steps that run before its handler, by their names in the contract
	after:    [dynamic]string, // and after it
	every:    string, // of the step that looks a login up again: how old a token may get, as in "5m"
	is_look_up: bool, // it is that step. What it returns is the caller, and no field of its own in the caps
	gifts:    [dynamic]Gift, // the fields of its caps that the steps before it fill in
	order:    []Part, // what a turn of it runs, one after the other. Only the program knows, and not the module
	when_old: []Part, // the same when the token of its caller is old: that is looked up first
	to_stay:  []Part, // and what has to succeed again for somebody who goes on listening: no step after the handler
	knows_operation: bool, // the caps of a step say for which operation it runs
	operation_at: uintptr, // where
	caps:     typeid,
	caller:   typeid, // what its caps have as `caller`: who is calling. nil when everybody may call
	caller_at: uintptr, // where that is in the caps
	stream:   Stream, // whether its body comes piece by piece, or its answer goes out like that
	pieces:   Pieces, // what the pieces are made of
	piece:    ^runtime.Type_Info, // one of these
	stream_at: uintptr, // where they go in the input
	state:    typeid, // what its caps have as `so_far` or as `sent`: what the pieces before have come to. nil when they do not ask
	state_at: uintptr, // where that is in the caps
	max_size: int, // how many bytes a body may have, 0 for the usual number
	takes:    Carriers, // where the token of the caller may be
	login:    string, // the page where a browser without one is sent to, "" when there is none
	gives:    Carrier, // how its answer goes out when that is a token
	hears:    typeid, // what comes behind its answer for somebody who goes on listening, nil when nobody can
	room:     []Room_Field, // who hears that: the parameters of its path
	at_most:  At_Most, // how often somebody may ask it, empty when nobody counts
	limit:    Limit, // that, and what was counted
	input:    typeid, // nil when the operation takes nothing
	data:     typeid, // what its handler returns, nil for nothing
	shape:    Shape, // what of that is a header, and what the body
	status:   int, // of an answer that succeeds
	says:     [][2]string, // the headers that are in every answer
	content:  string, // the type of its body, "" for the usual one
	varies:   string, // the headers that the answer to a GET depends on
	file:     string, // of the page that its answer goes into, "" when it answers with JSON
	page:     ^Page, // what is in there
	failures: [dynamic]Failure_Kind, // that the handler can return
	taken:    [dynamic]typeid, // the failures that the framework finds itself, for a value that is not unique
	grants:   [dynamic]Grant,
	data_caps: [dynamic]Grant, // of the rows of @data that it reads, which the framework answers itself
	writes:   bool, // it may change rows
	stores:   bool, // it has a table, so it needs the database
	sql:      Rights, // of its SQL, empty when it has none
	waits:    bool, // its handler may let time pass
	hashes:   bool, // it may make and check the hash of a password
	strained: bool, // somebody was told that it comes close to a limit
	stack:    int, // the place in STACKS of what its handler needs
	parts:    []string, // of the path, between its slashes. The first is empty
	params:   u64, // one bit for each part, set for a parameter
	fields:   []Input_Field, // of the input, in the order of its type
	from_path: []Param, // the fields that come in the path, in its order
	whole:    int, // the field that is the whole body, or -1
	asks:     bool, // a field comes in the query although there is a body
	reads:    bool, // a field comes in a header
	form:     bool, // it takes a form too
	ruled:    bool, // something in the input has a rule
	loc:      runtime.Source_Code_Location,
}

@(private)
Stream :: enum u8 {
	None,
	In, // its body comes piece by piece, and each is a turn
	Out, // it is asked again and again, and each answer is a piece of the body
}

@(private)
Pieces :: enum u8 {
	Lines, // of JSON
	Texts, // a line each
	Bytes,
}

// Gift is a field of the caps with what a step has returned.
@(private)
Gift :: struct {
	step:  int, // its place in Route.before
	field: int, // of the caps
}

// Part is a step or the handler in the turn of an operation, see order_parts in routes.odin.
@(private)
Part :: struct {
	route: ^Route, // its own, with its rights and failures
	keeps: int, // where in Turn.given its answer goes, for those that come later. Or one of the two below
	feeds: []Feed, // of the input of a step
}

@(private)
FOR_NOBODY :: -1 // nobody asks for its answer
@(private)
AS_CALLER :: -2 // its answer is who is calling, from then on

// Feed is a field of the input of a step.
@(private)
Feed :: struct {
	from, to: uintptr,
	size:     int,
	source:   enum u8 {
		Input, // of the operation
		Answer, // of its handler
		Token, // of the caller
	},
}

// Input_Field is what the tag of a field of an input says, read once when the app opens.
@(private)
Input_Field :: struct {
	name:  string, // as the client writes it
	place: string, // "query", "header", "headers" for all of them, "body", "stream", or "" for one that comes from where the method says
}

// Param is a parameter of the path, read once when the app opens.
@(private)
Param :: struct {
	field:       int, // of the input that it goes into
	least, most: i64, // of the whole numbers that fit there. For a field of another type nothing is between them
}

@(private)
Failure_Kind :: struct {
	type:   typeid,
	status: int,
}

// Room_Field is a parameter in the path of an operation that somebody can go on listening to. It is a field of its input,
// and one of what is told there. Both together say who hears it.
@(private)
Room_Field :: struct {
	in_input, in_told: uintptr,
	type:              ^runtime.Type_Info,
}

// Grant is a field of the caps that the framework fills in for every turn.
Grant :: struct {
	at:     uintptr,
	table:  ^Table, // nil for the time and for SQL
	rights: Rights,
	is_sql: bool,
	waits:  bool,
	hashes: bool,
	tells:  typeid, // what it may tell
	at_room: ^Route, // the operation at whose address that is heard
}

@(private)
add_failures :: proc(r: ^Route, $E: typeid, $I: int) {
	when I < intrinsics.type_union_variant_count(E) {
		V :: intrinsics.type_variant_type_of(E, I)
		append(&r.failures, Failure_Kind{V, status_of(V)})
		add_failures(r, E, I + 1)
	}
}

@(private)
status_of :: proc($T: typeid/Failure($Status)) -> int {
	return Status
}

// is_failure tells the failures that a handler returns from its answer. Both are a union when the answer is Json.
@(private)
is_failure :: proc(type: typeid) -> bool {
	_, is_union := runtime.type_info_base(type_info_of(type)).variant.(^runtime.Type_Info_Union)
	return is_union && type != Json
}

