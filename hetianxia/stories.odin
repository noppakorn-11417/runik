#+build !freestanding
package hetianxia

import "core:fmt"
import "core:nbio"
import "core:os"
import "core:slice"
import "core:strings"
import "core:sync"
import "core:thread"
import "core:time"

// open_to_try opens an app on a store to try things in. With a database that is one of the same kind as the
// app uses, at the address of DATABASE_URL, and it belongs to this run alone.
@(private)
open_to_try :: proc(app: ^App, contract: proc(app: ^App), module: []byte) -> (problem: string) {
	if err := nbio.ensure_thread_event_loop(); err != nil {
		return fmt.aprintf("this thread gets no event loop: %v", err)
	}
	app.tries = true
	return open(app, contract, os.get_env("DATABASE_URL", context.allocator), module)
}

// stories runs every story in a directory. A story starts from an empty store and says what each request
// has to answer. Together they have to show every way an operation can end, because a way that nobody
// showed is one that nobody looked at.
@(private)
stories :: proc(contract: proc(app: ^App), dir: string) -> (problems: int) {
	files, err := os.read_all_directory_by_path(dir, context.allocator)
	if err != nil {
		fmt.eprintfln("cannot read %s: %v", dir, err)
		return 1
	}
	slice.sort_by(files, proc(a, b: os.File_Info) -> bool {return a.name < b.name})

	app: App
	if problem := open_to_try(&app, contract, module_inside()); problem != "" {
		fmt.eprintln(problem)
		return 1
	}
	defer close(&app)
	if len(app.routes) == 0 {
		fmt.eprintfln("%s: the contract has no operations", dir)
		return 1
	}

	thread.create_and_start(stop_what_never_ends)
	seen := make(Turns)
	for file in files {
		if !strings.has_suffix(file.name, ".tsv") {
			continue
		}
		path := fmt.aprintf("%s/%s", dir, file.name)
		text, read_err := os.read_entire_file(path, context.allocator)
		if read_err != nil {
			fmt.eprintfln("cannot read %s: %v", path, read_err)
			problems += 1
			continue
		}
		journal := strings.builder_make()
		// Natively first, where a handler runs once and a question waits for its answer.
		differences := replay(&app, path, string(text), true, &seen, &journal)
		if differences == 0 {
			// Once more, from what the first time gave. A handler that remembers something outside the
			// tables gives another answer now, and so does a row that changes by being written down.
			differences = replay(&app, path, strings.to_string(journal), true)
			if differences > 0 {
				fmt.eprintfln("%s: these differences appear only the second time it runs", path)
			}
		}
		if differences == 0 && app.sandbox.ready != nil {
			// The same in the sandbox, where a handler starts again after every question that waits. Every
			// column has to be what it is natively.
			differences = replay(&app, path, strings.to_string(journal))
			if differences > 0 {
				fmt.eprintfln("%s: these differences appear only in the sandbox", path)
			}
		}
		problems += differences
	}

	for r in app.routes {
		if seen[fmt.tprintf("%s ok", r.pattern)] == 0 {
			fmt.eprintfln("%s: no story shows %s succeeding", dir, r.pattern)
			problems += 1
		}
		kinds := make([dynamic]Failure_Kind)
		append(&kinds, ..r.failures[:])
		for table in app.tables {
			for index in table.indexes {
				if slice.contains(r.taken[:], index.taken.type) && !slice.contains(kinds[:], index.taken) {
					append(&kinds, index.taken)
				}
			}
		}
		for kind in kinds {
			if code := code_of(kind.type); seen[fmt.tprintf("%s %s", r.pattern, code)] == 0 {
				fmt.eprintfln("%s: no story shows %s failing with %d %s", dir, r.pattern, kind.status, code)
				problems += 1
			}
		}
	}
	return
}

// A handler that never ends would hang ./check, and nobody would learn which one. So a second thread
// looks at how long the current turn has been running.
@(private = "file")
TURN_LIMIT :: 5 * time.Second

@(private = "file")
watched: struct {
	lock:  sync.Mutex,
	turn:  string, // empty between turns
	since: time.Tick,
}

@(private)
watch :: proc(turn: string) {
	sync.guard(&watched.lock)
	watched.turn, watched.since = turn, time.tick_now()
}

@(private = "file")
stop_what_never_ends :: proc() {
	for {
		time.sleep(TURN_LIMIT / 20)
		sync.guard(&watched.lock)
		if watched.turn != "" && time.tick_since(watched.since) > TURN_LIMIT {
			fmt.eprintfln("%s is still running after %v: a loop in it does not end, it does far too much, or the database does not answer", watched.turn, TURN_LIMIT)
			os.exit(1)
		}
	}
}
