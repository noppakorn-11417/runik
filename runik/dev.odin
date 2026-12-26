#+build !freestanding
package runik

// ./dev builds an app with -define:RUNIK_DEV=true. Such a program watches the files of its app while it serves,
// and what is saved decides what happens:
//
//	a handler, a file in queries       the lint and the module of the sandbox, then as below
//	a file in pages, data or web       the app opens once more next to the one that serves, and takes its place
//	contract.tsp                       the emitter writes contract.gen.odin again, and that is the next save
//	contract.gen.odin, runik/          the program is built again, tried, and takes over the port
//
// To open is what an app does when it starts: the database reads every query, and every page is read with the
// type of its answer. Only the database stays the one that the app opened when it started. When the new app
// opens, the requests that are being answered end, those that come meanwhile wait, and then the new handlers,
// queries, pages and files take the place of the old ones. When something does not work, the terminal says what
// and where, and the app answers as before.
//
// The queries, pages, rows of @data and files of web come from the folders of the app, and not from inside the program. None of
// this is in a program without DEV, so the one of ./release has nothing of it.

import "base:runtime"
import "core:c"
import "core:fmt"
import "core:hash"
import http "http"
import "core:nbio"
import "core:net"
import "core:os"
import "core:slice"
import "core:strconv"
import "core:strings"
import "core:sync"
import "core:sys/posix"
import "core:thread"
import "core:time"

_ :: runtime
_ :: c
_ :: fmt
_ :: hash
_ :: http
_ :: nbio
_ :: net
_ :: os
_ :: slice
_ :: strconv
_ :: strings
_ :: sync
_ :: posix
_ :: thread
_ :: time

