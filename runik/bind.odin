#+build !freestanding
package runik

import "base:runtime"
import "core:fmt"
import "core:mem"
import "core:net"
import "core:reflect"
import "core:slice"
import "core:strconv"
import "core:strings"
import "core:unicode/utf8"

// bind reads a request into the input of its operation. Every field has one place: the path when the
// pattern names it, else the body, or the query for a method that has no body. Where a method has a body,
// the tag of a field can say `from:"query"`, and `from:"body"` for the one field that is the whole body.
// Something in any other place is refused, because ignoring it would hide a mistake of the client. A field with
// `from:"header"` comes in the header that is called like it, and one with `from:"headers"` gets all of them.
@(private)
bind :: proc(r: ^Route, target: string, found: ^Found, sent: Request_Headers, body: string) -> (input: rawptr, problem: string) {
	type := request_type(r)
	fields := runtime.type_info_base(type).variant.(^runtime.Type_Info_Struct)
	input = new_value(type)
	most: [32]bool
	given := most[:fields.field_count] if int(fields.field_count) <= len(most) else make([]bool, fields.field_count)
	body := body
	if r.stream == .In {
		for field, i in r.fields {
			given[i] = field.place == "stream" // which nobody reads in here, see stream.odin
		}
		body = ""
	}
	reader: Reader
	if read_parts(&reader, r, fields, input, given, target, found, sent, body) && nothing_missing(&reader, fields, input, given) {
		return input, broken_rule({input, type.id}) if r.ruled else ""
	}
	return nil, reader.problem
}

// from_request_json reads an input that a story or a record has as one JSON object.
@(private)
from_request_json :: proc(r: ^Route, text: string) -> (input: rawptr, problem: string) {
	type := request_type(r)
	input, problem = from_json(text, type)
	if problem == "" {
		problem = broken_rule({input, type.id})
	}
	return
}

@(private)
request_type :: proc(r: ^Route) -> ^runtime.Type_Info {
	Nothing :: struct {}
	return type_info_of(r.input if r.input != nil else typeid_of(Nothing))
}

// wrong_address says what is wrong with the path, the query or the headers of a request that brings no body yet, because it
// asks for a WebSocket. The rest of the input comes with each message.
@(private)
wrong_address :: proc(app: ^App, r: ^Route, target: string, sent: Request_Headers) -> (problem: string) {
	found: Found = ---
	find_route(app, r.method, target, &found)
	type := request_type(r)
	fields := runtime.type_info_base(type).variant.(^runtime.Type_Info_Struct)
	input := new_value(type)
	given := make([]bool, fields.field_count)
	reader: Reader
	if !read_parts(&reader, r, fields, input, given, target, &found, sent, nil) {
		return reader.problem
	}
	comes_later := make([]bool, fields.field_count)
	for field, i in r.fields {
		comes_later[i] = field.place != "query" && field.place != "header" && !in_path(r, field.name)
		given[i] ||= comes_later[i]
	}
	if !nothing_missing(&reader, fields, input, given) {
		return reader.problem
	}
	for is_later, i in comes_later {
		if problem == "" && !is_later {
			problem = broken_field(fields, i, input)
		}
	}
	return
}

@(private = "file")
read_parts :: proc(reader: ^Reader, r: ^Route, fields: ^runtime.Type_Info_Struct, input: rawptr, given: []bool, target: string, found: ^Found, sent: Request_Headers, body: Maybe(string)) -> bool {
	for param, k in r.from_path {
		i, value := param.field, &found.values[k]
		if value.is_number && param.least <= value.number && value.number <= param.most && !given[i] {
			// The router has read this number on its way. The low bytes of it are the narrow one, as in read_scalar.
			given[i] = true
			mem.copy(rawptr(uintptr(input) + fields.offsets[i]), &value.number, fields.types[i].size)
			continue
		}
		read_url_part(reader, r, fields, input, given, r.fields[i].name, target[value.from:value.to]) or_return
	}
	if r.reads {
		read_headers(reader, r, fields, input, given, sent) or_return
	}
	query := target[min(found.end + 1, len(target)):]

	if !has_body(r) {
		if strings.trim_space(body.? or_else "") != "" {
			return wrong(reader, "this route takes no body")
		}
		return read_query(reader, r, fields, input, given, query, is_marked = false)
	}

	if query != "" && !r.asks {
		return wrong(reader, "this route takes no query")
	}
	// The body comes first, so that a field of the query in it is named as such, and not as given twice.
	if text, is_there := body.?; is_there {
		if _, count := header_of(sent, "content-type"); count > 1 {
			return wrong(reader, "the body has two types: Content-Type is there twice") // and a proxy may have gone by the other one
		}
		if r.form && form_in(sent) != .None {
			read_form(reader, r, fields, input, given, sent, text) or_return
		} else if r.whole >= 0 {
			read_whole_body(reader, r, fields, input, given, sent, text) or_return
		} else if strings.trim_space(text) != "" && !read_object(reader, r, fields, input, given, text) {
			if form_in(sent) != .None {
				reader.problem = "this route takes JSON, and no form"
			}
			return false
		}
	}
	return read_query(reader, r, fields, input, given, query, is_marked = true)
}

