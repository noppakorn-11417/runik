#+build !freestanding
package runik

import "base:runtime"
import "core:fmt"
import "core:hash"
import "core:nbio"
import "core:sync"
import "core:time"

// An adapter is everything the framework knows about one kind of database. It is a package of its own below
// this one, and an app names at most one in its contract. This file is the whole line between the two: what
// an adapter has to answer, and the few things of this package that it may use.
//
// A turn is one request, from the moment it arrives until its answer is saved. Its handler asks questions,
// one for each word: read, exists, find, create, create_many, update and drop, and the SQL of a file of the app with
// query, query_one and execute. The framework never looks into the SQL.
//
//	begin    the turn is about to ask. Only for an operation that has a table
//	ask      one question, once. An answer that the turn has is not asked for again
//	finish   the turn is over. With keep, nobody gets an answer before the change is saved. Without, it is as
//	         if the turn had not been
//
// Each of the three says how it went with a Step, at once or later. Every begin is followed by one finish,
// except after Again, which leaves nothing behind.
Adapter :: struct {
	name:   string, // as in @database("...") of the contract
	// open makes the tables, indexes and unique values fit the contract, and reads every query of
	// app.queries. A query that the database refuses keeps the app from opening, unless it is wrong on
	// purpose: then Query.refused says why. `address` says where the database is, in the words of the
	// adapter. When app.tries is set, the store is one to try things in: it belongs to this run alone, it is
	// empty, and it is gone after close, also when the program did not get to close it. There the ids of each
	// table start apart, at 1, 1001, 2001 and so on in the order of the contract, so that a story shows it
	// when a handler takes the id of one table for the id of another. A query that comes after open is
	// learned when it is first asked, there and when app.learns is set. Any other app refuses it.
	open:   proc(app: ^App, address: string) -> (problem: string),
	close:  proc(app: ^App),
	// migrate applies explicit SQL migrations. It may be nil for an adapter without migration support.
	migrate: proc(app: ^App, address: string, migrations: []Migration) -> (applied: int, problem: string),
	begin:  proc(t: ^Turn) -> Step,
	ask:    proc(t: ^Turn, q: ^Ask) -> Step,
	finish: proc(t: ^Turn, keep: bool) -> Step,
	// publish distributes committed Live messages when the adapter owns delivery.
	publish: proc(app: ^App, tellings: []Live_Message),
	// leave is for a thread that had turns and may end now, with its event loop. It comes back when nothing of the
	// adapter is on its way to that loop any more. It may be nil.
	leave:  proc(app: ^App),
	// describe says what the database knows about a query that an operation asks, for the reviewer. It is
	// only called for a store to try things in.
	describe: proc(app: ^App, route: ^Route, query: ^Query) -> Description,
	// Without this no story, replay or record can run on the database.
	trying: ^Trying,
}

// Migration is one ordered, user-supplied SQL change.
Migration :: struct {
	version:  i64,
	name:     string,
	checksum: string,
	text:     string,
}

// Live_Message is a committed message for a room, or a close code for listeners that may have missed one.
Live_Message :: struct {
	room: string,
	text: string,
	code: u16,
}

// live_messages returns the messages a turn is allowed to publish after it succeeds.
live_messages :: proc(t: ^Turn) -> []Live_Message {
	context.allocator = t.memory
	messages := make([]Live_Message, t.told)
	for telling, i in t.tells[:t.told] {
		messages[i] = {room = telling.room, text = telling.text}
	}
	return messages
}

// Trying is what stories, `replay`, `serve --record` and ./fuzz need besides. It is only called for a store
// to try things in, where turns come one at a time. finish without keep also puts the next ids back there.
Trying :: struct {
	// empty takes every row away, and the ids of each table start where they started.
	empty:   proc(app: ^App) -> (problem: string),
	// changed says which rows the turn has changed so far, in the order of its questions. It is called
	// between the last question and finish.
	changed: proc(t: ^Turn) -> []Write,
	// apply makes rows what a record says they became, outside of any turn. The next id of a table is past
	// every id that was ever written to it.
	apply:   proc(app: ^App, writes: []Write) -> (problem: string),
}

// Step is how the adapter went on with a turn.
Step :: enum u8 {
	Done, // the answer is there, or the change is saved
	Waits, // not yet: the adapter calls went_on when it is, on the thread that began the turn
	Again, // another turn was in the way. The adapter holds nothing of this one any more, and it starts from nothing
	Taken, // a value that has to be unique is there already: Ask.taken says which, when the adapter knows
	Refused, // the question cannot be answered, and the handler is at fault: Ask.problem says why. At the end of a turn: surely nothing of it is saved
	Lost, // the database cannot be reached. Nobody is at fault, and the client hears 503. At the end of a turn: nobody knows whether it is saved
}

