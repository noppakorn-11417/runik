package sqlite

// How values of a handler and values of SQLite become each other. A table of the app is strict, so a column
// holds its own type only: an integer, a real or text. A time is an integer of microseconds since 1970, a bool
// is 0 or 1, an enum the text of its name, and a list or a struct is JSON in text.

import runik ".."
import sq "c"
import "base:runtime"
import "core:c"
import "core:fmt"
import "core:mem"
import "core:reflect"
import "core:strings"

// Want is what a statement does with a parameter that tells what it has to be. SQLite has no types for
// parameters, and compares text with a number without a word: then it finds nothing. Its program says it.
Want :: enum u8 {
	Any,
	Text,
	Number,
}

// wants_of reads the program of a statement for what each parameter is compared with: the value goes into a
// register, and that register is compared with a column, or made a number that finds a row by its id. The
// result lives in context.allocator.
wants_of :: proc(st: ^sq.Stmt) -> []Want {
	wants := make([]Want, sq.bind_parameter_count(st))
	if len(wants) == 0 || sq.stmt_explain(st, 1) != .OK {
		return wants
	}
	defer sq.stmt_explain(st, 0)
	defer sq.reset(st)
	of := make(map[i64]int, allocator = context.temp_allocator) // the parameter that a register holds, from 1
	want :: proc(wants: []Want, of: map[i64]int, register: i64, it: Want) {
		if n := of[register]; n > 0 && wants[n - 1] == .Any {
			wants[n - 1] = it
		}
	}
	affinity :: proc(code: i64) -> Want {
		switch code & 0x47 {
		case 'B':
			return .Text
		case 'C', 'D', 'E', 'F':
			return .Number
		}
		return .Any
	}
	// A constant such as a parameter is put into its register at the end of a program, after what uses it.
	Op :: struct {
		code:       string,
		p1, p2, p3: i64,
		p4:         string,
		p5:         i64,
	}
	ops := make([dynamic]Op, context.temp_allocator)
	for sq.step(st) == .ROW {
		op := Op{strings.clone(sq.column_string(st, 1), context.temp_allocator), sq.column_int64(st, 2), sq.column_int64(st, 3), sq.column_int64(st, 4), strings.clone(sq.column_string(st, 5), context.temp_allocator), sq.column_int64(st, 6)}
		append(&ops, op)
		if op.code == "Variable" {
			of[op.p2] = int(op.p1)
		}
	}
	for op in ops {
		if (op.code == "SCopy" || op.code == "Copy") && op.p1 in of {
			of[op.p2] = of[op.p1]
		}
	}
	for op in ops {
		switch op.code {
		case "Eq", "Ne", "Lt", "Le", "Gt", "Ge":
			it := affinity(op.p5)
			want(wants, of, op.p1, it)
			want(wants, of, op.p3, it)
		case "Affinity":
			for code, i in op.p4 {
				want(wants, of, op.p1 + i64(i), affinity(i64(code)))
			}
		case "MustBeInt":
			want(wants, of, op.p1, .Number)
		case "SeekRowid", "NotExists":
			want(wants, of, op.p3, .Number)
		}
	}
	return wants
}

// What a value of a handler may not hold, as the framework says it of a row that a handler writes.
UNWRITABLE :: "something that could not be read back: a number or a time that JSON does not have, an enum value without a name, or a text that is not UTF-8 or has a zero in it"

// bind gives a statement one value of a handler. Text is not copied, so the value has to live until the
// statement is reset.
bind :: proc(st: ^sq.Stmt, n: int, value: rawptr, type: ^runtime.Type_Info, want := Want.Any) -> (problem: string) {
	type := type
	at := c.int(n)
	if runik.is_maybe(type) {
		if !runik.has_value(value, type) {
			sq.bind_null(st, at)
			return
		}
		type = runik.plain_type(type)
	}
	text: string
	is_number := false
	#partial switch t in runtime.type_info_base(type).variant {
	case ^runtime.Type_Info_Integer:
		sq.bind_int64(st, at, runik.whole(value, type))
		is_number = true
	case ^runtime.Type_Info_Float:
		sq.bind_double(st, at, f64((^f32)(value)^) if type.size == 4 else (^f64)(value)^)
		is_number = true
	case ^runtime.Type_Info_Boolean:
		sq.bind_int64(st, at, 1 if (^bool)(value)^ else 0)
		is_number = true
	case ^runtime.Type_Info_String:
		text = (^string)(value)^
	case ^runtime.Type_Info_Enum:
		ok: bool
		if text, ok = reflect.enum_name_from_value_any({value, type.id}); !ok {
			return "it is no value of its enum"
		}
	case:
		ok: bool
		if text, ok = runik.to_json({value, type.id}); !ok {
			return "it holds something that could not be read back"
		}
	}
	switch {
	case want == .Text && is_number:
		return fmt.aprintf("the SQL compares it with text, and the handler gives a %s", runik.type_text(type))
	case want == .Number && !is_number:
		return fmt.aprintf("the SQL compares it with a number, and the handler gives a %s", runik.type_text(type))
	case is_number:
		return
	}
	// Without an address SQLite takes a text for null, and an empty text has none.
	@(static) nothing := "x"
	sq.bind_text(st, at, raw_data(text) if len(text) > 0 else raw_data(nothing), c.int(len(text)), sq.STATIC)
	return
}