// read_object reads a body that is a JSON object with fields of the input.
@(private = "file")
read_object :: proc(reader: ^Reader, r: ^Route, fields: ^runtime.Type_Info_Struct, input: rawptr, given: []bool, body: string) -> bool {
	NO_OBJECT :: "the body is not a JSON object"
	start_reading(reader, body)
	if peek(reader) != '{' {
		return wrong(reader, NO_OBJECT)
	}
	before := slice.clone(given)
	if !read_fields(reader, fields, input, given) || !at_end(reader) {
		if !is_json(body) {
			reader.problem = NO_OBJECT
		}
		return false
	}
	for i in 0 ..< int(fields.field_count) {
		if given[i] && !before[i] && r.fields[i].place != "" {
			return wrong(reader, fmt.aprintf("%s: this comes in %s, not in the body", r.fields[i].name, "a header" if strings.has_prefix(r.fields[i].place, "header") else "the query"))
		}
	}
	return true
}

// ---- forms

@(private = "file")
Form :: enum {
	None,
	Urlencoded,
	Multipart,
}

// says_other_letters tells whether a Content-Type names a charset in which a text of these bytes is not what it is in UTF-8.
@(private = "file")
says_other_letters :: proc(content_type: string, text: []byte) -> bool {
	_, _, rest := strings.partition(content_type, ";")
	for parameter in strings.split_iterator(&rest, ";") {
		name, _, value := strings.partition(parameter, "=")
		if !strings.equal_fold(strings.trim_space(name), "charset") {
			continue
		}
		switch strings.to_lower(strings.trim(value, " \t\"'")) {
		case "utf-8", "utf8", "us-ascii":
		case "iso-8859-1": // which the client of Apache says with every text
			for c in text {
				if c >= 0x80 {
					return true
				}
			}
		case:
			return true
		}
	}
	return false
}

// form_in tells by the Content-Type how a body comes. Everything that is no form counts as JSON.
@(private = "file")
form_in :: proc(sent: Request_Headers) -> Form {
	content_type, _ := header_of(sent, "content-type")
	kind, _, _ := strings.partition(content_type, ";")
	switch strings.to_lower(strings.trim_space(kind)) {
	case "application/x-www-form-urlencoded":
		return .Urlencoded
	case "multipart/form-data":
		return .Multipart
	}
	return .None
}

