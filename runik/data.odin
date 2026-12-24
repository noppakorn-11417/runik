#+build !freestanding
package runik

import "base:runtime"
import "core:fmt"
import "core:os"

// The rows of @data stand in a file of the app, data/<name>.json: a JSON list of rows in the order of their
// ids, each id once. Nobody writes them. The file is inside the program, as the pages are, and is read once
// when the app opens. So the framework answers read, exists and find of these rows itself, at once and without
// a database. No adapter hears of such a table: it is in App.data, and its caps in Route.data_caps.

@(private)
add_data :: proc(app: ^App, name: string, row_type: typeid, loc: runtime.Source_Code_Location) {
	for table in app.data {
		if table.name == name || table.type == row_type {
			complain(app, loc, "data %s: its name or row type is taken by data %s", name, table.name)
		}
	}
	// It is checked as a table is, and then it is no table of the database.
	before := len(app.tables)
	add_table(app, name, row_type, loc)
	if len(app.tables) > before {
		table := pop(&app.tables)
		table.number = len(app.data)
		table.is_data = true
		append(&app.data, table)
	}
}

@(private)
data_of :: proc(app: ^App, type: typeid) -> ^Table {
	for table in app.data {
		if table.type == type {
			return table
		}
	}
	return nil
}

// data_rows reads the rows of a table of @data from its file, which the generated contract gives it as #load
// put it inside the program. A file that does not fit keeps the app from opening.
data_rows :: proc(app: ^App, $Row: typeid, text: string, loc := #caller_location) {
	read_data(app, data_of(app, Row), type_info_of([]Row), text, loc)
}

@(private = "file")
read_data :: proc(app: ^App, table: ^Table, type: ^runtime.Type_Info, text: string, loc: runtime.Source_Code_Location) {
	if table == nil || app.problem != "" {
		return
	}
	path := fmt.aprintf("data/%s.json", table.name)
	text := text
	when DEV {
		text = ""
		for file in read_folder(loc, "data") {
			if file.name == path[len("data/"):] {
				text = string(file.data)
			}
		}
	}
	if app.data_folder != "" {
		path = fmt.aprintf("%s/%s.json", app.data_folder, table.name)
		data, err := os.read_entire_file(path, context.allocator)
		if err != nil {
			app.problem = fmt.aprintf("%s: it cannot be read: %v", path, err)
			return
		}
		text = string(data)
	}
	value, problem := from_json(text, type)
	if problem != "" {
		app.problem = fmt.aprintf("%s: %s", path, problem)
		return
	}
	table.rows = (^runtime.Raw_Slice)(value)^
	size := runtime.type_info_base(type).variant.(^runtime.Type_Info_Slice).elem_size
	before: Id
	for i in 0 ..< table.rows.len {
		id := (^Id)(uintptr(table.rows.data) + uintptr(i * size) + table.id_at)^
		if id <= before {
			app.problem = fmt.aprintf("%s: %d.id: %d comes after %d, and the rows are in the order of their ids, each once and from 1", path, i, id, before)
			return
		}
		before = id
	}
}

// rows_of_data answers a question about a table of @data. The rows stay where they are: whoever takes them copies.
@(private)
rows_of_data :: proc(q: ^Ask, memory: runtime.Allocator) -> []rawptr {
	table := q.table
	type := type_info_of(table.type)
	row :: proc(table: ^Table, size, i: int) -> rawptr {
		return rawptr(uintptr(table.rows.data) + uintptr(i * size))
	}
	id :: proc(table: ^Table, size, i: int) -> Id {
		return (^Id)(uintptr(row(table, size, i)) + table.id_at)^
	}
	// The first row whose id is not below the one that is looked for.
	low, high := 0, table.rows.len
	for low < high {
		middle := (low + high) / 2
		if id(table, type.size, middle) < q.id {
			low = middle + 1
		} else {
			high = middle
		}
	}
	#partial switch q.verb {
	case .Read:
		if low < table.rows.len && id(table, type.size, low) == q.id {
			rows := make([]rawptr, 1, memory)
			rows[0] = row(table, type.size, low)
			return rows
		}
	case .Find:
		fields := runtime.type_info_base(type).variant.(^runtime.Type_Info_Struct)
		found := make([dynamic]rawptr, memory)
		// A page goes on after the id it names, in the order that it has.
		i, step := 0, 1
		if q.newest {
			i, step = table.rows.len - 1, -1
			if q.id != 0 {
				i = low - 1
			}
		} else if q.id != 0 {
			i = low + 1 if low < table.rows.len && id(table, type.size, low) == q.id else low
		}
		for ; i >= 0 && i < table.rows.len && len(found) < q.limit; i += step {
			at := row(table, type.size, i)
			if q.field == EVERY_ROW || same(rawptr(uintptr(at) + fields.offsets[q.field]), q.value, fields.types[q.field]) {
				append(&found, at)
			}
		}
		return found[:]
	}
	return nil
}
