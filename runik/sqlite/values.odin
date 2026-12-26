package sqlite

// How values of a handler and values of SQLite become each other. A table of the app is strict, so a column
// holds its own type only: an integer, a real, text or a blob, which is what bytes are. A time is an integer of microseconds since 1970, a bool
// is 0 or 1, an enum the text of its name, and a list or a struct is JSON in text.

import runik ".."
import sq "c"
import "base:runtime"
import "core:c"
import "core:encoding/hex"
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
// register, and that register is compared with a column, or made a number that finds a row by its id. A
// register that anything else writes or uses, such as a cast or a function, or that holds another value at
// another time, says nothing: when it is not certain what a parameter is compared with, it may be anything. The
// result lives in context.allocator.
wants_of :: proc(st: ^sq.Stmt) -> []Want {
	wants := make([]Want, sq.bind_parameter_count(st))
	if len(wants) == 0 || sq.stmt_explain(st, 1) != .OK {
		return wants
	}
	defer sq.stmt_explain(st, 0)
	defer sq.reset(st)
	Op :: struct {
		code:       string,
		p1, p2, p3: i64,
		p4:         string,
		p5:         i64,
	}
	ops := make([dynamic]Op, context.temp_allocator)
	for sq.step(st) == .ROW {
		append(&ops, Op{strings.clone(sq.column_string(st, 1), context.temp_allocator), sq.column_int64(st, 2), sq.column_int64(st, 3), sq.column_int64(st, 4), strings.clone(sq.column_string(st, 5), context.temp_allocator), sq.column_int64(st, 6)})
	}
	// The parameter that a register holds, from 1, and how often something puts a value there. A constant such
	// as a parameter is put into its register at the end of a program, after what uses it.
	of := make(map[i64]int, allocator = context.temp_allocator)
	written := make(map[i64]int, allocator = context.temp_allocator)
	for op in ops {
		switch op.code {
		case "Variable":
			of[op.p2] = int(op.p1)
			written[op.p2] += 1
		case "SCopy", "Copy":
			written[op.p2] += 1
		}
	}
	for op in ops {
		if (op.code == "SCopy" || op.code == "Copy") && op.p3 == 0 && op.p1 in of {
			of[op.p2] = of[op.p1]
		}
	}
	// reads says whether an operation only reads a register, or does not touch it. An operation that this does
	// not know may write or use it in any way. Many operands are no registers: cursors, places to jump to, pages.
	reads :: proc(op: Op, register: i64) -> bool {
		switch op.code {
		case "Variable", "SCopy", "Copy":
			return op.p3 == 0 || (register != op.p1 && register != op.p2) // a copy of more than one is no copy of one
		case "Eq", "Ne", "Lt", "Le", "Gt", "Ge", "IsNull", "NotNull", "MustBeInt", "If", "IfNot", "SeekRowid", "NotExists",
		     "Affinity", "ResultRow", "SeekGE", "SeekGT", "SeekLE", "SeekLT", "IdxGE", "IdxGT", "IdxLE", "IdxLT",
		     "Init", "Goto", "Halt", "Noop", "Transaction", "TableLock", "Explain", "OpenRead", "OpenWrite",
		     "OpenEphemeral", "OpenAutoindex", "OpenDup", "ReopenIdx", "SorterOpen", "Close", "Rewind", "Last", "Next",
		     "Prev", "SorterSort", "SorterNext", "Sort", "NullRow", "CursorHint", "ColumnsUsed", "Once", "Insert",
		     "IdxInsert", "Delete", "IdxDelete":
			return true
		case "Column", "MakeRecord":
			return register != op.p3
		case "Rowid", "IdxRowid", "NewRowid", "Integer", "Int64", "Real", "String8", "String", "Blob":
			return register != op.p2
		case "Null":
			return register < op.p2 || register > max(op.p2, op.p3)
		}
		return register != op.p1 && register != op.p2 && register != op.p3
	}
	for register in of {
		if written[register] != 1 {
			delete_key(&of, register)
			continue
		}
		for op in ops {
			if !reads(op, register) {
				delete_key(&of, register)
				break
			}
		}
	}
	// A parameter that is compared with text in one place and with a number in another may be either.
	affinity :: proc(code: i64) -> Want {
		switch code & 0x47 {
		case 'B':
			return .Text
		case 'C', 'D', 'E', 'F':
			return .Number
		}
		return .Any
	}
	sure := make([]bool, len(wants), context.temp_allocator) // nothing says otherwise yet
	for &one in sure {
		one = true
	}
	want :: proc(wants: []Want, sure: []bool, of: map[i64]int, register: i64, it: Want) {
		n, known := of[register]
		switch {
		case !known || it == .Any:
		case wants[n - 1] == .Any && sure[n - 1]:
			wants[n - 1] = it
		case wants[n - 1] != it:
			wants[n - 1], sure[n - 1] = .Any, false
		}
	}
	for op in ops {
		switch op.code {
		case "Eq", "Ne", "Lt", "Le", "Gt", "Ge":
			it := affinity(op.p5)
			want(wants, sure, of, op.p1, it)
			want(wants, sure, of, op.p3, it)
		case "Affinity":
			for code, i in op.p4 {
				want(wants, sure, of, op.p1 + i64(i), affinity(i64(code)))
			}
		case "MustBeInt":
			want(wants, sure, of, op.p1, .Number)
		case "SeekRowid", "NotExists":
			want(wants, sure, of, op.p3, .Number)
		}
	}
	// A parameter of which one register is not certain may be anything.
	for n in 1 ..= len(wants) {
		uses, trusted := 0, 0
		for op in ops {
			if op.code == "Variable" && int(op.p1) == n {
				uses += 1
				trusted += int(op.p2 in of)
			}
		}
		if uses != trusted {
			wants[n - 1] = .Any
		}
	}
	return wants
}