// read_form reads what a form of HTML sends into the same input that the JSON of a script gives. A form says some things in
// another way:
//
//	a number, a time or a word that was left empty comes as an empty text      it is not there
//	a box that is ticked and has no value of its own comes as "on"             true
//	a box that is not ticked does not come                                     it is not there
//	a line break in a text comes as \r\n                                       \n, as the browser has counted it
//	a file that nobody has picked comes with no name and no bytes              it is not there
//	a list comes as one field for each, and an empty one not at all            it is there, and empty
@(private = "file")
read_form :: proc(reader: ^Reader, r: ^Route, fields: ^runtime.Type_Info_Struct, input: rawptr, given: []bool, sent: Request_Headers, body: string) -> bool {
	parts: []Form_Part
	content_type, _ := header_of(sent, "content-type")
	if form_in(sent) == .Multipart {
		parts, reader.problem = read_multipart(transmute([]byte)body, content_type)
	} else if says_other_letters(content_type, transmute([]byte)body) {
		reader.problem = "a form is UTF-8, and its Content-Type says something else"
	} else {
		parts, reader.problem = read_urlencoded(transmute([]byte)body)
	}
	if reader.problem != "" {
		return false
	}
	rooms := make([]int, len(given)) // in each list
	came := make([]bool, len(given)) // also when it was empty
	for part in parts {
		append(&reader.path, part.name)
		i := -1
		for field, k in r.fields {
			if field.name == part.name {
				i = k
				break
			}
		}
		if i < 0 {
			return wrong(reader, "unknown field")
		}
		if place := r.fields[i].place; place != "" {
			return wrong(reader, fmt.aprintf("this comes in %s, not in the form", "a header" if strings.has_prefix(place, "header") else "the query"))
		}
		type, out := plain_type(fields.types[i]), rawptr(uintptr(input) + fields.offsets[i])
		is_there: bool
		if t, is_list := runtime.type_info_base(type).variant.(^runtime.Type_Info_Slice); is_list {
			list := (^runtime.Raw_Slice)(out)
			append(&reader.path, list.len)
			is_there = read_form_value(reader, part, t.elem, room_for_next(list, &rooms[i], t)) or_return
			pop(&reader.path)
			list.len += int(is_there)
		} else if given[i] || came[i] {
			return wrong(reader, "given twice")
		} else {
			is_there = read_form_value(reader, part, type, out) or_return
			given[i], came[i] = is_there, true
		}
		if is_there && is_maybe(fields.types[i]) {
			reflect.set_union_variant_raw_tag({out, fields.types[i].id}, 1)
		}
		pop(&reader.path)
	}
	for &is_given, i in given {
		_, is_list := runtime.type_info_base(fields.types[i]).variant.(^runtime.Type_Info_Slice)
		is_given ||= is_list && r.fields[i].place == ""
	}
	return true
}

@(private = "file")
read_form_value :: proc(reader: ^Reader, part: Form_Part, type: ^runtime.Type_Info, out: rawptr) -> (is_there, ok: bool) {
	filename, is_file := part.filename.?
	if type.id == File {
		if !is_file {
			return false, wrong(reader, `not a file: the form needs enctype="multipart/form-data"`)
		}
		if filename == "" {
			// A browser sends that when nobody has picked a file. With bytes in it, one reader has a file and another one nothing.
			return false, len(part.contents) == 0 || wrong(reader, "a file without a name")
		}
		file := (^File)(out)
		file^ = {contents = Bytes(part.contents), filename = filename}
		if part.content_type != "" {
			file.content_type = part.content_type
		}
		return true, true
	}
	kind, _, _ := strings.partition(part.content_type, ";")
	if is_file || strings.equal_fold(strings.trim_space(kind), "application/octet-stream") { // which is a file for some, also without a name
		return false, wrong(reader, "this is a file, and the field takes none")
	}
	if says_other_letters(part.content_type, part.contents) {
		return false, wrong(reader, "a text is UTF-8, and its Content-Type says something else")
	}
	text := string(part.contents)
	if is_text(type) {
		text, _ = strings.replace_all(text, "\r\n", "\n")
	} else if text == "" {
		return false, true
	} else if _, is_box := runtime.type_info_base(type).variant.(^runtime.Type_Info_Boolean); is_box && text == "on" {
		text = "true"
	} else {
		text = typed_number(text, type)
	}
	return true, read_url_text(reader, text, type, out)
}

// wrong_form says why an operation cannot take a form.
@(private)
wrong_form :: proc(r: ^Route) -> (problem: string) {
	if r.messages || !has_body(r) {
		return "a form comes in the body of a request, and this has none"
	}
	fields := runtime.type_info_base(request_type(r)).variant.(^runtime.Type_Info_Struct)
	for i in 0 ..< int(fields.field_count) {
		type := plain_type(fields.types[i])
		if t, is_list := runtime.type_info_base(type).variant.(^runtime.Type_Info_Slice); is_list && type.id != Bytes {
			type = t.elem
		}
		place := place_of(fields, i)
		switch {
		case place == "body":
			return fmt.aprintf("%s: a form has fields with names, so the body cannot be one value", fields.names[i])
		case place == "" && type.id != File && !is_one_value(type):
			return fmt.aprintf("%s: a field of a form is one value, a runik.File, or a list of these", fields.names[i])
		}
	}
	return ""
}

