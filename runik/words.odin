// Every public name in this file is a word a handler may use. ./check lists them in vocabulary.txt, so a
// new word has to be accepted by a human. They are the same for every database: a word becomes a question,
// and the adapter of the app answers it.
package runik

// Id names a row. The database hands them out, counting from 1 for each table. Every table of a contract
// has its own type for them, so that the id of one table does not fit another.
Id :: distinct i64

// Time is a moment, in microseconds since 1970. In JSON it is text: "2026-12-23T09:00:00.000Z". The time
// between two moments is a Time too: `caps.now - note.created > 24 * 60 * runik.MINUTE`.
Time :: distinct i64

MILLISECOND :: Time(1000)
SECOND :: 1000 * MILLISECOND
MINUTE :: 60 * SECOND

// Json is any value of JSON, for `unknown` in the contract. nil is null, an integer is an i64, and a number
// with a fraction or an exponent is an f64. A text may hold a zero character here. A list is a []Json and
// an object a []Json_Member, in the order in which its members came. It is at most 64 levels deep.
Json :: union {
	bool,
	i64,
	f64,
	string,
	[]Json,
	[]Json_Member,
}

Json_Member :: struct {
	name:  string,
	value: Json,
}

// A Json crosses the sandbox as it lies in memory. There a pointer is 4 bytes wide, and the slices, the texts and the
// tag lie as they do here. The fingerprint of the contract compares this too.
#assert(size_of(Json) == 24 && align_of(Json) == 8 && size_of(Json_Member) == 40 && offset_of(Json_Member, value) == 16)

// Bytes are bytes that mean nothing to the framework, such as a file. In JSON they are base64. A list of small
// numbers is []u8, and this is not one. A table can keep them in a field, and nobody finds a row by them.
Bytes :: distinct []byte

// File is what somebody has picked in a form, or sends as it is. Its name and its type are what the client says: the name
// can be anything, and nobody has looked whether the bytes are what the type says. In JSON the bytes are base64.
File :: struct {
	contents:     Bytes,
	content_type: Maybe(string) `json:"contentType"`,
	filename:     Maybe(string),
}

// Header is one header of a request, for an operation that gets all of them. Its name is in small letters.
Header :: struct {
	name:  string,
	value: string,
}

// Password is the hash of a password, for a field of a table. `hash` makes one, and `fits` says whether a text is the
// password it was made of. Nobody can read that out of it.
Password :: distinct string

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
	rows := [1]Row{row}
	ask_to_create(cap, rows[:])
	return rows[0]
}

// create_many adds all of these rows with one question, and sets their new ids in the list. An empty list asks nothing.
create_many :: proc(cap: ^Cap($Row, $Key, $Allowed, $Error), rows: []Row) where (.Create in Allowed) {
	if len(rows) > 0 {
		ask_to_create(cap, rows)
	}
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

// wait lets this much time pass, at least: `runik.wait(&caps.wait, 250 * runik.MILLISECOND)`. Nobody waits on a
// thread meanwhile, and `caps.now` stays what it was. It is only for an operation with @waits, before its first
// question to the database, and for at most a minute. A story does not wait at all.
wait :: proc(w: ^Wait, duration: Time) {
	ask_to_wait(w, duration)
}

// tell gives this to everybody who listens at the address that has it in its `Live`: `runik.tell(&caps.note_made,
// Note_Made{input.team, note})`. The parameters in the path of that address are fields of it, and say who that is. They get
// it once the turn is saved, and nobody hears of one that fails. It asks the database nothing, and waits for nothing.
tell :: proc(to: ^Tell($What), what: What) {
	what := what
	ask_to_tell(to, &what)
}

// hash makes the hash of a password, for the row of a new user or for a new password. That takes about 10 ms. Nobody
// waits on a thread meanwhile, and the turn holds nothing of the database: it starts again from nothing after it.
@(require_results)
hash :: proc(passwords: ^Passwords($Error), text: string) -> Password {
	made, _ := ask_of_password(passwords, .Hash, "", text)
	return made
}

// fits answers with the failure when a text is not the password that a hash was made of. An empty hash fits nothing, and
// to say so takes as long. So when nobody has the address of a login, look all the same: then no client learns which
// addresses are there.
@(require_results)
fits :: proc(passwords: ^Passwords($Error), hash: Password, text: string, otherwise: Error) -> Error {
	assert(otherwise != nil, "it looks at a password, and gives no failure for the wrong one")
	_, is_right := ask_of_password(passwords, .Fits, hash, text)
	return nil if is_right else otherwise
}

// query runs the SQL of a file in the folder queries, with these values for its parameters: `$1` is the first.
// Each column goes into the field of Row with its name, or a Row that is no struct takes the one column. The
// SQL is that of the database the app has picked, and the text has to be written here, as
// #load("queries/orders.sql", string).
query :: proc(sql: ^Sql($Allowed, $Error), $SQL: string, $Row: typeid, values: ..any) -> []Row {
	return ask_sql(sql, #hash(SQL, "fnv64a"), Row, .Rows, values)
}

// query_one is for SQL that gives one row or none. Like read, it takes the failure for none. With nil a
// missing row is a fault of the handler, and so is more than one row.
@(require_results)
query_one :: proc(sql: ^Sql($Allowed, $Error), $SQL: string, $Row: typeid, otherwise: Error, values: ..any) -> (row: Row, err: Error) {
	rows := ask_sql(sql, #hash(SQL, "fnv64a"), Row, .One if otherwise != nil else .Only_One, values)
	if len(rows) == 0 {
		return {}, otherwise
	}
	return rows[0], nil
}

// execute runs SQL that changes rows and gives none back, and says how many it changed. The compiler wants
// that number to be used: a change of no row is often a mistake that nobody sees.
@(require_results)
execute :: proc(sql: ^Sql($Allowed, $Error), $SQL: string, values: ..any) -> int where Allowed & {.Create, .Update, .Delete} != {} {
	counted := ask_sql(sql, #hash(SQL, "fnv64a"), Changed, .Count, values)
	return int(counted[0].rows) if len(counted) > 0 else 0
}
