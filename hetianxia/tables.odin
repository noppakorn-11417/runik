#+build !freestanding
package hetianxia

import "base:runtime"
import "core:mem"
import "core:strings"

// Table is what the contract says about a table. The rows themselves are with the adapter: this package
// keeps none.
Table :: struct {
	number:  int, // of the table in the contract, from 0
	name:    string,
	type:    typeid, // of a row
	id_at:   uintptr, // offset of the field `id`
	indexes: [dynamic]Index,
}

// Index is a promise of the contract about some fields: rows are found by them, and when it is unique, no
// two rows have the same values in them.
Index :: struct {
	table:  ^Table,
	fields: []int, // which fields of the row type, in order
	unique: bool,
	taken:  Failure_Kind, // what an operation answers that runs into a value that is there already. Its type is nil when none is meant to
}

@(private)
table_of :: proc(app: ^App, type: typeid) -> ^Table {
	for table in app.tables {
		if table.type == type {
			return table
		}
	}
	return nil
}

@(private)
table_named :: proc(app: ^App, name: string) -> ^Table {
	for table in app.tables {
		if table.name == name {
			return table
		}
	}
	return nil
}

// fields_of is the row type of a table, field by field.
fields_of :: proc(table: ^Table) -> ^runtime.Type_Info_Struct {
	return runtime.type_info_base(type_info_of(table.type)).variant.(^runtime.Type_Info_Struct)
}

// ask is how a word reaches the adapter when the handler is part of this program. guest.odin has the other
// one. Copies go both ways, so that neither side can change what the other holds.
@(private)
ask :: proc(cap: ^Cap($Row, $Key, $Allowed, $Error), question: Question) -> []Row {
	q := Ask {
		verb   = question.verb,
		table  = cap._table,
		id     = question.id,
		field  = question.field,
		value  = rawptr(uintptr(question.value)),
		limit  = question.limit,
		newest = question.newest,
	}
	if q.verb == .Create || q.verb == .Update {
		q.value = copy_of(q.value, type_info_of(Row))
	}
	answer, goes_on := ask_adapter(cap._turn, q)
	if !goes_on {
		return nil
	}
	rows := make([]Row, len(answer.rows))
	for row, i in answer.rows {
		rows[i] = (^Row)(row)^
		own(&rows[i], type_info_of(Row))
	}
	return rows
}

// whole is an integer of any size as the widest one.
whole :: proc(value: rawptr, type: ^runtime.Type_Info) -> i64 {
	signed := runtime.type_info_base(type).variant.(^runtime.Type_Info_Integer).signed
	switch type.size {
	case 1:
		return i64((^i8)(value)^) if signed else i64((^u8)(value)^)
	case 2:
		return i64((^i16)(value)^) if signed else i64((^u16)(value)^)
	case 4:
		return i64((^i32)(value)^) if signed else i64((^u32)(value)^)
	}
	return (^i64)(value)^
}

// copy_of copies a value and everything it points at to context.allocator.
@(private)
copy_of :: proc(value: rawptr, type: ^runtime.Type_Info) -> rawptr {
	copied := new_value(type)
	mem.copy(copied, value, type.size)
	own(copied, type)
	return copied
}

// own replaces everything a value points at with a copy from context.allocator.
@(private)
own :: proc(value: rawptr, type: ^runtime.Type_Info) {
	#partial switch t in runtime.type_info_base(type).variant {
	case ^runtime.Type_Info_String:
		text := (^string)(value)
		text^ = strings.clone(text^)
	case ^runtime.Type_Info_Slice:
		elements := (^runtime.Raw_Slice)(value)
		data, _ := mem.alloc(elements.len * t.elem_size, t.elem.align)
		mem.copy(data, elements.data, elements.len * t.elem_size)
		elements.data = data
		for i in 0 ..< elements.len {
			own(rawptr(uintptr(data) + uintptr(i * t.elem_size)), t.elem)
		}
	case ^runtime.Type_Info_Union:
		if has_value(value, type) {
			own(value, t.variants[0])
		}
	case ^runtime.Type_Info_Struct:
		for i in 0 ..< t.field_count {
			own(rawptr(uintptr(value) + t.offsets[i]), t.types[i])
		}
	}
}
