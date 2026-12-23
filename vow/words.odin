// Every public name in this file is a word a feature may use. ./check lists them
// in vocabulary.txt, so a new word has to be accepted by a human.
package vow

import "base:intrinsics"
import "core:os"

// Id names a row. Every row type has a field `id: vow.Id`.
Id :: distinct i64

// Table as a parameter lets the handler read the rows of one type.
Table :: struct($Row: typeid) {
	_rows: ^Rows,
}

// Fresh as a parameter is an id that no row of this type has used.
Fresh :: struct($Row: typeid) {
	id: Id,
}

// Put as a result adds a row, or replaces the row with the same id.
Put :: struct($Row: typeid) {
	row: Row,
}

// Del as a result removes a row. Removing an id that is not there succeeds.
Del :: struct($Row: typeid) {
	id: Id,
}

// The ways a handler refuses a request. The text is sent to the client.
Invalid :: distinct string
Forbidden :: distinct string
Not_Found :: distinct string
Conflict :: distinct string

// Rule is what a request field may demand, as in `rule:"required max=80"`.
// Text is measured in characters, a slice in elements.
Rule :: enum {
	required,
	min,
	max,
}

// get copies one row into the memory of the turn.
get :: proc(table: Table($Row), id: Id) -> (row: Row, found: bool) {
	index := find(table._rows, id) or_return
	return copy_of(Row, table._rows.list[index].row), true
}

// all copies every row into the memory of the turn, in id order.
all :: proc(table: Table($Row)) -> []Row {
	rows := make([]Row, len(table._rows.list))
	for entry, i in table._rows.list {
		rows[i] = copy_of(Row, entry.row)
	}
	return rows
}

// route ties a method and path to a handler. The handler's signature is the contract.
route :: proc(pattern: string, handler: $H, name := #caller_expression(handler), loc := #caller_location) -> Route where intrinsics.type_is_proc(H) {
	return route_of(pattern, handler, name, loc)
}

// run is the whole main procedure of an app.
run :: proc(routes: ..Route) {
	os.exit(command(routes, os.args[1:]))
}
