package runik

import "base:intrinsics"
import "base:runtime"

// Question is what a word asks of the database. From the sandbox it arrives as the bytes the handler wrote,
// so its layout is the same on both sides. That is why it holds addresses as numbers: a pointer is 4 bytes
// wide there.
@(private)
Question :: struct {
	verb:   Verb,
	table:  int, // which table of the contract. Only a question from the sandbox needs it
	id:     Id, // of the row to read or drop, or of the last row of the page before
	field:  int, // the field that has to equal the value, or EVERY_ROW
	limit:  int, // of rows to find, or how many there are to create. In a description, where the data of the module begins
	newest: bool,
	value:  u64, // address of the row to write, of the first one to create, or of what the field has to equal
	used:   u64, // the end of the memory that was handed out, in case the turn ends here
}

Verb :: enum {
	Read,
	Find,
	Create,
	Update,
	Drop,
	Query,
	// The rest is between guest.odin and sandbox.odin.
	Start,
	Input,
	Finish,
	Crash,
	Describe,
	Log,
	Seed,
	Wait, // for Question.limit microseconds. The turn lets time pass, and no adapter hears of it
	Caller,
	Gift, // what a step before the handler has returned. Question.limit is its place
	Hash, // of a password. No adapter hears of this one either, or of the next: see password.odin
	Fits, // whether a text is the password of a hash
	Tell, // Question.value to whoever listens. Question.id is its typeid, which is the same number on both sides
	State, // what the pieces before have come to, for an operation with a stream
	// Only a copy of the handlers with mistakes in it asks these.
	Mistake,
	Passed,
}

EVERY_ROW :: -1

// Sql_Question is the value of a Query. The module does not have the text of the SQL, only its hash.
@(private)
Sql_Question :: struct {
	query:  u64,
	row:    u64, // a typeid, which is the same number on both sides
	values: []Sql_Value,
	wants:  Wants,
	used:   u64, // the end of the memory that was handed out, in case the turn ends here
}

@(private)
Sql_Value :: struct {
	type: u64, // a typeid
	at:   u64,
}

// Password_Question is the value of a Hash and of a Fits.
@(private)
Password_Question :: struct {
	hash, text: string,
}

@(private)
Password_Answer :: struct {
	made:     string, // by a Hash
	is_right: bool, // the text of a Fits
}

// Wants is what a word wants of the rows of SQL.
@(private)
Wants :: enum u8 {
	Rows,
	One, // one row or none
	Only_One, // one row, and none is a fault
	Count, // how many rows it changed, and no rows
}

// Changed is the answer of SQL that counts.
@(private)
Changed :: struct {
	rows: i64,
}

// MISTAKES is for ./check, which tries the stories on handlers that are wrong: see caught.odin. The program
// that ./release builds has nothing of it inside.
@(private)
MISTAKES :: #config(RUNIK_MISTAKES, false)

// DEV is for ./dev, on the machine of whoever writes the app: the program watches the files of its app and
// takes over what changed, see dev.odin. The program that ./release builds has nothing of it inside, and
// neither has its module.
@(private)
DEV :: #config(RUNIK_DEV, false)

when DEV {
	// Type_Seen is a type of the app as the module has it. A value crosses with the layout of the program, and the
	// program of ./dev was built before the handlers that it takes over. So it needs each type as they have it.
	@(private)
	Type_Seen :: struct {
		id:   u64, // a typeid, which is the same number on both sides
		mix:  u64, // how it lies in memory
		name: string,
	}

	@(private)
	mix_of :: proc(type: ^runtime.Type_Info) -> (mix: u64) {
		mix_type(&mix, type)
		return
	}
}

@(private)
MOST_MISTAKES :: 65536

// Passed has a bit for every mistake that a turn came by, whether it was switched on or not.
@(private)
Passed :: [MOST_MISTAKES / 64]u64

