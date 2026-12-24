#+build !freestanding
package sandbox_test

import "../../hetianxia"
import "core:fmt"
import "core:nbio"
import "core:slice"
import "core:strings"
import "core:sync"

// An adapter that keeps the rows of these tests in memory, so that the sandbox can be tried without a
// database. Like a database across a network it never answers at once, so a handler in the sandbox starts
// again after every question that it asks. A turn sees what it wrote, others see it once it is kept, and
// nothing of it is left after the app. A row is kept as its JSON, which makes every answer a copy.
rows_adapter := hetianxia.Adapter {
	name   = "rows",
	open   = proc(app: ^hetianxia.App, address: string) -> string {
		kept := new(Kept)
		kept.tables = make([][dynamic]Entry, len(app.tables))
		kept.next = make([]hetianxia.Id, len(app.tables))
		app.held = kept
		return ""
	},
	close  = proc(app: ^hetianxia.App) {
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
	begin  = proc(t: ^hetianxia.Turn) -> hetianxia.Step {
		t.held = new(Changes, hetianxia.memory_of(t))
		return .Done
	},
	ask    = rows_ask,
	finish = proc(t: ^hetianxia.Turn, keep: bool) -> hetianxia.Step {
		context.allocator = t.app.memory // what is kept outlives the turn
		kept := (^Kept)(t.app.held)
		if !keep {
			return .Done
		}
		sync.guard(&kept.lock)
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
	hetianxia.use(&rows_adapter)
}

Kept :: struct {
	lock:   sync.Mutex,
	tables: [][dynamic]Entry, // in id order
	next:   []hetianxia.Id, // the last id of each table that was given out
}

Entry :: struct {
	id:   hetianxia.Id,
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

search :: proc(entries: []Entry, id: hetianxia.Id) -> (int, bool) {
	return slice.binary_search_by(entries, id, proc(entry: Entry, id: hetianxia.Id) -> slice.Ordering {return slice.cmp(entry.id, id)})
}

rows_ask :: proc(t: ^hetianxia.Turn, q: ^hetianxia.Ask) -> hetianxia.Step {
	context.allocator = hetianxia.memory_of(t)
	kept := (^Kept)(t.app.held)
	changes := (^Changes)(t.held)
	n := q.table.number
	type := type_info_of(q.table.type)
	sync.guard(&kept.lock)

	// What the turn sees of a row: what it wrote last, or else what is kept.
	seen :: proc(kept: ^Kept, changes: ^Changes, n: int, id: hetianxia.Id) -> string {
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
			row, _ := hetianxia.from_json(json, type)
			append(&rows, row)
		}
	case .Find:
		ids: [dynamic]hetianxia.Id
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
		fields := hetianxia.fields_of(q.table)
		wanted: string
		if q.field != hetianxia.EVERY_ROW {
			wanted, _ = hetianxia.to_json({q.value, fields.types[q.field].id})
		}
		for id in ids {
			beyond := q.id == 0 || (id < q.id if q.newest else id > q.id)
			json := seen(kept, changes, n, id)
			if !beyond || json == "" || len(rows) >= q.limit {
				continue
			}
			row, _ := hetianxia.from_json(json, type)
			if q.field != hetianxia.EVERY_ROW {
				value, _ := hetianxia.to_json({rawptr(uintptr(row) + fields.offsets[q.field]), fields.types[q.field].id})
				if value != wanted {
					continue
				}
			}
			append(&rows, row)
		}
	case .Create, .Update:
		id := (^hetianxia.Id)(uintptr(q.value) + q.table.id_at)
		if q.verb == .Create {
			kept.next[n] += 1
			id^ = kept.next[n]
		} else if seen(kept, changes, n, id^) == "" {
			q.problem = fmt.aprintf("it updated row %d, which is not there", i64(id^))
			return .Refused
		}
		json, _ := hetianxia.to_json({q.value, q.table.type})
		append(&changes.list, Change{n, {id^, json}})
		append(&rows, q.value)
	case .Drop:
		if seen(kept, changes, n, q.id) != "" {
			append(&changes.list, Change{n, {q.id, ""}})
		}
	}
	q.rows = rows[:]
	nbio.next_tick_poly(t, proc(_: ^nbio.Operation, t: ^hetianxia.Turn) {
		hetianxia.went_on(t, .Done)
	})
	return .Waits
}
