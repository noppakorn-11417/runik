package vow

import "base:runtime"
import "core:encoding/json"
import "core:fmt"
import "core:math"
import "core:mem"
import "core:reflect"
import "core:strconv"
import "core:strings"
import "core:unicode"
import "core:unicode/utf8"

// JSON for plain data, both ways, led by the type.
//
// core:encoding/json reads "3" as a number, wraps a number that is too large, and takes null or a missing
// field for zero. Each of those stores something nobody sent, so reading here is strict: the text holds
// exactly what the type says, or it is refused. A Maybe(T) field is the one thing that may be left out,
// and it is left out again when it is written.

@(private)
Reader :: struct {
	tokens:  json.Parser,
	path:    [dynamic]string, // where the reader is, to name a problem: lines, 0, count
	problem: string,
}

// from_json reads a value of a type. Everything it returns lives in context.allocator.
@(private)
from_json :: proc(text: string, type: ^runtime.Type_Info) -> (value: rawptr, problem: string) {
	r: Reader
	value = new_value(type)
	if start_reading(&r, text) {
		read_value(&r, type, value)
	}
	return value, r.problem
}

@(private)
new_value :: proc(type: ^runtime.Type_Info) -> rawptr {
	value, _ := mem.alloc(max(type.size, 1), type.align)
	return value
}

// start_reading checks the syntax of the whole text, so what follows only has to look at the types.
@(private)
start_reading :: proc(r: ^Reader, text: string) -> bool {
	if !utf8.valid_string(text) || !json.is_valid(transmute([]byte)text, .JSON, true) {
		return wrong(r, "not valid JSON")
	}
	r.tokens = json.make_parser(text, .JSON, true)
	return true
}

@(private)
wrong :: proc(r: ^Reader, what: string) -> bool {
	r.problem = what
	if len(r.path) > 0 {
		r.problem = fmt.aprintf("%s: %s", strings.join(r.path[:], "."), what)
	}
	return false
}

@(private = "file")
read_value :: proc(r: ^Reader, type: ^runtime.Type_Info, out: rawptr) -> bool {
	#partial switch t in runtime.type_info_base(type).variant {
	case ^runtime.Type_Info_Union:
		read_value(r, t.variants[0], out) or_return
		reflect.set_union_variant_raw_tag({out, type.id}, 1)
		return true
	case ^runtime.Type_Info_Struct:
		given := make([]bool, t.field_count)
		read_fields(r, t, out, given) or_return
		return nothing_missing(r, t, given)
	case ^runtime.Type_Info_Slice:
		return read_slice(r, t, out)
	}

	token := r.tokens.curr_token
	json.advance_token(&r.tokens)
	text := token.text
	if token.kind == .String {
		if has_half_a_pair(text) {
			return wrong(r, "not a text that can be stored")
		}
		text, _ = json.unquote_string(token, .JSON)
	}
	return read_scalar(r, token.kind, text, type, out)
}

// has_half_a_pair finds a \ud83e without the \udd5a that completes the character. core puts U+FFFD there.
@(private = "file")
has_half_a_pair :: proc(quoted: string) -> bool {
	is_open := false
	for i := 0; i < len(quoted); i += 1 {
		unit: u64
		if quoted[i] == '\\' {
			i += 1
			if quoted[i] == 'u' {
				unit, _ = strconv.parse_u64_of_base(quoted[i + 1:i + 5], 16)
				i += 4
			}
		}
		if closes := unit >= 0xdc00 && unit < 0xe000; closes != is_open {
			return true
		}
		is_open = unit >= 0xd800 && unit < 0xdc00
	}
	return false
}

@(private)
read_fields :: proc(r: ^Reader, t: ^runtime.Type_Info_Struct, out: rawptr, given: []bool) -> bool {
	if r.tokens.curr_token.kind != .Open_Brace {
		return wrong(r, "wrong type")
	}
	json.advance_token(&r.tokens)
	for r.tokens.curr_token.kind != .Close_Brace {
		name, _ := json.unquote_string(r.tokens.curr_token, .JSON)
		json.advance_token(&r.tokens) // the name
		json.advance_token(&r.tokens) // the colon

		append(&r.path, name)
		i := claim(r, t, name, given) or_return
		read_value(r, t.types[i], rawptr(uintptr(out) + t.offsets[i])) or_return
		pop(&r.path)

		if r.tokens.curr_token.kind == .Comma {
			json.advance_token(&r.tokens)
		}
	}
	json.advance_token(&r.tokens)
	return true
}

// claim finds the field a name belongs to. Every field is given once.
@(private)
claim :: proc(r: ^Reader, t: ^runtime.Type_Info_Struct, name: string, given: []bool) -> (index: int, ok: bool) {
	for i in 0 ..< int(t.field_count) {
		if t.names[i] == name {
			if given[i] {
				return 0, wrong(r, "given twice")
			}
			given[i] = true
			return i, true
		}
	}
	return 0, wrong(r, "unknown field")
}

