#+build !freestanding
package runik

import "core:fmt"
import http "http"
import "core:net"
import "core:os"
import "core:strconv"
import "core:strings"
import "core:terminal"
import "paseto"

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
  migrate <directory>   apply ordered SQL migrations from <directory> to the database in DATABASE_URL
    --address <address> answer on another address of this machine, such as 0.0.0.0 in a container or ::1.
                        Whatever can reach the address can use every operation that needs no login
    --token-keys <file> the keys of the tokens, for an app that has logins: one in each line, as the
                        command key prints it. The first one seals, and all of them open. When the file
                        changes, the next requests get the new keys, without a restart
    --plain-cookie      to try an app on this machine that keeps its logins in a cookie: a browser takes the
                        usual one only over HTTPS. Not together with --address
    --origin <site>     pages of this other site may call the app as well, such as https://www.example.com.
                        It can be there more than once. The site of the app itself belongs here only when a
                        proxy in front of it changes the Host
    --header <line>     put this header into the answer with every page and every file of web, such as
                        "Content-Security-Policy: default-src 'self'". It can be there more than once
    --data <folder>     read the rows of @data from <folder>/<name>.json, and not from inside the program
    --https <port>      answer HTTPS on this port as well, on the same address and with the same handlers. A
                        WebSocket is a wss there
    --certificate <file> the certificate of --https with its chain, and
    --key <file>        its key, both PEM files. When they change, the next connections get the new pair,
                         without a restart
    --record <file>     for trying things: start from the rows that the file says, in a store of its own,
                        and add every request to the file in the form of a story
    --native            run the handlers as a part of this program, to debug: a handler that crashes takes
                        the whole app with it
    --quiet             write no line for each request. What handlers log, and what went wrong, still
                        comes out
    --compress          send answers and files of web as brotli or gzip to a client that takes that.
                        Off by default: an answer that holds a secret next to what a client sent can give
                        the secret away by its length, also over TLS (BREACH)
    --no-database       open without the database. An operation with a table answers 503, and the others
                        and the files of web work
  replay <file>         run today's handlers on a record or a story and print the differences
    --native            without the sandbox
  stories <dir>         run every story in a directory, and check that together they show every way an
                        operation can end, also through one of its steps
    --memory <file>     write how much memory each operation took at most in the sandbox
  key                   print a new key for --token-keys. Whoever has it can log in as anybody
  token <who>           print a token for somebody, to try the app with: <who> is JSON with what a token
                        holds, such as {"user":1}
    --token-keys <file> the keys that the app has
  database              print which database this app was built for
  queries <file>        print as JSON what the database says about each line of the file: the pattern of an
                        operation or a step, a tab, and a query that it asks. For ./check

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
	o: Options
	rest := args[1:] if len(args) > 1 else nil
	for i := 0; i < len(rest); i += 1 {
		switch {
		case rest[i] == "--native":
			o.native = true
		case rest[i] == "--quiet":
			o.quiet = true
		case rest[i] == "--compress":
			o.compress = true
		case rest[i] == "--no-database":
			o.no_database = true
		case rest[i] == "--plain-cookie":
			o.plain_cookie = true
		case rest[i] == "--origin" && i + 1 < len(rest):
			append(&o.origins, rest[i + 1])
			i += 1
		case rest[i] == "--header" && i + 1 < len(rest):
			append(&o.headers, rest[i + 1])
			i += 1
		case rest[i] == "--record" && i + 1 < len(rest):
			o.record = rest[i + 1]
			i += 1
		case rest[i] == "--data" && i + 1 < len(rest):
			o.data = rest[i + 1]
			i += 1
		case rest[i] == "--address" && i + 1 < len(rest):
			o.address = rest[i + 1]
			i += 1
		case rest[i] == "--memory" && i + 1 < len(rest):
			o.memory = rest[i + 1]
			i += 1
		case rest[i] == "--https" && i + 1 < len(rest):
			o.https = rest[i + 1]
			i += 1
		case rest[i] == "--certificate" && i + 1 < len(rest):
			o.certificate = rest[i + 1]
			i += 1
		case rest[i] == "--key" && i + 1 < len(rest):
			o.key = rest[i + 1]
			i += 1
		case rest[i] == "--token-keys" && i + 1 < len(rest):
			o.token_keys = rest[i + 1]
			i += 1
		case o.argument == "":
			o.argument = rest[i]
		}
	}
	argument := o.argument

	when MISTAKES {
		if name == "caught" && len(args) == 5 {
			return caught(contract, args[1], args[2], args[3], args[4])
		}
	}
	when DEV {
		if name == "opens" {
			return opens(contract, o)
		}
	}
	problem := USAGE
	switch {
	case name == "serve":
		problem = serve_command(contract, o)
	case name == "migrate" && argument != "":
		return migrate_command(contract, argument)
	case name == "stories" && argument != "":
		return 0 if stories(contract, argument, o.memory) == 0 else 1
	case name == "replay" && argument != "":
		text, err := os.read_entire_file(argument, context.allocator)
		if err != nil {
			problem = fmt.aprintf("cannot read %s: %v", argument, err)
			break
		}
		app: App
		if problem = open_to_try(&app, contract, nil if o.native else module_inside()); problem == "" {
			defer close(&app)
			return 0 if replay(&app, argument, string(text), o.native) == 0 else 1
		}
	case name == "queries" && argument != "":
		return describe_queries(contract, argument)
	case name == "key", name == "token" && argument != "":
		text: string
		if text, problem = token_command(contract, name, o); problem == "" {
			fmt.println(text)
		}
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

// Options is what stands behind the name of a command. A command looks at those it knows.
@(private)
Options :: struct {
	argument:    string, // the port, the file or the folder
	address:     string,
	data:        string,
	record:      string,
	memory:      string,
	https:       string, // its port
	certificate: string,
	key:         string,
	token_keys:  string,
	origins:     [dynamic]string,
	headers:     [dynamic]string,
	native:      bool,
	quiet:       bool,
	compress:    bool,
	no_database: bool,
	plain_cookie: bool,
}

// token_command makes a new key, or the token of somebody. It needs the contract and no database.
@(private)
token_command :: proc(contract: proc(app: ^App), name: string, o: Options) -> (text, problem: string) {
	app: App
	defer close(&app)
	if problem = read_contract(&app, contract, nil); problem != "" {
		return "", strings.clone(problem)
	}
	if problem = keys_missing(&app, "k4.local." if name == "key" else o.token_keys); problem != "" {
		return
	}
	if name == "key" {
		key := new_key()
		return paseto.write_key(&key), ""
	}
	who: rawptr
	if who, problem = from_json(o.argument, type_info_of(app.token.type)); problem != "" {
		return "", fmt.aprintf("who the token is for: %s", problem)
	}
	if app.keys, problem = read_keys(o.token_keys); problem != "" {
		return
	}
	now := time_now()
	claims, ok := write_claims(&app.token, {caller = who, made = now, ends = now + app.token.life})
	if !ok || token_size(len(claims)) > paseto.LONGEST {
		return "", "this does not fit into a token"
	}
	return seal_token(&app, claims), ""
}

// keys_missing says when an app and --token-keys do not go together.
@(private)
keys_missing :: proc(app: ^App, token_keys: string) -> (problem: string) {
	switch {
	case app.token.type == nil && token_keys != "":
		return "this app has no logins: its contract has no @token, so there is nothing to make a key for"
	case app.token.type != nil && token_keys == "":
		return "this app has logins, so it needs a key for its tokens: --token-keys <file>, with a line that the command `key` of this program prints"
	}
	return ""
}

@(private)
serve_command :: proc(contract: proc(app: ^App), o: Options) -> (problem: string) {
	port := 8080
	if o.argument != "" {
		ok: bool
		if port, ok = strconv.parse_int(o.argument); !ok {
			return fmt.aprintf("%q is not a port", o.argument)
		}
	}
	https: Https
	if o.https == "" {
		if o.certificate != "" || o.key != "" {
			return "--certificate and --key are for --https <port>, which is missing"
		}
	} else {
		https_port, is_port := strconv.parse_int(o.https)
		if !is_port {
			return fmt.aprintf("%q is not a port", o.https)
		}
		if https_port == port && port != 0 {
			return fmt.aprintf("HTTP and HTTPS cannot both be on port %d", port)
		}
		switch {
		case o.certificate == "" && o.key == "":
			return "--https needs --certificate <file> and --key <file>: a certificate with its chain, and its key, both PEM files"
		case o.certificate == "":
			return "--https needs --certificate <file> as well: the certificate of the key, with its chain, as a PEM file"
		case o.key == "":
			return "--https needs --key <file> as well: the key of the certificate, as a PEM file"
		}
		when DEV {
			return "./dev answers plain HTTP only: leave out --https"
		}
		https = {https_port, o.certificate, o.key}
	}
	address: net.Address // nil answers on 127.0.0.1
	if o.address != "" {
		// An address alone, without a port or a name.
		address = net.parse_address(o.address)
		_, is_ip4 := address.(net.IP4_Address)
		if address == nil || strings.contains_any(o.address, "[]") || (is_ip4 && strings.contains_rune(o.address, ':')) {
			return fmt.aprintf("%q is not an address, such as 0.0.0.0 or ::1", o.address)
		}
	}
	switch {
	case o.record != "" && o.address != "":
		// A record holds everything that clients send.
		return "--record stays on 127.0.0.1, because it writes down what clients send: leave out --address"
	case o.plain_cookie && o.address != "":
		return "--plain-cookie stays on 127.0.0.1, because whoever is on the way can take such a cookie: leave out --address, or answer over HTTPS without --plain-cookie"
	case o.record != "" && o.no_database:
		return "--record starts from rows, which --no-database does without: leave out one of them"
	}
	headers := make([dynamic][2]string)
	defer delete(headers)
	for line in o.headers {
		header: [2]string
		if header, problem = read_header(line); problem != "" {
			return fmt.aprintf("--header %q: %s", line, problem)
		}
		append(&headers, header)
	}
	for origin in o.origins {
		if not_an_origin(origin) {
			return fmt.aprintf("--origin %q is not what a browser says: it looks like https://www.example.com, in small letters, with a port only when that is not the usual one, and with nothing behind it", origin)
		}
	}
	module := module_inside()
	if module == nil && !o.native {
		return "this program has no sandbox for its handlers. ./release builds one that has, and `serve --native` goes without"
	}
	app := App {
		compress = o.compress, // before the contract is read, so that the files of web are compressed with it
	}
	when DEV {
		app.learns = true
	}
	defer close(&app)
	app.no_database, app.data_folder = o.no_database, o.data
	if o.record != "" {
		if problem = open_to_try(&app, contract, nil if o.native else module); problem != "" {
			return
		}
		if problem = restore(&app, o.record); problem != "" {
			return
		}
	} else if problem = open(&app, contract, os.get_env("DATABASE_URL", context.allocator), nil if o.native else module); problem != "" {
		return strings.clone(problem) // close gives back what the app said
	}
	if problem = keys_missing(&app, o.token_keys); problem != "" {
		return
	}
	if o.plain_cookie && app.token.type == nil {
		return "this app has no logins, so it gives out no cookie: leave out --plain-cookie"
	}
	app.quiet, app.plain_cookie, app.origins, app.headers = o.quiet, o.plain_cookie, o.origins[:], headers[:]
	return serve(&app, address, port, proc(server: ^http.Server) {
		terminal.set_termination_handler(proc "contextless" (server: rawptr) -> bool {
			return http.shutdown_async((^http.Server)(server))
		}, server)
		fmt.printfln("http://%s", net.endpoint_to_string(server.endpoint))
		if server.tls_socket != {} {
			fmt.printfln("https://%s", net.endpoint_to_string(server.tls_endpoint))
		}
	}, https, o.token_keys)
}
