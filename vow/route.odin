package vow

import "base:intrinsics"
import "base:runtime"
import "core:fmt"
import "core:reflect"
import "core:strings"

// A Route is a handler plus everything its signature says.
Route :: struct {
	pattern: string, // "GET /notes/:id", also the name of the route in the journal
	method:  string,
	path:    string,
	name:    string, // of the handler
	needs:   [dynamic; MAX_NEEDS]Side,
	gives:   [dynamic; MAX_GIVES]Side,
	request: Side, // the need of kind Request, zero when there is none
	writes:  bool, // some result is an effect
	handler: rawptr,
	call:    proc(t: ^Turn, handler: rawptr),
	loc:     runtime.Source_Code_Location,
}

@(private)
MAX_NEEDS :: 6
@(private)
MAX_GIVES :: 4

// A Side is one parameter or one result, read by its type.
@(private)
Side :: struct {
	kind: Kind,
	type: typeid, // the row type for Read, Fresh, Put and Del
	many: bool, // the result is a slice of effects: none, one or more
}

@(private)
Kind :: enum {
	Read,
	Fresh,
	Request,
	Body,
	Put,
	Del,
	Refusal,
}

@(private)
need :: proc {
	need_table,
	need_fresh,
	need_request,
}

@(private)
need_table :: proc($T: typeid/Table($Row)) -> Side {
	return {kind = .Read, type = Row}
}

@(private)
need_fresh :: proc($T: typeid/Fresh($Row)) -> Side {
	return {kind = .Fresh, type = Row}
}

@(private)
need_request :: proc($T: typeid) -> Side {
	#assert(intrinsics.type_is_struct(T), "a parameter is a vow.Table, a vow.Fresh or a request struct")
	return {kind = .Request, type = T}
}

@(private)
give :: proc {
	give_put,
	give_puts,
	give_del,
	give_dels,
	give_other,
}

@(private)
give_put :: proc($T: typeid/Put($Row)) -> Side {
	return {kind = .Put, type = Row}
}

@(private)
give_puts :: proc($T: typeid/[]Put($Row)) -> Side {
	return {kind = .Put, type = Row, many = true}
}

@(private)
give_del :: proc($T: typeid/Del($Row)) -> Side {
	return {kind = .Del, type = Row}
}

@(private)
give_dels :: proc($T: typeid/[]Del($Row)) -> Side {
	return {kind = .Del, type = Row, many = true}
}

@(private)
give_other :: proc($T: typeid) -> Side {
	return {kind = .Refusal when intrinsics.type_is_union(T) else .Body, type = T}
}

@(private)
arg :: proc {
	arg_table,
	arg_fresh,
	arg_request,
}

@(private)
arg_table :: proc(t: ^Turn, $T: typeid/Table($Row)) -> T {
	return {rows_of(t.app, Row)}
}

@(private)
arg_fresh :: proc(t: ^Turn, $T: typeid/Fresh($Row)) -> T {
	return {t.inputs.fresh[rows_of(t.app, Row).name]}
}

@(private)
arg_request :: proc(t: ^Turn, $T: typeid) -> T {
	return (^T)(t.request)^
}

@(private)
route_of :: proc(pattern: string, handler: $H, name: string, loc: runtime.Source_Code_Location) -> (r: Route) {
	N :: intrinsics.type_proc_parameter_count(H)
	M :: intrinsics.type_proc_return_count(H)
	#assert(N <= MAX_NEEDS, "a handler takes at most 6 parameters")
	#assert(M >= 1, "a handler returns a response, an effect or a refusal")
	#assert(M <= MAX_GIVES, "a handler returns at most 4 values")

	r.pattern = pattern
	r.name = name
	r.loc = loc
	r.handler = rawptr(handler)

	when N > 0 {append(&r.needs, need(intrinsics.type_proc_parameter_type(H, 0)))}
	when N > 1 {append(&r.needs, need(intrinsics.type_proc_parameter_type(H, 1)))}
	when N > 2 {append(&r.needs, need(intrinsics.type_proc_parameter_type(H, 2)))}
	when N > 3 {append(&r.needs, need(intrinsics.type_proc_parameter_type(H, 3)))}
	when N > 4 {append(&r.needs, need(intrinsics.type_proc_parameter_type(H, 4)))}
	when N > 5 {append(&r.needs, need(intrinsics.type_proc_parameter_type(H, 5)))}
	when M > 0 {append(&r.gives, give(intrinsics.type_proc_return_type(H, 0)))}
	when M > 1 {append(&r.gives, give(intrinsics.type_proc_return_type(H, 1)))}
	when M > 2 {append(&r.gives, give(intrinsics.type_proc_return_type(H, 2)))}
	when M > 3 {append(&r.gives, give(intrinsics.type_proc_return_type(H, 3)))}

	// The results reach `finish` as `any` values, so one line covers every result list.
	r.call = proc(t: ^Turn, handler: rawptr) {
		h := (H)(handler)
		when N == 0 {
			finish(t, h())
		} else when N == 1 {
			finish(t, h(arg(t, intrinsics.type_proc_parameter_type(H, 0))))
		} else when N == 2 {
			finish(t, h(arg(t, intrinsics.type_proc_parameter_type(H, 0)), arg(t, intrinsics.type_proc_parameter_type(H, 1))))
		} else when N == 3 {
			finish(t, h(arg(t, intrinsics.type_proc_parameter_type(H, 0)), arg(t, intrinsics.type_proc_parameter_type(H, 1)), arg(t, intrinsics.type_proc_parameter_type(H, 2))))
		} else when N == 4 {
			finish(t, h(arg(t, intrinsics.type_proc_parameter_type(H, 0)), arg(t, intrinsics.type_proc_parameter_type(H, 1)), arg(t, intrinsics.type_proc_parameter_type(H, 2)), arg(t, intrinsics.type_proc_parameter_type(H, 3))))
		} else when N == 5 {
			finish(t, h(arg(t, intrinsics.type_proc_parameter_type(H, 0)), arg(t, intrinsics.type_proc_parameter_type(H, 1)), arg(t, intrinsics.type_proc_parameter_type(H, 2)), arg(t, intrinsics.type_proc_parameter_type(H, 3)), arg(t, intrinsics.type_proc_parameter_type(H, 4))))
		} else {
			finish(t, h(arg(t, intrinsics.type_proc_parameter_type(H, 0)), arg(t, intrinsics.type_proc_parameter_type(H, 1)), arg(t, intrinsics.type_proc_parameter_type(H, 2)), arg(t, intrinsics.type_proc_parameter_type(H, 3)), arg(t, intrinsics.type_proc_parameter_type(H, 4)), arg(t, intrinsics.type_proc_parameter_type(H, 5))))
		}
	}
	return
}

