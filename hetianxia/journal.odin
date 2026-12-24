#+build !freestanding
package hetianxia

import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:sync"

// The journal has one line per turn and seven columns with a tab between them:
//
//	time  caller  route  input  status  response  writes
//
// A column with nothing in it holds "-". Nobody has to log in yet, so that is every caller. What a turn
// wrote is JSON too, in order: [["put","notes",{"id":1,...}],["drop","notes",2]]. JSON escapes tabs and
// newlines inside text, so splitting is safe.
@(private)
Line :: struct {
	now:      Time,
	route:    string,
	input:    string,
	status:   string,
	response: string,
	writes:   string,
}

@(private)
NOTHING :: "-"

@(private)
line_of :: proc(t: ^Turn) -> string {
	now, _ := time_text(t.now)
	response := t.out.response if t.out.response != "" else NOTHING
	writes := t.out.writes if t.out.writes != "" else NOTHING
	return fmt.aprintf("%s\t%s\t%s\t%s\t%d\t%s\t%s", now, NOTHING, t.route.pattern, t.input, t.out.status, response, writes)
}

@(private)
read_line :: proc(text: string) -> (line: Line, problem: string) {
	columns := strings.split(text, "\t")
	if len(columns) != 7 {
		return line, fmt.aprintf("a line has 7 columns with a tab between them, this one has %d", len(columns))
	}
	if columns[1] != NOTHING {
		return line, fmt.aprintf("the second column is the caller, and nobody can log in yet: write %s", NOTHING)
	}
	line = {
		route    = columns[2],
		input    = columns[3],
		status   = columns[4],
		response = columns[5],
		writes   = columns[6],
	}
	line.now, problem = read_time(columns[0])
	return line, fmt.aprintf("%s: %s", columns[0], problem) if problem != "" else ""
}

// write_effects needs the JSON of every row to be there already.
@(private)
write_effects :: proc(effects: []Effect) -> string {
	if len(effects) == 0 {
		return ""
	}
	b := strings.builder_make()
	for effect, i in effects {
		strings.write_string(&b, "[" if i == 0 else ",")
		if effect.row != nil {
			fmt.sbprintf(&b, `["put","%s",%s]`, effect.rows.name, effect.json)
		} else {
			fmt.sbprintf(&b, `["drop","%s",%d]`, effect.rows.name, i64(effect.id))
		}
	}
	strings.write_byte(&b, ']')
	return strings.to_string(b)
}

@(private)
read_effects :: proc(app: ^App, text: string) -> (effects: []Effect, problem: string) {
	if text == NOTHING {
		return
	}
	// take moves past one token, which has to be of this kind.
	take :: proc(r: ^Reader, kind: json.Token_Kind) -> (text: string, ok: bool) {
		token := r.tokens.curr_token
		if token.kind != kind {
			return "", wrong(r, `what a turn wrote looks like [["put","notes",{"id":1}],["drop","notes",2]]`)
		}
		json.advance_token(&r.tokens)
		text = token.text
		if kind == .String {
			text, _ = json.unquote_string(token, .JSON)
		}
		return text, true
	}
	read_one :: proc(app: ^App, r: ^Reader) -> (effect: Effect, ok: bool) {
		take(r, .Open_Bracket) or_return
		verb := take(r, .String) or_return
		take(r, .Comma) or_return
		name := take(r, .String) or_return
		take(r, .Comma) or_return
		effect.rows = rows_named(app, name)
		if effect.rows == nil {
			return effect, wrong(r, fmt.aprintf("no table is called %s", name))
		}
		switch verb {
		case "put":
			type := type_info_of(effect.rows.type)
			effect.row = new_value(type)
			read_value(r, type, effect.row) or_return
			effect.id = (^Id)(uintptr(effect.row) + effect.rows.id_at)^
			effect.json, _ = to_json({effect.row, type.id})
		case "drop":
			read_value(r, type_info_of(Id), &effect.id) or_return
		case:
			return effect, wrong(r, fmt.aprintf("%s is neither put nor drop", verb))
		}
		take(r, .Close_Bracket) or_return
		return effect, true
	}

	r: Reader
	if !start_reading(&r, text) {
		return nil, r.problem
	}
	list: [dynamic]Effect
	take(&r, .Open_Bracket)
	for r.problem == "" && r.tokens.curr_token.kind != .Close_Bracket {
		effect, ok := read_one(app, &r)
		if ok {
			append(&list, effect)
		}
		if r.tokens.curr_token.kind == .Comma {
			json.advance_token(&r.tokens)
		}
	}
	return list[:], r.problem
}

// record adds the lines of some turns to the journal, all or none. A journal file is left as it was when
// that fails.
@(private)
record :: proc(app: ^App, turns: []Turn) -> (ok: bool) {
	if app.database.url != "" {
		return save_lines(app, turns)
	}
	if app.journal == nil {
		return true
	}
	b := strings.builder_make()
	for &t in turns {
		fmt.sbprintln(&b, line_of(&t))
	}

	sync.guard(&app.journal_lock)
	if _, err := os.write(app.journal, b.buf[:]); err != nil {
		os.truncate(app.journal, app.journal_end)
		return false
	}
	app.journal_end += i64(len(b.buf))
	return true
}

