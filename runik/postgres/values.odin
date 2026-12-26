package postgres

// How values of a handler and columns of Postgres become each other, in the binary form of the protocol.

import runik ".."
import "base:intrinsics"
import "base:runtime"
import "core:fmt"
import "core:mem"
import "core:reflect"
import "core:strings"

BOOL :: 16
BYTEA :: 17
NAME :: 19
INT8 :: 20
INT2 :: 21
INT4 :: 23
TEXT :: 25
JSON :: 114
FLOAT4 :: 700
FLOAT8 :: 701
VARCHAR :: 1043
TIMESTAMPTZ :: 1184
JSONB :: 3802
BOOLS :: 1000
BYTEAS :: 1001
INT4S :: 1007
TEXTS :: 1009
INT8S :: 1016
FLOAT4S :: 1021
FLOAT8S :: 1022
TIMESTAMPTZS :: 1185
JSONBS :: 3807

// Postgres counts microseconds from the year 2000, and a Time from 1970.
SINCE_2000 :: 946_684_800_000_000

type_name_of :: proc(oid: u32) -> string {
	switch oid {
	case BOOL:
		return "boolean"
	case BYTEA:
		return "bytea"
	case INT8:
		return "bigint"
	case INT2:
		return "smallint"
	case INT4:
		return "integer"
	case TEXT, VARCHAR:
		return "text"
	case JSON:
		return "json"
	case JSONB:
		return "jsonb"
	case FLOAT4:
		return "real"
	case FLOAT8:
		return "double precision"
	case TIMESTAMPTZ:
		return "timestamptz"
	case 1700:
		return "numeric"
	case 1082:
		return "date"
	case 1114:
		return "timestamp"
	}
	if element := element_of(oid); element != 0 {
		return fmt.aprintf("%s[]", type_name_of(element))
	}
	return fmt.aprintf("a type with the number %d", oid)
}

// column_type is what a field of a row is stored as.
column_type :: proc(type: ^runtime.Type_Info) -> string {
	switch runik.plain_type(type).id {
	case runik.Time:
		return "timestamp with time zone"
	case runik.Bytes:
		return "bytea"
	}
	#partial switch _ in runtime.type_info_base(runik.plain_type(type)).variant {
	case ^runtime.Type_Info_Integer:
		return "bigint"
	case ^runtime.Type_Info_Float:
		return "real" if runik.plain_type(type).size == 4 else "double precision"
	case ^runtime.Type_Info_Boolean:
		return "boolean"
	case ^runtime.Type_Info_String, ^runtime.Type_Info_Enum:
		return "text"
	}
	return "jsonb"
}

// Column is one field of many rows, as a value of a statement: a list with an element for each row, null for an empty Maybe.
Column :: struct {
	type:   ^runtime.Type_Info,
	first:  rawptr,
	stride: int, // from one to the next
	count:  int,
}

// encode writes one value the way the statement wants its parameter. A text and bytes stay where they are.
encode :: proc(value: rawptr, type: ^runtime.Type_Info, oid: u32) -> (bytes: []byte, is_null: bool, problem: string) {
	if runik.is_maybe(type) {
		if !runik.has_value(value, type) {
			return nil, true, ""
		}
		return encode(value, runik.plain_type(type), oid)
	}
	if text, is_there := text_of(value, type, oid); is_there {
		return text, false, ""
	}
	b := strings.builder_make()
	if element := element_of(oid); element != 0 {
		if type.id == Column {
			problem = add_list(&b, (^Column)(value)^, element)
			return b.buf[:], false, problem
		}
		if t, is_list := runtime.type_info_base(type).variant.(^runtime.Type_Info_Slice); is_list && type.id != runik.Bytes {
			list := (^runtime.Raw_Slice)(value)
			problem = add_list(&b, {t.elem, list.data, t.elem_size, list.len}, element)
			return b.buf[:], false, problem
		}
	}
	problem = add_value(&b, value, type, oid)
	return b.buf[:], false, problem
}

// text_of gives the bytes of a value that has them somewhere already.
@(private = "file")
text_of :: proc(value: rawptr, type: ^runtime.Type_Info, oid: u32) -> (text: []byte, is_there: bool) {
	if type.id == runik.Bytes {
		return ([]byte)((^runik.Bytes)(value)^), oid == BYTEA
	}
	if oid != TEXT && oid != VARCHAR {
		return
	}
	#partial switch _ in runtime.type_info_base(type).variant {
	case ^runtime.Type_Info_String:
		return transmute([]byte)(^string)(value)^, true
	case ^runtime.Type_Info_Enum:
		name, ok := reflect.enum_name_from_value_any({value, type.id})
		return transmute([]byte)name, ok
	}
	return
}

