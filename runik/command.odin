#+build !freestanding
package runik

import "core:fmt"
import http "http"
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
  serve [port ...]      answer HTTP/1.1 and cleartext HTTP/2 (prior knowledge) on 127.0.0.1 (default port
                        8080). Extra ports listen on the same address with the same threads and handlers. An
                        app with tables keeps its rows in the database that DATABASE_URL names. The handlers
                        run in the sandbox, so this program has to have their module inside, as ./release
                        builds it
    --address <address> answer on another address of this machine, such as 0.0.0.0 in a container or ::1.
                        The app asks nobody who they are: whatever can reach the address can use it
    --data <folder>     read the rows of @data from <folder>/<name>.json, and not from inside the program
    --https <port>      answer HTTPS (HTTP/2 via ALPN when libnghttp2 is present, HTTP/3 over UDP when
                        libngtcp2, libnghttp3 and OpenSSL 3.5+ are present, and HTTP/1.1) on this port
                        as well, on the same address and with the same handlers. May be given more than once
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
	o: Options
	extra_ports_buf, extra_https_buf: [dynamic]string
	defer delete(extra_ports_buf)
	defer delete(extra_https_buf)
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
			if o.https == "" {
				o.https = rest[i + 1]
			} else {
				append(&extra_https_buf, rest[i + 1])
			}
			i += 1
		case rest[i] == "--certificate" && i + 1 < len(rest):
			o.certificate = rest[i + 1]
			i += 1
		case rest[i] == "--key" && i + 1 < len(rest):
			o.key = rest[i + 1]
			i += 1
		case o.argument == "":
			o.argument = rest[i]
		case name == "serve" && !strings.has_prefix(rest[i], "-"):
			append(&extra_ports_buf, rest[i])
		}
	}
	o.extra_ports = extra_ports_buf[:]
	o.extra_https = extra_https_buf[:]
	argument := o.argument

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
		problem = serve_command(contract, o)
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
	extra_ports: []string,
	address:     string,
	data:        string,
	record:      string,
	memory:      string,
	https:       string, // its first port
	extra_https: []string,
	certificate: string,
	key:         string,
	native:      bool,
	quiet:       bool,
	compress:    bool,
	no_database: bool,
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
	extra_ports := make([dynamic]int, 0, len(o.extra_ports))
	defer delete(extra_ports)
	for raw in o.extra_ports {
		p, ok := strconv.parse_int(raw)
		if !ok {
			return fmt.aprintf("%q is not a port", raw)
		}
		if p != 0 && (p == port || _has_port(extra_ports[:], p)) {
			return fmt.aprintf("port %d is given twice", p)
		}
		append(&extra_ports, p)
	}
	https: Https
	extra_https := make([dynamic]int, 0, len(o.extra_https))
	defer delete(extra_https)
	if o.https == "" {
		if o.certificate != "" || o.key != "" {
			return "--certificate and --key are for --https <port>, which is missing"
		}
	} else {
		https_port, is_port := strconv.parse_int(o.https)
		if !is_port {
			return fmt.aprintf("%q is not a port", o.https)
		}
		if https_port != 0 && (https_port == port || _has_port(extra_ports[:], https_port)) {
			return fmt.aprintf("HTTP and HTTPS cannot both be on port %d", https_port)
		}
		for raw in o.extra_https {
			p, ok := strconv.parse_int(raw)
			if !ok {
				return fmt.aprintf("%q is not a port", raw)
			}
			if p != 0 && (p == port || _has_port(extra_ports[:], p)) {
				return fmt.aprintf("HTTP and HTTPS cannot both be on port %d", p)
			}
			if p != 0 && (p == https_port || _has_port(extra_https[:], p)) {
				return fmt.aprintf("port %d is given twice", p)
			}
			append(&extra_https, p)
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
		https = {port = https_port, certificate = o.certificate, key = o.key, extra_ports = extra_https[:]}
	}
	if 1 + len(extra_ports) + (1 if o.https != "" else 0) + len(extra_https) > http.MAX_LISTENERS {
		return fmt.aprintf("at most %d ports may be listened on at once", http.MAX_LISTENERS)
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
	case o.record != "" && o.no_database:
		return "--record starts from rows, which --no-database does without: leave out one of them"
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
	app.quiet = o.quiet
	return serve(&app, address, port, proc(server: ^http.Server) {
		terminal.set_termination_handler(proc "contextless" (server: rawptr) -> bool {
			return http.shutdown_async((^http.Server)(server))
		}, server)
		for l in 0 ..< server.listener_count {
			scheme := "https" if server.listeners[l].is_tls else "http"
			fmt.printfln("%s://%s", scheme, net.endpoint_to_string(server.listeners[l].endpoint))
		}
	}, https, extra_ports[:])
}

@(private="file")
_has_port :: proc(ports: []int, target: int) -> bool {
	for p in ports {
		if p == target {
			return true
		}
	}
	return false
}
