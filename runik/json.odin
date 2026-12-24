#+build !freestanding
package runik

import "base:runtime"
import "core:encoding/base64"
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
// exactly what the type says, or it is refused. Two kinds of field may be left out: one with a default in the
// contract, and a Maybe(T), which is left out again when it is written.
//
// Reading goes through the text once. The type says what has to come next, and what comes has to be JSON.
// Only when something is refused does core look at the whole text: whether it is JSON at all is the first thing
// that somebody has to know, whatever the reader did not like.

@(private)
Reader :: struct {
	text:    string,
	at:      int, // the next byte
	path:    [dynamic]union {string, int}, // where the reader is, to name a problem: lines, 0, count
	problem: string,
	// The elements of the lists and the members of the objects of a Json that are open. Each gets a slice of
	// its own size when it ends, so nothing is copied twice.
	values:  [dynamic]Json,
	members: [dynamic]Json_Member,
}

@(private)
NOT_JSON :: "not valid JSON"

// JSON_DEPTH is how many lists and objects a Json may have inside of each other. Whatever reads, writes or copies
// one stops there, so that no side runs out of its stack.
@(private)
JSON_DEPTH :: 64
@(private)
TOO_DEEP :: "deeper than 64 levels of lists and objects"

// from_json reads a value of a type. A text in it is a part of `text` where nothing in it was escaped, so
// `text` has to live as long as the value. Everything else lives in context.allocator.
from_json :: proc(text: string, type: ^runtime.Type_Info) -> (value: rawptr, problem: string) {
	r: Reader
	start_reading(&r, text)
	value = new_value(type)
	if !read_value(&r, type, value) || !at_end(&r) {
		problem = r.problem if is_json(text) else NOT_JSON
	}
	return
}

// start_reading begins with a text. Some programs put a mark in front of one, to say that it is UTF-8.
@(private)
start_reading :: proc(r: ^Reader, text: string) {
	r.text, r.at = text, len("\ufeff") if strings.has_prefix(text, "\ufeff") else 0
}

@(private)
new_value :: proc(type: ^runtime.Type_Info) -> rawptr {
	value, _ := mem.alloc(max(type.size, 1), type.align)
	return value
}

// is_json says whether a text is JSON from its first byte to its last.
@(private)
is_json :: proc(text: string) -> bool {
	// core takes a zero byte at the end for the end of the text, and JSON has none anywhere.
	return utf8.valid_string(text) && strings.index_byte(text, 0) < 0 && json.is_valid(transmute([]byte)text, .JSON, true)
}

@(private)
wrong :: proc(r: ^Reader, what: string) -> bool {
	r.problem = what
	if len(r.path) > 0 {
		b := strings.builder_make()
		for place, i in r.path {
			if i > 0 {
				strings.write_byte(&b, '.')
			}
			switch p in place {
			case string:
				strings.write_string(&b, p)
			case int:
				strings.write_int(&b, p)
			}
		}
		fmt.sbprintf(&b, ": %s", what)
		r.problem = strings.to_string(b)
	}
	return false
}

// peek moves to the next byte that is not a space, and gives it. It is 0 at the end of the text.
@(private)
peek :: proc(r: ^Reader) -> byte {
	for r.at < len(r.text) {
		switch c := r.text[r.at]; c {
		case ' ', '\t', '\n', '\r':
			r.at += 1
		case:
			return c
		}
	}
	return 0
}

// next moves past a byte when it is the one that comes next.
@(private)
next :: proc(r: ^Reader, c: byte) -> bool {
	if peek(r) != c {
		return false
	}
	r.at += 1
	return true
}

@(private)
at_end :: proc(r: ^Reader) -> bool {
	return peek(r) == 0 && r.at == len(r.text) || wrong(r, NOT_JSON)
}

// more goes to the next element of a list or an object, or past its end.
@(private)
more :: proc(r: ^Reader, is_first: ^bool, end: byte) -> (is_there, ok: bool) {
	if next(r, end) {
		return false, true
	}
	if !is_first^ && (!next(r, ',') || peek(r) == end) {
		return false, wrong(r, NOT_JSON)
	}
	is_first^ = false
	return true, true
}

