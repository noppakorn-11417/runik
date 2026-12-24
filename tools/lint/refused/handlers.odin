// Everything the lint has to refuse, each at the line where it is and in the words behind the exclamation
// mark. ./check compares them. Nobody compiles this file.
#+vet !unused //! a handler has no file tags
package refused

import "../../../runik"
import "core:fmt"
import "core:log"
import "core:math/rand"
import "core:os" //! a handler cannot import core:os

Kind :: enum {
	tea,
	milk,
}

Row :: struct {
	id:   runik.Id,
	kind: Kind,
}

Not_Found :: distinct runik.Failure(404) //! runik.Failure is not in vocabulary.txt

One_Caps :: struct {
	now:  runik.Time,
	rows: []Row,
}

counter: int //! a handler has no global variables: state lives in tables

ROWS :: #load("queries/rows.sql", string) //! #load is only for the text of a query, right where it is asked: runik.query(&caps.sql, #load("queries/list.sql", string), Note, ...)

@(private)
helper :: proc() {} //! a handler has no attributes

Packed :: struct #packed { //! a handler cannot control the layout of a struct
	small: u8,
}

Nested :: struct {
	using row: Row, //! a handler has no using: it hides where a name comes from
	next:      ^Nested, //! a handler has no pointers besides its caps
	by_name:   map[string]int, //! a map stays in one procedure, as in `seen: map[string]bool`: its order is another one each time
	turned:    matrix[2, 2]f32, //! Matrix_Type is outside the safe subset
}

quick :: proc(#any_int number: int) -> int { //! a field and a parameter have no directives
	return number
}

unchecked :: proc(numbers: []int) -> int #no_bounds_check { //! a handler cannot switch checks off or call foreign code
	return numbers[0]
}

rows_nobody_uses :: proc(caps: ^One_Caps, id: runik.Id) -> (err: Not_Found) {
	_, found := runik.read(&caps.rows, id) //! nobody uses this row: runik.exists says whether it is there
	_, found = runik.read(&caps.rows, id) //! nobody uses this row: runik.exists says whether it is there
	_ = runik.read(&caps.rows, id, Not_Found{"no"}) or_return //! nobody uses this row: runik.exists says whether it is there
	runik.read(&caps.rows, id, Not_Found{"no"}) or_return //! nobody uses this row: runik.exists says whether it is there
	_ = runik.exists(&caps.rows, id) //! nobody uses what runik.exists says
	return
}

queries :: proc(caps: ^One_Caps, other: ^One_Caps) -> int {
	rows := runik.query(&caps.sql, #load("queries/rows.sql", string), Row)
	plain := runik.query(&caps.sql, "select id, kind from rows", Row) //! the text of a query is a file of its own: put it in queries/<name>.sql next to the handlers, and write #load("queries/<name>.sql", string) here
	named := runik.query(&caps.sql, ROWS, Row) //! the text of a query is a file of its own: put it in queries/<name>.sql next to the handlers, and write #load("queries/<name>.sql", string) here
	secret := runik.query(&caps.sql, #load("../secret.txt", string), Row) //! a query is a file in the folder queries of the app, loaded as text: #load("queries/<name>.sql", string)
	deeper, _ := runik.query_one(&caps.sql, #load("queries/old/rows.sql", string), Row, nil) //! a query is a file in the folder queries of the app, loaded as text: #load("queries/<name>.sql", string)
	bytes := runik.query(&caps.sql, #load("queries/rows.sql"), Row) //! a query is a file in the folder queries of the app, loaded as text: #load("queries/<name>.sql", string)
	changed := runik.execute(&other.sql, #load("queries/forget.sql", string)) //! a query goes through the caps of its operation: runik.execute(&caps.sql, ...)
	return len(rows) + len(plain) + len(named) + len(secret) + int(deeper.id) + len(bytes) + changed
}

maps :: proc(names: []string) -> string {
	seen: map[string]bool
	counts := make(map[string]int)
	known := map[string]int {
		"tea" = 1,
	}
	for name in names {
		seen[name] = name in known && counts[name] > len(known)
	}
	for name in seen { //! the map seen is for looking things up, as in `x in seen`, seen[x] and len(seen): its order is another one each time
		return name
	}
	other := counts //! the map counts is for looking things up, as in `x in counts`, counts[x] and len(counts): its order is another one each time
	return fmt.tprintf("%v", known) //! the map known is for looking things up, as in `x in known`, known[x] and len(known): its order is another one each time
}

forgotten :: proc(kind: Kind) -> int {
	#partial switch kind { //! a switch names every value: with #partial the compiler does not say which one is forgotten
	case .tea:
		return 1
	}
	switch kind {
	case .tea:
		return 1
	case: //! `case:` hides a value that somebody adds later: name the ones that are left
		return 2
	}
	switch {
	case kind == .tea:
		return 1
	case:
		return 2
	}
}

outside :: proc(caps: ^One_Caps, number: f32) -> int {
	using caps //! Using_Stmt is outside the safe subset
	first := &caps.rows[0] //! a handler has no pointers: & is only for runik.read(&caps.notes, id) and its like, append(&xs, x) and for &x in xs
	context.allocator = {} //! context belongs to the framework
	bits := transmute(u32)number //! Type_Cast is outside the safe subset
	size := size_of(int) //! size_of is a builtin a handler may not use, or name something after
	wanted := os.args //! core:os.args is not in vocabulary.txt
	when ODIN_DEBUG { //! When_Stmt is outside the safe subset
		return size
	}
	#no_bounds_check { //! a handler cannot switch checks off
		return caps.rows[size].kind
	}
	return len(caps.rows._hidden) + somewhere //! _hidden belongs to the framework | somewhere is not available to a handler
}

// The framework sets up the logger and the generator of every turn, and keeps what they give the same.
chance :: proc(names: []string) -> string {
	log.info("plain") //! core:log.info is not in vocabulary.txt
	log.fatalf("the end") //! core:log.fatalf is not in vocabulary.txt
	rand.reset(42) //! core:math/rand.reset is not in vocabulary.txt
	context.random_generator = {} //! context belongs to the framework
	return names[rand.uint64() % u64(len(names))] //! core:math/rand.uint64 is not in vocabulary.txt
}