// ---- the query

// read_query reads the pairs of the query. Where the method has a body, only a field marked for the query
// takes one.
@(private = "file")
read_query :: proc(reader: ^Reader, r: ^Route, fields: ^runtime.Type_Info_Struct, input: rawptr, given: []bool, query: string, is_marked: bool) -> bool {
	if query == "" {
		return true
	}
	pairs, _ := strings.replace_all(query, "+", " ")
	for pair in strings.split_iterator(&pairs, "&") {
		if pair != "" {
			name, _, value := strings.partition(pair, "=")
			read_url_part(reader, r, fields, input, given, name, value, "query" if is_marked else "") or_return
		}
	}
	return true
}

// read_whole_body reads the one field that is the whole body: a text, a number, a bool or a time as it would
// stand in a URL, bytes and a file as they are, and anything else as JSON.
@(private = "file")
read_whole_body :: proc(reader: ^Reader, r: ^Route, fields: ^runtime.Type_Info_Struct, input: rawptr, given: []bool, sent: Request_Headers, body: string) -> bool {
	i := r.whole
	type, out := fields.types[i], rawptr(uintptr(input) + fields.offsets[i])
	given[i] = true
	kind := body_kind(type)
	if kind == .Bytes {
		(^Bytes)(out)^ = Bytes(transmute([]byte)body)
		return true
	}
	if kind == .File {
		file := (^File)(out)
		file.contents = Bytes(transmute([]byte)body)
		if type, _ := header_of(sent, "content-type"); type != "" {
			if !utf8.valid_string(type) {
				return wrong(reader, "the Content-Type is not UTF-8")
			}
			file.content_type = type
		}
		return true
	}
	append(&reader.path, r.fields[i].name)
	if body == "" && !(kind == .Text && is_text(type)) {
		return wrong(reader, "missing")
	}
	#partial switch kind {
	case .Text:
		read_url_text(reader, body, type, out) or_return
	case .Json:
		start_reading(reader, body)
		if !read_value(reader, type, out) || !at_end(reader) {
			if !is_json(body) {
				resize(&reader.path, 1)
				wrong(reader, NOT_JSON)
			}
			return false
		}
	}
	pop(&reader.path)
	return true
}

// Body says how a value that is a whole body is written, in a request and in an answer, as TypeSpec says.
@(private)
Body :: enum {
	Json,
	Text, // text/plain, as in a URL: 55, true, 2026-12-23T09:00:02.000Z
	Bytes, // application/octet-stream, as they are
	File, // as they are too, with the type that it says
}

@(private)
body_kind :: proc(type: ^runtime.Type_Info) -> Body {
	switch type.id {
	case Time:
		return .Text
	case Bytes:
		return .Bytes
	case File:
		return .File
	}
	#partial switch _ in runtime.type_info_base(type).variant {
	case ^runtime.Type_Info_String, ^runtime.Type_Info_Integer, ^runtime.Type_Info_Float, ^runtime.Type_Info_Boolean:
		return .Text
	}
	return .Json
}

@(private)
is_text :: proc(type: ^runtime.Type_Info) -> bool {
	_, is_string := runtime.type_info_base(type).variant.(^runtime.Type_Info_String)
	return is_string
}

// read_url_part reads one part of the path or of the query. A field that has a place of its own takes only
// what comes from there.
@(private = "file")
read_url_part :: proc(reader: ^Reader, r: ^Route, fields: ^runtime.Type_Info_Struct, input: rawptr, given: []bool, encoded_name, encoded_text: string, place := "") -> bool {
	name, name_ok := net.percent_decode(encoded_name)
	text, text_ok := net.percent_decode(encoded_text)
	if !name_ok || !text_ok {
		return wrong(reader, "the URL is not valid percent-encoding")
	}
	append(&reader.path, name)
	i := -1
	for field, k in r.fields {
		if field.name == name {
			i = k
			break
		}
	}
	switch {
	case i < 0:
		return wrong(reader, "unknown field")
	case strings.has_prefix(r.fields[i].place, "header"):
		return wrong(reader, "this comes in a header, not in the query")
	case place != "" && r.fields[i].place != place:
		return wrong(reader, "this comes in the body, not in the query")
	case given[i]:
		return wrong(reader, "given twice")
	}
	given[i] = true
	read_url_text(reader, text, fields.types[i], rawptr(uintptr(input) + fields.offsets[i])) or_return
	pop(&reader.path)
	return true
}

