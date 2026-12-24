package postgres

// How values of a handler and columns of Postgres become each other, in the binary form of the protocol.

import runik ".."
import "base:runtime"
import "core:fmt"
import "core:mem"
import "core:reflect"
import "core:strings"

BOOL :: 16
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

// Postgres counts microseconds from the year 2000, and a Time from 1970.
SINCE_2000 :: 946_684_800_000_000

type_name_of :: proc(oid: u32) -> string {
	switch oid {
	case BOOL:
		return "boolean"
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
	return fmt.aprintf("a type with the number %d", oid)
}

// column_type is what a field of a row is stored as.
column_type :: proc(type: ^runtime.Type_Info) -> string {
	if runik.plain_type(type).id == runik.Time {
		return "timestamp with time zone"
	}
	#partial switch _ in runtime.type_info_base(runik.plain_type(type)).variant {
	case ^runtime.Type_Info_Integer:
		return "bigint"
	case ^runtime.Type_Info_Float:
		return "double precision"
	case ^runtime.Type_Info_Boolean:
		return "boolean"
	case ^runtime.Type_Info_String, ^runtime.Type_Info_Enum:
		return "text"
	}
	return "jsonb"
}

@(private = "file")
big :: proc(n: $T, $B: typeid) -> []byte {
	at := new(B)
	at^ = B(n)
	return mem.ptr_to_bytes(at)
}

// encode writes one value the way the statement wants its parameter.
encode :: proc(value: rawptr, type: ^runtime.Type_Info, oid: u32) -> (bytes: []byte, is_null: bool, problem: string) {
	if runik.is_maybe(type) {
		if !runik.has_value(value, type) {
			return nil, true, ""
		}
		return encode(value, runik.plain_type(type), oid)
	}
	if oid == JSONB || oid == JSON {
		text, ok := runik.to_json({value, type.id})
		if !ok {
			return nil, false, "it holds something that could not be read back"
		}
		if oid == JSONB {
			text = strings.concatenate({"\x01", text})
		}
		return transmute([]byte)text, false, ""
	}
	#partial switch t in runtime.type_info_base(type).variant {
	case ^runtime.Type_Info_Integer:
		n := runik.whole(value, type)
		switch {
		case type.id == runik.Time:
			if oid == TIMESTAMPTZ {
				return big(n - SINCE_2000, i64be), false, ""
			}
		case oid == INT8:
			return big(n, i64be), false, ""
		case oid == INT4 && n == i64(i32(n)):
			return big(n, i32be), false, ""
		case oid == INT2 && n == i64(i16(n)):
			return big(n, i16be), false, ""
		}
	case ^runtime.Type_Info_Float:
		n := f64((^f32)(value)^) if type.size == 4 else (^f64)(value)^
		switch oid {
		case FLOAT8:
			return big(n, f64be), false, ""
		case FLOAT4:
			return big(n, f32be), false, ""
		}
	case ^runtime.Type_Info_Boolean:
		if oid == BOOL {
			b := make([]byte, 1)
			b[0] = 1 if (^bool)(value)^ else 0
			return b, false, ""
		}
	case ^runtime.Type_Info_String:
		if oid == TEXT || oid == VARCHAR {
			return transmute([]byte)(^string)(value)^, false, ""
		}
	case ^runtime.Type_Info_Enum:
		if oid == TEXT || oid == VARCHAR {
			name, ok := reflect.enum_name_from_value_any({value, type.id})
			if ok {
				return transmute([]byte)name, false, ""
			}
		}
	}
	return nil, false, fmt.aprintf("the SQL wants a %s there, and the handler gives a %s", type_name_of(oid), runik.type_text(type))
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
	}
	return no_fit(oid, type)
}

@(private = "file")
no_fit :: proc(oid: u32, type: ^runtime.Type_Info) -> string {
	return fmt.aprintf("the column is a %s, and the field is a %s: add a cast to the SQL, or change the field", type_name_of(oid), runik.type_text(type))
}