// Start says what a turn in the sandbox runs. It is the answer to a Finish too, as long as something comes after what is
// finished: a step, or the handler. So the program says what runs next, and not the module.
@(private)
Start :: struct {
	operation: int, // which one of the contract, or DESCRIBE when the instance is new
	now:       Time,
	whole:     int, // the operation that it is a part of
	input:     int, // the address of its input. 0 when it has to ask for that
}

// Desk is where the memory of a turn in the sandbox begins, and all that changes in the module while it runs. The host puts
// there what the turn runs first, and the input behind it, so the module does not have to ask for them. Below the desk
// nothing changes, so nothing there has to be put back after a turn.
@(private)
Desk :: struct {
	start:     Start,
	free, end: int, // of the memory that is left. 0 when the host has put nothing here
	chance:    u64, // the address of the generator of the turn, once it has one
}

// The desk of a module begins on a page of the processor. There are larger ones than this, and then it is only slower.
@(private)
DESK_PAGE :: 16 * 1024

@(private)
DESCRIBE :: -1

// Finish is how a handler in the sandbox ends.
@(private)
Finish :: struct {
	data:    u64, // address of what it returned, 0 for nothing
	failure: int, // which failure of the operation, counting from 1. 0 when it succeeded
	message: string,
	frames:  u64, // an address just above the stack frames the handler had
	used:    u64, // the end of the memory that was handed out
}

@(private)
Crash :: struct {
	prefix, message, file: string,
	line:                  int,
}

// Log_Line is what a handler in the sandbox writes with core:log. The host adds which request it belongs to.
@(private)
Log_Line :: struct {
	level: runtime.Logger_Level,
	text:  string,
	file:  string,
	line:  int,
}

// Seed starts the random numbers of a turn. The generator is the one of base:runtime, ChaCha8, on both sides.
@(private)
Seed :: [32]byte

// MEMORY_LIMIT is what an instance of the module may have, and what may go in and come out of it.
@(private)
MEMORY_LIMIT :: 16 * 1024 * 1024
@(private)
OUT_OF_MEMORY :: "it needs more than 16 MB of memory"

@(private)
address_of :: proc(value: rawptr) -> u64 {
	return u64(uintptr(value))
}

// A fingerprint covers the tables and operations of a contract in their order, and how their types lie in
// memory. The program compares its own with that of the module before the first turn, because each side
// reads the memory of the other.
@(private)
mix_table :: proc(fingerprint: ^u64, name: string, row_type: typeid) {
	mix_text(fingerprint, name)
	mix_type(fingerprint, type_info_of(row_type))
}

@(private)
mix_route :: proc(fingerprint: ^u64, r: ^Route) {
	mix_text(fingerprint, r.pattern)
	for type in ([]typeid{r.input, r.data, r.caller, r.hears, r.state}) {
		mix(fingerprint, type != nil)
		if type != nil {
			mix_type(fingerprint, type_info_of(type))
		}
	}
	for steps in ([][dynamic]string{r.before, r.after}) {
		for step in steps {
			mix_text(fingerprint, step)
		}
	}
	for kind in r.failures {
		mix(fingerprint, kind.status)
		mix_text(fingerprint, type_info_of(kind.type).variant.(^runtime.Type_Info_Named).name)
	}
}

// mix_fields covers a promise about some fields of a table, such as an index.
@(private)
mix_fields :: proc(fingerprint: ^u64, word: string, row_type: typeid, fields: []string) {
	mix_text(fingerprint, word)
	mix_type(fingerprint, type_info_of(row_type))
	for field in fields {
		mix_text(fingerprint, field)
	}
}

@(private = "file")
mix :: proc(fingerprint: ^u64, value: $T) {
	fingerprint^ = (fingerprint^ ~ u64(value)) * 0x100_0000_01b3
}

@(private = "file")
mix_text :: proc(fingerprint: ^u64, text: string) {
	mix(fingerprint, len(text))
	for c in transmute([]byte)text {
		mix(fingerprint, c)
	}
}