// restore rebuilds the state from what the turns wrote and keeps the file open for new lines.
// No handler runs, so the state does not depend on today's code.
@(private)
restore :: proc(app: ^App, path: string) -> (problem: string) {
	file, err := os.open(path, {.Read, .Write, .Create, .Append}, os.Permissions_Read_All + {.Write_User})
	if err != nil {
		return fmt.aprintf("cannot open %s: %v", path, err)
	}
	app.journal = file
	data, read_err := os.read_entire_file(file, context.allocator)
	if read_err != nil {
		return fmt.aprintf("cannot read %s: %v", path, read_err)
	}
	defer delete(data)

	// A crash of the machine can cut the last line short. Its response was never sent.
	end := strings.last_index_byte(string(data), '\n') + 1
	if end != len(data) {
		fmt.eprintfln("hetianxia: dropping the unfinished last line of %s", path)
		if truncate_err := os.truncate(file, i64(end)); truncate_err != nil {
			return fmt.aprintf("cannot repair %s: %v", path, truncate_err)
		}
	}
	app.journal_end = i64(end)

	scratch: Memory
	defer free_memory(&scratch)
	text := string(data[:end])
	for number := 1; text != ""; number += 1 {
		row, _ := strings.split_lines_iterator(&text)
		context.allocator = allocator_of(&scratch)
		line, line_problem := read_line(row)
		effects: []Effect
		if line_problem == "" {
			effects, line_problem = read_effects(app, line.writes)
		}
		if line_problem != "" {
			return fmt.tprintf("%s:%d: %s", path, number, line_problem)
		}
		apply(app, effects)
		free_memory(&scratch)
	}
	return ""
}

// Told is a line of a story or a journal: a request, and what has to come back.
@(private)
Told :: struct {
	line:     Line,
	route:    ^Route,
	wrote:    []Effect, // nil when the line leaves that to the handler, with a "?"
	expected: string, // in the words of retell
}

@(private)
read_told :: proc(app: ^App, text: string) -> (told: Told, problem: string) {
	line: Line
	if line, problem = read_line(text); problem != "" {
		return
	}
	told.line = line
	if line.writes != "?" {
		if told.wrote, problem = read_effects(app, line.writes); problem != "" {
			return
		}
	}
	for &route in app.routes {
		if route.pattern == line.route {
			told.route = &route
		}
	}
	if told.route == nil {
		return told, fmt.aprintf("no operation is called %s", line.route)
	}
	type := told.route.data if strings.has_prefix(line.status, "2") else typeid_of(Error_Body)
	told.expected = in_one_line(line.status, same_json(line.response, type), write_effects(told.wrote), line.writes == "?")
	return
}

// retell has the handler of a turn answer the request of a line again.
@(private)
retell :: proc(t: ^Turn, told: Told) -> (got: string) {
	input, problem := from_request_json(t.route, told.line.input)
	if problem == "" {
		perform(t, input)
	} else {
		t.out = refuse(400, "invalid", problem)
	}
	if t.out.fault != "" {
		return t.out.fault
	}
	return in_one_line(fmt.aprint(t.out.status), t.out.response, t.out.writes, told.line.writes == "?")
}

@(private = "file")
in_one_line :: proc(status, response, writes: string, any_writes: bool) -> string {
	something :: proc(text: string) -> string {
		return text if text != "" else NOTHING
	}
	return strings.join({status, something(response), "" if any_writes else something(writes)}, " ")
}

// Turns is how often a replay saw an operation succeed, or fail in one way: "GET /notes/:id not_found".
@(private)
Turns :: map[string]int

// replay runs today's handlers on the turns of a journal or a story, from an empty store, and prints
// every difference. The state moves on by what the line says was written, so one difference does not
// cause the next. A line that says "?" there leaves it to the handler.
@(private)
replay :: proc(contract: proc(app: ^App), name, text: string, module: []byte = nil, seen: ^Turns = nil, journal: ^strings.Builder = nil) -> (differences: int) {
	app: App
	if problem := open(&app, contract, module = module); problem != "" {
		fmt.eprintln(problem)
		return 1
	}
	defer close(&app)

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
		told, problem := read_told(&app, row)
		if problem != "" {
			fmt.eprintfln("%s: %s", at, problem)
			return differences + 1
		}

		r := told.route
		t := Turn {
			app   = &app,
			route = r,
			now   = told.line.now,
			at    = at,
			input = told.line.input,
		}
		watch(fmt.aprintf("%s: %s %s %s", at, r.name, r.pattern, told.line.input))
		got := retell(&t, told)
		watch("")
		if seen != nil && t.out.fault == "" && (t.failure != nil || t.out.status < 300) {
			key := fmt.aprintf("%s %s", r.pattern, code_of(t.failure) if t.failure != nil else "ok")
			seen[strings.clone(key, caller)] += 1
		}
		if got != told.expected {
			differences += 1
			fmt.eprintfln("%s: %s %s\n  expected  %s\n  got       %s", at, r.pattern, told.line.input, told.expected, got)
		}
		if journal != nil {
			fmt.sbprintln(journal, line_of(&t))
		}
		apply(&app, told.wrote if told.line.writes != "?" else t.effects[:])
	}
	return
}

// same_json writes JSON the way the framework does, so that a story may have spaces and any order of
// fields. A text that does not fit the type stays as it is, and shows up as a difference.
@(private = "file")
same_json :: proc(text: string, type: typeid) -> string {
	if text == NOTHING || type == nil {
		return text
	}
	value, problem := from_json(text, type_info_of(type))
	if problem != "" {
		return text
	}
	same, _ := to_json({value, type})
	return same
}
