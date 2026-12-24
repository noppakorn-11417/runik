#+build !freestanding
package sandbox_test

import "../../hetianxia"
import "../wasmtime"
import "base:runtime"
import "core:fmt"
import "core:strings"
import "core:sync"
import "core:testing"
import "core:thread"

// Run with ./check, which builds this package as a module first.
HANDLERS :: #load(hetianxia.MODULE)

@(private = "file")
expect_open :: proc(t: ^testing.T, app: ^hetianxia.App, loc := #caller_location) {
	testing.expect_value(t, hetianxia.open(app, contract, module = HANDLERS), "", loc)
}

@(private = "file")
ask :: proc(app: ^hetianxia.App, way: Way, number := 5) -> hetianxia.Outcome {
	out, _ := hetianxia.call(app, "POST", "/wrong", fmt.tprintf(`{{"way":"%v","number":%d}}`, way, number))
	return out
}

@(private = "file")
rows :: proc(app: ^hetianxia.App) -> int {
	out, _ := hetianxia.call(app, "GET", "/things", "")
	return strings.count(out.response, "written first") if out.status == 200 else -1
}

// Whatever a handler does, the client gets a 500, what it wrote is gone, and the next request is fine.
@(test)
a_handler_fails_alone :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	app: hetianxia.App
	expect_open(t, &app)
	defer hetianxia.close(&app)

	cases := []struct {
		way:   Way,
		fault: string,
	} {
		{.index, "go_wrong: Bounds check failed: 5 is out of range 0..<1, at "},
		{.unwrap, "go_wrong: "},
		{.divide, "go_wrong: it divides by zero, in sandbox_test::go_wrong"},
		{.loop, "go_wrong: it does too much: a loop in it does not end, or it goes through far too many rows, in sandbox_test::go_wrong"},
		{.find_forever, "go_wrong: it asks more than 1000 questions"},
		{.recurse, "go_wrong: it calls itself too many times"},
		{.grow, "go_wrong: it needs more than 16 MB of memory, at "},
		{.write_forever, "go_wrong: it asks more than 1000 questions"},
		{.huge_answer, "go_wrong: it writes and returns more than 16 MB"},
		{.dangling, "go_wrong: the response holds a slice of the handler's own stack"},
		{.no_such_row, "go_wrong: things: it updated row 999, which is not there"},
		{.not_a_number, "go_wrong: the response holds something that could not be read back"},
		{.no_name, "go_wrong: a row of things holds something that could not be read back"},
		{.half_a_letter, "go_wrong: a row of things holds something that could not be read back"},
		{.zero_in_text, "go_wrong: the response holds something that could not be read back"},
	}
	for c, i in cases {
		testing.expect_value(t, ask(&app, .none).status, 200)
		out := ask(&app, c.way)
		testing.expectf(t, out.status == 500 && strings.has_prefix(out.fault, c.fault), "%v: %d %s", c.way, out.status, out.fault)
		testing.expect_value(t, out.response, `{"error":"fault","message":"the handler failed"}`)
		testing.expect_value(t, out.writes, "")
		testing.expect_value(t, rows(&app), i + 1)
	}
}

@(test)
nothing_is_remembered :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	app: hetianxia.App
	expect_open(t, &app)
	defer hetianxia.close(&app)
	for _ in 0 ..< 3 {
		testing.expect_value(t, ask(&app, .remember).status, 200)
	}
}

// A turn runs in the memory of the one before. It cannot tell.
@(test)
memory_is_new_for_every_turn :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	app: hetianxia.App
	expect_open(t, &app)
	defer hetianxia.close(&app)
	for size in ([]int{1, 5_000, 60_000, 500_000, 1_100_000, 4_000_000}) {
		for _ in 0 ..< 3 {
			testing.expect_value(t, ask(&app, .litter, size).status, 200)
			out := ask(&app, .look, size)
			testing.expectf(t, out.status == 200 && strings.contains(out.response, `"size":0.0`), "%d bytes: %s", size, out.response)
			ask(&app, .index)
		}
	}
}

@(test)
a_turn_tells_how_close_it_came :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	app: hetianxia.App
	expect_open(t, &app)
	defer hetianxia.close(&app)
	little, much, loop := ask(&app, .none), ask(&app, .much), ask(&app, .loop)
	testing.expectf(t, little.status == 200 && little.strain < 10, "%v", little)
	testing.expectf(t, much.status == 200 && much.strain > 50 && much.strain < 80, "%v", much)
	testing.expectf(t, loop.status == 500 && loop.strain == 100, "%v", loop)
}

