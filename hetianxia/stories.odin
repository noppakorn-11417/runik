#+build !freestanding
package hetianxia

import "core:fmt"
import "core:os"
import "core:slice"
import "core:strings"
import "core:sync"
import "core:thread"
import "core:time"

// stories runs every story in a directory. A story is a journal that somebody wrote: it starts from an
// empty store and says what each request has to answer. Together they have to show every way an
// operation can end, because a way that nobody showed is one that nobody looked at.
@(private)
stories :: proc(contract: proc(app: ^App), dir: string) -> (problems: int) {
	files, err := os.read_all_directory_by_path(dir, context.allocator)
	if err != nil {
		fmt.eprintfln("cannot read %s: %v", dir, err)
		return 1
	}
	slice.sort_by(files, proc(a, b: os.File_Info) -> bool {return a.name < b.name})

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
		differences := replay(contract, path, string(text), nil, &seen, &journal)
		if differences == 0 {
			// Once more, from the journal of the first time. A handler that remembers something outside
			// the tables gives another answer now, and so does a row that changes by being written down.
			differences = replay(contract, path, strings.to_string(journal))
			if differences > 0 {
				fmt.eprintfln("%s: these differences appear only the second time it runs", path)
			}
		}
		if module := module_inside(); differences == 0 && module != nil {
			// The same journal in the sandbox, where every column has to be what it is here.
			differences = replay(contract, path, strings.to_string(journal), module)
			if differences > 0 {
				fmt.eprintfln("%s: these differences appear only in the sandbox", path)
			}
		}
		problems += differences
	}

	app: App
	if problem := open(&app, contract); problem != "" {
		fmt.eprintln(problem)
		return problems + 1
	}
	if len(app.routes) == 0 {
		fmt.eprintfln("%s: the contract has no operations", dir)
		return problems + 1
	}
	for r in app.routes {
		if seen[fmt.tprintf("%s ok", r.pattern)] == 0 {
			fmt.eprintfln("%s: no story shows %s succeeding", dir, r.pattern)
			problems += 1
		}
		for kind in r.failures {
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
TURN_LIMIT :: 2 * time.Second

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
			fmt.eprintfln("%s is still running after %v: a loop in it does not end, or it does far too much", watched.turn, TURN_LIMIT)
			os.exit(1)
		}
	}
}