// Limits are what a field may demand, as in `rule:"min=1 max=80"`. Text is measured in characters, a list
// in elements.
@(private)
Limits :: struct {
	min, max: Maybe(f64),
}

@(private)
limits_of :: proc(tag: reflect.Struct_Tag) -> (limits: Limits, problem: string) {
	text := reflect.struct_tag_get(tag, "rule")
	for word in strings.fields_iterator(&text) {
		name, _, number := strings.partition(word, "=")
		limit, is_number := strconv.parse_f64(number)
		switch {
		case !is_number:
			return limits, fmt.aprintf("rule %q needs a number", word)
		case name == "min":
			limits.min = limit
		case name == "max":
			limits.max = limit
		case:
			return limits, fmt.aprintf("rule %q is neither min nor max", name)
		}
	}
	return limits, ""
}

// has_rule says whether a value of this type can break a rule at all. Most inputs cannot.
@(private)
has_rule :: proc(type: ^runtime.Type_Info) -> bool {
	#partial switch t in runtime.type_info_base(plain_type(type)).variant {
	case ^runtime.Type_Info_Struct:
		for i in 0 ..< t.field_count {
			if limits, _ := limits_of(reflect.Struct_Tag(t.tags[i])); limits != {} || has_rule(t.types[i]) {
				return true
			}
		}
	case ^runtime.Type_Info_Slice:
		return has_rule(t.elem)
	}
	return false
}

// broken_rule names the first field that breaks its rule, using the words of the tag.
@(private)
broken_rule :: proc(value: any) -> (problem: string) {
	#partial switch t in runtime.type_info_base(type_info_of(value.id)).variant {
	case ^runtime.Type_Info_Struct:
		for i in 0 ..< t.field_count {
			if problem = broken_field(t, int(i), value.data); problem != "" {
				return
			}
		}
	case ^runtime.Type_Info_Slice:
		if is_flat(t.elem) {
			return ""
		}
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

// broken_field looks at one field of a struct, and at what is in it.
@(private = "file")
broken_field :: proc(t: ^runtime.Type_Info_Struct, i: int, data: rawptr) -> (problem: string) {
	field := any{rawptr(uintptr(data) + t.offsets[i]), plain_type(t.types[i]).id}
	if is_maybe(t.types[i]) && !has_value(field.data, t.types[i]) {
		return ""
	}
	if limits, _ := limits_of(reflect.Struct_Tag(t.tags[i])); limits != {} {
		size, _ := measure(field)
		switch {
		case limits.min != nil && size < limits.min.?:
			return fmt.aprintf("%s: min=%v", json_name(t, i), limits.min.?)
		case limits.max != nil && size > limits.max.?:
			return fmt.aprintf("%s: max=%v", json_name(t, i), limits.max.?)
		}
	}
	if problem = broken_rule(field); problem != "" {
		return fmt.aprintf("%s.%s", json_name(t, i), problem)
	}
	return ""
}

// bad_rule checks the tags themselves, once, when the app opens. A default is one of them.
@(private)
bad_rule :: proc(type: ^runtime.Type_Info) -> (problem: string) {
	#partial switch t in runtime.type_info_base(type).variant {
	case ^runtime.Type_Info_Struct:
		for i in 0 ..< t.field_count {
			tag, field := reflect.Struct_Tag(t.tags[i]), plain_type(t.types[i])
			limits: Limits
			limits, problem = limits_of(tag)
			if _, measurable := measure({nil, field.id}); problem == "" && limits != {} && !measurable {
				problem = fmt.aprintf("a rule cannot apply to %v", field.id)
			}
			if text, has_default := reflect.struct_tag_lookup(tag, "default"); problem == "" && has_default {
				value := new_value(field)
				defer free(value)
				r: Reader
				if is_maybe(t.types[i]) {
					problem = "a field with a default is always there, so it is no Maybe"
				} else if !read_url_text(&r, text, field, value) {
					problem = fmt.aprintf("default %q: %s", text, r.problem)
				}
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