@(test)
others_go_on_meanwhile :: proc(t: ^testing.T) {
	Client :: struct {
		app:   ^hetianxia.App,
		ways:  []Way,
		wrong: int,
	}
	app: hetianxia.App
	context.allocator = runtime.heap_allocator()
	expect_open(t, &app)
	defer hetianxia.close(&app)

	clients := [8]Client{}
	threads: [8]^thread.Thread
	for &client, i in clients {
		client = {&app, {.none, .remember} if i % 2 == 0 else {.index, .recurse, .grow, .divide}, 0}
		threads[i] = thread.create_and_start_with_data(&client, proc(data: rawptr) {
			client := (^Client)(data)
			for i in 0 ..< 40 {
				arena: runtime.Arena
				defer runtime.arena_destroy(&arena)
				context.allocator = runtime.arena_allocator(&arena)
				context.temp_allocator = context.allocator
				way := client.ways[i % len(client.ways)]
				want := 200 if way == .none || way == .remember else 500
				if ask(client.app, way).status != want || rows(client.app) < 0 {
					sync.atomic_add(&client.wrong, 1)
				}
			}
		})
	}
	for client, i in threads {
		thread.join(client)
		thread.destroy(client)
		testing.expect_value(t, clients[i].wrong, 0)
	}
	context.allocator = context.temp_allocator
	testing.expect_value(t, rows(&app), 4 * 40)
}

@(test)
every_word_says_the_same_in_the_sandbox :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	vocabulary, source := #load("../../vocabulary.txt", string), #load("words.odin", string)
	for line in strings.split_lines_iterator(&vocabulary) {
		if _, _, word := strings.partition(line, "core:"); word != "" {
			word = word[strings.last_index_byte(word, '/') + 1:]
			testing.expectf(t, strings.contains(source, fmt.tprintf("%s(", word)), "words.odin does not use %s", word)
		}
	}

	native, inside: hetianxia.App
	testing.expect_value(t, hetianxia.open(&native, contract), "")
	defer hetianxia.close(&native)
	expect_open(t, &inside)
	defer hetianxia.close(&inside)
	bodies := []string {
		`{"text":"","part":"a","reals":[],"ints":[],"small":0}`,
		`{"text":" Six EGGS and six eggs\n","part":"egg","reals":[0,-0.0,1,2.5,-2.5,3.5,0.1,1e21,1e-7,123456789.123],"ints":[7,-3,7,0,42,9223372036854775807,-9223372036854775808],"small":0.1}`,
		`{"text":"ซื้อไข่ ๖ ฟอง ซื้อนม","part":"ซื้อ","reals":[1.7976931348623157e308,5e-324,2.2250738585072014e-308,0.30000000000000004],"ints":[10,1,21,11,2,12],"small":3.4028234663852886e38}`,
		`{"text":"3.14159","part":"3","reals":[3.141592653589793],"ints":[1],"small":1e-45}`,
		`{"text":"-42","part":"-42","reals":[9007199254740993,4503599627370497.5],"ints":[-1,-2,-3],"small":16777217}`,
		`{"text":"ÀÉÎ straße İI ﬀ 🥚🥚","part":"🥚","reals":[1e300,-1e300,1e22,1e23],"ints":[100,99,98],"small":-7.5}`,
	}
	for body in bodies {
		here, _ := hetianxia.call(&native, "POST", "/words", body)
		there, _ := hetianxia.call(&inside, "POST", "/words", body)
		testing.expect_value(t, here.status, 200)
		// The time is that of each call.
		if a, b := without_time(here.response), without_time(there.response); a != b {
			testing.expectf(t, false, "%s\n  here     %s\n  sandbox  %s %s", body, a, b, there.fault)
		}
	}
}

@(private = "file")
without_time :: proc(text: string) -> string {
	b := strings.builder_make()
	for word in strings.split(text, " ") {
		is_time := len(word) == 16 && strings.trim_left(word, "0123456789") == ""
		fmt.sbprintf(&b, "%s ", "time" if is_time else word)
	}
	return strings.to_string(b)
}

@(default_calling_convention = "c", link_prefix = "wasmtime_")
foreign _ {
	wat2wasm :: proc(text: [^]byte, size: uint, out: ^wasmtime.Bytes) -> ^wasmtime.Error ---
}

