#+build !freestanding
package runik

import "base:runtime"
import "core:fmt"
import "core:hash"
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
	// For a table of @data, which is in App.data and not in App.tables: its rows, one after the other in the
	// order of their ids. See data.odin.
	is_data: bool,
	rows:    runtime.Raw_Slice,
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

// row_at is where one of the rows of a table lies that a handler creates.
row_at :: proc(rows: rawptr, #any_int i: int, table: ^Table) -> uintptr {
	return uintptr(rows) + uintptr(i * type_info_of(table.type).size)
}

// ask is how a word reaches the adapter when the handler is part of this program. guest.odin has the other
// one. Copies go both ways, so that neither side can change what the other holds.
@(private)
ask :: proc(cap: ^Cap($Row, $Key, $Allowed, $Error), question: Question) -> []Row {
	q := Ask {
		verb   = question.verb,
		row    = type_info_of(Row),
		table  = cap._table,
		id     = question.id,
		field  = question.field,
		value  = rawptr(uintptr(question.value)),
		limit  = question.limit,
		newest = question.newest,
	}
	if q.verb == .Update {
		q.value = copy_of(q.value, type_info_of(Row))
	}
	answer, goes_on := ask_adapter(cap._turn, q)
	return rows_of(Row, answer if goes_on else nil)
}

// ask_to_create is how runik.create and create_many reach the adapter from a handler in this program. The adapter puts the
// ids into the rows. The handler waits in here until that is done, so nobody needs a copy.
@(private)
ask_to_create :: proc(cap: ^Cap($Row, $Key, $Allowed, $Error), rows: []Row) {
	ask_adapter(cap._turn, {verb = .Create, row = type_info_of(Row), table = cap._table, value = raw_data(rows), limit = len(rows)})
}

// ask_to_wait is how runik.wait reaches the turn of a handler in this program.
@(private)
ask_to_wait :: proc(w: ^Wait, duration: Time) {
	let_time_pass(w._turn, duration)
}

// ask_to_tell is how runik.tell reaches the turn of a handler in this program.
@(private)
ask_to_tell :: proc(to: ^Tell($What), what: ^What) {
	tell_when_saved(to._turn, What, copy_of(what, type_info_of(What)))
}

// ask_of_password is how runik.hash and runik.fits reach the turn of a handler in this program.
@(private)
ask_of_password :: proc(passwords: ^Passwords($Error), verb: Verb, hash: Password, text: string) -> (made: Password, is_right: bool) {
	if answer, goes_on := ask_of_hash(passwords._turn, verb, string(hash), text); goes_on {
		return Password(answer.made), answer.is_right
	}
	return
}

// ask_sql is how query, query_one and execute reach the adapter from a handler in this program. The values
// are copied, because the question may have to wait for its answer.
@(private)
ask_sql :: proc(sql: ^Sql($Allowed, $Error), key: u64, $Row: typeid, wants: Wants, values: []any) -> []Row {
	copies := make([]any, len(values))
	for value, i in values {
		copies[i] = {copy_of(value.data, type_info_of(value.id)), value.id}
	}
	answer, goes_on := ask_with_sql(sql._turn, key, type_info_of(Row), wants, copies)
	return rows_of(Row, answer if goes_on else nil)
}

// rows_of copies the rows of an answer, so that the handler cannot change what the turn holds.
@(private)
rows_of :: proc($Row: typeid, answer: ^Ask) -> []Row {
	if answer == nil {
		return nil
	}
	rows := make([]Row, len(answer.rows))
	for row, i in answer.rows {
		rows[i] = (^Row)(row)^
		left := MEMORY_LIMIT
		own(&rows[i], type_info_of(Row), 0, &left)
	}
	return rows
}

// queries tells the app which SQL its handlers may run: every .sql file of its folder queries. The generated
// contract calls it.
queries :: proc(app: ^App, files: []runtime.Load_Directory_File, loc := #caller_location) {
	files := files
	when DEV {
		files = read_folder(loc, "queries")
	}
	for file in files {
		if !strings.has_suffix(file.name, ".sql") {
			continue
		}
		query := new(Query, app.memory)
		query^ = {
			key  = hash.fnv64a(file.data),
			name = file.name,
			text = string(file.data),
		}
		when DEV {
			query.text = lasting_text(query.key, query.text)
		}
		app.queries[query.key] = query
	}
}

// Fit says where each column of an answer goes in a row type: by its name, into the field that has it.
// An adapter works this out once for a statement and a row type, and keeps it.
Fit :: struct {
	places:  []Place, // one for each column
	problem: string, // why the columns do not fit the type, empty when they do
}

Place :: struct {
	at:   uintptr,
	type: ^runtime.Type_Info,
}