@(private)
read_value :: proc(r: ^Reader, type: ^runtime.Type_Info, out: rawptr) -> bool {
	if type.id == Json {
		return read_json(r, (^Json)(out), 0)
	}
	if type.id == Bytes {
		if peek(r) != '"' {
			return wrong(r, "wrong type")
		}
		text, _ := read_text(r) or_return
		data, err := base64.decode(text, options = {.Strict})
		if err != nil {
			return wrong(r, "not base64")
		}
		(^Bytes)(out)^ = Bytes(data)
		return true
	}
	#partial switch t in runtime.type_info_base(type).variant {
	case ^runtime.Type_Info_Union:
		read_value(r, t.variants[0], out) or_return
		reflect.set_union_variant_raw_tag({out, type.id}, 1)
		return true
	case ^runtime.Type_Info_Struct:
		given := make([]bool, t.field_count)
		read_fields(r, t, out, given) or_return
		return nothing_missing(r, t, out, given)
	case ^runtime.Type_Info_Slice:
		return read_slice(r, t, out)
	}

	switch c := peek(r); c {
	case '"':
		text, is_whole := read_text(r) or_return
		if !is_whole {
			return wrong(r, "not a text that can be stored")
		}
		return read_scalar(r, .String, text, type, out)
	case '-', '0' ..= '9':
		text, is_integer := read_number(r) or_return
		if !is_integer {
			if _, wants_integer := runtime.type_info_base(type).variant.(^runtime.Type_Info_Integer); wants_integer {
				if whole, is_whole := whole_number(text); is_whole {
					return read_scalar(r, .Integer, whole, type, out)
				}
			}
		}
		return read_scalar(r, .Integer if is_integer else .Float, text, type, out)
	case 't':
		read_word(r, "true") or_return
		return read_scalar(r, .True, "true", type, out)
	case 'f':
		read_word(r, "false") or_return
		return read_scalar(r, .False, "false", type, out)
	}
	return wrong(r, "wrong type")
}

// read_json reads any value. The elements of a list wait on a stack of the reader until its end.
@(private = "file")
read_json :: proc(r: ^Reader, out: ^Json, depth: int) -> bool {
	switch peek(r) {
	case '[':
		if depth == JSON_DEPTH {
			return wrong(r, TOO_DEEP)
		}
		r.at += 1
		first := len(r.values)
		is_first := true
		for (more(r, &is_first, ']') or_return) {
			value: Json
			read_json(r, &value, depth + 1) or_return
			append(&r.values, value)
		}
		list := make([]Json, len(r.values) - first) if len(r.values) > first else []Json{}
		copy(list, r.values[first:])
		resize(&r.values, first)
		out^ = list
		return true
	case '{':
		if depth == JSON_DEPTH {
			return wrong(r, TOO_DEEP)
		}
		r.at += 1
		first := len(r.members)
		is_first := true
		for (more(r, &is_first, '}') or_return) {
			member: Json_Member
			is_whole: bool
			member.name, is_whole = read_text(r) or_return
			if !is_whole {
				return wrong(r, "not a text that can be stored")
			}
			if !next(r, ':') {
				return wrong(r, NOT_JSON)
			}
			read_json(r, &member.value, depth + 1) or_return
			append(&r.members, member)
		}
		members := make([]Json_Member, len(r.members) - first) if len(r.members) > first else []Json_Member{}
		copy(members, r.members[first:])
		resize(&r.members, first)
		out^ = members
		return true
	case '"':
		text, is_whole := read_text(r) or_return
		if !is_whole {
			return wrong(r, "not a text that can be stored")
		}
		out^ = text
		return true
	case '-', '0' ..= '9':
		text, is_integer := read_number(r) or_return
		if is_integer {
			whole: i64
			read_scalar(r, .Integer, text, type_info_of(i64), &whole) or_return
			out^ = whole
			return true
		}
		fraction, _ := strconv.parse_f64(text)
		if math.is_inf(fraction) {
			return wrong(r, "out of range")
		}
		out^ = fraction
		return true
	case 't':
		read_word(r, "true") or_return
		out^ = true
		return true
	case 'f':
		read_word(r, "false") or_return
		out^ = false
		return true
	case 'n':
		read_word(r, "null") or_return
		out^ = nil
		return true
	}
	return wrong(r, NOT_JSON)
}

@(private = "file")
read_word :: proc(r: ^Reader, word: string) -> bool {
	if !strings.has_prefix(r.text[r.at:], word) {
		return wrong(r, NOT_JSON)
	}
	r.at += len(word)
	return true
}