// settle fills in what the pattern and sides imply, and says what is wrong with the signature.
@(private)
settle :: proc(r: ^Route) -> (problem: string) {
	space := strings.index_byte(r.pattern, ' ')
	if space < 1 || !strings.has_prefix(r.pattern[space + 1:], "/") {
		return `a pattern looks like "GET /notes/:id"`
	}
	r.method = r.pattern[:space]
	r.path = r.pattern[space + 1:]
	r.request = {}

	for side in r.needs {
		switch {
		case side.kind == .Request && r.request.type != nil:
			return "a handler takes at most one request struct"
		case side.kind == .Request:
			r.request = side
		case side.kind == .Fresh && !gives(r, .Put, side.type):
			return fmt.aprintf("vow.Fresh(%v) needs a vow.Put(%v) among the results", side.type, side.type)
		}
	}

	seen: bit_set[Kind]
	for side in r.gives {
		if side.kind in seen && (side.kind == .Body || side.kind == .Refusal) {
			return "a handler returns at most one response and one union of refusals"
		}
		seen += {side.kind}
		if side.kind == .Refusal {
			for variant in refusals_in(side) {
				if refusal_kind(variant.id) == nil {
					return fmt.aprintf("%v is not a way to refuse a request", variant.id)
				}
			}
		}
	}
	r.writes = .Put in seen || .Del in seen

	for side in ([]Side{r.request, r.gives[0]}) {
		if side.kind == .Request || side.kind == .Body {
			if problem = not_plain(type_info_of(side.type)); problem != "" {
				return fmt.aprintf("%v: %s", side.type, problem)
			}
		}
	}
	if r.request.type != nil {
		if problem = bad_rule(type_info_of(r.request.type)); problem != "" {
			return fmt.aprintf("%v: %s", r.request.type, problem)
		}
	}
	path := r.path
	for segment in strings.split_iterator(&path, "/") {
		if strings.has_prefix(segment, ":") && (r.request.type == nil || reflect.struct_field_by_name(r.request.type, segment[1:]).type == nil) {
			return fmt.aprintf("the request struct has no field for %s", segment)
		}
	}
	if r.request.type != nil {
		for field in reflect.struct_fields_zipped(r.request.type) {
			#partial switch _ in runtime.type_info_base(plain_type(field.type)).variant {
			case ^runtime.Type_Info_Struct, ^runtime.Type_Info_Slice:
				if !has_body(r) || in_path(r, field.name) {
					return fmt.aprintf("%s: a %s does not fit in a URL", field.name, type_text(field.type))
				}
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

@(private)
gives :: proc(r: ^Route, kind: Kind, type: typeid) -> bool {
	for side in r.gives {
		if side.kind == kind && side.type == type {
			return true
		}
	}
	return false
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
				// Both would make the JSON differ from the fields the manifest shows.
				if reflect.struct_tag_get(reflect.Struct_Tag(t.tags[i]), "json") != "" || .Using in t.field_flags[i] {
					return fmt.aprintf("%s: a field cannot have a json tag or using", t.names[i])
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

@(private)
refusals_in :: proc(side: Side) -> []^runtime.Type_Info {
	return runtime.type_info_base(type_info_of(side.type)).variant.(^runtime.Type_Info_Union).variants
}
