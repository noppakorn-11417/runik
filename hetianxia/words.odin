// Every public name in this file is a word a handler may use. ./check lists them in vocabulary.txt, so a
// new word has to be accepted by a human.
package hetianxia

// Id names a row. The framework hands them out, counting from 1 for each table.
Id :: distinct i64

// Time is a moment, in microseconds since 1970. In JSON it is text: "2026-12-23T09:00:00.000Z".
Time :: distinct i64

// read copies one row into the memory of the turn.
read :: proc(cap: ^Cap($Row, $Allowed), id: Id) -> (row: Row, found: bool) where (.Read in Allowed) {
	rows := ask(cap, {verb = .Read, id = id})
	if len(rows) == 0 {
		return
	}
	return rows[0], true
}

// find copies the rows whose field equals a value, or every row when no field is named. They come in id
// order, or newest first. A page of `limit` rows continues `after` the last row of the page before.
find :: proc {
	find_by,
	find_all,
}

// create adds a row and returns it with its id. The id in the row it is given does not matter.
create :: proc(cap: ^Cap($Row, $Allowed), row: Row) -> Row where (.Create in Allowed) {
	row := row
	return ask(cap, {verb = .Create, value = address_of(&row)})[0]
}

// update replaces the row with the same id, which has to be there.
update :: proc(cap: ^Cap($Row, $Allowed), row: Row) where (.Update in Allowed) {
	row := row
	ask(cap, {verb = .Update, value = address_of(&row)})
}

// drop removes a row. Dropping one that is not there succeeds.
drop :: proc(cap: ^Cap($Row, $Allowed), id: Id) where (.Delete in Allowed) {
	ask(cap, {verb = .Drop, id = id})
}
