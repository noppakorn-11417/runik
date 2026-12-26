// Generated from contract.tsp. Do not edit: change contract.tsp and run ./generate.
package hello

import "../../runik"

Language_Id :: distinct runik.Id

// Ways to say hello. They stand in data/languages.json, and nobody writes them.
Language :: struct {
	id:   Language_Id,
	name: string,
	word: string,
}

Greeting :: struct {
	text: string,
	at:   runik.Time,
}

Total :: struct {
	sum:   i64,
	count: i32,
}

Too_Loud :: distinct runik.Failure(422)

// GET /hello
// Greets somebody, or the world. A name in capitals is too loud.
Hello_Greet :: #type proc(caps: ^Hello_Greet_Caps, input: Hello_Greet_Request) -> (Greeting, Hello_Greet_Error)
Hello_Greet_Caps :: struct {
	now: runik.Time,
}
Hello_Greet_Request :: struct {
	name: string `rule:"max=40" default:"world"`,
}
Hello_Greet_Error :: union {Too_Loud}

// GET /hello/languages
// The first ways to say hello, as many as asked for.
Hello_Languages :: #type proc(caps: ^Hello_Languages_Caps, input: Hello_Languages_Request) -> []Language
Hello_Languages_Caps :: struct {
	now:       runik.Time,
	languages: runik.Cap(Language, Language_Id, {.Read}, runik.No_Failure),
}
Hello_Languages_Request :: struct {
	limit: i32 `rule:"min=1 max=100" default:"100"`,
}

// POST /hello/sum
// Adds up what it is given.
Hello_Sum :: #type proc(caps: ^Hello_Sum_Caps, input: Hello_Sum_Request) -> Total
Hello_Sum_Caps :: struct {
	now: runik.Time,
}
Hello_Sum_Request :: struct {
	numbers: []i64 `rule:"max=100"`,
}

contract :: proc(app: ^runik.App) {
	runik.data(app, "languages", Language)
	runik.route(app, "GET /hello", Hello_Greet, hello_greet)
	runik.route(app, "GET /hello/languages", Hello_Languages, hello_languages)
	runik.route(app, "POST /hello/sum", Hello_Sum, hello_sum)
	when ODIN_OS != .Freestanding {
		runik.data_rows(app, Language, #load("data/languages.json", string))
		runik.web(app, "web", #load_directory("web"))
	}
}

main :: proc() {
	runik.run(contract)
}

// The sandbox starts here instead.
when ODIN_OS == .Freestanding {
	@(export)
	turn :: proc "c" () {
		runik.run(contract)
	}
}
