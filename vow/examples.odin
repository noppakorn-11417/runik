package vow

import "core:fmt"
import "core:os"
import "core:strings"

// examples runs the requests in a file, in order, from an empty store, and prints the file again
// with what each request did. A request line starts in the first column and looks like
//
//	POST /notes {"title":"milk"}
//
// The indented lines below it are written by this procedure. The run also proves three things:
// every promise in the contract was seen at least once, the journal restores the same state, and
// the handlers give the same answers a second time.
@(private)
examples :: proc(routes: []Route, path: string) -> (problems: int) {
	source, err := os.read_entire_file(path, context.allocator)
	if err != nil {
		fmt.eprintfln("cannot read %s: %v", path, err)
		return 1
	}
	journal := fmt.aprintf("%s.journal", os.args[0])
	os.remove(journal)

	app: App
	if problem := open(&app, routes, journal); problem != "" {
		fmt.eprintln(problem)
		return 1
	}
	app.check_purity = true

	seen: map[string]bool
	turn_memory: Memory
	text := string(source)
	for line in strings.split_lines_iterator(&text) {
		if strings.has_prefix(line, " ") || strings.has_prefix(line, "\t") {
			continue
		}
		fmt.println(line)
		if line == "" || strings.has_prefix(line, "#") {
			continue
		}
		method, _, rest := strings.partition(line, " ")
		target, _, body := strings.partition(rest, " ")

		promise: string
		{
			context.allocator = allocator_of(&turn_memory)
			defer free_memory(&turn_memory)
			out, r := call(&app, method, target, body)
			fmt.printfln("  %d %s" if out.response != "" else "  %d%s", out.status, out.response)
			for effect in out.effects {
				fmt.printfln("  %s", effect)
			}
			if out.fault != "" {
				fmt.eprintfln("%s: %s", line, out.fault)
				problems += 1
			}
			// Without inputs the request was refused before the handler ran, which shows nothing about it.
			if out.inputs != "" {
				promise = fmt.tprintf("%s %d", r.pattern, out.status)
			}
		}
		seen[promise] = true
	}

	for &r in routes {
		success := 204
		for side in r.gives {
			if side.kind == .Body {
				success = 200
			}
		}
		problems += expect(seen, &r, success)
		for side in r.gives {
			if side.kind == .Refusal {
				for variant in refusals_in(side) {
					problems += expect(seen, &r, refusal_kind(variant.id).status)
				}
			}
		}
	}

	restored, replayed: App
	if problem := open(&restored, routes, journal); problem != "" {
		fmt.eprintln(problem)
		return problems + 1
	}
	if dump(&restored) != dump(&app) {
		fmt.eprintln("the state restored from the journal is not the state of the app")
		problems += 1
	}
	open(&replayed, routes)
	return problems + replay(&replayed, journal)
}

@(private)
expect :: proc(seen: map[string]bool, r: ^Route, status: int) -> (problems: int) {
	if seen[fmt.tprintf("%s %d", r.pattern, status)] {
		return 0
	}
	fmt.eprintfln("no example shows %s answering %d", r.pattern, status)
	return 1
}
