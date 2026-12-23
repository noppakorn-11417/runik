#+build !freestanding
package hetianxia

import "core:fmt"
import http "core:http/server"
import "core:os"
import "core:strconv"
import "core:terminal"

// run is the whole main procedure of an app.
run :: proc(contract: proc(app: ^App)) {
	os.exit(command(contract, os.args[1:]))
}

@(private)
USAGE :: `usage:
  serve [port]      answer HTTP on 127.0.0.1 (default port 8080). The state is in the Postgres that
                    DATABASE_URL names, or in journal.tsv when it is not set
  replay <file>     run today's handlers on a journal or a story and print the differences
  stories <dir>     run every story in a directory, and check that together they show every way an
                    operation can end

Handlers run in the sandbox when this program was built with their module inside, and natively when not.
Then stories runs them both ways.`

// The handlers as a module, nil in a program without one.
@(private)
module_inside :: proc() -> []byte {
	when MODULE != "" {
		return #load(MODULE)
	} else {
		return nil
	}
}

@(private)
command :: proc(contract: proc(app: ^App), args: []string) -> (exit_code: int) {
	context.allocator = store_allocator()
	name := args[0] if len(args) > 0 else ""
	argument := args[1] if len(args) > 1 else ""

	problem := USAGE
	switch {
	case name == "serve":
		problem = serve_command(contract, argument if argument != "" else "8080")
	case name == "stories" && argument != "":
		return 0 if stories(contract, argument) == 0 else 1
	case name == "replay" && argument != "":
		text, err := os.read_entire_file(argument, context.allocator)
		if err == nil {
			return 0 if replay(contract, argument, string(text), module_inside()) == 0 else 1
		}
		problem = fmt.aprintf("cannot read %s: %v", argument, err)
	}
	if problem != "" {
		fmt.eprintln(problem)
		return 1
	}
	return 0
}

@(private = "file")
serve_command :: proc(contract: proc(app: ^App), port_text: string) -> (problem: string) {
	port, ok := strconv.parse_int(port_text)
	if !ok {
		return fmt.aprintf("%q is not a port", port_text)
	}
	store := os.get_env("DATABASE_URL", context.allocator)
	if store == "" {
		store = "journal.tsv"
	}
	app: App
	defer close(&app)
	if problem = open(&app, contract, store, module_inside()); problem != "" {
		return
	}
	return serve(&app, port, proc(server: ^http.Server) {
		terminal.set_termination_handler(proc "contextless" (server: rawptr) -> bool {
			return http.shutdown_async((^http.Server)(server))
		}, server)
		fmt.printfln("http://127.0.0.1:%d", server.endpoint.port)
	})
}