// Ask is one question of a handler, and the room for its answer. It lives as long as the turn.
Ask :: struct {
	verb:    Verb, // Read, Find, Create, Update, Drop or Query
	by:      int, // the place in Turn.order of the step or the handler that asks
	row:     ^runtime.Type_Info, // what one row of the answer is
	// For the five words.
	table:   ^Table,
	id:      Id, // of the row to read or drop, or of the last row of the page before
	field:   int, // the field that has to equal the value, or EVERY_ROW
	value:   rawptr, // the row to write, the first of those to create, or what the field has to equal
	limit:   int, // of rows to find. For Create, how many there are: they lie one behind the other, and all of them are made or none
	newest:  bool,
	// For SQL.
	query:   ^Query,
	values:  []any, // one for each parameter, in the memory of the turn
	counts:  bool, // it wants to know how many rows changed, and no rows
	// The answer, in the memory of the turn. Rows that were created have their ids in `value` then, and are not in here.
	rows:    []rawptr,
	changed: i64, // rows that SQL changed, when it counts
	taken:   ^Index, // for Taken
	problem: string, // for Refused and Lost
	is_too_large: bool, // for Refused: only because there are too many rows, or too much in them, or because it took too long. Fewer could be all right
}

// Query is the SQL of one file in the folder queries of the app.
Query :: struct {
	key:     u64, // the hash of its text, which is all that a handler in the sandbox knows of it
	name:    string, // of the file, as take_from_stock.sql
	text:    string,
	held:    rawptr, // what the adapter keeps for it
	wrong:   int, // for a text that caught.odin made wrong: the number of the mistake
	refused: string, // for a wrong text: why the database does not take it
	asked:   int, // how often a turn asked it. Stories want each to be asked
}

// Description is what a database says about a query.
Description :: struct {
	refused: string, // why the operation may not ask it, empty when it may
	touches: []Touch,
	remarks: []string, // such as: goes through all of stock
}

Touch :: struct {
	does:    string, // reads, creates, updates or deletes
	table:   string,
	columns: []string,
}

// Write is one row that a turn changed.
Write :: struct {
	table: ^Table,
	id:    Id,
	row:   rawptr, // what it is now, nil when it is gone
	json:  string, // of the row. The framework fills this in
	told:  ^Route, // no adapter gets one with this: the operation at whose address something was told, which is in `json`
}

@(private)
the_adapter: ^Adapter
@(private)
too_many_adapters: bool

// use is what the package of an adapter calls before main, so that importing it is all an app has to do.
use :: proc "contextless" (adapter: ^Adapter) {
	too_many_adapters ||= the_adapter != nil && the_adapter != adapter
	the_adapter = adapter
}

// went_on is how an adapter says what became of a step that had to wait.
went_on :: proc(t: ^Turn, step: Step) {
	assert(step != .Waits)
	take_step(t, step, later = true)
}

// went_on_there says the same from another thread. The turn goes on on its own, and may be over before this comes back.
went_on_there :: proc(t: ^Turn, step: Step) {
	t.step = step
	call_there(t.home, t, proc(_: ^nbio.Operation, t: ^Turn) {
		went_on(t, t.step)
	})
}

// not_saved is how an adapter goes on with a turn when the database surely keeps nothing of it. At the end of a turn that is
// Refused: after Lost nobody knows, and then everybody who listens has to come back and look.
not_saved :: proc(t: ^Turn) -> Step {
	return .Refused if t.phase == .Ends else .Lost
}

// say_lost tells whoever runs the app why requests get a 503. While the database is away every request does,
// so the same reason is written once in ten seconds.
say_lost :: proc(why: string) {
	Said :: struct {
		lock: sync.Mutex,
		why:  u64, // the hash of what was written last
		at:   time.Tick,
		more: int, // requests since then
	}
	@(static) said: Said
	key := hash.fnv64a(transmute([]byte)why)
	sync.guard(&said.lock)
	if said.why == key && time.tick_since(said.at) < 10 * time.Second {
		said.more += 1
		return
	}
	if said.more > 0 {
		fmt.eprintfln("runik: %d more requests got a 503 for the reason before", said.more)
	}
	fmt.eprintln("runik: the database:", why)
	said.why, said.at, said.more = key, time.tick_now(), 0
}

// say_too_slow is `say_lost` for a turn whose change is not saved because it took longer than it may. A piece of a stream is made
// again with less then, and nobody has to hear of it.
say_too_slow :: proc(t: ^Turn, why: string) {
	t.is_too_large = true
	if !is_made_again(t) {
		say_lost(why)
	}
}

// memory_of is where the answers of a turn go. It lasts until the turn is over.
memory_of :: proc(t: ^Turn) -> runtime.Allocator {
	return t.memory
}