// read_text reads a string. is_whole says that every \ud83e in it has the \udd5a that completes the character.
@(private)
read_text :: proc(r: ^Reader) -> (text: string, is_whole, ok: bool) {
	if !next(r, '"') {
		return "", false, wrong(r, NOT_JSON)
	}
	start := r.at
	is_escaped, is_ascii := false, true
	for r.at < len(r.text) {
		c := r.text[r.at]
		switch {
		case c == '"':
			text = r.text[start:r.at]
			r.at += 1
			if !is_ascii && !utf8.valid_string(text) {
				return "", false, wrong(r, NOT_JSON)
			}
			if !is_escaped {
				return text, true, true
			}
			quoted := r.text[start - 1:r.at]
			is_whole = !has_half_a_pair(quoted)
			text, _ = json.unquote_string({kind = .String, text = quoted}, .JSON)
			return text, is_whole, true
		case c < ' ':
			return "", false, wrong(r, NOT_JSON)
		case c == '\\':
			is_escaped = true
			switch r.text[r.at + 1] if r.at + 1 < len(r.text) else 0 {
			case '"', '\\', '/', 'b', 'f', 'n', 'r', 't':
				r.at += 2
			case 'u':
				if r.at + 6 > len(r.text) || !is_hex(r.text[r.at + 2:r.at + 6]) {
					return "", false, wrong(r, NOT_JSON)
				}
				r.at += 6
			case:
				return "", false, wrong(r, NOT_JSON)
			}
		case:
			is_ascii &&= c < 0x80
			r.at += 1
		}
	}
	return "", false, wrong(r, NOT_JSON)
}

@(private = "file")
is_hex :: proc(digits: string) -> bool {
	for i in 0 ..< len(digits) {
		switch digits[i] {
		case '0' ..= '9', 'a' ..= 'f', 'A' ..= 'F':
		case:
			return false
		}
	}
	return true
}

@(private = "file")
read_number :: proc(r: ^Reader) -> (text: string, is_integer, ok: bool) {
	digits :: proc(r: ^Reader) -> (any_there: bool) {
		for r.at < len(r.text) && r.text[r.at] >= '0' && r.text[r.at] <= '9' {
			r.at += 1
			any_there = true
		}
		return
	}
	is :: proc(r: ^Reader, one, other: byte) -> bool {
		if r.at < len(r.text) && (r.text[r.at] == one || r.text[r.at] == other) {
			r.at += 1
			return true
		}
		return false
	}
	start := r.at
	is(r, '-', '-')
	is_integer = true
	ok = is(r, '0', '0') || digits(r)
	if ok && is(r, '.', '.') {
		is_integer = false
		ok = digits(r)
	}
	if ok && is(r, 'e', 'E') {
		is_integer = false
		is(r, '+', '-')
		ok = digits(r)
	}
	if !ok {
		return "", false, wrong(r, NOT_JSON)
	}
	return r.text[start:r.at], is_integer, true
}

// whole_number writes 5.0 as 5 and 12e1 as 120. JSON has one kind of number, so those are integers too,
// and some clients send them. A number with a fraction is not.
@(private = "file")
whole_number :: proc(text: string) -> (whole: string, ok: bool) {
	mantissa, _, power := strings.partition(text, "e")
	if len(mantissa) == len(text) {
		mantissa, _, power = strings.partition(text, "E")
	}
	before, _, fraction := strings.partition(mantissa, ".")
	fraction = strings.trim_right(fraction, "0")
	shift := 0
	if power != "" {
		shift = strconv.parse_int(strings.trim_prefix(power, "+"), 10) or_return
	}
	digits := fmt.aprintf("%s%s", strings.trim_prefix(before, "-"), fraction)
	shift -= len(fraction)
	if strings.trim_left(digits, "0") == "" {
		return "0", true
	}
	if shift < 0 {
		cut := len(digits) + shift
		if cut < 1 || strings.trim_right(digits[cut:], "0") != "" {
			return "", false
		}
		digits = digits[:cut]
	} else {
		// More zeros than any 64-bit number has are as good as endless ones.
		digits = fmt.aprintf("%s%s", digits, strings.repeat("0", min(shift, 32)))
	}
	digits = strings.trim_left(digits, "0")
	return fmt.aprintf("-%s", digits) if before[0] == '-' else digits, true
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
	if !next(r, '{') {
		return wrong(r, "wrong type")
	}
	is_first := true
	for (more(r, &is_first, '}') or_return) {
		name, _ := read_text(r) or_return
		if !next(r, ':') {
			return wrong(r, NOT_JSON)
		}
		append(&r.path, name)
		i := claim(r, t, name, given) or_return
		read_value(r, t.types[i], rawptr(uintptr(out) + t.offsets[i])) or_return
		pop(&r.path)
	}
	return true
}