// fit_columns matches the columns of an answer with the fields of a row type, by their names in JSON. A column
// `rating_score` goes into the field `score` of the field `rating` when no field has the whole name. Every
// column needs a field and every field a column. A type that is no struct takes an answer of one column. The
// result lives in context.allocator.
fit_columns :: proc(names: []string, row: ^runtime.Type_Info) -> ^Fit {
	fit := new(Fit)
	if _, is_struct := runtime.type_info_base(row).variant.(^runtime.Type_Info_Struct); !is_struct {
		if len(names) == 1 {
			fit.places = make([]Place, 1)
			fit.places[0] = {0, row}
		} else {
			fit.problem = fmt.aprintf("it gives %d columns, and a %s holds one", len(names), type_text(row))
		}
		return fit
	}
	fit.places = make([]Place, len(names))
	for name, i in names {
		place, found := place_of(row, name)
		if !found {
			fit.problem = fmt.aprintf("it gives the column %s, and %s has no field for it", name, type_text(row))
			return fit
		}
		for earlier, j in fit.places[:i] {
			if place.at < earlier.at + uintptr(earlier.type.size) && earlier.at < place.at + uintptr(place.type.size) {
				fit.problem = fmt.aprintf("it gives the column %s twice", name) if name == names[j] else fmt.aprintf("its columns %s and %s go into the same field of %s", names[j], name, type_text(row))
				return fit
			}
		}
		fit.places[i] = place
	}
	if missing := not_filled(row, 0, fit.places); missing != "" {
		fit.problem = fmt.aprintf("it gives no column for the field %s of %s", missing, type_text(row))
	}
	return fit
}

@(private = "file")
place_of :: proc(type: ^runtime.Type_Info, column: string) -> (place: Place, found: bool) {
	fields := runtime.type_info_base(type).variant.(^runtime.Type_Info_Struct) or_return
	if i := field_named(fields, column); i >= 0 {
		return {fields.offsets[i], fields.types[i]}, true
	}
	for i in 0 ..< fields.field_count {
		name := json_name(fields, i)
		if len(column) > len(name) + 1 && strings.has_prefix(column, name) && column[len(name)] == '_' {
			if place, found = place_of(fields.types[i], column[len(name) + 1:]); found {
				place.at += fields.offsets[i]
				return
			}
		}
	}
	return
}

// not_filled gives the name of a field that no column goes into.
@(private = "file")
not_filled :: proc(type: ^runtime.Type_Info, at: uintptr, places: []Place) -> (name: string) {
	fields := runtime.type_info_base(type).variant.(^runtime.Type_Info_Struct)
	next: for i in 0 ..< fields.field_count {
		from, inner := at + fields.offsets[i], fields.types[i]
		has_a_part := false
		for place in places {
			if place.at == from && place.type == inner {
				continue next
			}
			has_a_part ||= place.at >= from && place.at < from + uintptr(inner.size)
		}
		name = json_name(fields, i)
		if !has_a_part {
			return
		}
		if part := not_filled(inner, from, places); part != "" {
			return fmt.tprintf("%s.%s", name, part)
		}
	}
	return ""
}

// same says whether two values are equal, with everything they point at.
@(private)
same :: proc(a, b: rawptr, type: ^runtime.Type_Info) -> bool {
	#partial switch t in runtime.type_info_base(type).variant {
	case ^runtime.Type_Info_String:
		return (^string)(a)^ == (^string)(b)^
	case ^runtime.Type_Info_Slice:
		x, y := (^runtime.Raw_Slice)(a), (^runtime.Raw_Slice)(b)
		if x.len != y.len {
			return false
		}
		if is_flat(t.elem) {
			return mem.compare_ptrs(x.data, y.data, x.len * t.elem_size) == 0
		}
		for i in 0 ..< x.len {
			if !same(rawptr(uintptr(x.data) + uintptr(i * t.elem_size)), rawptr(uintptr(y.data) + uintptr(i * t.elem_size)), t.elem) {
				return false
			}
		}
		return true
	case ^runtime.Type_Info_Union:
		there := has_value(a, type)
		return there == has_value(b, type) && (!there || same(a, b, t.variants[0]))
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
	left := MEMORY_LIMIT
	own(copied, type, 0, &left)
	return copied
}

// own replaces everything a value points at with a copy from context.allocator. A list of a Json can be in itself. So
// this goes no deeper than a Json may be and copies no more than a turn may hand over, as dangles_below does. Whoever
// writes such a value refuses it.
@(private)
own :: proc(value: rawptr, type: ^runtime.Type_Info, depth: int, left: ^int) {
	#partial switch t in runtime.type_info_base(type).variant {
	case ^runtime.Type_Info_String:
		text := (^string)(value)
		text^ = strings.clone(text^)
	case ^runtime.Type_Info_Slice:
		elements := (^runtime.Raw_Slice)(value)
		if left^ -= elements.len * t.elem_size; left^ < 0 {
			return
		}
		data, _ := mem.alloc(elements.len * t.elem_size, t.elem.align)
		mem.copy(data, elements.data, elements.len * t.elem_size)
		elements.data = data
		if is_flat(t.elem) {
			return
		}
		for i in 0 ..< elements.len {
			own(rawptr(uintptr(data) + uintptr(i * t.elem_size)), t.elem, depth, left)
		}
	case ^runtime.Type_Info_Union:
		if variant := variant_of(value, type); variant != nil && depth <= JSON_DEPTH {
			own(value, variant, depth + 1, left)
		}
	case ^runtime.Type_Info_Struct:
		for i in 0 ..< t.field_count {
			own(rawptr(uintptr(value) + t.offsets[i]), t.types[i], depth, left)
		}
	}
}
