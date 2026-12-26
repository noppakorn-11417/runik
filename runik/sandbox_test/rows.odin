#+build !freestanding
package sandbox_test

import "../../runik"
import "core:fmt"
import "core:nbio"
import "core:slice"
import "core:strings"
import "core:sync"

// An adapter that keeps the rows of these tests in memory, so that the sandbox can be tried without a
// database. Like a database across a network it never answers at once, so a handler in the sandbox starts
// again after every question that it asks. A turn sees what it wrote, others see it once it is kept, and
// nothing of it is left after the app. A row is kept as its JSON, which makes every answer a copy.
rows_adapter := runik.Adapter {
	name   = "rows",
	open   = proc(app: ^runik.App, address: string) -> string {
		kept := new(Kept)
		kept.tables = make([][dynamic]Entry, len(app.tables))
		kept.next = make([]runik.Id, len(app.tables))
		app.held = kept
		return ""
	},
	close  = proc(app: ^runik.App) {
		kept := (^Kept)(app.held)
		for &entries in kept.tables {
			for entry in entries {
				delete(entry.json)
			}
			delete(entries)
		}
		delete(kept.tables)
		delete(kept.next)
		free(kept)
	},
	begin  = proc(t: ^runik.Turn) -> runik.Step {
		t.held = new(Changes, runik.memory_of(t))
		sync.atomic_add(&(^Kept)(t.app.held).begun, 1)
		return .Done
	},
	ask    = rows_ask,
	finish = proc(t: ^runik.Turn, keep: bool) -> runik.Step {
		context.allocator = t.app.memory // what is kept outlives the turn
		kept := (^Kept)(t.app.held)
		sync.atomic_sub(&kept.begun, 1)
		if !keep {
			return .Done
		}
		sync.guard(&kept.lock)
		if kept.loses > 0 {
			// Somebody else was first, and has added a row to the first table.
			kept.loses -= 1
			kept.next[0] += 1
			append(&kept.tables[0], Entry{kept.next[0], fmt.aprintf(`{{"id":%d,"name":"in the way","tags":[],"last":"none"}}`, i64(kept.next[0]))})
			return .Again
		}
		for change in (^Changes)(t.held).list {
			entries := &kept.tables[change.table]
			i, found := search(entries[:], change.id)
			if found {
				delete(entries[i].json)
				ordered_remove(entries, i)
			}
			if change.json != "" {
				inject_at(entries, i, Entry{change.id, strings.clone(change.json)})
			}
		}
		return .Done
	},
}

@(init)
use_rows :: proc "contextless" () {
	runik.use(&rows_adapter)
}

Kept :: struct {
	lock:   sync.Mutex,
	tables: [][dynamic]Entry, // in id order
	next:   []runik.Id, // the last id of each table that was given out
	loses:  int, // so many turns lose against somebody else when they are over, and start from nothing
	asked:  int, // how many questions there were
	begun:  int, // how many turns hold something of it right now
}

Entry :: struct {
	id:   runik.Id,
	json: string,
}

// Changes is what a turn wrote, in order. An empty text drops the row.
Changes :: struct {
	list: [dynamic]Change,
}
Change :: struct {
	table: int,
	using entry: Entry,
}

search :: proc(entries: []Entry, id: runik.Id) -> (int, bool) {
	return slice.binary_search_by(entries, id, proc(entry: Entry, id: runik.Id) -> slice.Ordering {return slice.cmp(entry.id, id)})
}

rows_ask :: proc(t: ^runik.Turn, q: ^runik.Ask) -> runik.Step {
	context.allocator = runik.memory_of(t)
	sync.atomic_add(&(^Kept)(t.app.held).asked, 1)
	if q.verb == .Query {
		// This adapter has no SQL. It gives back every value that is of the type of a row, and counts them all.
		rows: [dynamic]rawptr
		for value in q.values {
			if value.id == q.row.id {
				append(&rows, value.data)
			}
		}
		q.rows, q.changed = rows[:], i64(len(q.values))
		nbio.next_tick_poly(t, proc(_: ^nbio.Operation, t: ^runik.Turn) {
			runik.went_on(t, .Done)
		})
		return .Waits
	}
	kept := (^Kept)(t.app.held)
	changes := (^Changes)(t.held)
	n := q.table.number
	type := type_info_of(q.table.type)
	sync.guard(&kept.lock)

	// What the turn sees of a row: what it wrote last, or else what is kept.
	seen :: proc(kept: ^Kept, changes: ^Changes, n: int, id: runik.Id) -> string {
		#reverse for change in changes.list {
			if change.table == n && change.id == id {
				return change.json
			}
		}
		i, found := search(kept.tables[n][:], id)
		return kept.tables[n][i].json if found else ""
	}
	rows: [dynamic]rawptr
	#partial switch q.verb {
	case .Read:
		if json := seen(kept, changes, n, q.id); json != "" {
			row, _ := runik.from_json(strings.clone(json), type) // what is kept can change once the lock is let go
			append(&rows, row)
		}
	case .Find:
		ids: [dynamic]runik.Id
		for entry in kept.tables[n] {
			append(&ids, entry.id)
		}
		for change in changes.list {
			if change.table == n && !slice.contains(ids[:], change.id) {
				append(&ids, change.id)
			}
		}
		slice.sort(ids[:])
		if q.newest {
			slice.reverse(ids[:])
		}
		fields := runik.fields_of(q.table)
		wanted: string
		if q.field != runik.EVERY_ROW {
			wanted, _ = runik.to_json({q.value, fields.types[q.field].id})
		}
		for id in ids {
			beyond := q.id == 0 || (id < q.id if q.newest else id > q.id)
			json := seen(kept, changes, n, id)
			if !beyond || json == "" || len(rows) >= q.limit {
				continue
			}
			row, _ := runik.from_json(strings.clone(json), type) // what is kept can change once the lock is let go
			if q.field != runik.EVERY_ROW {
				value, _ := runik.to_json({rawptr(uintptr(row) + fields.offsets[q.field]), fields.types[q.field].id})
				if value != wanted {
					continue
				}
			}
			append(&rows, row)
		}
	case .Create:
		for i in 0 ..< q.limit {
			row := runik.row_at(q.value, i, q.table)
			kept.next[n] += 1
			(^runik.Id)(row + q.table.id_at)^ = kept.next[n]
			json, _ := runik.to_json({rawptr(row), q.table.type})
			append(&changes.list, Change{n, {kept.next[n], json}})
		}
	case .Update:
		id := (^runik.Id)(uintptr(q.value) + q.table.id_at)^
		if seen(kept, changes, n, id) == "" {
			q.problem = fmt.aprintf("it updated row %d, which is not there", i64(id))
			return .Refused
		}
		json, _ := runik.to_json({q.value, q.table.type})
		append(&changes.list, Change{n, {id, json}})
	case .Drop:
		if seen(kept, changes, n, q.id) != "" {
			append(&changes.list, Change{n, {q.id, ""}})
		}
	}
	q.rows = rows[:]
	nbio.next_tick_poly(t, proc(_: ^nbio.Operation, t: ^runik.Turn) {
		runik.went_on(t, .Done)
	})
	return .Waits
}
