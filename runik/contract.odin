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

// route ties an operation to its handler. H is the type of the operation, so a handler that does not fit
// its contract does not compile. `taken` are the failures of `unique` that the operation may answer with, and
// `page` is the file of the HTML that its answer goes into. `takes` is where the token of the caller comes from: only an
// operation whose caps have a `caller` needs one, and everybody may call the others. With `gives` the client gets what
// the handler returns as a token.
route :: proc(app: ^App, pattern: string, $H: typeid, handler: H, taken: []typeid = nil, page := "", takes := Carriers{}, gives := Carrier.None, name := #caller_expression(handler), loc := #caller_location) where intrinsics.type_is_proc(H) {
	N :: intrinsics.type_proc_parameter_count(H)
	M :: intrinsics.type_proc_return_count(H)
	#assert(N == 1 || N == 2, "a handler takes its caps, and its input when there is any")
	#assert(M <= 2, "a handler returns data, an error, both or nothing")
	Caps :: intrinsics.type_elem_type(intrinsics.type_proc_parameter_type(H, 0))
	r := Route {
		pattern = pattern,
		name    = name,
		handler = rawptr(handler),
		caps    = Caps,
		file    = page,
		takes   = takes,
		gives   = gives,
		loc     = loc,
	}
	when intrinsics.type_has_field(Caps, "caller") {
		r.caller = intrinsics.type_field_type(Caps, "caller")
		r.caller_at = offset_of_by_string(Caps, "caller")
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
	r.call = proc(t: ^Turn, caps, input: rawptr) {
		handler := (H)(t.route.handler)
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
	add_route(app, r)
}

// A Route is an operation: its handler and everything its type says.
Route :: struct {
	number:   int, // of the operation in the contract, from 0
	pattern:  string, // "GET /notes/:id", also the name of the operation in a story
	method:   string,
	path:     string,
	name:     string, // of the handler
	handler:  rawptr,
	call:     proc(t: ^Turn, caps, input: rawptr),
	caps:     typeid,
	caller:   typeid, // what its caps have as `caller`: who is calling. nil when everybody may call
	caller_at: uintptr, // where that is in the caps
	takes:    Carriers, // where the token of the caller may be
	gives:    Carrier, // how its answer goes out when that is a token
	input:    typeid, // nil when the operation takes nothing
	data:     typeid, // nil when it answers without a body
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
	strained: bool, // somebody was told that it comes close to a limit
	deep:     bool, // its handler needed more stack than a turn starts with, see SMALL_STACK
	parts:    []string, // of the path, between its slashes. The first is empty
	shape:    u64, // one bit for each part, set for a parameter
	fields:   []Input_Field, // of the input, in the order of its type
	whole:    int, // the field that is the whole body, or -1
	asks:     bool, // a field comes in the query although there is a body
	ruled:    bool, // something in the input has a rule
	loc:      runtime.Source_Code_Location,
}

// Input_Field is what the tag of a field of an input says, read once when the app opens.
@(private)
Input_Field :: struct {
	name:  string, // as the client writes it
	place: string, // "query", "body", or "" for one that comes from where the method says
}

@(private)
Failure_Kind :: struct {
	type:   typeid,
	status: int,
}

// Grant is a field of the caps that the framework fills in for every turn.
Grant :: struct {
	at:     uintptr,
	table:  ^Table, // nil for the time and for SQL
	rights: Rights,
	is_sql: bool,
	waits:  bool,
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