// claim finds the field a name belongs to. Every field is given once.
@(private)
claim :: proc(r: ^Reader, t: ^runtime.Type_Info_Struct, name: string, given: []bool) -> (index: int, ok: bool) {
	index = field_named(t, name)
	if index < 0 {
		return 0, wrong(r, "unknown field")
	}
	if given[index] {
		return 0, wrong(r, "given twice")
	}
	given[index] = true
	return index, true
}

// nothing_missing puts the default of the contract where nobody gave a value. It is written in the tag of
// the field the way it would stand in a URL.
@(private)
nothing_missing :: proc(r: ^Reader, t: ^runtime.Type_Info_Struct, out: rawptr, given: []bool) -> bool {
	for is_given, i in given {
		if is_given || is_maybe(t.types[i]) {
			continue
		}
		append(&r.path, json_name(t, i))
		text, has_default := reflect.struct_tag_lookup(reflect.Struct_Tag(t.tags[i]), "default")
		if !has_default {
			return wrong(r, "missing")
		}
		read_url_text(r, text, t.types[i], rawptr(uintptr(out) + t.offsets[i])) or_return
		pop(&r.path)
	}
	return true
}

@(private = "file")
read_slice :: proc(r: ^Reader, t: ^runtime.Type_Info_Slice, out: rawptr) -> bool {
	if !next(r, '[') {
		return wrong(r, "wrong type")
	}
	list: runtime.Raw_Slice
	room := 0
	is_first := true
	for (more(r, &is_first, ']') or_return) {
		if list.len == room {
			room = max(4, room * 2)
			data, _ := mem.alloc(room * t.elem_size, t.elem.align)
			mem.copy(data, list.data, list.len * t.elem_size)
			list.data = data
		}
		append(&r.path, list.len)
		read_value(r, t.elem, rawptr(uintptr(list.data) + uintptr(list.len * t.elem_size))) or_return
		pop(&r.path)
		list.len += 1
	}
	(^runtime.Raw_Slice)(out)^ = list
	return true
}