// What a value of a handler may not hold, as the framework says it of a row that a handler writes.
UNWRITABLE :: "something that could not be read back: a number or a time that JSON does not have, an enum value without a name, or a text that is not UTF-8 or has a zero in it"

// bind gives a statement one value of a handler. Text and bytes are not copied, so the value has to live until the
// statement is reset.
bind :: proc(st: ^sq.Stmt, n: int, value: rawptr, type: ^runtime.Type_Info, want := Want.Any) -> (problem: string) {
	type := type
	at := c.int(n)
	took :: proc(result: sq.Result) -> string {
		return "" if result == .OK else fmt.aprintf("SQLite does not take it: %s", sq.errstr(result))
	}
	result: sq.Result
	if runik.is_maybe(type) {
		if !runik.has_value(value, type) {
			return took(sq.bind_null(st, at))
		}
		type = runik.plain_type(type)
	}
	// Without an address SQLite takes a text or bytes for null, and empty ones have none.
	@(static) nothing := "x"
	text: string
	is_number := false
	if type.id == runik.Bytes {
		if want != .Any {
			return fmt.aprintf("the SQL compares it with %s, and the handler gives a %s", "text" if want == .Text else "a number", runik.type_text(type))
		}
		bytes := (^runik.Bytes)(value)^
		return took(sq.bind_blob(st, at, raw_data(bytes) if len(bytes) > 0 else raw_data(nothing), c.int(len(bytes)), sq.STATIC))
	}
	#partial switch t in runtime.type_info_base(type).variant {
	case ^runtime.Type_Info_Integer:
		result = sq.bind_int64(st, at, runik.whole(value, type))
		is_number = true
	case ^runtime.Type_Info_Float:
		result = sq.bind_double(st, at, f64((^f32)(value)^) if type.size == 4 else (^f64)(value)^)
		is_number = true
	case ^runtime.Type_Info_Boolean:
		result = sq.bind_int64(st, at, 1 if (^bool)(value)^ else 0)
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
		return took(result)
	}
	return took(sq.bind_text(st, at, raw_data(text) if len(text) > 0 else raw_data(nothing), c.int(len(text)), sq.STATIC))
}

// read_column puts one column of the row that a statement is on into a field. Text and bytes are copied to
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
	if type.id == runik.Bytes && kind == .BLOB {
		size = int(sq.column_bytes(st, n))
		bytes, _ := mem.alloc_bytes_non_zeroed(size, 1)
		copy(bytes, ([^]byte)(sq.column_blob(st, n))[:size])
		(^runik.Bytes)(at)^ = runik.Bytes(bytes)
		return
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
		if kind == .TEXT && type.id != runik.Bytes {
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
	if type.id == runik.Bytes {
		return fmt.aprintf("x'%s'", string(hex.encode(([]byte)((^runik.Bytes)(value)^))))
	}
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
