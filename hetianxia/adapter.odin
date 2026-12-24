#+build !freestanding
package hetianxia

import "base:runtime"
import "core:fmt"
import "core:hash"
import "core:sync"
import "core:time"

// An adapter is everything the framework knows about one kind of database. It is a package of its own below
// this one, and an app names at most one in its contract. This file is the whole line between the two: what
// an adapter has to answer, and the few things of this package that it may use.
//
// A turn is one request, from the moment it arrives until its answer is saved. Its handler asks questions,
// one for each word: read, exists, find, create, update and drop.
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
	// open makes the tables, indexes and unique values fit the contract. `address` says where the database is,
	// in the words of the adapter. When app.tries is set, the store is one to try things in: it belongs to
	// this run alone, it is empty, and it is gone after close, also when the program did not get to close it.
	open:   proc(app: ^App, address: string) -> (problem: string),
	close:  proc(app: ^App),
	begin:  proc(t: ^Turn) -> Step,
	ask:    proc(t: ^Turn, q: ^Ask) -> Step,
	finish: proc(t: ^Turn, keep: bool) -> Step,
	// Without this no story, replay or record can run on the database.
	trying: ^Trying,
}

// Trying is what stories, `replay`, `serve --record` and ./fuzz need besides. It is only called for a store
// to try things in, where turns come one at a time. finish without keep also puts the next ids back there.
Trying :: struct {
	// empty takes every row away, and new rows count from 1 again.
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
	Refused, // the question cannot be answered, and the handler is at fault: Ask.problem says why
	Lost, // the database cannot be reached or did not save. Nobody is at fault, and the client hears 503
}

// Ask is one question of a handler, and the room for its answer. It lives as long as the turn.
Ask :: struct {
	verb:    Verb, // Read, Find, Create, Update or Drop
	table:   ^Table,
	id:      Id, // of the row to read or drop, or of the last row of the page before
	field:   int, // the field that has to equal the value, or EVERY_ROW
	value:   rawptr, // the row to write, or what the field has to equal
	limit:   int,
	newest:  bool,
	// The answer, in the memory of the turn. A row that was created comes back with its id.
	rows:    []rawptr,
	taken:   ^Index, // for Taken
	problem: string, // for Refused and Lost
}

// Write is one row that a turn changed.
Write :: struct {
	table: ^Table,
	id:    Id,
	row:   rawptr, // what it is now, nil when it is gone
	json:  string, // of the row. The framework fills this in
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
		fmt.eprintfln("hetianxia: %d more requests got a 503 for the reason before", said.more)
	}
	fmt.eprintln("hetianxia: the database:", why)
	said.why, said.at, said.more = key, time.tick_now(), 0
}

// memory_of is where the answers of a turn go. It lasts until the turn is over.
memory_of :: proc(t: ^Turn) -> runtime.Allocator {
	return t.memory
}
