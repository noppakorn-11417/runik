package vow

import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:strconv"
import "core:strings"
import "core:sync"

// The journal has one line per turn, with a tab between columns:
//
//	route  request  inputs  status  response  effect  effect ...
//
// JSON escapes tabs and newlines inside text, so splitting is safe.
@(private)
Line :: struct {
	route:    string,
	request:  string,
	inputs:   Inputs,
	status:   string,
	response: string,
	effects:  []string,
}

@(private)
line_of :: proc(t: ^Turn) -> string {
	b := strings.builder_make()
	fmt.sbprintf(&b, "%s\t%s\t%s\t%d\t%s", t.route.pattern, t.text, t.out.inputs, t.out.status, t.out.response)
	for effect in t.out.effects {
		fmt.sbprintf(&b, "\t%s", effect)
	}
	return strings.to_string(b)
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

@(private)
read_line :: proc(text: string) -> (line: Line, ok: bool) {
	columns := strings.split(text, "\t")
	if len(columns) < 5 {
		return
	}
	line = {
		route    = columns[0],
		request  = columns[1],
		status   = columns[3],
		response = columns[4],
		effects  = columns[5:],
	}
	ok = json.unmarshal_string(columns[2], &line.inputs) == nil
	return
}

@(private)
read_effect :: proc(app: ^App, text: string) -> (effect: Effect, problem: string) {
	kind, _, rest := strings.partition(text, " ")
	name, _, value := strings.partition(rest, " ")
	effect.rows = rows_named(app, name)
	if effect.rows == nil {
		return effect, "no such table"
	}
	switch kind {
	case "put":
		effect.kind = .Put
		effect.row, problem = from_json(value, type_info_of(effect.rows.type))
		effect.id = (^Id)(uintptr(effect.row) + effect.rows.id_at)^
		return
	case "del":
		effect.kind = .Del
		id, is_number := strconv.parse_i64(value)
		effect.id = Id(id)
		return effect, "" if is_number else "no such id"
	}
	return effect, "neither put nor del"
}

@(private)
apply_line :: proc(app: ^App, line: Line) -> (problem: string) {
	for name in line.inputs.fresh {
		if rows_named(app, name) == nil {
			return fmt.aprintf("no table is called %s", name)
		}
	}
	effects := make([]Effect, len(line.effects))
	for text, i in line.effects {
		if effects[i], problem = read_effect(app, text); problem != "" {
			return fmt.aprintf("cannot apply %s: %s", text, problem)
		}
	}
	apply(app, line.inputs, effects)
	return ""
}

// restore rebuilds the state from recorded effects and keeps the file open for new lines.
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
		fmt.eprintfln("vow: dropping the unfinished last line of %s", path)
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
		line, ok := read_line(row)
		line_problem := apply_line(app, line) if ok else "this is not a journal line"
		if line_problem != "" {
			return fmt.tprintf("%s:%d: %s", path, number, line_problem)
		}
		free_memory(&scratch)
	}
	return ""
}

// replay runs today's handlers on the recorded requests and prints every difference.
// The recorded effects move the state forward, so one difference does not cause the next.
@(private)
replay :: proc(app: ^App, path: string) -> (differences: int) {
	data, err := os.read_entire_file(path, context.allocator)
	if err != nil {
		fmt.eprintfln("cannot read %s: %v", path, err)
		return 1
	}

	scratch: Memory
	defer free_memory(&scratch)
	text := string(data)
	for number := 1; text != ""; number += 1 {
		row, _ := strings.split_lines_iterator(&text)
		context.allocator = allocator_of(&scratch)
		context.temp_allocator = context.allocator
		defer free_memory(&scratch)

		line, ok := read_line(row)
		if !ok {
			fmt.eprintfln("%s:%d: this is not a journal line", path, number)
			return differences + 1
		}
		recorded := fmt.aprintf("%s %s %s", line.status, line.response, strings.join(line.effects, " "))
		now := "the route is gone"
		for &r in app.routes {
			if r.pattern == line.route {
				request, problem := read_request(&r, line.request)
				out := turn(app, &r, request, line.inputs) if problem == "" else refuse(400, "Invalid", problem)
				now = fmt.aprintf("%d %s %s", out.status, out.response, strings.join(out.effects, " "))
				if out.fault != "" {
					now = out.fault
				}
			}
		}
		if now != recorded {
			differences += 1
			fmt.eprintfln("%s:%d: %s %s\n  recorded  %s\n  now       %s", path, number, line.route, line.request, recorded, now)
		}
		if problem := apply_line(app, line); problem != "" {
			fmt.eprintfln("%s:%d: %s", path, number, problem)
			return differences + 1
		}
	}
	return
}
