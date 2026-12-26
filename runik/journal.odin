#+build !freestanding
package runik

import "core:fmt"
import "core:os"
import "core:slice"
import "core:strings"

// A story and a record have one line per turn and seven columns with a tab between them:
//
//	time  caller  route  input  status  response  writes
//
// A column with nothing in it holds "-". The caller is what a handler gets as `caps.caller`, as JSON. It is never a
// token, and "-" where everybody may call. What a turn wrote is JSON too: [["put","notes",{"id":1,...}],["drop","notes",2]].
// Every row is there once, as it is after the turn, in the order in which the turn first changed them. Behind the rows
// stands what it told to whoever listens at an address: ["tell","/teams/:team/notes/live",{"team":7,...}]. JSON escapes tabs
// and newlines inside text, so splitting is safe.
//
// The answer of an operation with a page is what goes into the page. When it is one text, that text is the
// whole page. A line without a route has only writes: rows that are there without any request, such as those
// of a table that the app only reads.
//
// A story is written by somebody, and says what has to happen. A record is written by the app while
// somebody tries it: `serve --record`. Both are played by `replay`. The rows live in the database, and the
// file is what was asked of them.
//
// A turn that took a random number has an eighth column in a record: the seed of its numbers, see
// chance.odin. A line without one, as in a story or an older record, gets a seed from what it says.
@(private)
Line :: struct {
	now:      Time,
	caller:   string,
	route:    string,
	input:    string,
	status:   string,
	response: string,
	writes:   string,
	seed:     Maybe(Seed),
}

@(private)
NOTHING :: "-"

@(private)
line_of :: proc(t: ^Turn, r: ^Route, input: string, is_page := false) -> string {
	now, _ := time_text(t.now)
	response := shown(t, is_page) if t.out.response != "" else NOTHING
	writes := t.out.writes if t.out.writes != "" && (t.kept || !t.begun) else NOTHING
	caller := NOTHING
	if r.caller != nil && t.caller != nil {
		caller, _ = to_json({caller_of(t), r.caller})
	}
	line := fmt.aprintf("%s\t%s\t%s\t%s\t%d\t%s\t%s", now, caller, r.pattern, input, t.out.status, response, writes)
	return fmt.aprintf("%s\t%s", line, seed_text(t.seed)) if t.seeded else line
}

// shown is what a turn answered, as a line has it.
@(private = "file")
shown :: proc(t: ^Turn, is_page: bool) -> string {
	if !is_page || t.out.page == "" {
		return t.out.response
	}
	page, _ := to_json(t.out.page)
	return page
}

@(private)
read_line :: proc(text: string) -> (line: Line, problem: string) {
	columns := strings.split(text, "\t")
	if len(columns) != 7 && len(columns) != 8 {
		return line, fmt.aprintf("a line has 7 columns with a tab between them, and an eighth for a seed. This one has %d", len(columns))
	}
	if len(columns) == 8 {
		seed, is_seed := read_seed(columns[7])
		if !is_seed {
			return line, "the eighth column is the seed of the random numbers of the turn: 64 hex digits"
		}
		line.seed = seed
	}
	line.caller = columns[1]
	line.route = columns[2]
	line.input = columns[3]
	line.status = columns[4]
	line.response = columns[5]
	line.writes = columns[6]
	line.now, problem = read_time(columns[0])
	return line, fmt.aprintf("%s: %s", columns[0], problem) if problem != "" else ""
}

// written puts what an adapter says a turn changed into the form of a line: every row once, as it is now.
@(private)
written :: proc(t: ^Turn, changed: []Write) -> (writes: []Write, text: string, ok: bool) {
	Key :: struct {
		table: ^Table,
		id:    Id,
	}
	place := make(map[Key]int, len(changed))
	list := make([dynamic]Write, 0, len(changed))
	for write in changed {
		if at, known := place[{write.table, write.id}]; known {
			list[at].row = write.row
		} else {
			place[{write.table, write.id}] = len(list)
			append(&list, write)
		}
	}
	for &write in list {
		if write.row != nil {
			if write.json, ok = to_json({write.row, write.table.type}); !ok {
				return nil, "", false
			}
		}
	}
	return list[:], write_writes(list[:], t.tells[:t.told]), true
}