// read_url_text stores a part of the URL. It arrives as text, so the type decides how to read it.
@(private)
read_url_text :: proc(r: ^Reader, text: string, type: ^runtime.Type_Info, out: rawptr) -> bool {
	kind := json.Token_Kind.Invalid
	#partial switch t in runtime.type_info_base(type).variant {
	case ^runtime.Type_Info_Union:
		if !is_maybe(type) {
			return wrong(r, "wrong type")
		}
		read_url_text(r, text, t.variants[0], out) or_return
		reflect.set_union_variant_raw_tag({out, type.id}, 1)
		return true
	case ^runtime.Type_Info_String, ^runtime.Type_Info_Enum:
		kind = .String
	case:
		switch {
		case type.id == Time:
			kind = .String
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

// read_scalar stores one number, bool, text, enum or time. The machines this runs on are little-endian,
// so the low bytes of a wide number are the narrow one.
@(private = "file")
read_scalar :: proc(r: ^Reader, kind: json.Token_Kind, text: string, type: ^runtime.Type_Info, out: rawptr) -> bool {
	if type.id == Time && kind == .String {
		if (^Time)(out)^, r.problem = read_time(text); r.problem != "" {
			return wrong(r, r.problem)
		}
		return true
	}
	#partial switch t in runtime.type_info_base(type).variant {
	case ^runtime.Type_Info_String:
		if kind != .String {
			break
		}
		if !utf8.valid_string(text) || strings.index_byte(text, 0) >= 0 {
			return wrong(r, "not a text that can be stored") // not every database can keep a zero character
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
		if kind != .Integer || type.id == Time {
			break
		}
		// JSON has no leading zeros, and no 64-bit number has more than 20 digits.
		if len(strings.trim_prefix(text, "-")) > 20 {
			return wrong(r, "out of range")
		}
		number: i128
		if len(text) <= 18 {
			small: i64
			for c in transmute([]byte)strings.trim_prefix(text, "-") {
				small = small * 10 + i64(c - '0')
			}
			number = i128(-small if text[0] == '-' else small)
		} else {
			number, _ = strconv.parse_i128_of_base(text, 10)
		}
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

// to_json writes a value. It fails on everything from_json would not read: NaN, the infinities, a time past
// the year 9999, an enum value without a name, and a text that is not UTF-8 or has a zero in it. If one of
// these were stored, it could not be read back.
to_json :: proc(value: any) -> (text: string, ok: bool) {
	b := strings.builder_make(0, 512)
	ok = write_json(&b, value.data, type_info_of(value.id))
	return strings.to_string(b), ok
}

// room makes sure that so many bytes fit, and says where they go. `took` says how many were used. An answer has
// thousands of short texts, and adding them one by one takes longer than copying them.
@(private)
room :: #force_inline proc(b: ^strings.Builder, size: int) -> [^]byte {
	at := len(b.buf)
	if at + size > cap(b.buf) {
		reserve(&b.buf, max(2 * cap(b.buf), at + size))
	}
	return raw_data(b.buf)[at:]
}

@(private)
took :: #force_inline proc(b: ^strings.Builder, size: int) {
	(^runtime.Raw_Dynamic_Array)(&b.buf).len += size
}

@(private)
put :: proc(b: ^strings.Builder, text: string) {
	copy(room(b, len(text))[:len(text)], text)
	took(b, len(text))
}

@(private)
write_json :: proc(b: ^strings.Builder, data: rawptr, type: ^runtime.Type_Info) -> bool {
	if type.id == Bytes {
		bytes := (^Bytes)(data)^
		size := base64.encoded_len(([]byte)(bytes))
		at := room(b, size + 2)
		at[0], at[size + 1] = '"', '"'
		base64.encode_into_buf(at[1:size + 1], ([]byte)(bytes))
		took(b, size + 2)
		return true
	}
	if type.id == Time {
		text := time_text((^Time)(data)^) or_return
		fmt.sbprintf(b, `"%s"`, text)
		return true
	}
	#partial switch t in runtime.type_info_base(type).variant {
	case ^runtime.Type_Info_String:
		return write_text(b, (^string)(data)^)
	case ^runtime.Type_Info_Enum:
		name := reflect.enum_name_from_value_any({data, type.id}) or_return
		return write_text(b, name)
	case ^runtime.Type_Info_Boolean:
		put(b, "true" if (^bool)(data)^ else "false")
		return true
	case ^runtime.Type_Info_Integer:
		write_whole(b, whole(data, type), t.signed)
		return true
	case ^runtime.Type_Info_Union:
		if type.id == Json {
			return write_any(b, (^Json)(data), 0)
		}
		return write_json(b, data, t.variants[0])
	case ^runtime.Type_Info_Float:
		return write_float(b, f64((^f32)(data)^) if type.size == 4 else (^f64)(data)^, 8 * type.size)
	case ^runtime.Type_Info_Slice:
		elements := (^runtime.Raw_Slice)(data)
		room(b, 1)[0] = '['
		took(b, 1)
		for i in 0 ..< elements.len {
			if i > 0 {
				room(b, 1)[0] = ','
				took(b, 1)
			}
			write_json(b, rawptr(uintptr(elements.data) + uintptr(i * t.elem_size)), t.elem) or_return
		}
		room(b, 1)[0] = ']'
		took(b, 1)
		return true
	case ^runtime.Type_Info_Struct:
		before := byte('{')
		for i in 0 ..< t.field_count {
			field := rawptr(uintptr(data) + t.offsets[i])
			if is_maybe(t.types[i]) && !has_value(field, t.types[i]) {
				continue
			}
			name := json_name(t, i)
			to := room(b, len(name) + 4)
			to[0], to[1] = before, '"'
			copy(to[2:][:len(name)], name)
			to[len(name) + 2], to[len(name) + 3] = '"', ':'
			took(b, len(name) + 4)
			write_json(b, field, t.types[i]) or_return
			before = ','
		}
		put(b, "{}" if before == '{' else "}")
		return true
	}
	return false
}

// write_any writes a Json, and fails on what reading it back would refuse. A list can be in itself, so it
// also fails when the text grows larger than a response may be.
@(private = "file")
write_any :: proc(b: ^strings.Builder, value: ^Json, depth: int) -> bool {
	switch v in value^ {
	case nil:
		put(b, "null")
	case bool:
		put(b, "true" if v else "false")
	case i64:
		write_whole(b, v, true)
	case f64:
		return write_float(b, v, 64)
	case string:
		return write_text(b, v, may_hold_zero = true)
	case []Json:
		if depth == JSON_DEPTH || len(b.buf) > MEMORY_LIMIT {
			return false
		}
		room(b, 1)[0] = '['
		took(b, 1)
		for &element, i in v {
			if i > 0 {
				room(b, 1)[0] = ','
				took(b, 1)
			}
			write_any(b, &element, depth + 1) or_return
		}
		room(b, 1)[0] = ']'
		took(b, 1)
	case []Json_Member:
		if depth == JSON_DEPTH || len(b.buf) > MEMORY_LIMIT {
			return false
		}
		room(b, 1)[0] = '{'
		took(b, 1)
		for &member, i in v {
			if i > 0 {
				room(b, 1)[0] = ','
				took(b, 1)
			}
			write_text(b, member.name, may_hold_zero = true) or_return
			room(b, 1)[0] = ':'
			took(b, 1)
			write_any(b, &member.value, depth + 1) or_return
		}
		room(b, 1)[0] = '}'
		took(b, 1)
	}
	return true
}

// write_float writes the shortest number that is read back as the same one. A whole one gets a fraction, so
// that it is not read back as an integer.
@(private = "file")
write_float :: proc(b: ^strings.Builder, number: f64, bit_size: int) -> bool {
	if math.is_nan(number) || math.is_inf(number) {
		return false
	}
	size := abs(number)
	text := strconv.write_float(room(b, 32)[:32], number, 'e' if size != 0 && (size < 1e-6 || size >= 1e21) else 'f', -1, bit_size, flags = {})
	took(b, len(text))
	if strings.index_any(text, ".e") < 0 {
		put(b, ".0")
	}
	return true
}

@(private = "file")
write_whole :: proc(b: ^strings.Builder, n: i64, signed: bool) {
	left := u64(n)
	to := room(b, 20)
	at := 0
	if signed && n < 0 {
		to[0], at, left = '-', 1, u64(-n)
	}
	count := 1
	for rest := left; rest > 9; rest /= 10 {
		count += 1
	}
	for i := at + count - 1; i >= at; i -= 1 {
		to[i] = '0' + byte(left % 10)
		left /= 10
	}
	took(b, at + count)
}

// write_text copies text in runs. Letters of every script stay themselves, and so do combining marks:
// core escapes those, which turns every Thai vowel and tone mark into \u0e48, and people read stories and records.
// What nobody can see is escaped, so it shows up in a review. It writes every text, and says whether that
// text would be read back as it is: a zero character only where it may be, as in a Json.
@(private)
write_text :: proc(b: ^strings.Builder, text: string, may_hold_zero := false) -> (is_exact: bool) {
	is_exact = true
	room(b, len(text) + 2)[0] = '"'
	took(b, 1)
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
		is_exact &&= (c != 0 || may_hold_zero) && (r != utf8.RUNE_ERROR || width > 1)
		put(b, text[start:i])
		json.write_json_escaped_rune(strings.to_writer(b), r)
		i += width
		start = i
	}
	put(b, text[start:])
	room(b, 1)[0] = '"'
	took(b, 1)
	return
}

