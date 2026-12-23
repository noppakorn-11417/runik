package vow

import "base:runtime"
import "core:fmt"
import "core:net"
import "core:reflect"
import "core:strconv"
import "core:strings"
import "core:unicode/utf8"

// bind reads a request into the request struct of its route. Every field has one place: the path when
// the pattern names it, else the body, or the query for a method that has no body. Something in any
// other place is refused, because ignoring it would hide a mistake of the client.
@(private)
bind :: proc(r: ^Route, path, query, body: string) -> (request: rawptr, problem: string) {
	type := request_type(r)
	fields := runtime.type_info_base(type).variant.(^runtime.Type_Info_Struct)
	request = new_value(type)
	given := make([]bool, fields.field_count)
	reader: Reader
	if read_parts(&reader, r, fields, request, given, path, query, body) && nothing_missing(&reader, fields, given) {
		return request, broken_rule({request, type.id})
	}
	return nil, reader.problem
}

// read_request reads a request the journal wrote as one JSON object.
@(private)
read_request :: proc(r: ^Route, text: string) -> (request: rawptr, problem: string) {
	type := request_type(r)
	request, problem = from_json(text, type)
	if problem == "" {
		problem = broken_rule({request, type.id})
	}
	return
}

@(private)
request_type :: proc(r: ^Route) -> ^runtime.Type_Info {
	Nothing :: struct {}
	return type_info_of(r.request.type if r.request.type != nil else typeid_of(Nothing))
}

@(private = "file")
read_parts :: proc(reader: ^Reader, r: ^Route, fields: ^runtime.Type_Info_Struct, request: rawptr, given: []bool, path, query, body: string) -> bool {
	names, values := r.path, path
	for name in strings.split_iterator(&names, "/") {
		value, _ := strings.split_iterator(&values, "/")
		if strings.has_prefix(name, ":") {
			read_url_part(reader, fields, request, given, name[1:], value) or_return
		}
	}

	if has_body(r) {
		if query != "" {
			return wrong(reader, "this route takes no query")
		}
		if strings.trim_space(body) == "" {
			return true
		}
		if !start_reading(reader, body) || reader.tokens.curr_token.kind != .Open_Brace {
			return wrong(reader, "the body is not a JSON object")
		}
		return read_fields(reader, fields, request, given)
	}
	if strings.trim_space(body) != "" {
		return wrong(reader, "this route takes no body")
	}
	pairs, _ := strings.replace_all(query, "+", " ")
	for pair in strings.split_iterator(&pairs, "&") {
		if pair != "" {
			name, _, value := strings.partition(pair, "=")
			read_url_part(reader, fields, request, given, name, value) or_return
		}
	}
	return true
}

@(private = "file")
read_url_part :: proc(reader: ^Reader, fields: ^runtime.Type_Info_Struct, request: rawptr, given: []bool, encoded_name, encoded_text: string) -> bool {
	name, name_ok := net.percent_decode(encoded_name)
	text, text_ok := net.percent_decode(encoded_text)
	if !name_ok || !text_ok {
		return wrong(reader, "the URL is not valid percent-encoding")
	}
	append(&reader.path, name)
	i := claim(reader, fields, name, given) or_return
	read_url_text(reader, text, fields.types[i], rawptr(uintptr(request) + fields.offsets[i])) or_return
	pop(&reader.path)
	return true
}

@(private)
Limits :: struct {
	required: bool,
	min, max: Maybe(f64),
}

@(private)
limits_of :: proc(tag: reflect.Struct_Tag) -> (limits: Limits, problem: string) {
	text := reflect.struct_tag_get(tag, "rule")
	for word in strings.fields_iterator(&text) {
		name, _, number := strings.partition(word, "=")
		rule, known := reflect.enum_from_name(Rule, name)
		if !known {
			return limits, fmt.aprintf("rule %q is not one of required, min and max", name)
		}
		if rule == .required {
			limits.required = true
			continue
		}
		limit, is_number := strconv.parse_f64(number)
		if !is_number {
			return limits, fmt.aprintf("rule %q needs a number", word)
		}
		if rule == .min {
			limits.min = limit
		} else {
			limits.max = limit
		}
	}
	return limits, ""
}

// broken_rule names the first field that breaks its rule, using the words of the tag.
@(private)
broken_rule :: proc(value: any) -> (problem: string) {
	#partial switch t in runtime.type_info_base(type_info_of(value.id)).variant {
	case ^runtime.Type_Info_Struct:
		for i in 0 ..< t.field_count {
			field := any{rawptr(uintptr(value.data) + t.offsets[i]), plain_type(t.types[i]).id}
			if is_maybe(t.types[i]) && !has_value(field.data, t.types[i]) {
				continue
			}
			if limits, _ := limits_of(reflect.Struct_Tag(t.tags[i])); limits != {} {
				size, _ := measure(field)
				switch {
				case limits.required && size == 0:
					return fmt.aprintf("%s: required", t.names[i])
				case limits.min != nil && size < limits.min.?:
					return fmt.aprintf("%s: min=%v", t.names[i], limits.min.?)
				case limits.max != nil && size > limits.max.?:
					return fmt.aprintf("%s: max=%v", t.names[i], limits.max.?)
				}
			}
			if problem = broken_rule(field); problem != "" {
				return fmt.aprintf("%s.%s", t.names[i], problem)
			}
		}
	case ^runtime.Type_Info_Slice:
		slice := (^runtime.Raw_Slice)(value.data)
		for i in 0 ..< slice.len {
			element := any{rawptr(uintptr(slice.data) + uintptr(i * t.elem_size)), t.elem.id}
			if problem = broken_rule(element); problem != "" {
				return fmt.aprintf("%d.%s", i, problem)
			}
		}
	}
	return ""
}

// bad_rule checks the tags themselves, once, when the app opens.
@(private)
bad_rule :: proc(type: ^runtime.Type_Info) -> (problem: string) {
	#partial switch t in runtime.type_info_base(type).variant {
	case ^runtime.Type_Info_Struct:
		for i in 0 ..< t.field_count {
			limits: Limits
			limits, problem = limits_of(reflect.Struct_Tag(t.tags[i]))
			field := plain_type(t.types[i])
			if _, measurable := measure({nil, field.id}); problem == "" && limits != {} && !measurable {
				problem = fmt.aprintf("a rule cannot apply to %v", field.id)
			}
			if problem == "" {
				problem = bad_rule(field)
			}
			if problem != "" {
				return fmt.aprintf("%s: %s", t.names[i], problem)
			}
		}
	case ^runtime.Type_Info_Slice:
		return bad_rule(t.elem)
	}
	return ""
}

// measure is the number a rule compares. A nil value only asks whether the type has one.
@(private)
measure :: proc(value: any) -> (size: f64, measurable: bool) {
	#partial switch t in runtime.type_info_base(type_info_of(value.id)).variant {
	case ^runtime.Type_Info_String:
		if value.data != nil {
			size = f64(utf8.rune_count_in_string((^string)(value.data)^))
		}
		return size, true
	case ^runtime.Type_Info_Slice:
		if value.data != nil {
			size = f64((^runtime.Raw_Slice)(value.data).len)
		}
		return size, true
	case ^runtime.Type_Info_Integer:
		if value.data != nil && t.signed {
			number, _ := reflect.as_i64(value)
			size = f64(number)
		} else if value.data != nil {
			number, _ := reflect.as_u64(value)
			size = f64(number)
		}
		return size, true
	case ^runtime.Type_Info_Float:
		if value.data != nil {
			size, _ = reflect.as_f64(value)
		}
		return size, true
	}
	return 0, false
}