// rows_in leaves out what was told: a store only has rows.
@(private)
rows_in :: proc(writes: []Write) -> []Write {
	rows := make([dynamic]Write, 0, len(writes))
	for write in writes {
		if write.told == nil {
			append(&rows, write)
		}
	}
	return rows[:]
}

// write_writes needs the JSON of every row to be there already.
@(private)
write_writes :: proc(writes: []Write, tells: []Telling = nil) -> string {
	if len(writes) + len(tells) == 0 {
		return ""
	}
	b := strings.builder_make()
	for write, i in writes {
		strings.write_string(&b, "[" if i == 0 else ",")
		switch {
		case write.told != nil:
			fmt.sbprintf(&b, `["tell","%s",%s]`, write.told.path, write.json)
		case write.row != nil:
			fmt.sbprintf(&b, `["put","%s",%s]`, write.table.name, write.json)
		case:
			fmt.sbprintf(&b, `["drop","%s",%d]`, write.table.name, i64(write.id))
		}
	}
	for telling, i in tells {
		strings.write_string(&b, "[" if len(writes) + i == 0 else ",")
		fmt.sbprintf(&b, `["tell","%s",%s]`, telling.at.path, telling.text)
	}
	strings.write_byte(&b, ']')
	return strings.to_string(b)
}

@(private)
read_writes :: proc(app: ^App, text: string) -> (writes: []Write, problem: string) {
	if text == NOTHING {
		return
	}
	LOOKS_LIKE :: `what a turn wrote looks like [["put","notes",{"id":1}],["drop","notes",2]]`
	read_one :: proc(app: ^App, r: ^Reader) -> (write: Write, ok: bool) {
		take :: proc(r: ^Reader, c: byte) -> bool {
			return next(r, c) || wrong(r, LOOKS_LIKE)
		}
		read_word :: proc(r: ^Reader) -> (word: string, ok: bool) {
			if peek(r) != '"' {
				return "", wrong(r, LOOKS_LIKE)
			}
			word, _ = read_text(r) or_return
			return word, true
		}
		take(r, '[') or_return
		verb := read_word(r) or_return
		take(r, ',') or_return
		name := read_word(r) or_return
		take(r, ',') or_return
		if verb == "tell" {
			for &route in app.routes {
				if route.hears != nil && route.path == name {
					write.told = &route
				}
			}
			if write.told == nil {
				return write, wrong(r, fmt.aprintf("nobody can listen at %s", name))
			}
			type := type_info_of(write.told.hears)
			what := new_value(type)
			read_value(r, type, what) or_return
			write.json, _ = to_json({what, type.id})
			take(r, ']') or_return
			return write, true
		}
		write.table = table_named(app, name)
		if write.table == nil {
			return write, wrong(r, fmt.aprintf("no table is called %s", name))
		}
		switch verb {
		case "put":
			type := type_info_of(write.table.type)
			write.row = new_value(type)
			read_value(r, type, write.row) or_return
			write.id = (^Id)(uintptr(write.row) + write.table.id_at)^
			write.json, _ = to_json({write.row, type.id})
		case "drop":
			read_value(r, type_info_of(Id), &write.id) or_return
		case:
			return write, wrong(r, fmt.aprintf("%s is neither put nor drop nor tell", verb))
		}
		take(r, ']') or_return
		return write, true
	}
	read_all :: proc(app: ^App, r: ^Reader) -> (writes: []Write, ok: bool) {
		if !next(r, '[') {
			return nil, wrong(r, LOOKS_LIKE)
		}
		list: [dynamic]Write
		is_first := true
		for (more(r, &is_first, ']') or_return) {
			append(&list, read_one(app, r) or_return)
		}
		return list[:], at_end(r)
	}

	r: Reader
	start_reading(&r, text)
	ok: bool
	if writes, ok = read_all(app, &r); !ok {
		return nil, r.problem if is_json(text) else NOT_JSON
	}
	return writes, ""
}