// A Maybe(T) is a union with one variant, and its T starts where the Maybe does. The only other union in
// plain data is Json.
is_maybe :: proc(type: ^runtime.Type_Info) -> bool {
	t, ok := runtime.type_info_base(type).variant.(^runtime.Type_Info_Union)
	return ok && len(t.variants) == 1
}

// plain_type is T for a Maybe(T), and any other type itself.
plain_type :: proc(type: ^runtime.Type_Info) -> ^runtime.Type_Info {
	if t, ok := runtime.type_info_base(type).variant.(^runtime.Type_Info_Union); ok && len(t.variants) == 1 {
		return t.variants[0]
	}
	return type
}

// variant_of is the type of what a Maybe or a Json holds, nil when it holds nothing. The tag counts the
// variants from 1.
variant_of :: proc(value: rawptr, type: ^runtime.Type_Info) -> ^runtime.Type_Info {
	t := runtime.type_info_base(type).variant.(^runtime.Type_Info_Union)
	tag := reflect.get_union_variant_raw_tag({value, type.id})
	return t.variants[tag - 1] if tag > 0 else nil
}

has_value :: proc(maybe: rawptr, type: ^runtime.Type_Info) -> bool {
	return reflect.union_variant_typeid({maybe, type.id}) != nil
}

// type_text is the type as somebody would write it. Odin prints a Maybe(string) as Maybe($T=string).
type_text :: proc(type: ^runtime.Type_Info) -> string {
	if type.id == Json {
		return "runik.Json"
	}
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
