package vow

import "core:fmt"
import "core:os"
import "core:strconv"

@(private)
USAGE :: `usage:
  serve [port]       answer HTTP on 127.0.0.1 (default port 8080). The state is in the Postgres that
                     DATABASE_URL names, or in journal.tsv when it is not set
  replay <journal>   run today's handlers on a recorded journal and print the differences
  contract           print what every signature promises
  examples <file>    run the requests in a file and print what each one did`

@(private)
command :: proc(routes: []Route, args: []string) -> (exit_code: int) {
	context.allocator = store_allocator()
	name := args[0] if len(args) > 0 else ""
	argument := args[1] if len(args) > 1 else ""

	if name == "examples" && argument != "" {
		return 0 if examples(routes, argument) == 0 else 1
	}

	store := ""
	if name == "serve" {
		store = os.get_env("DATABASE_URL", context.allocator)
		if store == "" {
			store = "journal.tsv"
		}
	}

	app: App
	problem := open(&app, routes, store)
	defer close(&app)
	switch {
	case problem != "":
	case name == "serve":
		port, ok := strconv.parse_int(argument if argument != "" else "8080")
		if !ok {
			problem = fmt.aprintf("%q is not a port", argument)
		} else {
			problem = serve(&app, port)
		}
	case name == "contract":
		fmt.print(contract(&app))
	case name == "replay" && argument != "":
		return 0 if replay(&app, argument) == 0 else 1
	case:
		problem = USAGE
	}
	if problem != "" {
		fmt.eprintln(problem)
		return 1
	}
	return 0
}