@(private)
nothing_missing :: proc(r: ^Reader, t: ^runtime.Type_Info_Struct, given: []bool) -> bool {
	for is_given, i in given {
		if !is_given && !is_maybe(t.types[i]) {
			append(&r.path, t.names[i])
			return wrong(r, "missing")
		}
	}
	return true
}

@(private = "file")
read_slice :: proc(r: ^Reader, t: ^runtime.Type_Info_Slice, out: rawptr) -> bool {
	if r.tokens.curr_token.kind != .Open_Bracket {
		return wrong(r, "wrong type")
	}
	json.advance_token(&r.tokens)
	list: runtime.Raw_Slice
	room := 0
	for r.tokens.curr_token.kind != .Close_Bracket {
		if list.len == room {
			room = max(4, room * 2)
			data, _ := mem.alloc(room * t.elem_size, t.elem.align)
			mem.copy(data, list.data, list.len * t.elem_size)
			list.data = data
		}
		append(&r.path, fmt.aprint(list.len))
		read_value(r, t.elem, rawptr(uintptr(list.data) + uintptr(list.len * t.elem_size))) or_return
		pop(&r.path)
		list.len += 1

		if r.tokens.curr_token.kind == .Comma {
			json.advance_token(&r.tokens)
		}
	}
	json.advance_token(&r.tokens)
	(^runtime.Raw_Slice)(out)^ = list
	return true
}

// read_url_text stores a part of the URL. It arrives as text, so the type decides how to read it.
@(private)
read_url_text :: proc(r: ^Reader, text: string, type: ^runtime.Type_Info, out: rawptr) -> bool {
	kind := json.Token_Kind.Invalid
	#partial switch t in runtime.type_info_base(type).variant {
	case ^runtime.Type_Info_Union:
		read_url_text(r, text, t.variants[0], out) or_return
		reflect.set_union_variant_raw_tag({out, type.id}, 1)
		return true
	case ^runtime.Type_Info_String, ^runtime.Type_Info_Enum:
		kind = .String
	case:
		switch {
		case text == "true":
			kind = .True
		case text == "false":
			kind = .False
		case json.is_valid_number(text, .JSON):
			kind = .Float if strings.contains_any(text, ".eE") else .Integer
		}
	}
	return read_scalar(r, kind, text, type, out)
}

// read_scalar stores one number, bool, text or enum. The machines this runs on are little-endian, so the
// low bytes of a wide number are the narrow one.
@(private = "file")
read_scalar :: proc(r: ^Reader, kind: json.Token_Kind, text: string, type: ^runtime.Type_Info, out: rawptr) -> bool {
	#partial switch t in runtime.type_info_base(type).variant {
	case ^runtime.Type_Info_String:
		if kind != .String {
			break
		}
		if !utf8.valid_string(text) || strings.index_byte(text, 0) >= 0 {
			return wrong(r, "not a text that can be stored") // Postgres has no zero character
		}
		(^string)(out)^ = text
		return true

	case ^runtime.Type_Info_Enum:
		if kind != .String {
			break
		}
		member, known := reflect.enum_from_name_any(type.id, text)
		if !known {
			return wrong(r, fmt.aprintf("not one of %s", strings.join(t.names, ", ")))
		}
		mem.copy(out, &member, type.size)
		return true

	case ^runtime.Type_Info_Boolean:
		if kind != .True && kind != .False {
			break
		}
		(^bool)(out)^ = kind == .True
		return true

	case ^runtime.Type_Info_Integer:
		if kind != .Integer {
			break
		}
		// JSON has no leading zeros, and no 64-bit number has more than 20 digits.
		if len(strings.trim_prefix(text, "-")) > 20 {
			return wrong(r, "out of range")
		}
		number, _ := strconv.parse_i128_of_base(text, 10)
		bits := uint(type.size * 8)
		lowest, highest := i128(0), i128(1) << bits - 1
		if t.signed {
			lowest, highest = -(i128(1) << (bits - 1)), i128(1) << (bits - 1) - 1
		}
		if number < lowest || number > highest {
			return wrong(r, "out of range")
		}
		mem.copy(out, &number, type.size)
		return true

	case ^runtime.Type_Info_Float:
		if kind != .Integer && kind != .Float {
			break
		}
		number, _ := strconv.parse_f64(text)
		if type.size == 4 {
			(^f32)(out)^ = f32(number)
			number = f64(f32(number))
		} else {
			(^f64)(out)^ = number
		}
		if math.is_inf(number) {
			return wrong(r, "out of range")
		}
		return true
	}
	return wrong(r, "wrong type")
}

// to_json writes a value. It fails only on a number JSON does not have: NaN and the infinities.
@(private)
to_json :: proc(value: any) -> (text: string, ok: bool) {
	b := strings.builder_make(0, 256)
	ok = write_json(&b, value.data, type_info_of(value.id))
	return strings.to_string(b), ok
}