when DEV {
	@(private)
	Dev :: struct {
		contract: proc(app: ^App),
		app:      ^App, // that serves
		server:   ^http.Server,
		socket:   nbio.TCP_Socket,
		next:     string, // the program that takes over the port once the server has stopped
		lock:     sync.Mutex, // of the next four
		busy:     int, // requests that are being answered
		paused:   bool, // the app is about to change, and requests wait
		idle:     sync.Cond, // none is being answered any more
		parked:   [dynamic]^Parked,
		memory:   ^Memory, // of what the last change gave the app. nil while it has what it started with
		texts:    map[u64]string, // of every query that was read, by its hash
	}

	@(private)
	dev: Dev

	// Parked is a request, or a message of a WebSocket, that waits until the app has changed.
	@(private)
	Parked :: struct {
		front: ^Front,
		data:  rawptr,
		again: proc(front: ^Front, data: rawptr),
		loop:  ^nbio.Event_Loop,
	}

	// out_of_date is set when the handlers that were just read need a program that is built again.
	@(private, thread_local)
	out_of_date: bool

	// The socket that a program hands over to the next one.
	@(private = "file")
	HANDED :: "RUNIK_LISTEN_FD"

	// Editors write a file in more than one step. What comes within this time belongs to the same save.
	@(private = "file")
	SETTLE :: 10 * time.Millisecond

	// read_folder gives the files of a folder next to the generated contract, as #load_directory would.
	@(private)
	read_folder :: proc(loc: runtime.Source_Code_Location, folder: string) -> []runtime.Load_Directory_File {
		dir := fmt.tprintf("%s/%s", loc.file_path[:strings.last_index_byte(loc.file_path, '/')], folder)
		infos, _ := os.read_all_directory_by_path(dir, context.temp_allocator)
		slice.sort_by(infos, proc(a, b: os.File_Info) -> bool {return a.name < b.name})
		files := make([dynamic]runtime.Load_Directory_File)
		for info in infos {
			if info.type == .Regular {
				data, _ := os.read_entire_file(info.fullpath, context.allocator)
				append(&files, runtime.Load_Directory_File{strings.clone(info.name), data})
			}
		}
		return files[:]
	}

	// lasting_text keeps the text of a query as long as the program runs. An adapter may keep it as long as the
	// app is open, and the app outlives the change that read it.
	@(private)
	lasting_text :: proc(key: u64, text: string) -> string {
		sync.guard(&dev.lock)
		if known, ok := dev.texts[key]; ok {
			return known
		}
		lasting := strings.clone(text, runtime.heap_allocator())
		map_insert(&dev.texts, key, lasting)
		return lasting
	}

	// dev_listen takes the socket that the program before handed over, or listens on the port.
	@(private)
	dev_listen :: proc(server: ^http.Server, address: net.Address, port: int) -> (socket: nbio.TCP_Socket, problem: string) {
		if handed := os.get_env(HANDED, context.temp_allocator); handed != "" {
			fd, _ := strconv.parse_int(handed)
			socket = nbio.TCP_Socket(fd)
			os.unset_env(HANDED)
		} else {
			err: net.Network_Error
			if socket, err = http.listen_tcp({address if address != nil else net.IP4_Loopback, port}); err != nil {
				return {}, fmt.aprintf("cannot listen on port %d: %v", port, err)
			}
		}
		// What this program starts, such as the compiler, must not keep the port.
		posix.fcntl(posix.FD(socket), .SETFD, c.int(posix.FD_CLOEXEC))
		server.endpoint, _ = net.bound_endpoint(socket)
		dev.socket = socket
		return
	}

	// hand_over replaces this program with the one that was built again, on the same socket and with the same
	// arguments. Requests that come meanwhile wait in the socket. It comes back when there is none, or when it
	// cannot start.
	@(private)
	hand_over :: proc() {
		if dev.next == "" {
			return
		}
		posix.fcntl(posix.FD(dev.socket), .SETFD, c.int(0))
		args := make([dynamic]cstring)
		append(&args, strings.clone_to_cstring(dev.next))
		for arg in os.args[1:] {
			append(&args, strings.clone_to_cstring(arg))
		}
		append(&args, nil)
		env := make([dynamic]cstring)
		current, _ := os.environ(context.allocator)
		for e in current {
			append(&env, strings.clone_to_cstring(e))
		}
		append(&env, fmt.ctprintf("%s=%d", HANDED, int(dev.socket)))
		append(&env, nil)
		posix.execve(args[0], raw_data(args), raw_data(env))
		fmt.eprintfln("runik: cannot start %s: %v", dev.next, posix.errno())
	}

	// opens is how a program that was built again is tried before it takes over: it opens the app and stops.
	@(private)
	opens :: proc(contract: proc(app: ^App), o: Options) -> (exit_code: int) {
		app: App
		defer close(&app)
		problem := open(&app, contract, os.get_env("DATABASE_URL", context.allocator), module_inside())
		if problem == "" && keys_missing(&app, o.token_keys) != "" {
			problem = "it has logins now, or none any more: start ./dev again, which sees to the keys"
		}
		if problem != "" {
			fmt.eprintln(problem)
			return 1
		}
		return 0
	}

	// dev_enter is where a request or a message starts. While the app changes, it waits, and comes `again` afterwards.
	@(private)
	dev_enter :: proc(front: ^Front, data: rawptr, again: proc(front: ^Front, data: rawptr)) -> bool {
		sync.guard(&dev.lock)
		if dev.paused {
			append(&dev.parked, new_clone(Parked{front, data, again, nbio.current_thread_event_loop()}))
			return false
		}
		dev.busy += 1
		return true
	}

	// dev_leave is where it has its answer.
	@(private)
	dev_leave :: proc() {
		sync.guard(&dev.lock)
		assert(dev.busy > 0, "a request is answered that never came through dev_enter")
		dev.busy -= 1
		if dev.busy == 0 && dev.paused {
			sync.cond_signal(&dev.idle)
		}
	}

	// types_differ says why this program cannot take over the handlers of a module, or nothing.
	@(private)
	types_differ :: proc(seen: []Type_Seen) -> string {
		for type in seen {
			mine := type_info_of(transmute(typeid)type.id)
			switch {
			case mine == nil || transmute(u64)mine.id != type.id:
				out_of_date = true
				return fmt.aprintf("the handlers have a type that this program does not know: %s", type.name)
			case not_plain(mine) == "" && mix_of(mine) != type.mix:
				out_of_date = true
				return fmt.aprintf("the handlers have another %s than this program", type.name)
			}
		}
		return ""
	}

	// dev_close gives back what the last change gave the app, before close gives back the rest.
	@(private)
	dev_close :: proc(app: ^App) {
		if app != dev.app || dev.memory == nil {
			return
		}
		context.allocator = allocator_of(dev.memory)
		close_sandbox(&app.sandbox)
		app.queries, app.pages, app.web = nil, nil, nil
		for &r in app.routes {
			r.page = nil
		}
		free_memory(dev.memory)
		free(dev.memory, runtime.heap_allocator())
		dev.memory = nil
	}

	@(private = "file")
	Watcher :: struct {
		dir:     string, // of the app, as seen from the folder of the project: "notes"
		program: string, // this one
		adapter: string, // the folder of the adapter below runik, or nothing
		seen:    map[string]Seen,
		watch:   Watch,
	}

	@(private = "file")
	Seen :: struct {
		modified: time.Time,
		size:     i64,
		hash:     u64,
	}

	// dev_watch starts to watch the files of an app that serves in the sandbox, on a thread of its own.
	@(private)
	dev_watch :: proc(app: ^App, server: ^http.Server) {
		if app.sandbox.ready == nil || app.tries || len(app.routes) == 0 {
			return
		}
		dev.app, dev.server = (^App)(rawptr(app)), (^http.Server)(rawptr(server))
		dev.parked.allocator = runtime.heap_allocator()
		w := new(Watcher)
		here, _ := os.get_working_directory(context.allocator)
		gen := app.routes[0].loc.file_path
		dir := gen[:strings.last_index_byte(gen, '/')]
		if !strings.has_prefix(dir, here) || len(dir) <= len(here) {
			fmt.eprintfln("runik: %s is not below this folder, so nothing that changes there is taken over", dir)
			return
		}
		w.dir = dir[len(here) + 1:]
		w.program = os.args[0] if strings.has_prefix(os.args[0], "/") else fmt.aprintf("%s/%s", here, os.args[0])
		if the_adapter != nil {
			w.adapter = fmt.aprintf("runik/%s", the_adapter.name)
		}
		fmt.eprintfln("runik: takes over what is saved in %s", w.dir)
		thread.create_and_start_with_poly_data(w, watch_files, self_cleanup = true)
	}

	@(private = "file")
	watch_files :: proc(w: ^Watcher) {
		look(w)
		for {
			free_all(context.temp_allocator)
			dirs, files := watched(w)
			watch_arm(&w.watch, dirs[:], files[:])
			changed := look(w)
			if len(changed) == 0 {
				watch_wait(&w.watch)
				watch_disarm(&w.watch)
				continue
			}
			watch_disarm(&w.watch)
			noticed := time.tick_now()
			time.sleep(SETTLE)
			append(&changed, ..look(w)[:])
			if take(w, changed[:], noticed) {
				return
			}
		}
	}

	// watched gives the folders to watch, and the files in them.
	@(private = "file")
	watched :: proc(w: ^Watcher) -> (dirs, files: [dynamic]string) {
		dirs.allocator, files.allocator = context.temp_allocator, context.temp_allocator
		append(&dirs, w.dir, fmt.tprintf("%s/queries", w.dir), fmt.tprintf("%s/pages", w.dir), fmt.tprintf("%s/data", w.dir), "runik")
		if w.adapter != "" {
			append(&dirs, w.adapter)
		}
		// Every folder below web, at any depth.
		web := make([dynamic]string, context.temp_allocator)
		append(&web, fmt.tprintf("%s/web", w.dir))
		for i := 0; i < len(web); i += 1 {
			infos, err := os.read_all_directory_by_path(web[i], context.temp_allocator)
			if err != nil {
				continue
			}
			append(&dirs, web[i])
			for info in infos {
				if info.type == .Directory && !strings.has_prefix(info.name, ".") {
					append(&web, fmt.tprintf("%s/%s", web[i], info.name))
				}
			}
		}
		for dir in dirs {
			infos, _ := os.read_all_directory_by_path(dir, context.temp_allocator)
			for info in infos {
				if info.type == .Regular && counts(w, dir, info.name) {
					append(&files, fmt.tprintf("%s/%s", dir, info.name))
				}
			}
		}
		return
	}

	// counts says whether a file is a part of the app.
	@(private = "file")
	counts :: proc(w: ^Watcher, dir, name: string) -> bool {
		switch {
		case strings.has_prefix(name, "."):
			return false
		case dir == w.dir:
			return strings.has_suffix(name, ".odin") || strings.has_suffix(name, ".tsp")
		case dir == "runik" || dir == w.adapter:
			return strings.has_suffix(name, ".odin") && !strings.has_suffix(name, "_test.odin")
		case strings.has_suffix(dir, "/queries"):
			return strings.has_suffix(name, ".sql")
		}
		return true
	}

	// look compares the files with what it saw before, and gives those that changed. A file is read only when its
	// time or size changed, and counts as changed only when what is in it did.
	@(private = "file")
	look :: proc(w: ^Watcher) -> (changed: [dynamic]string) {
		changed.allocator = context.temp_allocator
		_, files := watched(w)
		now := make(map[string]Seen)
		for path in files {
			info, err := os.stat(path, context.temp_allocator)
			if err != nil {
				continue
			}
			seen := Seen{info.modification_time, info.size, 0}
			if before, known := w.seen[path]; known && before.modified == seen.modified && before.size == seen.size {
				seen.hash = before.hash
			} else {
				data, _ := os.read_entire_file(path, context.temp_allocator)
				seen.hash = hash.fnv64a(data)
			}
			now[strings.clone(path)] = seen
			if before, known := w.seen[path]; !known || before.hash != seen.hash {
				append(&changed, path)
			}
		}
		for path in w.seen {
			if path not_in now {
				append(&changed, strings.clone(path, context.temp_allocator))
			}
		}
		for path in w.seen {
			delete(path)
		}
		delete(w.seen)
		w.seen = now
		return
	}

	@(private = "file")
	Change :: enum {
		None,
		Files, // pages or web
		Handlers, // or queries
		Program, // the generated contract or the framework
	}

	@(private = "file")
	change_of :: proc(paths: []string) -> (change: Change, contract: bool) {
		for path in paths {
			switch {
			case strings.has_suffix(path, ".tsp"):
				contract = true
			case strings.has_prefix(path, "runik/") || strings.has_suffix(path, ".gen.odin"):
				change = .Program
			case strings.has_suffix(path, ".odin") || strings.has_suffix(path, ".sql"):
				// A handler knows a query by the hash of its text, which #load gives it in the module.
				change = max(change, .Handlers)
			case:
				change = max(change, .Files)
			}
		}
		return
	}

	@(private = "file")
	TSP :: "node_modules/.bin/tsp"

	// take takes over what changed, and is true when it hands the port over to a program that was built again.
	@(private = "file")
	take :: proc(w: ^Watcher, saved: []string, noticed: time.Tick) -> (handed_over: bool) {
		sorted := slice.clone(saved, context.temp_allocator)
		slice.sort(sorted)
		what := strings.join(slice.unique(sorted), ", ", context.temp_allocator)
		change, contract := change_of(saved)
		if contract {
			// What the emitter writes is one more change, and a new contract.gen.odin builds the program.
			if !os.exists(TSP) {
				refused(w, what, "nothing here reads it: run ./generate once", "")
			} else if output, ok := run_tool({TSP, "compile", fmt.tprintf("%s/contract.tsp", w.dir), "--emit", "runik-tsp", "--pretty=false", "--option", fmt.tprintf("runik-tsp.emitter-output-dir=%s", absolute(w.dir))}); !ok {
				refused(w, what, "the contract cannot be read", output)
			} else {
				written, _ := change_of(look(w)[:])
				change = max(change, written)
			}
		}
		if change == .None {
			return
		}

		if change >= .Handlers {
			if output, ok := run_tool({"build/lint", w.dir}); !ok {
				refused(w, what, "the lint refuses it", output)
				return
			}
			if output, ok := run_tool({"tools/module", w.dir, MODULE, "-define:RUNIK_DEV=true"}); !ok {
				refused(w, what, "it does not compile", output)
				return
			}
		}
		if change < .Program {
			problem := take_over(slice.any_of_proc(saved, proc(path: string) -> bool {return strings.has_suffix(path, ".sql")}))
			if problem == "" {
				fmt.eprintfln("runik: %s: the app answers with it, %.2f s after the save", what, time.duration_seconds(time.tick_since(noticed)))
				return
			}
			if !out_of_date {
				refused(w, what, "the app does not open with it", problem)
				return
			}
			fmt.eprintfln("runik: %s: %s, so the program is built again", what, problem)
		}

		next := fmt.tprintf("%s.next", w.program)
		if output, ok := run_tool({".odin/odin", "build", w.dir, fmt.tprintf("-define:RUNIK_MODULE=%s", MODULE), "-define:RUNIK_DEV=true", fmt.tprintf("-out:%s", next)}); !ok {
			refused(w, what, "the program does not compile", output)
			return
		}
		if output, ok := run_tool(slice.concatenate([][]string{{next, "opens"}, os.args[2:]}, context.temp_allocator)); !ok {
			refused(w, what, "the new program does not open", output)
			return
		}
		if err := os.rename(next, w.program); err != nil {
			refused(w, what, "the new program cannot take the place of this one", fmt.tprint(err))
			return
		}
		dev.next = strings.clone(w.program, runtime.heap_allocator())
		fmt.eprintfln("runik: %s: a new program takes over, %.2f s after the save", what, time.duration_seconds(time.tick_since(noticed)))
		// serve comes back once the requests that came before are answered, and then run hands over.
		http.shutdown(dev.server)
		return true
	}

	// refused says why a change is not taken over. A place in the output is named from the folder of the project.
	@(private = "file")
	refused :: proc(w: ^Watcher, what, why, output: string) {
		here, _ := os.get_working_directory(context.temp_allocator)
		text, _ := strings.replace_all(strings.trim_space(output), fmt.tprintf("%s/", here), "", context.temp_allocator)
		b := strings.builder_make(context.temp_allocator)
		for line in strings.split_lines_iterator(&text) {
			strings.write_string(&b, "    ")
			// What the app says is about its own folders.
			for folder in ([]string{"queries/", "pages/", "web/"}) {
				if strings.has_prefix(line, folder) {
					fmt.sbprintf(&b, "%s/", w.dir)
				}
			}
			fmt.sbprintln(&b, line)
		}
		fmt.eprintfln("runik: %s: %s, and the app answers as before:\n%s", what, why, strings.trim_right_space(strings.to_string(b)))
	}

	@(private = "file")
	run_tool :: proc(command: []string) -> (output: string, ok: bool) {
		state, stdout, stderr, err := os.process_exec({command = command}, context.temp_allocator)
		if err != nil && !state.exited {
			return fmt.tprintf("cannot run %s: %v", command[0], err), false
		}
		return fmt.tprintf("%s%s", stderr, stdout), state.exit_code == 0
	}

	@(private = "file")
	absolute :: proc(path: string) -> string {
		here, _ := os.get_working_directory(context.temp_allocator)
		return fmt.tprintf("%s/%s", here, path)
	}

	// take_over reads the contract once more, with the module, the queries, pages and files of now, and gives the app
	// that serves what is new. When a query changed, the database reads them all first, as when the app opens. It is
	// empty when that worked.
	@(private = "file")
	take_over :: proc(queries_changed: bool) -> (problem: string) {
		module, err := os.read_entire_file(MODULE, context.temp_allocator)
		if err != nil {
			return fmt.tprintf("cannot read %s: %v", MODULE, err)
		}
		if queries_changed && dev.app.adapter != nil {
			// The database of the app that serves stays. This one is only there to read the queries.
			reading: Memory
			defer free_memory(&reading)
			context.allocator = allocator_of(&reading)
			check := App {
				data_folder = dev.app.data_folder,
			}
			problem = open(&check, dev.contract, os.get_env("DATABASE_URL", context.temp_allocator))
			if check.adapter != nil {
				check.adapter.close(&check)
			}
			if problem != "" {
				return strings.clone(problem, context.temp_allocator)
			}
		}
		app := dev.app
		next := App {
			compress    = app.compress,
			data_folder = app.data_folder,
		}
		fresh := new(Memory, runtime.heap_allocator())
		{
			context.allocator = allocator_of(fresh)
			out_of_date = false
			if problem = read_contract(&next, dev.contract, module); problem != "" {
				problem = strings.clone(problem, context.temp_allocator)
				close_sandbox(&next.sandbox)
			}
		}
		if problem != "" {
			free_memory(fresh)
			free(fresh, runtime.heap_allocator())
			return
		}

		sync.lock(&dev.lock)
		dev.paused = true
		for dev.busy > 0 {
			sync.cond_wait(&dev.idle, &dev.lock)
		}
		// What the adapter keeps for a query it knows already stays. One that it does not know it learns when a
		// turn asks it first.
		for key, query in next.queries {
			query.held = nil
			if before, known := app.queries[key]; known {
				query.held = before.held
			}
		}
		app.sandbox, next.sandbox = next.sandbox, app.sandbox
		app.queries, next.queries = next.queries, app.queries
		app.pages, next.pages = next.pages, app.pages
		app.web, next.web = next.web, app.web
		for &r, i in app.routes {
			r.page, next.routes[i].page = next.routes[i].page, r.page
		}
		for table, i in app.data {
			table.rows, next.data[i].rows = next.data[i].rows, table.rows
		}
		dev.paused = false
		parked := dev.parked
		dev.parked = make([dynamic]^Parked, runtime.heap_allocator())
		sync.unlock(&dev.lock)
		for p in parked {
			call_there(p.loop, p, proc(_: ^nbio.Operation, p: ^Parked) {
				p.again(p.front, p.data)
			})
		}
		delete(parked)

		// next has what the app had before. What the app started with stays where it is, except for the sandbox.
		before := dev.memory
		{
			context.allocator = app.memory
			if before != nil {
				context.allocator = allocator_of(before)
			}
			close_sandbox(&next.sandbox)
		}
		if before != nil {
			free_memory(before)
			free(before, runtime.heap_allocator())
		}
		dev.memory = fresh
		return ""
	}
}
