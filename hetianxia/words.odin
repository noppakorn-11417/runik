// Every public name in this file is a word a handler may use. ./check lists them in vocabulary.txt, so a
// new word has to be accepted by a human. They are the same for every database: a word becomes a question,
// and the adapter of the app answers it.
package hetianxia

// Id names a row. The database hands them out, counting from 1 for each table. Every table of a contract
// has its own type for them, so that the id of one table does not fit another.
Id :: distinct i64

// Time is a moment, in microseconds since 1970. In JSON it is text: "2026-12-23T09:00:00.000Z".
Time :: distinct i64

// read copies one row into the memory of the turn. It takes the failure for a row that is not there, and
// `or_return` answers with it. Without one, the second result says whether the row is there.
read :: proc {
	read_or_fail,
	read_if_there,
}

// exists is for a handler that needs to know that a row is there and not what is in it. It takes a failure
// like read, or answers with a bool.
exists :: proc {
	exists_or_fail,
	exists_or_not,
}

// find copies the rows whose field equals a value, or every row when no field is named. They come in id
// order, or newest first. A page of `limit` rows continues `after` the last row of the page before.
find :: proc {
	find_by,
	find_all,
}

// create adds a row and returns it with its id. The id in the row it is given does not matter.
create :: proc(cap: ^Cap($Row, $Key, $Allowed, $Error), row: Row) -> Row where (.Create in Allowed) {
	row := row
	made := ask(cap, {verb = .Create, value = address_of(&row)})
	return made[0] if len(made) > 0 else row // none when the turn is over already, which only a handler in the program gets to see
}

// update replaces the row with the same id, which has to be there.
update :: proc(cap: ^Cap($Row, $Key, $Allowed, $Error), row: Row) where (.Update in Allowed) {
	row := row
	ask(cap, {verb = .Update, value = address_of(&row)})
}

// drop removes a row. Dropping one that is not there succeeds.
drop :: proc(cap: ^Cap($Row, $Key, $Allowed, $Error), id: Key) where (.Delete in Allowed) {
	ask(cap, {verb = .Drop, id = Id(id)})
}
