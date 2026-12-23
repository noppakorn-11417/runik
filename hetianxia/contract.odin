// What the generated file of an app uses. A handler mentions none of these names.
package hetianxia

import "base:intrinsics"
import "base:runtime"
import "core:fmt"
import "core:os"
import "core:reflect"
import "core:strings"

// Failure is one way an operation can fail. The type carries the status and its name is the error code:
// `Not_Found :: distinct hetianxia.Failure(404)` answers 404 with {"error":"not_found","message":"..."}.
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

// Cap is what an operation may do with one table. Using a right that is not Allowed does not compile.
Cap :: struct($Row: typeid, $Allowed: Rights) {
	_turn:    ^Turn,
	_rows:    ^Rows,
	// These hold no data. They put the parameters where type info shows them.
	_row:     [0]Row,
	_allowed: [0][transmute(u8)Allowed]byte,
}

// run is the whole main procedure of an app.
run :: proc(contract: proc(app: ^App)) {
	os.exit(command(contract, os.args[1:]))
}

// table ties a row type to the name of its table.
table :: proc(app: ^App, name: string, $Row: typeid, loc := #caller_location) {
	add_table(app, name, Row, loc)
}

// route ties an operation to its handler. H is the type of the operation, so a handler that does not fit
// its contract does not compile.
route :: proc(app: ^App, pattern: string, $H: typeid, handler: H, name := #caller_expression(handler), loc := #caller_location) where intrinsics.type_is_proc(H) {
	N :: intrinsics.type_proc_parameter_count(H)
	M :: intrinsics.type_proc_return_count(H)
	#assert(N == 1 || N == 2, "a handler takes its caps, and its input when there is any")
	#assert(M <= 2, "a handler returns data, an error, both or nothing")

	r := Route {
		pattern = pattern,
		name    = name,
		handler = rawptr(handler),
		caps    = intrinsics.type_elem_type(intrinsics.type_proc_parameter_type(H, 0)),
		loc     = loc,
	}
	when N == 2 {
		r.input = intrinsics.type_proc_parameter_type(H, 1)
	}
	when M == 2 {
		r.data = intrinsics.type_proc_return_type(H, 0)
		add_failures(&r, intrinsics.type_proc_return_type(H, 1), 0)
	} else when M == 1 {
		when intrinsics.type_is_union(intrinsics.type_proc_return_type(H, 0)) {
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
	pattern:  string, // "GET /notes/:id", also the name of the operation in the journal
	method:   string,
	path:     string,
	name:     string, // of the handler
	handler:  rawptr,
	call:     proc(t: ^Turn, caps, input: rawptr),
	caps:     typeid,
	input:    typeid, // nil when the operation takes nothing
	data:     typeid, // nil when it answers without a body
	failures: [dynamic]Failure_Kind,
	grants:   [dynamic]Grant,
	writes:   bool,
	loc:      runtime.Source_Code_Location,
}

@(private)
Failure_Kind :: struct {
	type:   typeid,
	status: int,
}

// Grant is a field of the caps that the framework fills in for every turn.
@(private)
Grant :: struct {
	at:   uintptr,
	rows: ^Rows, // nil for the time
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
	type := type_info_of(row_type)
	for rows in app.tables {
		if rows.name == name || rows.type == row_type {
			complain(app, loc, "table %s: its name or row type is taken by table %s", name, rows.name)
		}
	}
	if problem := not_plain(type); problem != "" {
		complain(app, loc, "table %s: %s", name, problem)
	}
	if fields, is_struct := runtime.type_info_base(type).variant.(^runtime.Type_Info_Struct); is_struct {
		for i in 0 ..< fields.field_count {
			if fields.names[i] == "id" && fields.types[i].id == Id {
				rows := new(Rows)
				rows^ = {
					name  = name,
					type  = row_type,
					id_at = fields.offsets[i],
					next  = 1,
				}
				append(&app.tables, rows)
				return
			}
		}
	}
	complain(app, loc, "table %s: its row type needs a field `id: hetianxia.Id`", name)
}

// add_route works out what the pattern and the types imply. The emitter refuses most mistakes this finds,
// with better words. It is here for a contract that somebody wrote by hand.
@(private)
add_route :: proc(app: ^App, route: Route) {
	r := route
	space := strings.index_byte(r.pattern, ' ')
	if space < 1 || !strings.has_prefix(r.pattern[space + 1:], "/") {
		complain(app, r.loc, `%q: a pattern looks like "GET /notes/:id"`, r.pattern)
		delete(r.failures)
		return
	}
	r.method = r.pattern[:space]
	r.path = r.pattern[space + 1:]

	fields := runtime.type_info_base(type_info_of(r.caps)).variant.(^runtime.Type_Info_Struct)
	for i in 0 ..< fields.field_count {
		if fields.types[i].id == Time {
			append(&r.grants, Grant{at = fields.offsets[i]})
			continue
		}
		cap, is_struct := runtime.type_info_base(fields.types[i]).variant.(^runtime.Type_Info_Struct)
		if !is_struct || cap.field_count != 4 || cap.names[3] != "_allowed" {
			complain(app, r.loc, "%s: nobody knows what to put in %v.%s", r.pattern, r.caps, fields.names[i])
			continue
		}
		row := cap.types[2].variant.(^runtime.Type_Info_Array).elem
		allowed := cap.types[3].variant.(^runtime.Type_Info_Array).elem.variant.(^runtime.Type_Info_Array).count
		rows := rows_of(app, row.id)
		if rows == nil {
			complain(app, r.loc, "%s: no table holds %v", r.pattern, row.id)
		}
		append(&r.grants, Grant{at = fields.offsets[i], rows = rows})
		r.writes ||= transmute(Rights)u8(allowed) & {.Create, .Update, .Delete} != {}
	}

	for type in ([]typeid{r.input, r.data}) {
		if problem := not_plain(type_info_of(type)) if type != nil else ""; problem != "" {
			complain(app, r.loc, "%s: %v: %s", r.pattern, type, problem)
		}
	}
	if app.problem == "" {
		if problem := bad_input(&r); problem != "" {
			complain(app, r.loc, "%s: %s", r.pattern, problem)
		}
	}
	for earlier in app.routes {
		if collide(earlier, r) {
			complain(app, r.loc, "%s matches the same requests as %s", r.pattern, earlier.pattern)
		}
	}
	append(&app.routes, r)
}

@(private = "file")
bad_input :: proc(r: ^Route) -> (problem: string) {
	fields, is_struct := runtime.type_info_base(request_type(r)).variant.(^runtime.Type_Info_Struct)
	if !is_struct {
		return "the input is a struct"
	}
	if problem = bad_rule(request_type(r)); problem != "" {
		return
	}
	path := r.path
	for segment in strings.split_iterator(&path, "/") {
		if strings.has_prefix(segment, ":") && field_named(fields, segment[1:]) < 0 {
			return fmt.aprintf("the input has no field for %s", segment)
		}
	}
	for i in 0 ..< int(fields.field_count) {
		#partial switch _ in runtime.type_info_base(plain_type(fields.types[i])).variant {
		case ^runtime.Type_Info_Struct, ^runtime.Type_Info_Slice:
			if !has_body(r) || in_path(r, json_name(fields, i)) {
				return fmt.aprintf("%s: a %s does not fit in a URL", fields.names[i], type_text(fields.types[i]))
			}
		}
	}
	return ""
}

@(private)
has_body :: proc(r: ^Route) -> bool {
	return r.method != "GET" && r.method != "DELETE" && r.method != "HEAD"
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
	return true
}

// not_plain says why values of a type cannot be copied, stored and written as JSON.
@(private)
not_plain :: proc(type: ^runtime.Type_Info) -> (problem: string) {
	#partial switch t in runtime.type_info_base(type).variant {
	case ^runtime.Type_Info_Integer:
		// Postgres has nothing that holds every u64.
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
		return not_plain(t.elem)
	case ^runtime.Type_Info_Struct:
		if .raw_union not_in t.flags {
			for i in 0 ..< t.field_count {
				if .Using in t.field_flags[i] {
					return fmt.aprintf("%s: a field cannot have using", t.names[i])
				}
				field := t.types[i]
				if u, is_union := runtime.type_info_base(field).variant.(^runtime.Type_Info_Union); is_union && len(u.variants) == 1 {
					field = u.variants[0]
				}
				if problem = not_plain(field); problem != "" {
					return fmt.aprintf("%s: %s", t.names[i], problem)
				}
			}
			return ""
		}
	}
	return fmt.aprintf("%s is not plain data (number, bool, string, enum, struct or slice, and Maybe of those for a field)", type_text(type))
}

// json_name is what a field is called outside: postCode for post_code with the tag json:"postCode".
@(private)
json_name :: proc(t: ^runtime.Type_Info_Struct, #any_int i: int) -> string {
	if t.tags[i] != "" {
		if name := reflect.struct_tag_get(reflect.Struct_Tag(t.tags[i]), "json"); name != "" {
			return name
		}
	}
	return t.names[i]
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