// write_record adds the line of a turn to the record. Turns there come one at a time, so the lines are in the
// order in which they happened.
@(private)
write_record :: proc(t: ^Turn) {
	r, asked := t.route, t.input
	if t.place == 0 && len(t.order) > len(r.order) {
		// The step that looks up an old token ended it. A caller in a line counts as fresh, so that step would not run
		// when the line is played again. It gets one of its own.
		r, asked = runs_now(t), input_of(t)
	}
	input, _ := to_json({asked, request_type(r).id})
	line := fmt.aprintf("%s\n", line_of(t, r, input))
	if _, err := os.write(t.app.record, transmute([]byte)line); err != nil {
		fmt.eprintln("runik: the record cannot be written:", err)
	}
}

// restore makes the store what a record says it became, line by line. No handler runs, so the rows do not
// depend on today's code. Then the app goes on writing to the same file.
@(private)
restore :: proc(app: ^App, path: string) -> (problem: string) {
	file, err := os.open(path, {.Read, .Write, .Create, .Append}, os.Permissions_Read_All + {.Write_User})
	if err != nil {
		return fmt.aprintf("cannot open %s: %v", path, err)
	}
	app.record = file
	data, read_err := os.read_entire_file(file, context.allocator)
	if read_err != nil {
		return fmt.aprintf("cannot read %s: %v", path, read_err)
	}
	defer delete(data)
	// A crash can cut the last line short. Its answer was never sent.
	end := strings.last_index_byte(string(data), '\n') + 1
	if end != len(data) {
		fmt.eprintfln("runik: dropping the unfinished last line of %s", path)
		if truncate_err := os.truncate(file, i64(end)); truncate_err != nil {
			return fmt.aprintf("cannot repair %s: %v", path, truncate_err)
		}
	}
	if app.adapter == nil {
		return ""
	}
	scratch: Memory
	defer free_memory(&scratch)
	text := string(data[:end])
	for number := 1; text != ""; number += 1 {
		row, _ := strings.split_lines_iterator(&text)
		if row == "" || strings.has_prefix(row, "#") {
			continue
		}
		context.allocator = allocator_of(&scratch)
		line, line_problem := read_line(row)
		writes: []Write
		if line_problem == "" {
			writes, line_problem = read_writes(app, line.writes)
		}
		if rows := rows_in(writes); line_problem == "" && len(rows) > 0 {
			line_problem = app.adapter.trying.apply(app, rows)
		}
		if line_problem != "" {
			return fmt.tprintf("%s:%d: %s", path, number, line_problem)
		}
		free_memory(&scratch)
	}
	return ""
}

// Told is a line of a story or a record: a request, and what has to come back.
@(private)
Told :: struct {
	line:     Line,
	route:    ^Route, // nil for rows that are there without any request
	caller:   rawptr, // nil when the line has none
	is_page:  bool, // it has the whole page that the operation answered with
	wrote:    []Write, // what the line says the turn wrote. nil when it leaves that to the handler, with a "?"
	writes:   string, // the same in the words of the framework, or "?"
	expected: string, // in the words of retell
}

@(private)
read_told :: proc(app: ^App, text: string) -> (told: Told, problem: string) {
	if told.line, problem = read_line(text); problem != "" {
		return
	}
	told.writes = "?"
	if told.line.writes != "?" {
		if told.wrote, problem = read_writes(app, told.line.writes); problem != "" {
			return
		}
		told.writes = write_writes(told.wrote)
	}
	if told.line.route == NOTHING {
		if told.line.caller != NOTHING || told.line.input != NOTHING || told.line.status != NOTHING || told.line.response != NOTHING || len(told.wrote) == 0 || len(rows_in(told.wrote)) != len(told.wrote) {
			problem = "a line without a route only has the rows that are there, in the last column"
		}
		return
	}
	for &route in app.routes {
		if route.pattern == told.line.route {
			told.route = &route
		}
	}
	if told.route == nil {
		return told, fmt.aprintf("no operation is called %s", told.line.route)
	}
	if told.route.stream != .None && told.writes != "?" {
		sort_rows(told.wrote)
		told.writes = write_writes(told.wrote)
	}
	if told.line.caller != NOTHING {
		if told.route.caller == nil {
			return told, fmt.aprintf("everybody may call %s, and it does not know who does: write %s for the caller", told.line.route, NOTHING)
		}
		if told.caller, problem = from_json(told.line.caller, type_info_of(told.route.caller)); problem != "" {
			return told, fmt.aprintf("the caller: %s", problem)
		}
	}
	has_succeeded := strings.has_prefix(told.line.status, "2") || strings.has_prefix(told.line.status, "3")
	type := told.route.data if has_succeeded else typeid_of(Error_Body)
	if told.route.page != nil && strings.has_prefix(told.line.response, `"`) {
		told.is_page = true
		type = string
	}
	told.expected = in_one_line(told.line.status, same_json(told.line.response, type), told.writes)
	return
}

