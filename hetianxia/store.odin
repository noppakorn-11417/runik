package hetianxia

import "base:intrinsics"
import "base:runtime"
import "core:fmt"
import "core:mem"
import "core:slice"
import "core:strings"

// Rows is one table: every row has its own allocation, listed in id order.
@(private)
Rows :: struct {
	name:  string, // of the table
	type:  typeid, // of a row
	id_at: uintptr, // offset of the field `id`
	list:  [dynamic]Entry,
	next:  Id, // of the next new row. It never goes down, so the id of a dropped row is not used again
}

@(private)
Entry :: struct {
	id:  Id,
	row: rawptr, // nil in a list of changes, for a row that was dropped
}

// Effect is one thing a turn wrote.
@(private)
Effect :: struct {
	rows: ^Rows,
	id:   Id,
	row:  rawptr, // nil when the row was dropped
	json: string, // of the row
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

@(private)
search :: proc(list: []Entry, id: Id) -> (index: int, found: bool) {
	return slice.binary_search_by(list, id, proc(entry: Entry, id: Id) -> slice.Ordering {
		return slice.cmp(entry.id, id)
	})
}

// A turn keeps what it writes to itself until it is over. Its own reads see it and other turns do not,
// so they never wait for it, and undoing a turn is forgetting it.

@(private)
Key :: struct {
	rows: ^Rows,
	id:   Id,
}

@(private)
write_effect :: proc(t: ^Turn, rows: ^Rows, id: Id, row: rawptr) {
	kept: rawptr
	if row != nil {
		// A copy, because the handler may go on to change what its row points at.
		type := type_info_of(rows.type)
		kept = new_value(type)
		mem.copy(kept, row, type.size)
		own(kept, type)
	}
	t.latest[{rows, id}] = len(t.effects)
	append(&t.effects, Effect{rows = rows, id = id, row = kept})
}

@(private)
next_id :: proc(t: ^Turn, rows: ^Rows) -> Id {
	id := t.next[rows] or_else rows.next
	t.next[rows] = id + 1
	return id
}

@(private)
visible :: proc(t: ^Turn, rows: ^Rows, id: Id) -> (row: rawptr) {
	if i, changed := t.latest[{rows, id}]; changed {
		return t.effects[i].row
	}
	if i, found := search(rows.list[:], id); found {
		return rows.list[i].row
	}
	return nil
}

@(private)
find_all :: proc(cap: ^Cap($Row, $Allowed), after := Id(0), limit := max(int), newest := false) -> []Row where (.Read in Allowed) {
	walk := walk_rows(cap._turn, cap._rows, after, newest)
	found := make([dynamic]Row, 0, clamp(limit, 0, len(walk.stored) + len(walk.changed)))
	for len(found) < limit {
		row := next_row(&walk)
		if row == nil {
			break
		}
		append(&found, copy_of(Row, row))
	}
	return found[:]
}

@(private)
find_by :: proc(cap: ^Cap($Row, $Allowed), $field: string, value: $V, after := Id(0), limit := max(int), newest := false) -> []Row where (.Read in Allowed),
	intrinsics.type_has_field(Row, field),
	(intrinsics.type_field_type(Row, field) == V || intrinsics.type_field_type(Row, field) == Maybe(V)) {
	F :: intrinsics.type_field_type(Row, field)
	found: [dynamic]Row
	walk := walk_rows(cap._turn, cap._rows, after, newest)
	for len(found) < limit {
		row := next_row(&walk)
		if row == nil {
			break
		}
		has := (^F)(uintptr(row) + offset_of_by_string(Row, field))^
		when F == V {
			is_match := has == value
		} else {
			inner, is_match := has.?
			is_match &&= inner == value
		}
		if is_match {
			append(&found, copy_of(Row, row))
		}
	}
	return found[:]
}

// Walk goes over the rows a turn sees: the stored ones and its own changes, which hide the stored row
// with the same id.
@(private)
Walk :: struct {
	stored, changed: []Entry,
	newest:          bool,
}

@(private)
walk_rows :: proc(t: ^Turn, rows: ^Rows, after: Id, newest: bool) -> Walk {
	changed: [dynamic]Entry
	for effect, i in t.effects {
		if effect.rows == rows && t.latest[{rows, effect.id}] == i {
			append(&changed, Entry{effect.id, effect.row})
		}
	}
	slice.sort_by(changed[:], proc(a, b: Entry) -> bool {return a.id < b.id})
	return {beyond(rows.list[:], after, newest), beyond(changed[:], after, newest), newest}
}

// beyond is the part of a list that follows a row. The row itself may be gone.
@(private = "file")
beyond :: proc(list: []Entry, after: Id, newest: bool) -> []Entry {
	i, found := search(list, after)
	switch {
	case !newest:
		return list[i + int(found):]
	case after == 0:
		return list
	}
	return list[:i]
}

@(private)
next_row :: proc(w: ^Walk) -> (row: rawptr) {
	peek :: proc(list: []Entry, newest: bool) -> Id {
		return list[len(list) - 1].id if newest else list[0].id
	}
	take :: proc(list: ^[]Entry, newest: bool) -> (entry: Entry) {
		if newest {
			entry = list[len(list) - 1]
			list^ = list[:len(list) - 1]
		} else {
			entry = list[0]
			list^ = list[1:]
		}
		return
	}

	for {
		entry: Entry
		switch {
		case len(w.stored) == 0 && len(w.changed) == 0:
			return nil
		case len(w.changed) == 0:
			entry = take(&w.stored, w.newest)
		case len(w.stored) == 0:
			entry = take(&w.changed, w.newest)
		case:
			stored, changed := peek(w.stored, w.newest), peek(w.changed, w.newest)
			if stored == changed {
				take(&w.stored, w.newest)
			}
			is_stored_next := stored < changed if !w.newest else stored > changed
			entry = take(&w.stored if is_stored_next else &w.changed, w.newest)
		}
		if entry.row != nil {
			return entry.row
		}
	}
}

// apply is the only place state changes. It copies rows out of the turn, so the turn's memory can go.
@(private)
apply :: proc(app: ^App, effects: []Effect) {
	context.allocator = app.memory
	for effect in effects {
		rows := effect.rows
		index, found := search(rows.list[:], effect.id)
		if found {
			free_row(rows, rows.list[index].row)
		}
		if effect.row != nil {
			type := type_info_of(rows.type)
			row := new_value(type)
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
