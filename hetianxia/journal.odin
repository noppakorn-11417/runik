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

// record adds the line of a turn to the journal. On failure a journal file is left as it was.
@(private)
record :: proc(t: ^Turn) -> (ok: bool) {
	app := t.app
	if app.database.url != "" {
		return save_line(t)
	}
	if app.journal == nil {
		return true
	}
	line := fmt.aprintf("%s\n", line_of(t))

	sync.guard(&app.journal_lock)
	if _, err := os.write_string(app.journal, line); err != nil {
		os.truncate(app.journal, app.journal_end)
		return false
	}
	app.journal_end += i64(len(line))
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

// Turns is how often a replay saw an operation succeed, or fail in one way: "GET /notes/:id not_found".
@(private)
Turns :: map[string]int

// replay runs today's handlers on the turns of a journal or a story, from an empty store, and prints
// every difference. The state moves on by what the line says was written, so one difference does not
// cause the next. A line that says "?" there leaves it to the handler.
@(private)
replay :: proc(contract: proc(app: ^App), name, text: string, seen: ^Turns = nil, journal: ^strings.Builder = nil) -> (differences: int) {
	app: App
	if problem := open(&app, contract); problem != "" {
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
		line, problem := read_line(row)
		recorded: []Effect
		if problem == "" && line.writes != "?" {
			recorded, problem = read_effects(&app, line.writes)
		}
		r: ^Route
		for &candidate in app.routes {
			if candidate.pattern == line.route {
				r = &candidate
			}
		}
		if problem == "" && r == nil {
			problem = fmt.aprintf("no operation is called %s", line.route)
		}
		if problem != "" {
			fmt.eprintfln("%s: %s", at, problem)
			return differences + 1
		}

		t := Turn {
			app   = &app,
			route = r,
			now   = line.now,
			at    = at,
			input = line.input,
		}
		input: rawptr
		if input, problem = from_request_json(r, line.input); problem == "" {
			// Comparing the whole state is for stories, which are short.
			before := dump(&app) if seen != nil else ""
			watch(fmt.aprintf("%s: %s %s %s", at, r.name, r.pattern, line.input))
			perform(&t, input)
			watch("")
			if seen != nil && dump(&app) != before {
				fail(&t, "it changed the store without its caps")
			}
			if seen != nil && t.out.fault == "" {
				key := fmt.aprintf("%s %s", r.pattern, code_of(t.failure) if t.failure != nil else "ok")
				seen[strings.clone(key, caller)] += 1
			}
		} else {
			t.out = refuse(400, "invalid", problem)
		}

		expected := fmt.aprintf("%s %s", line.status, same_json(line.response, r.data if strings.has_prefix(line.status, "2") else typeid_of(Error_Body)))
		got := fmt.aprintf("%d %s", t.out.status, t.out.response if t.out.response != "" else NOTHING)
		if line.writes != "?" {
			wrote := write_effects(recorded)
			expected = fmt.aprintf("%s %s", expected, wrote if wrote != "" else NOTHING)
			got = fmt.aprintf("%s %s", got, t.out.writes if t.out.writes != "" else NOTHING)
		}
		if t.out.fault != "" {
			got = t.out.fault
		}
		if got != expected {
			differences += 1
			fmt.eprintfln("%s: %s %s\n  expected  %s\n  got       %s", at, line.route, line.input, expected, got)
		}
		if journal != nil {
			fmt.sbprintln(journal, line_of(&t))
		}
		apply(&app, recorded if line.writes != "?" else t.effects[:])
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