// add_value writes a value that is no list of Postgres behind what is there.
@(private = "file")
add_value :: proc(b: ^strings.Builder, value: rawptr, type: ^runtime.Type_Info, oid: u32) -> (problem: string) {
	add :: proc(b: ^strings.Builder, n: $T) {
		bytes := transmute([size_of(T)]byte)n
		append(&b.buf, ..bytes[:])
	}
	if text, is_there := text_of(value, type, oid); is_there {
		append(&b.buf, ..text)
		return
	}
	if (oid == JSONB || oid == JSON) && type.id != runik.Bytes {
		if oid == JSONB {
			append(&b.buf, 1)
		}
		return "" if runik.write_json(b, value, type) else "it holds something that could not be read back"
	}
	#partial switch _ in runtime.type_info_base(type).variant {
	case ^runtime.Type_Info_Integer:
		n := runik.whole(value, type)
		switch {
		case type.id == runik.Time:
			if oid == TIMESTAMPTZ {
				add(b, i64be(n - SINCE_2000))
				return
			}
		case oid == INT8:
			add(b, i64be(n))
			return
		case oid == INT4 && n == i64(i32(n)):
			add(b, i32be(n))
			return
		case oid == INT2 && n == i64(i16(n)):
			add(b, i16be(n))
			return
		}
	case ^runtime.Type_Info_Float:
		n := f64((^f32)(value)^) if type.size == 4 else (^f64)(value)^
		switch oid {
		case FLOAT8:
			add(b, f64be(n))
			return
		case FLOAT4:
			add(b, f32be(n))
			return
		}
	case ^runtime.Type_Info_Boolean:
		if oid == BOOL {
			append(&b.buf, 1 if (^bool)(value)^ else 0)
			return
		}
	}
	return no_place(oid, type)
}

// add_list writes a list of one dimension: how many dimensions, whether it has nulls, the type of its elements; then its length
// and its first index, and each element with its length before it, which is -1 for a null.
@(private = "file")
add_list :: proc(b: ^strings.Builder, list: Column, element: u32) -> (problem: string) {
	put :: proc(b: ^strings.Builder, n: int) {
		bytes := transmute([4]byte)i32be(n)
		append(&b.buf, ..bytes[:])
	}
	type, is_optional := runik.plain_type(list.type), runik.is_maybe(list.type)
	value_at :: proc(list: Column, i: int) -> rawptr {
		return rawptr(uintptr(list.first) + uintptr(i * list.stride))
	}
	size := 20 + list.count * (4 + size_of_type(element))
	if element == TEXT || element == BYTEA {
		for i in 0 ..< list.count {
			if value := value_at(list, i); !is_optional || runik.has_value(value, list.type) {
				text, _ := text_of(value, type, element)
				size += len(text)
			}
		}
	}
	reserve(&b.buf, size)
	put(b, 1 if list.count > 0 else 0)
	put(b, 0)
	put(b, int(element))
	if list.count > 0 {
		put(b, list.count)
		put(b, 1)
	}
	for i in 0 ..< list.count {
		value := value_at(list, i)
		if is_optional && !runik.has_value(value, list.type) {
			b.buf[7] = 1 // the last byte of whether it has nulls
			put(b, -1)
			continue
		}
		at := len(b.buf)
		put(b, 0)
		if problem = add_value(b, value, type, element); problem != "" {
			return
		}
		intrinsics.unaligned_store((^i32be)(&b.buf[at]), i32be(len(b.buf) - at - 4))
	}
	return
}

@(private = "file")
no_place :: proc(oid: u32, type: ^runtime.Type_Info) -> string {
	return fmt.aprintf("the SQL wants a %s there, and the handler gives a %s", type_name_of(oid), runik.type_text(type))
}

// element_of is the type of the elements of a list of Postgres, or 0 for another type.
@(private = "file")
element_of :: proc(oid: u32) -> u32 {
	switch oid {
	case INT8S:
		return INT8
	case INT4S:
		return INT4
	case TEXTS:
		return TEXT
	case BOOLS:
		return BOOL
	case BYTEAS:
		return BYTEA
	case FLOAT4S:
		return FLOAT4
	case FLOAT8S:
		return FLOAT8
	case TIMESTAMPTZS:
		return TIMESTAMPTZ
	case JSONBS:
		return JSONB
	}
	return 0
}

// size_of_type is how many bytes a value of a type of Postgres has in the binary form, or 0 when that differs.
@(private = "file")
size_of_type :: proc(oid: u32) -> int {
	switch oid {
	case INT8, FLOAT8, TIMESTAMPTZ:
		return 8
	case INT4, FLOAT4:
		return 4
	case INT2:
		return 2
	case BOOL:
		return 1
	}
	return 0
}