// retell has today's handler answer the request of a line again. It comes back when the turn is over. With a
// judge the turn keeps what it wrote only when the judge says so.
@(private)
retell :: proc(app: ^App, told: ^Told, at: string, native := false, attempt := Attempt{}, judge: proc(t: ^Turn) -> bool = nil) -> (t: ^Turn, got: string) {
	if told.route.stream != .None {
		return retell_stream(app, told, at, native, attempt)
	}
	t = new(Turn)
	t^ = {
		app     = app,
		route   = told.route,
		now     = told.line.now,
		at      = at,
		native  = native || app.sandbox.ready == nil,
		memory  = context.allocator,
		ctx     = told,
		caller  = told.caller,
		attempt = attempt,
		judge   = judge,
	}
	t.seed, t.seeded = told.line.seed.? or_else {}, told.line.seed != nil
	problem: string
	if told.route.caller != nil && told.caller == nil {
		t.out = unauthenticated()
	} else if t.input, problem = from_request_json(told.route, told.line.input); problem == "" {
		play(t)
	} else {
		t.out = refuse(400, "invalid", problem)
	}
	return t, line_got(t, told)
}

// line_got is what became of a turn, to be compared with what a line says.
@(private)
line_got :: proc(t: ^Turn, told: ^Told) -> string {
	if t.out.fault != "" {
		return t.out.fault
	}
	return in_one_line(fmt.aprint(t.out.status), shown(t, told.is_page), t.out.writes if told.writes != "?" else "?")
}

// put_there gives the store these rows, outside of any turn. Another app of the same contract may have read their line.
@(private)
put_there :: proc(app: ^App, rows: []Write) -> (problem: string) {
	if len(rows) == 0 {
		return ""
	}
	if app.adapter == nil {
		return "the app has no tables"
	}
	own := slice.clone(rows)
	for &write in own {
		write.table = app.tables[write.table.number]
	}
	if problem = app.adapter.trying.apply(app, own); problem == "" && app.trail.is_kept {
		append_to_trail(app, write_writes(own))
	}
	return
}

// as_told is the judge of a replay: what a turn wrote stays when it is what the line says.
@(private)
as_told :: proc(t: ^Turn) -> bool {
	writes := (^Told)(t.ctx).writes
	return writes == "?" || writes == t.out.writes
}

@(private = "file")
in_one_line :: proc(status, response, writes: string) -> string {
	something :: proc(text: string) -> string {
		return text if text != "" else NOTHING
	}
	return strings.join({status, something(response), "" if writes == "?" else something(writes)}, " ")
}

// Turns is how often a replay saw an operation succeed, or fail in one way: "GET /notes/:id not_found".
@(private)
Turns :: map[string]int

// Logged is what each line of a story wrote to the log, by its number.
@(private)
Logged :: map[int]string

// Needed is the most memory that a line took in the sandbox, for each operation.
@(private)
Needed :: map[string]Need

@(private)
Need :: struct {
	bytes: int,
	at:    string, // the line
}