@(private = "file")
write_json :: proc(b: ^strings.Builder, data: rawptr, type: ^runtime.Type_Info) -> bool {
	value := any{data, type.id}
	#partial switch t in runtime.type_info_base(type).variant {
	case ^runtime.Type_Info_String:
		write_text(b, (^string)(data)^)
		return true
	case ^runtime.Type_Info_Enum:
		write_text(b, reflect.enum_string(value))
		return true
	case ^runtime.Type_Info_Boolean:
		on, _ := reflect.as_bool(value)
		strings.write_string(b, "true" if on else "false")
		return true
	case ^runtime.Type_Info_Integer:
		digits: [32]byte
		if t.signed {
			number, _ := reflect.as_i64(value)
			strings.write_string(b, strconv.write_int(digits[:], number, 10))
		} else {
			number, _ := reflect.as_u64(value)
			strings.write_string(b, strconv.write_uint(digits[:], number, 10))
		}
		return true
	case ^runtime.Type_Info_Union:
		return write_json(b, data, t.variants[0])
	case ^runtime.Type_Info_Slice:
		elements := (^runtime.Raw_Slice)(data)
		strings.write_byte(b, '[')
		for i in 0 ..< elements.len {
			if i > 0 {
				strings.write_byte(b, ',')
			}
			write_json(b, rawptr(uintptr(elements.data) + uintptr(i * t.elem_size)), t.elem) or_return
		}
		strings.write_byte(b, ']')
		return true
	case ^runtime.Type_Info_Struct:
		strings.write_byte(b, '{')
		is_first := true
		for i in 0 ..< t.field_count {
			field := rawptr(uintptr(data) + t.offsets[i])
			if is_maybe(t.types[i]) && !has_value(field, t.types[i]) {
				continue
			}
			strings.write_string(b, `"` if is_first else `,"`)
			strings.write_string(b, t.names[i])
			strings.write_string(b, `":`)
			write_json(b, field, t.types[i]) or_return
			is_first = false
		}
		strings.write_byte(b, '}')
		return true
	}
	// Floats, and the ids of Inputs.
	text, err := json.marshal(value, {sort_maps_by_key = true})
	strings.write_bytes(b, text)
	return err == nil
}

// write_text copies text in runs. Letters of every script stay themselves, and so do combining marks:
// core escapes those, which turns every Thai vowel and tone mark into \u0e48, and people read the journal.
// What nobody can see is escaped, so it shows up in a review.
@(private = "file")
write_text :: proc(b: ^strings.Builder, text: string) {
	strings.write_byte(b, '"')
	start := 0
	for i := 0; i < len(text); {
		c := text[i]
		if c >= ' ' && c < 0x7f && c != '"' && c != '\\' {
			i += 1
			continue
		}
		r, width := utf8.decode_rune_in_string(text[i:])
		// The Thai block has no invisible characters, so it can skip the table lookups.
		is_thai := r >= 0x0e01 && r <= 0x0e5b && !(r > 0x0e3a && r < 0x0e3f)
		if c >= 0x80 && width > 1 && (is_thai || unicode.is_print(r) || unicode.is_nonspacing_mark(r) || unicode.is_spacing_mark(r)) {
			i += width
			continue
		}
		strings.write_string(b, text[start:i])
		json.write_json_escaped_rune(strings.to_writer(b), r)
		i += width
		start = i
	}
	strings.write_string(b, text[start:])
	strings.write_byte(b, '"')
}

// A Maybe(T) is the only union in plain data. Its T starts where the Maybe does.
@(private)
is_maybe :: proc(type: ^runtime.Type_Info) -> bool {
	_, ok := runtime.type_info_base(type).variant.(^runtime.Type_Info_Union)
	return ok
}

// plain_type is T for a Maybe(T), and any other type itself.
@(private)
plain_type :: proc(type: ^runtime.Type_Info) -> ^runtime.Type_Info {
	if t, ok := runtime.type_info_base(type).variant.(^runtime.Type_Info_Union); ok {
		return t.variants[0]
	}
	return type
}

@(private)
has_value :: proc(maybe: rawptr, type: ^runtime.Type_Info) -> bool {
	return reflect.union_variant_typeid({maybe, type.id}) != nil
}

// type_text is the type as somebody would write it. Odin prints a Maybe(string) as Maybe($T=string).
@(private)
type_text :: proc(type: ^runtime.Type_Info) -> string {
	#partial switch t in type.variant {
	case ^runtime.Type_Info_Slice:
		return fmt.aprintf("[]%s", type_text(t.elem))
	case ^runtime.Type_Info_Named:
		if is_maybe(type) {
			return fmt.aprintf("Maybe(%s)", type_text(plain_type(type)))
		}
	}
	return fmt.aprint(type.id)
}
