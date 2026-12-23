package vow

import "base:runtime"
import "core:fmt"
import "core:mem"
import "core:slice"
import "core:strings"

// Rows is one table: every row has its own allocation, listed in id order.
@(private)
Rows :: struct {
	type:   typeid,
	name:   string,
	id_at:  uintptr, // offset of the field `id`
	list:   [dynamic]Entry,
	next:   Id, // the id vow.Fresh hands out
}

@(private)
Entry :: struct {
	id:  Id,
	row: rawptr,
}

@(private)
Effect :: struct {
	kind: Kind, // Put or Del
	rows: ^Rows,
	id:   Id,
	row:  rawptr, // only for Put
	json: string, // of the row, only for Put in a turn
}

@(private)
rows_of :: proc(app: ^App, type: typeid) -> ^Rows {
	for rows in app.tables {
		if rows.type == type {
			return rows
		}
	}
	return nil
}

@(private)
rows_named :: proc(app: ^App, name: string) -> ^Rows {
	for rows in app.tables {
		if rows.name == name {
			return rows
		}
	}
	return nil
}

// add_table makes the table a signature mentions, once per row type.
@(private)
add_table :: proc(app: ^App, side: Side) -> (problem: string) {
	if rows_of(app, side.type) != nil {
		return ""
	}
	type := type_info_of(side.type)
	named, is_named := type.variant.(^runtime.Type_Info_Named)
	if !is_named {
		return "a row type needs a name"
	}
	if rows_named(app, named.name) != nil {
		return fmt.aprintf("two row types are called %s", named.name)
	}
	if problem = not_plain(type); problem != "" {
		return fmt.aprintf("%s: %s", named.name, problem)
	}
	fields, is_struct := runtime.type_info_base(type).variant.(^runtime.Type_Info_Struct)
	if is_struct {
		for i in 0 ..< fields.field_count {
			if fields.names[i] == "id" && fields.types[i].id == Id {
				rows := new(Rows)
				rows^ = {
					type   = side.type,
					name   = named.name,
					id_at  = fields.offsets[i],
					next   = 1,
				}
				append(&app.tables, rows)
				return ""
			}
		}
	}
	return fmt.aprintf("row type %s needs a field `id: vow.Id`", named.name)
}

@(private)
find :: proc(rows: ^Rows, id: Id) -> (index: int, found: bool) {
	return slice.binary_search_by(rows.list[:], id, proc(entry: Entry, id: Id) -> slice.Ordering {
		return slice.cmp(entry.id, id)
	})
}

// apply is the only place state changes. It copies rows out of the turn, so the turn's memory can go.
@(private)
apply :: proc(app: ^App, inputs: Inputs, effects: []Effect) {
	context.allocator = app.memory
	for name, id in inputs.fresh {
		rows := rows_named(app, name)
		rows.next = max(rows.next, id + 1)
	}
	for effect in effects {
		rows := effect.rows
		index, found := find(rows, effect.id)
		if found {
			free_row(rows, rows.list[index].row)
		}
		if effect.kind == .Put {
			type := type_info_of(rows.type)
			row, _ := mem.alloc(type.size, type.align)
			mem.copy(row, effect.row, type.size)
			own(row, type)
			if found {
				rows.list[index].row = row
			} else {
				inject_at(&rows.list, index, Entry{effect.id, row})
			}
			rows.next = max(rows.next, effect.id + 1)
		} else if found {
			ordered_remove(&rows.list, index)
		}
	}
}

@(private)
copy_of :: proc($Row: typeid, row: rawptr) -> Row {
	value := (^Row)(row)^
	own(&value, type_info_of(Row))
	return value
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

@(private)
free_row :: proc(rows: ^Rows, row: rawptr) {
	disown :: proc(value: rawptr, type: ^runtime.Type_Info) {
		#partial switch t in runtime.type_info_base(type).variant {
		case ^runtime.Type_Info_String:
			delete((^string)(value)^)
		case ^runtime.Type_Info_Slice:
			elements := (^runtime.Raw_Slice)(value)
			for i in 0 ..< elements.len {
				disown(rawptr(uintptr(elements.data) + uintptr(i * t.elem_size)), t.elem)
			}
			free(elements.data)
		case ^runtime.Type_Info_Union:
			if has_value(value, type) {
				disown(value, t.variants[0])
			}
		case ^runtime.Type_Info_Struct:
			for i in 0 ..< t.field_count {
				disown(rawptr(uintptr(value) + t.offsets[i]), t.types[i])
			}
		}
	}
	disown(row, type_info_of(rows.type))
	free(row)
}

// dump writes the whole state as text, to compare two states.
@(private)
dump :: proc(app: ^App) -> string {
	b := strings.builder_make()
	for rows in app.tables {
		fmt.sbprintf(&b, "%s next=%d\n", rows.name, i64(rows.next))
		for entry in rows.list {
			text, _ := to_json({entry.row, rows.type})
			fmt.sbprintf(&b, "  %s\n", text)
		}
	}
	return strings.to_string(b)
}