// read_column puts one column of the row that a statement is on into a field. Text is copied to
// context.allocator. It says how many bytes the value had.
read_column :: proc(st: ^sq.Stmt, i: int, type: ^runtime.Type_Info, at: rawptr) -> (size: int, problem: string) {
	type := type
	n := c.int(i)
	kind := sq.column_type(st, n)
	if runik.is_maybe(type) {
		if kind == .NULL {
			return
		}
		reflect.set_union_variant_raw_tag({at, type.id}, 1)
		type = runik.plain_type(type)
	} else if kind == .NULL {
		return 0, fmt.aprintf("is null, and its field is a %s, which cannot be empty", runik.type_text(type))
	}
	#partial switch t in runtime.type_info_base(type).variant {
	case ^runtime.Type_Info_Integer:
		if kind == .INTEGER {
			value := sq.column_int64(st, n)
			mem.copy(at, &value, type.size) // little endian
			if runik.whole(at, type) != value {
				return 8, fmt.aprintf("is %d, which does not fit in a %s", value, runik.type_text(type))
			}
			return 8, ""
		}
	case ^runtime.Type_Info_Float:
		if kind == .FLOAT || kind == .INTEGER {
			value := sq.column_double(st, n)
			if type.size == 4 {
				(^f32)(at)^ = f32(value)
			} else {
				(^f64)(at)^ = value
			}
			return 8, ""
		}
	case ^runtime.Type_Info_Boolean:
		if kind == .INTEGER {
			(^bool)(at)^ = sq.column_int64(st, n) != 0
			return 8, ""
		}
	case ^runtime.Type_Info_String:
		if kind == .TEXT {
			text := sq.column_string(st, i)
			(^string)(at)^ = strings.clone(text)
			return len(text), ""
		}
	case ^runtime.Type_Info_Enum:
		if kind == .TEXT {
			text := sq.column_string(st, i)
			for name, j in t.names {
				if name == text {
					value := i64(t.values[j])
					mem.copy(at, &value, type.size)
					return len(text), ""
				}
			}
			return len(text), fmt.aprintf("is %q, which is not one of the values of %s", text, runik.type_text(type))
		}
	case:
		if kind == .TEXT {
			text := sq.column_string(st, i)
			value, wrong := runik.from_json(strings.clone(text), type)
			if wrong != "" {
				return len(text), wrong
			}
			mem.copy(at, value, type.size)
			return len(text), ""
		}
	}
	NAMES := [sq.Type]string {
		.INTEGER = "an integer",
		.FLOAT   = "a real",
		.TEXT    = "text",
		.BLOB    = "a blob",
		.NULL    = "null",
	}
	return 0, fmt.aprintf("is %s, and the field is a %s: add a cast to the SQL, or change the field", NAMES[kind], runik.type_text(type))
}

// literal writes a value of a field as SQL, for a default.
literal :: proc(type: ^runtime.Type_Info, value: rawptr) -> string {
	#partial switch t in runtime.type_info_base(type).variant {
	case ^runtime.Type_Info_Integer:
		return fmt.aprint(runik.whole(value, type))
	case ^runtime.Type_Info_Float:
		return fmt.aprint(f64((^f32)(value)^) if type.size == 4 else (^f64)(value)^)
	case ^runtime.Type_Info_Boolean:
		return "1" if (^bool)(value)^ else "0"
	case ^runtime.Type_Info_Enum:
		name, _ := reflect.enum_name_from_value_any({value, type.id})
		return quoted(name)
	case ^runtime.Type_Info_String:
		return quoted((^string)(value)^)
	}
	text, _ := runik.to_json({value, type.id})
	return quoted(text)
}

quoted :: proc(text: string) -> string {
	escaped, _ := strings.replace_all(text, "'", "''")
	return fmt.aprintf("'%s'", escaped)
}
