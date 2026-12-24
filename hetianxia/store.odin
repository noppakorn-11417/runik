#+build !freestanding
package hetianxia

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
write_effect :: proc(t: ^Turn, rows: ^Rows, id: Id, row: rawptr) {
	append(&t.effects, Effect{rows = rows, id = id, row = row})
	if rows not_in t.changed {
		t.changed[rows] = {}
	}
	list := &t.changed[rows]
	i, found := search(list[:], id)
	if found {
		list[i].row = row
	} else {
		inject_at(list, i, Entry{id, row})
	}
}

@(private)
next_id :: proc(t: ^Turn, rows: ^Rows) -> Id {
	id := t.next[rows] or_else rows.next
	t.next[rows] = id + 1
	return id
}

@(private)
visible :: proc(t: ^Turn, rows: ^Rows, id: Id) -> (row: rawptr) {
	if i, found := search(t.changed[rows][:], id); found {
		return t.changed[rows][i].row
	}
	if i, found := search(rows.list[:], id); found {
		return rows.list[i].row
	}
	return nil
}

// ask is how a word reaches the store when the handler is part of this program. guest.odin has the other
// one. Copies go both ways, so that neither side can change what the other holds.
@(private)
ask :: proc(cap: ^Cap($Row, $Key, $Allowed, $Error), question: Question) -> []Row {
	question := question
	if question.verb == .Create || question.verb == .Update {
		question.value = address_of(copy_of(rawptr(uintptr(question.value)), type_info_of(Row)))
	}
	found := reply(cap._turn, cap._rows, question)
	rows := make([]Row, len(found))
	for row, i in found {
		rows[i] = (^Row)(row)^
		own(&rows[i], type_info_of(Row))
	}
	return rows
}

// reply does what a question asks, for a handler in this program and for one in the sandbox. The rows it
// returns still belong to the store or to the turn. A row to write belongs to the turn already.
@(private)
reply :: proc(t: ^Turn, rows: ^Rows, q: Question) -> (found: []rawptr) {
	list: [dynamic]rawptr
	value := rawptr(uintptr(q.value))
	#partial switch q.verb {
	case .Read:
		if row := visible(t, rows, q.id); row != nil {
			append(&list, row)
		}
	case .Find:
		fields := runtime.type_info_base(type_info_of(rows.type)).variant.(^runtime.Type_Info_Struct)
		walk := walk_rows(t, rows, q.id, q.newest)
		for len(list) < q.limit {
			row := next_row(&walk)
			if row == nil {
				break
			}
			t.looked_at += 1
			if q.field == EVERY_ROW || same(rawptr(uintptr(row) + fields.offsets[q.field]), value, fields.types[q.field]) {
				append(&list, row)
			}
		}
	case .Create:
		id := next_id(t, rows)
		(^Id)(uintptr(value) + rows.id_at)^ = id
		write_effect(t, rows, id, value)
		append(&list, value)
	case .Update:
		id := (^Id)(uintptr(value) + rows.id_at)^
		if visible(t, rows, id) == nil {
			fail(t, fmt.aprintf("it updated row %d of %s, which is not there", i64(id), rows.name))
			break
		}
		write_effect(t, rows, id, value)
	case .Drop:
		if visible(t, rows, q.id) != nil {
			write_effect(t, rows, q.id, nil)
		}
	}
	return list[:]
}

// same is `==` for two values of a plain type.
@(private = "file")
same :: proc(a, b: rawptr, type: ^runtime.Type_Info) -> bool {
	#partial switch t in runtime.type_info_base(type).variant {
	case ^runtime.Type_Info_String:
		return (^string)(a)^ == (^string)(b)^
	case ^runtime.Type_Info_Float:
		// 0 equals -0, which has other bytes.
		return (^f32)(a)^ == (^f32)(b)^ if type.size == 4 else (^f64)(a)^ == (^f64)(b)^
	case ^runtime.Type_Info_Union:
		has := has_value(a, type)
		return has == has_value(b, type) && (!has || same(a, b, t.variants[0]))
	case ^runtime.Type_Info_Struct:
		for i in 0 ..< t.field_count {
			if !same(rawptr(uintptr(a) + t.offsets[i]), rawptr(uintptr(b) + t.offsets[i]), t.types[i]) {
				return false
			}
		}
		return true
	}
	return mem.compare_ptrs(a, b, type.size) == 0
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
	return {beyond(rows.list[:], after, newest), beyond(t.changed[rows][:], after, newest), newest}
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
			row := copy_of(effect.row, type_info_of(rows.type))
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

// empty takes every row away, as if the app had just been made.
@(private)
empty :: proc(app: ^App) {
	context.allocator = app.memory
	for rows in app.tables {
		for entry in rows.list {
			free_row(rows, entry.row)
		}
		clear(&rows.list)
		rows.next = 1
	}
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