// decode reads one value. Its length has to be the one of its type, whatever the bytes say, so that nothing
// is read past the end of a value.
decode :: proc(data: []byte, oid: u32, type: ^runtime.Type_Info, at: rawptr) -> (problem: string) {
	if runik.is_maybe(type) {
		if problem = decode(data, oid, runik.plain_type(type), at); problem == "" {
			reflect.set_union_variant_raw_tag({at, type.id}, 1)
		}
		return
	}
	if type.id == runik.Bytes {
		if oid != BYTEA {
			return no_fit(oid, type)
		}
		(^runik.Bytes)(at)^ = runik.Bytes(data) // the result lives as long as the turn
		return
	}
	if oid == JSONB || oid == JSON {
		if oid == JSONB && (len(data) == 0 || data[0] != 1) {
			return "a jsonb came in a form that is not known"
		}
		text := string(data[1:] if oid == JSONB else data)
		value, wrong := runik.from_json(text, type)
		if wrong != "" {
			return wrong
		}
		mem.copy(at, value, type.size)
		return
	}
	if size := size_of_type(oid); size > 0 && len(data) != size {
		return fmt.aprintf("a %s came with %d bytes", type_name_of(oid), len(data))
	}
	#partial switch t in runtime.type_info_base(type).variant {
	case ^runtime.Type_Info_Integer:
		n: i64
		switch oid {
		case INT8:
			n = i64((^i64be)(raw_data(data))^)
		case INT4:
			n = i64((^i32be)(raw_data(data))^)
		case INT2:
			n = i64((^i16be)(raw_data(data))^)
		case TIMESTAMPTZ:
			if type.id == runik.Time {
				(^i64)(at)^ = i64((^i64be)(raw_data(data))^) + SINCE_2000
				return
			}
			return fmt.aprintf("the column is a timestamptz, and the field is a %s", runik.type_text(type))
		case:
			return no_fit(oid, type)
		}
		if type.id == runik.Time {
			return no_fit(oid, type)
		}
		mem.copy(at, &n, type.size) // little endian
		if runik.whole(at, type) != n {
			return fmt.aprintf("%d does not fit in a %s", n, runik.type_text(type))
		}
		return
	case ^runtime.Type_Info_Float:
		n: f64
		switch oid {
		case FLOAT8:
			n = f64((^f64be)(raw_data(data))^)
		case FLOAT4:
			n = f64((^f32be)(raw_data(data))^)
		case:
			return no_fit(oid, type)
		}
		if type.size == 4 {
			(^f32)(at)^ = f32(n)
		} else {
			(^f64)(at)^ = n
		}
		return
	case ^runtime.Type_Info_Boolean:
		if oid == BOOL {
			(^bool)(at)^ = data[0] != 0
			return
		}
	case ^runtime.Type_Info_String:
		if oid == TEXT || oid == VARCHAR || oid == NAME {
			(^string)(at)^ = string(data) // the result lives as long as the turn
			return
		}
	case ^runtime.Type_Info_Enum:
		if oid == TEXT || oid == VARCHAR {
			for name, i in t.names {
				if name == string(data) {
					value := i64(t.values[i])
					mem.copy(at, &value, type.size)
					return
				}
			}
			return fmt.aprintf("%q is not one of the values of %s", string(data), runik.type_text(type))
		}
	case ^runtime.Type_Info_Slice:
		element := element_of(oid)
		if element == 0 {
			break
		}
		// The header is checked as it is read, and so is every length, so that nothing is read past the end.
		if len(data) < 12 {
			return "a list came that is shorter than its header"
		}
		dimensions := int((^i32be)(raw_data(data))^)
		n := 0
		rest := data[12:]
		if dimensions == 1 && len(data) >= 20 {
			n = int((^i32be)(&data[12])^)
			rest = data[20:]
		} else if dimensions != 0 {
			return "a list came with more than one dimension, or without its length"
		}
		if n < 0 || n > len(rest) / 4 {
			return "a list came that is shorter than it says"
		}
		list, _ := mem.alloc(n * t.elem_size, t.elem.align)
		(^runtime.Raw_Slice)(at)^ = {list, n}
		for i in 0 ..< n {
			if len(rest) < 4 {
				return "a list came that is shorter than it says"
			}
			size := int((^i32be)(raw_data(rest))^)
			if size < 0 {
				return "a list came with a null in it, and the field has no room for one"
			}
			if size > len(rest) - 4 {
				return "a value in a list is longer than the list"
			}
			if problem = decode(rest[4:][:size], element, t.elem, rawptr(uintptr(list) + uintptr(i * t.elem_size))); problem != "" {
				return
			}
			rest = rest[4 + size:]
		}
		return
	}
	return no_fit(oid, type)
}

@(private = "file")
no_fit :: proc(oid: u32, type: ^runtime.Type_Info) -> string {
	return fmt.aprintf("the column is a %s, and the field is a %s: add a cast to the SQL, or change the field", type_name_of(oid), runik.type_text(type))
}
