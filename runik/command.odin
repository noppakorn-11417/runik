#+build !freestanding
package runik

import "core:fmt"
import http "core:http/server"
import "core:net"
import "core:os"
import "core:strconv"
import "core:strings"
import "core:terminal"

// run is the whole main procedure of an app.
run :: proc(contract: proc(app: ^App)) {
	when DEV {
		dev.contract = contract
	}
	exit_code := command(contract, os.args[1:])
	when DEV {
		hand_over() // to a program that was built again, if there is one
	}
	os.exit(exit_code)
}

@(private)
USAGE :: `usage:
  serve [port]          answer HTTP on 127.0.0.1 (default port 8080). An app with tables keeps its rows in
                        the database that DATABASE_URL names. The handlers run in the sandbox, so this
                        program has to have their module inside, as ./release builds it
    --address <address> answer on another address of this machine, such as 0.0.0.0 in a container or ::1.
                        The app asks nobody who they are: whatever can reach the address can use it
    --record <file>     for trying things: start from the rows that the file says, in a store of its own,
                        and add every request to the file in the form of a story
    --native            run the handlers as a part of this program, to debug: a handler that crashes takes
                        the whole app with it
    --quiet             write no line for each request. What handlers log, and what went wrong, still
                        comes out
  replay <file>         run today's handlers on a record or a story and print the differences
    --native            without the sandbox
  stories <dir>         run every story in a directory, and check that together they show every way an
                        operation can end
    --memory <file>     write how much memory each operation took at most in the sandbox
  database              print which database this app was built for
  queries <file>        print as JSON what the database says about each line of the file: the pattern of an
                        operation, a tab, and a query that it asks. For ./check

With the module of the handlers inside, stories runs them both natively and in the sandbox, and replay in
the sandbox. Without it both run them natively. Stories, replay and a record use a store of their own,
which is empty at first and gone afterwards. It is of the same kind as the database of the app, in the
place that DATABASE_URL names.`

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
	native, quiet, record, memory, address, argument := false, false, "", "", "", ""
	rest := args[1:] if len(args) > 1 else nil
	for i := 0; i < len(rest); i += 1 {
		switch {
		case rest[i] == "--native":
			native = true
		case rest[i] == "--quiet":
			quiet = true
		case rest[i] == "--record" && i + 1 < len(rest):
			record = rest[i + 1]
			i += 1
		case rest[i] == "--address" && i + 1 < len(rest):
			address = rest[i + 1]
			i += 1
		case rest[i] == "--memory" && i + 1 < len(rest):
			memory = rest[i + 1]
			i += 1
		case argument == "":
			argument = rest[i]
		}
	}

	when MISTAKES {
		if name == "caught" && len(args) == 5 {
			return caught(contract, args[1], args[2], args[3], args[4])
		}
	}
	when DEV {
		if name == "opens" {
			return opens(contract)
		}
	}
	problem := USAGE
	switch {
	case name == "serve":
		problem = serve_command(contract, argument if argument != "" else "8080", record, native, address, quiet)
	case name == "stories" && argument != "":
		return 0 if stories(contract, argument, memory) == 0 else 1
	case name == "replay" && argument != "":
		text, err := os.read_entire_file(argument, context.allocator)
		if err != nil {
			problem = fmt.aprintf("cannot read %s: %v", argument, err)
			break
		}
		app: App
		if problem = open_to_try(&app, contract, nil if native else module_inside()); problem == "" {
			defer close(&app)
			return 0 if replay(&app, argument, string(text), native) == 0 else 1
		}
	case name == "queries" && argument != "":
		return describe_queries(contract, argument)
	case name == "database":
		fmt.println(the_adapter.name if the_adapter != nil else "none")
		return 0
	}
	if problem != "" {
		fmt.eprintln(problem)
		return 1
	}
	return 0
}

@(private)
serve_command :: proc(contract: proc(app: ^App), port_text, record: string, native: bool, address_text := "", quiet := false) -> (problem: string) {
	port, ok := strconv.parse_int(port_text)
	if !ok {
		return fmt.aprintf("%q is not a port", port_text)
	}
	address: net.Address // nil answers on 127.0.0.1
	if address_text != "" {
		// An address alone, without a port or a name.
		address = net.parse_address(address_text)
		_, is_ip4 := address.(net.IP4_Address)
		if address == nil || strings.contains_any(address_text, "[]") || (is_ip4 && strings.contains_rune(address_text, ':')) {
			return fmt.aprintf("%q is not an address, such as 0.0.0.0 or ::1", address_text)
		}
		if record != "" {
			// A record holds everything that clients send.
			return "--record stays on 127.0.0.1, because it writes down what clients send: leave out --address"
		}
	}
	module := module_inside()
	if module == nil && !native {
		return "this program has no sandbox for its handlers. ./release builds one that has, and `serve --native` goes without"
	}
	app: App
	when DEV {
		app.learns = true
	}
	defer close(&app)
	if record != "" {
		if problem = open_to_try(&app, contract, nil if native else module); problem != "" {
			return
		}
		if problem = restore(&app, record); problem != "" {
			return
		}
	} else if problem = open(&app, contract, os.get_env("DATABASE_URL", context.allocator), nil if native else module); problem != "" {
		return
	}
	app.quiet = quiet
	return serve(&app, address, port, proc(server: ^http.Server) {
		terminal.set_termination_handler(proc "contextless" (server: rawptr) -> bool {
			return http.shutdown_async((^http.Server)(server))
		}, server)
		fmt.printfln("http://%s", net.endpoint_to_string(server.endpoint))
	})
}