// mix_type covers how a type lies in memory. Json holds itself, so inside of it Json is only a name.
@(private = "file")
mix_type :: proc(fingerprint: ^u64, type: ^runtime.Type_Info, is_in_json := false) {
	if is_in_json && type.id == Json {
		mix_text(fingerprint, "Json")
		return
	}
	inside := is_in_json || type.id == Json
	mix(fingerprint, type.size)
	mix(fingerprint, type.align)
	#partial switch t in runtime.type_info_base(type).variant {
	case ^runtime.Type_Info_Integer:
		mix(fingerprint, t.signed)
	case ^runtime.Type_Info_Float:
		mix_text(fingerprint, "float")
	case ^runtime.Type_Info_Boolean:
		mix_text(fingerprint, "bool")
	case ^runtime.Type_Info_String:
		mix_text(fingerprint, "string")
	case ^runtime.Type_Info_Enum:
		for name, i in t.names {
			mix_text(fingerprint, name)
			mix(fingerprint, i64(t.values[i]))
		}
	case ^runtime.Type_Info_Slice:
		mix_text(fingerprint, "list")
		mix_type(fingerprint, t.elem, inside)
	case ^runtime.Type_Info_Union:
		mix(fingerprint, t.tag_offset)
		mix(fingerprint, t.tag_type.size if t.tag_type != nil else 0)
		for variant in t.variants {
			mix_type(fingerprint, variant, inside)
		}
	case ^runtime.Type_Info_Struct:
		for i in 0 ..< t.field_count {
			mix_text(fingerprint, t.names[i])
			mix(fingerprint, t.offsets[i])
			mix_type(fingerprint, t.types[i], inside)
		}
	}
}

@(private, require_results)
read_or_fail :: proc(cap: ^Cap($Row, $Key, $Allowed, $Error), id: Key, otherwise: Error) -> (row: Row, err: Error) where (.Read in Allowed) {
	rows := ask(cap, {verb = .Read, id = Id(id)})
	if len(rows) == 0 {
		assert(otherwise != nil, "it reads a row that is not there, and gives no failure for that")
		return {}, otherwise
	}
	return rows[0], nil
}

@(private, require_results)
read_if_there :: proc(cap: ^Cap($Row, $Key, $Allowed, $Error), id: Key) -> (row: Row, found: bool) where (.Read in Allowed) {
	rows := ask(cap, {verb = .Read, id = Id(id)})
	if len(rows) == 0 {
		return
	}
	return rows[0], true
}

@(private, require_results)
exists_or_fail :: proc(cap: ^Cap($Row, $Key, $Allowed, $Error), id: Key, otherwise: Error) -> (err: Error) where (.Read in Allowed) {
	_, err = read_or_fail(cap, id, otherwise)
	return
}

@(private, require_results)
exists_or_not :: proc(cap: ^Cap($Row, $Key, $Allowed, $Error), id: Key) -> bool where (.Read in Allowed) {
	_, found := read_if_there(cap, id)
	return found
}

@(private, require_results)
find_all :: proc(cap: ^Cap($Row, $Key, $Allowed, $Error), after := Key(0), limit := max(int), newest := false) -> []Row where (.Read in Allowed) {
	return ask(cap, {verb = .Find, field = EVERY_ROW, id = Id(after), limit = limit, newest = newest})
}

@(private, require_results)
find_by :: proc(cap: ^Cap($Row, $Key, $Allowed, $Error), $field: string, value: $V, after := Key(0), limit := max(int), newest := false) -> []Row where (.Read in Allowed),
	intrinsics.type_has_field(Row, field),
	intrinsics.type_is_comparable(V),
	(intrinsics.type_field_type(Row, field) == V || intrinsics.type_field_type(Row, field) == Maybe(V)) {
	wanted: intrinsics.type_field_type(Row, field) = value
	FIELD :: intrinsics.type_field_index_of(Row, field)
	return ask(cap, {verb = .Find, field = int(FIELD), id = Id(after), limit = limit, newest = newest, value = address_of(&wanted)})
}
