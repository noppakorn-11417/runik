// Generated from contract.tsp. Do not edit: change contract.tsp and run ./generate.
package hello

import "../hetianxia"

Greeting :: struct {
	text: string,
	at:   hetianxia.Time,
}

Total :: struct {
	sum:   i64,
	count: i32,
}

Too_Loud :: distinct hetianxia.Failure(422)

// GET /hello
// Greets somebody, or the world. A name in capitals is too loud.
Hello_Greet :: #type proc(caps: ^Hello_Greet_Caps, input: Hello_Greet_Request) -> (Greeting, Hello_Greet_Error)
Hello_Greet_Caps :: struct {
	now: hetianxia.Time,
}
Hello_Greet_Request :: struct {
	name: string `rule:"max=40" default:"world"`,
}
Hello_Greet_Error :: union {Too_Loud}

// POST /hello/sum
// Adds up what it is given.
Hello_Sum :: #type proc(caps: ^Hello_Sum_Caps, input: Hello_Sum_Request) -> Total
Hello_Sum_Caps :: struct {
	now: hetianxia.Time,
}
Hello_Sum_Request :: struct {
	numbers: []i64 `rule:"max=100"`,
}

contract :: proc(app: ^hetianxia.App) {
	hetianxia.route(app, "GET /hello", Hello_Greet, hello_greet)
	hetianxia.route(app, "POST /hello/sum", Hello_Sum, hello_sum)
}

main :: proc() {
	hetianxia.run(contract)
}

// The sandbox starts here instead.
when ODIN_OS == .Freestanding {
	@(export)
	turn :: proc "c" () {
		hetianxia.run(contract)
	}
}