// The handlers of an app cannot do any of this, because the compiler checked them. The host does not count
// on that. These modules are written by hand, and each one breaks a rule.
@(test)
a_module_is_not_trusted :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator

	// A question at 0: verb, table, id, field, limit, newest, value, used. A Finish at 256: data, failure,
	// message (address and length), frames, used. The verbs count from 0 in the order of question.odin.
	IMPORTS :: `(import "hetianxia" "ask" (func $ask (param i32) (result i64))) (import "hetianxia" "take" (func $take (param i32)))`
	STACK :: `(global (export "__stack_pointer") (mut i32) (i32.const 0))`
	MODULE :: `(module %s (memory (export "memory") 1) ` + STACK + `
		(func $put (param $at i32) (param $value i64) (i64.store (local.get $at) (local.get $value)))
		(func $ask_for (param $verb i64) (param $table i64) (param $value i64)
			(call $put (i32.const 0) (local.get $verb)) (call $put (i32.const 8) (local.get $table))
			(call $put (i32.const 48) (local.get $value)) (call $put (i32.const 56) (i64.const 65536)) (drop (call $ask (i32.const 0))))
		(func (export "turn")
			(call $ask_for (i64.const 5) (i64.const 0) (i64.const 0)) (call $take (i32.const 128))
			(if (i64.eq (i64.load (i32.const 128)) (i64.const -1))
				(then (call $ask_for (i64.const 9) (i64.const 0) (i64.const %d)) (return)))
			%s))`

	cases := []struct {
		turn, fault: string,
	} {
		{``, "list: it ended without an answer"},
		{`unreachable`, "list: "},
		{`(drop (call $ask (i32.const 65530)))`, "list: it points outside its memory"},
		{`(drop (call $ask (i32.const -8)))`, "list: it points outside its memory"},
		{`(call $ask_for (i64.const 77) (i64.const 0) (i64.const 0))`, "list: it asks a question that does not exist"},
		{`(call $ask_for (i64.const -1) (i64.const 0) (i64.const 0))`, "list: it asks a question that does not exist"},
		// GET /things may only read things, which is table 0.
		{`(call $ask_for (i64.const 4) (i64.const 0) (i64.const 0))`, "list: it asks to Drop table 0"},
		{`(call $ask_for (i64.const 2) (i64.const 0) (i64.const 512))`, "list: it asks to Create table 0"},
		{`(call $ask_for (i64.const 0) (i64.const 1) (i64.const 0))`, "list: it asks to Read table 1"},
		{`(call $ask_for (i64.const 0) (i64.const -1) (i64.const 0))`, "list: it asks to Read table -1"},
		{`(call $put (i32.const 24) (i64.const 99)) (call $ask_for (i64.const 1) (i64.const 0) (i64.const 0))`, "list: it looks for a field that does not exist"},
		{`(call $put (i32.const 24) (i64.const 1)) (call $put (i32.const 512) (i64.const 60000)) (call $put (i32.const 520) (i64.const 9000)) (call $ask_for (i64.const 1) (i64.const 0) (i64.const 512))`, "list: it points outside its memory"},
		// The answer to Start is 16 bytes. It has to fit, on an address a number can have.
		{`(call $ask_for (i64.const 5) (i64.const 0) (i64.const 0)) (call $take (i32.const 65528))`, "list: it wants the answer where there is no room for it"},
		{`(call $ask_for (i64.const 5) (i64.const 0) (i64.const 0)) (call $take (i32.const 129))`, "list: it wants the answer where there is no room for it"},
		{`(call $take (i32.const 128))`, "list: it takes an answer that is not there"},
		{`(call $ask_for (i64.const 0) (i64.const 0) (i64.const 0)) (call $take (i32.const 128))`, "list: it takes an answer that is not there"},
		{`(call $put (i32.const 264) (i64.const 1)) (call $ask_for (i64.const 7) (i64.const 0) (i64.const 256))`, "list: it failed in a way the contract does not have"},
		{`(call $put (i32.const 264) (i64.const -1)) (call $ask_for (i64.const 7) (i64.const 0) (i64.const 256))`, "list: it failed in a way the contract does not have"},
		// Lists of things that are longer than the memory, shorter than nothing, and longer than any memory.
		{`(call $put (i32.const 256) (i64.const 512)) (call $put (i32.const 520) (i64.const 9000)) (call $ask_for (i64.const 7) (i64.const 0) (i64.const 256))`, "list: it points outside its memory"},
		{`(call $put (i32.const 256) (i64.const 512)) (call $put (i32.const 520) (i64.const -1)) (call $ask_for (i64.const 7) (i64.const 0) (i64.const 256))`, "list: it points outside its memory"},
		{`(call $put (i32.const 256) (i64.const 512)) (call $put (i32.const 520) (i64.const 0x7fffffffffffffff)) (call $ask_for (i64.const 7) (i64.const 0) (i64.const 256))`, "list: it points outside its memory"},
		// One thing whose size, a Maybe, is neither there nor missing.
		{`(call $put (i32.const 256) (i64.const 512)) (call $put (i32.const 512) (i64.const 1024)) (call $put (i32.const 520) (i64.const 1)) (call $put (i32.const 1072) (i64.const 7)) (call $ask_for (i64.const 7) (i64.const 0) (i64.const 256))`, "list: it has a value that is neither there nor missing"},
		{`(call $ask_for (i64.const 7) (i64.const 0) (i64.const 256)) (call $ask_for (i64.const 7) (i64.const 0) (i64.const 256))`, "list: "},
	}
	print: u64
	{
		app: hetianxia.App
		expect_open(t, &app)
		defer hetianxia.close(&app)
		print = app.fingerprint
	}
	for c in cases {
		app: hetianxia.App
		module := assemble(t, fmt.aprintf(MODULE, IMPORTS, i64(print), c.turn))
		testing.expect_value(t, hetianxia.open(&app, contract, module = module), "")
		out, _ := hetianxia.call(&app, "GET", "/things", "")
		testing.expectf(t, out.status == 500 && strings.has_prefix(out.fault, c.fault), "%s\n  gave %d %s", c.turn, out.status, out.fault)
		hetianxia.close(&app)
	}

	// The last case finished once in good order: an empty list. A single time is an answer.
	{
		app: hetianxia.App
		module := assemble(t, fmt.aprintf(MODULE, IMPORTS, i64(print), `(call $put (i32.const 256) (i64.const 512)) (call $put (i32.const 296) (i64.const 65536)) (call $ask_for (i64.const 7) (i64.const 0) (i64.const 256))`))
		testing.expect_value(t, hetianxia.open(&app, contract, module = module), "")
		out, _ := hetianxia.call(&app, "GET", "/things", "")
		testing.expect_value(t, out.response, "[]")
		hetianxia.close(&app)
	}

	unusable := []struct {
		module, problem: string,
	} {
		{fmt.aprintf(MODULE, IMPORTS, i64(print + 1), ""), "the module in this program was built from another contract"},
		{fmt.aprintf(MODULE, IMPORTS + ` (import "hetianxia" "open_file" (func $more))`, i64(print), ""), "unknown import"},
		{fmt.aprintf(MODULE, IMPORTS + ` (import "wasi_snapshot_preview1" "clock_time_get" (func $more))`, i64(print), ""), "unknown import"},
		{`(module (memory (export "memory") 1))`, "the sandbox does not start: the module does not export the procedure turn"},
		{`(module (func (export "turn")))`, "the sandbox does not start: the module does not export its memory"},
		{`(module (memory (export "memory") 1) (func (export "turn")))`, "the sandbox does not start: the module does not export the pointer of its stack"},
		{`(module (memory (export "memory") 1) ` + STACK + ` (func (export "turn")))`, "the sandbox does not start: it ended without an answer"},
		{`(module (memory (export "memory") 1) ` + STACK + ` (func (export "turn") (param i64)))`, "the sandbox does not start: expected 1 arguments, got 0"},
		{`(module (memory (export "memory") 1) ` + STACK + ` (func (export "turn") (result i64) (i64.const 0)))`, "the sandbox does not start: expected 1 results, got 0"},
		{`(module (memory (export "memory") 1) ` + STACK + ` (func (export "turn") (loop (br 0))))`, "the sandbox does not start: it does too much"},
		{`(module (memory (export "memory") 300) (func (export "turn")))`, "module memory does not fit"},
	}
	for c in unusable {
		app: hetianxia.App
		problem := hetianxia.open(&app, contract, module = assemble(t, c.module))
		testing.expectf(t, strings.has_prefix(problem, c.problem), "%s\n  gave %s", c.module, problem)
		hetianxia.close(&app)
	}

	app: hetianxia.App
	testing.expect(t, hetianxia.open(&app, contract, module = {1, 2, 3}) != "")
	hetianxia.close(&app)
}

@(private = "file")
assemble :: proc(t: ^testing.T, text: string) -> []byte {
	bytes: wasmtime.Bytes
	if error := wat2wasm(raw_data(text), len(text), &bytes); error != nil {
		message: wasmtime.Bytes
		wasmtime.error_message(error, &message)
		testing.expectf(t, false, "%s\n%s", string(message.data[:message.size]), text)
	}
	return bytes.data[:bytes.size]
}