// replay runs today's handlers on the lines of a record or a story, in a store that is empty at first, and
// prints every difference. The store moves on by what the line says was written: what a handler writes
// otherwise is undone, and the rows of the line are put in its place. So one difference does not cause the
// next. A line that says "?" there leaves it to the handler. With `logged` the log of each line has to be the
// same as in an earlier replay, and the first replay fills it in.
@(private)
replay :: proc(app: ^App, name, text: string, native := false, seen: ^Turns = nil, journal: ^strings.Builder = nil, logged: ^Logged = nil, needed: ^Needed = nil) -> (differences: int) {
	if problem := begin_trail(app); problem != "" {
		fmt.eprintfln("%s: the store cannot be emptied: %s", name, problem)
		return 1
	}
	scratch: Memory
	defer free_memory(&scratch)
	rest := text
	for number := 1; rest != ""; number += 1 {
		row, _ := strings.split_lines_iterator(&rest)
		if row == "" || strings.has_prefix(row, "#") {
			if journal != nil {
				fmt.sbprintln(journal) // so that both have the same line numbers
			}
			continue
		}
		caller := context.allocator
		context.allocator = allocator_of(&scratch)
		context.temp_allocator = context.allocator
		defer free_memory(&scratch)

		at := fmt.aprintf("%s:%d", name, number)
		told, problem := read_told(app, row)
		if problem != "" {
			fmt.eprintfln("%s: %s", at, problem)
			return differences + 1
		}
		r := told.route
		if r == nil {
			if problem = put_there(app, told.wrote); problem != "" {
				fmt.eprintfln("%s: the store cannot take these rows: %s", at, problem)
				return differences + 1
			}
			if journal != nil {
				fmt.sbprintln(journal, row)
			}
			continue
		}
		watch(fmt.aprintf("%s: %s %s %s", at, r.name, r.pattern, told.line.input))
		t, got := retell(app, &told, at, native, judge = as_told)
		watch("")
		if seen != nil && (t.failure != nil || succeeded(t)) {
			ends := code_of(t.failure) if t.failure != nil else "ok"
			seen[strings.clone(fmt.aprintf("%s %s", r.pattern, ends), caller)] += 1
			for part, i in t.order[:t.place + 1] {
				// Its steps succeed or fail here too, whatever they belong to.
				if part.route != r {
					seen[strings.clone(fmt.aprintf("%s %s", part.route.pattern, ends if i == t.place else "ok"), caller)] += 1
				}
			}
			if told.is_page {
				seen[strings.clone(fmt.aprintf("%s page", r.pattern), caller)] += 1
			}
		}
		before, is_known := "", false
		if logged != nil {
			before, is_known = logged[number]
		}
		switch {
		case got != told.expected:
			differences += 1
			fmt.eprintfln("%s: %s %s\n  expected  %s\n  got       %s", at, r.pattern, told.line.input, told.expected, got)
			fmt.eprint(logged_lines(t.out.log))
		case is_known && before != t.out.log:
			differences += 1
			fmt.eprintfln("%s: %s %s writes another log\n  expected  %s\n  got       %s", at, r.pattern, told.line.input, in_one_line_log(before), in_one_line_log(t.out.log))
		case logged != nil && !is_known:
			logged[number] = strings.clone(t.out.log, caller)
		}
		if needed != nil && !t.native && t.out.fault == "" && t.needed > needed[r.pattern].bytes {
			needed[strings.clone(r.pattern, caller)] = {t.needed, strings.clone(at, caller)}
		}
		if journal != nil {
			fmt.sbprintln(journal, line_of(t, t.route, told.line.input, told.is_page))
		}
		// The store goes on from what the line says, whatever the handler did.
		if !t.kept {
			if problem = put_there(app, rows_in(told.wrote)); problem != "" {
				fmt.eprintfln("%s: the store cannot take what this line wrote: %s", at, problem)
				return differences + 1
			}
		}
	}
	return
}

// same_json writes JSON the way the framework does, so that a story may have spaces and any order of
// fields. A text that does not fit the type stays as it is, and shows up as a difference.
@(private)
same_json :: proc(text: string, type: typeid) -> string {
	if text == NOTHING || type == nil {
		return text
	}
	value, problem := from_json(text, type_info_of(type))
	if problem != "" {
		return text
	}
	same, ok := to_json({value, type})
	return same if ok else text
}
