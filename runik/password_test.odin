#+build !freestanding
package runik

import "core:fmt"
import http "http"
import "core:log"
import "core:nbio"
import "core:slice"
import "core:strings"
import "core:sync"
import "core:testing"
import "core:thread"
import "core:time"

@(private = "file")
Wrong :: distinct Failure(401)
@(private = "file")
Look_Error :: union {
	Wrong,
}
@(private = "file")
Look_Caps :: struct {
	passwords: Passwords(Look_Error),
}
@(private = "file")
Pair :: struct {
	hash, text: string,
}
@(private = "file")
look :: proc(caps: ^Look_Caps, input: Pair) -> Look_Error {
	return fits(&caps.passwords, Password(input.hash), input.text, Wrong{"wrong"})
}
@(private = "file")
make_one :: proc(caps: ^Look_Caps, input: Pair) -> string {
	return string(hash(&caps.passwords, input.text))
}
@(private = "file")
Wait_Caps :: struct {
	passwords: Passwords(No_Failure),
	wait:      Wait,
}
// wait_and_make waits on both sides of a hash, and starts from nothing for each of the two.
@(private = "file")
wait_and_make :: proc(caps: ^Wait_Caps, input: Pair) -> string {
	wait(&caps.wait, MILLISECOND)
	first := hash(&caps.passwords, input.text)
	wait(&caps.wait, MILLISECOND)
	return fmt.aprintf("%s %s", first, hash(&caps.passwords, input.text))
}
@(private = "file")
contract_with_passwords :: proc(app: ^App) {
	route(app, "POST /look", type_of(look), look)
	route(app, "POST /make", type_of(make_one), make_one)
	route(app, "POST /wait", type_of(wait_and_make), wait_and_make)
}
@(private = "file")
asks_about :: proc(app: ^App, hash, text: string) -> Outcome {
	out, _ := call(app, "POST", "/look", fmt.aprintf(`{{"hash":%q,"text":%q}}`, hash, text))
	return out
}

@(private = "file")
fits_text :: proc(hash, text: string) -> (is_right, is_strange: bool) {
	one := Hashed{verb = .Fits, hash = hash, text = text}
	work_out(&one, context.allocator)
	return one.is_right, one.is_strange
}

// What the reference implementation of Argon2 has made fits its password. These are those of Argon2id in its src/test.c, at
// commit f57e61e, but for the one that takes 256 MB. So a table of another app can be taken over.
@(test)
hashes_of_the_reference_fit :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	for c in ([][2]string {
		{"$argon2id$v=19$m=65536,t=2,p=1$c29tZXNhbHQ$CTFhFdXPJO1aFaMaO6Mm5c8y7cJHAph8ArZWb2GRPPc", "password"},
		{"$argon2id$v=19$m=256,t=2,p=1$c29tZXNhbHQ$nf65EOgLrQMR/uIPnA4rEsF5h7TKyQwu9U1bMCHGi/4", "password"},
		{"$argon2id$v=19$m=256,t=2,p=2$c29tZXNhbHQ$bQk8UB/VmZZF4Oo79iDXuL5/0ttZwg2f/5U52iv1cDc", "password"},
		{"$argon2id$v=19$m=65536,t=1,p=1$c29tZXNhbHQ$9qWtwbpyPd3vm1rB1GThgPzZ3/ydHL92zKL+15XZypg", "password"},
		{"$argon2id$v=19$m=65536,t=4,p=1$c29tZXNhbHQ$kCXUjmjvc5XMqQedpMTsOv+zyJEf5PhtGiUghW9jFyw", "password"},
		{"$argon2id$v=19$m=65536,t=2,p=1$c29tZXNhbHQ$C4TWUs9rDEvq7w3+J4umqA32aWKB1+DSiRuBfYxFj94", "differentpassword"},
		{"$argon2id$v=19$m=65536,t=2,p=1$ZGlmZnNhbHQ$vfMrBczELrFdWP0ZsfhWsRPaHppYdP3MVEMIVlqoFBw", "password"},
	}) {
		is_right, is_strange := fits_text(c[0], c[1])
		testing.expectf(t, is_right && !is_strange, "%q does not fit %s", c[1], c[0])
		is_right, _ = fits_text(c[0], strings.concatenate({c[1], " "}))
		testing.expect(t, !is_right, "another password fits")
	}
}

@(test)
a_hash_fits_its_password_and_no_other :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	make_hash :: proc(text: string) -> string {
		one := Hashed{verb = .Hash, text = text}
		work_out(&one, context.allocator)
		return strings.clone(one.made)
	}
	for text in ([]string{"eggs", "", "ไข่ \"6\"\n", strings.repeat("e", 100_000)}) {
		first, second := make_hash(text), make_hash(text)
		testing.expect(t, first != second, "two hashes have the same salt")
		testing.expect(t, strings.has_prefix(first, "$argon2id$v=19$m=19456,t=2,p=1$") && len(first) == 97, first)
		for hash in ([]string{first, second}) {
			is_right, is_strange := fits_text(hash, text)
			testing.expect(t, is_right && !is_strange, hash)
			is_right, _ = fits_text(hash, strings.concatenate({text, "e"}))
			testing.expect(t, !is_right, "another password fits")
		}
	}
	// Whatever else stands in a table fits nothing, and nobody falls over it.
	good := make_hash("eggs")
	for strange in ([]string {
		"plain:eggs",
		"eggs",
		"$2y$10$abcdefghijklmnopqrstuv",
		"$argon2i$v=19$m=65536,t=2,p=1$c29tZXNhbHQ$wWKIMhR9lyDFvRz9YTZweHKfbftvj+qf+YFY4NeBbtA",
		strings.concatenate({"$argon2id$v=16$", good[len("$argon2id$v=19$"):]}),
		"$argon2id$v=19$m=7,t=2,p=1$c29tZXNhbHQ$CTFhFdXPJO1aFaMaO6Mm5c8y7cJHAph8ArZWb2GRPPc",
		"$argon2id$v=19$m=19456,t=0,p=1$c29tZXNhbHQ$CTFhFdXPJO1aFaMaO6Mm5c8y7cJHAph8ArZWb2GRPPc",
		"$argon2id$v=19$m=64,t=2,p=9$c29tZXNhbHQ$CTFhFdXPJO1aFaMaO6Mm5c8y7cJHAph8ArZWb2GRPPc",
		"$argon2id$v=19$m=262145,t=2,p=1$c29tZXNhbHQ$CTFhFdXPJO1aFaMaO6Mm5c8y7cJHAph8ArZWb2GRPPc", // 1 KB more than 256 MB
		"$argon2id$v=19$m=999999999,t=2,p=1$c29tZXNhbHQ$CTFhFdXPJO1aFaMaO6Mm5c8y7cJHAph8ArZWb2GRPPc",
		"$argon2id$v=19$m=19456,t=33,p=1$c29tZXNhbHQ$CTFhFdXPJO1aFaMaO6Mm5c8y7cJHAph8ArZWb2GRPPc",
		"$argon2id$v=19$m=99999999999999999999,t=2,p=1$c29tZXNhbHQ$CTFh",
		"$argon2id$v=19$m=,t=2,p=1$c29tZXNhbHQ$CTFhFdXPJO1aFaMaO6Mm5c8y7cJHAph8ArZWb2GRPPc",
		"$argon2id$v=19$m=19456,t=2,p=1$c29t$CTFhFdXPJO1aFaMaO6Mm5c8y7cJHAph8ArZWb2GRPPc",
		"$argon2id$v=19$m=19456,t=2,p=1$c29tZXNhbHQ$",
		"$argon2id$v=19$m=19456,t=2,p=1$c29tZXNhbHQ",
		"$argon2id$v=19$m=19456,t=2,p=1$c29t ZXNhbHQ$CTFhFdXPJO1aFaMaO6Mm5c8y7cJHAph8ArZWb2GRPPc",
		strings.concatenate({good, strings.repeat("A", 200)}),
		good[:len(good) - 30],
	}) {
		is_right, is_strange := fits_text(strange, "eggs")
		testing.expectf(t, !is_right && is_strange, "%s: %v %v", strange, is_right, is_strange)
	}
	// Nobody has this address: that is no fault of anybody.
	is_right, is_strange := fits_text("", "")
	testing.expect(t, !is_right && !is_strange)
}

// A client could tell from the time of an answer whether an address is there, when a hash that nobody has would be faster.
@(test)
nobody_learns_who_is_there :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	app: App
	testing.expect_value(t, open(&app, contract_with_passwords), "")
	defer close(&app)
	made, _ := call(&app, "POST", "/make", `{"hash":"","text":"eggs"}`)
	testing.expect_value(t, asks_about(&app, made.page, "eggs").status, 204)
	took: [2][5]time.Duration
	for i in 0 ..< 5 {
		for hash, j in ([]string{made.page, ""}) {
			since := time.tick_now()
			out := asks_about(&app, hash, "milk")
			took[j][i] = time.tick_since(since)
			testing.expect_value(t, out.response, `{"error":"wrong","message":"wrong"}`)
		}
	}
	slice.sort(took[0][:])
	slice.sort(took[1][:])
	testing.expectf(t, took[1][2] > took[0][2] / 2, "%v for a wrong password, and %v for an address that nobody has", took[0][2], took[1][2])
}

// The hash that a story has can be read, so an app that serves takes none of those. Its log says that there is one.
@(test)
only_a_story_has_plain_hashes :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	app: App
	testing.expect_value(t, open(&app, contract_with_passwords), "")
	defer close(&app)
	out := asks_about(&app, "plain:eggs", "eggs")
	testing.expect_value(t, out.status, 401)
	testing.expect_value(t, out.log, "warn runik: the hash of a password in the database is none that this app can read, so no password fits it\n")
	story := App{tries = true}
	testing.expect_value(t, open(&story, contract_with_passwords), "")
	defer close(&story)
	testing.expect_value(t, asks_about(&story, "plain:eggs", "eggs").status, 204)
	made, _ := call(&story, "POST", "/make", `{"hash":"","text":"eggs"}`)
	testing.expect_value(t, made.page, "plain:eggs")
}

// A handler that writes a row to the log with %v writes the hash that is in it too.
@(test)
a_hash_stays_out_of_the_log :: proc(t: ^testing.T) {
	// Not the memory of context.temp_allocator, because core:log gives back what it takes there.
	memory: Memory
	defer free_memory(&memory)
	context.allocator = allocator_of(&memory)
	app: App
	testing.expect_value(t, open(&app, proc(app: ^App) {
		tell :: proc(caps: ^Look_Caps, input: Pair) {
			log.infof("%v, %s\nand %s of %s", input, Password(input.hash), input.hash, input.text)
		}
		route(app, "POST /tell", type_of(tell), tell)
	}), "")
	defer close(&app)
	HASH :: "$argon2id$v=19$m=65536,t=2,p=1$c29tZXNhbHQ$CTFhFdXPJO1aFaMaO6Mm5c8y7cJHAph8ArZWb2GRPPc"
	for c in ([][2]string {
		{HASH, `Pair{hash = "$argon2id$...", text = "eggs"}, $argon2id$...\nand $argon2id$... of eggs`},
		{HASH[:30], `Pair{hash = "$argon2id$...", text = "eggs"}, $argon2id$...\nand $argon2id$... of eggs`},
		{"$argon2id", `Pair{hash = "$argon2id", text = "eggs"}, $argon2id\nand $argon2id of eggs`},
		{"", `Pair{hash = "", text = "eggs"}, \nand  of eggs`},
	}) {
		out, _ := call(&app, "POST", "/tell", fmt.aprintf(`{{"hash":%q,"text":"eggs"}}`, c[0]))
		_, _, said := strings.partition(out.log, ": ")
		testing.expect_value(t, said, strings.concatenate({c[1], "\n"}))
	}
}

// A turn that starts from nothing has let its time pass already, and does not wait for it again.
@(test)
a_turn_waits_once :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	app: App
	testing.expect_value(t, open(&app, contract_with_passwords), "")
	defer close(&app)
	nbio.ensure_thread_event_loop()
	turn := Turn {
		app    = &app,
		route  = &app.routes[2],
		now    = 1,
		input  = &Pair{text = "eggs"},
		memory = context.allocator,
	}
	play(&turn)
	testing.expect(t, turn.out.status == 200 && strings.count(turn.out.page, "$argon2id$") == 2, turn.out.fault)
	testing.expect_value(t, turn.waits, 2)
	testing.expect_value(t, len(turn.hashed), 2)
}

// When the line for a hash is too long, whoever comes hears that at once, and the others get their answer.
@(test)
a_long_line_for_hashes_is_said_at_once :: proc(t: ^testing.T) {
	Shared :: struct {
		app:             App,
		wrong, too_late: int,
	}
	shared: Shared
	testing.expect_value(t, open(&shared.app, contract_with_passwords), "")
	defer close(&shared.app)
	shared.app.hasher.pace = time.Hour // as if one took so long
	threads: [12]^thread.Thread
	for &worker in threads {
		worker = thread.create_and_start_with_poly_data(&shared, proc(shared: ^Shared) {
			nbio.ensure_thread_event_loop()
			context.allocator = context.temp_allocator
			switch asks_about(&shared.app, "", "eggs").status {
			case 401:
				sync.atomic_add(&shared.wrong, 1)
			case 503:
				sync.atomic_add(&shared.too_late, 1)
			}
			free_all(context.temp_allocator)
		})
	}
	for worker in threads {
		thread.join(worker)
		thread.destroy(worker)
	}
	testing.expect(t, shared.wrong >= HASH_THREADS && shared.too_late > 0 && shared.wrong + shared.too_late == len(threads), fmt.tprint(shared.wrong, shared.too_late))
	// The log says why, once for all of them.
	said := shared.app.hasher.full
	testing.expect(t, said.at != 0 && said.more == shared.too_late - 1, fmt.tprint(said, shared.too_late))
}

// Over HTTP, with a handler in this program: its thread waits, and the one of the server does not.
@(test)
a_hash_keeps_no_client_waiting :: proc(t: ^testing.T) {
	Running :: struct {
		app:     App,
		server:  ^http.Server,
		is_open: sync.Sema,
	}
	@(static) running: Running
	testing.expect_value(t, open(&running.app, proc(app: ^App) {
		contract_with_passwords(app)
		route(app, "GET /door", type_of(open_door), open_door)
	}), "")
	running.app.quiet, running.app.threads = true, 1
	server := thread.create_and_start(proc() {
		problem := serve(&running.app, nil, 0, proc(server: ^http.Server) {
			running.server = server
			sync.post(&running.is_open)
		})
		fmt.assertf(problem == "", "%s", problem)
	})
	sync.wait(&running.is_open)
	port := running.server.endpoint.port
	Slow :: struct {
		port:    int,
		is_over: bool,
		answer:  string,
	}
	slow := Slow{port = port}
	client := thread.create_and_start_with_poly_data(&slow, proc(slow: ^Slow) {
		answer := exchange(slow.port, "POST /look HTTP/1.1\r\nHost: x\r\nConnection: close\r\nContent-Length: 22\r\n\r\n{\"hash\":\"\",\"text\":\"a\"}")
		slow.answer = "401" if strings.has_prefix(answer, "HTTP/1.1 401") else "another"
		sync.atomic_store(&slow.is_over, true)
	})
	meanwhile := 0
	for !sync.atomic_load(&slow.is_over) {
		testing.expect(t, strings.has_suffix(ask_on(port, "GET /door"), "come in"))
		meanwhile += int(!sync.atomic_load(&slow.is_over))
	}
	testing.expect(t, meanwhile > 2, "nobody else got an answer while it waited")
	testing.expect_value(t, slow.answer, "401")
	thread.join(client)
	thread.destroy(client)
	http.shutdown_async(running.server)
	thread.join(server)
	thread.destroy(server)
	close(&running.app)
}

@(private = "file")
open_door :: proc(caps: ^Everything) -> string {
	return "come in"
}
@(private = "file")
Everything :: struct {
	now: Time,
}

@(test)
a_hash_stays_in_its_table :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	Row :: struct {
		id:       Id,
		password: Password,
	}
	Many :: struct {
		rows: []Row,
	}
	Asks :: struct {
		password: Password,
	}
	shows :: proc(caps: ^Everything) -> Many {return {}}
	takes :: proc(caps: ^Everything, input: Asks) {}
	gives :: proc(caps: ^Everything) -> Password {return ""}
	for c in ([]struct {
			contract: proc(app: ^App),
			problem:  string,
		} {
			{proc(app: ^App) {route(app, "GET /all", type_of(shows), shows)}, "GET /all: Many: rows: password: the hash of a password stays in its table"},
			{proc(app: ^App) {route(app, "POST /one", type_of(takes), takes)}, "POST /one: Asks: password: the hash of a password stays in its table"},
			{proc(app: ^App) {route(app, "GET /one", type_of(gives), gives)}, "GET /one: Password: the hash of a password stays in its table"},
			{proc(app: ^App) {step(app, "step one", type_of(gives), gives)}, "step one: Password: the hash of a password stays in its table"},
			{proc(app: ^App) {token(app, Asks, "1d")}, "Asks.password: a field of a token is one number, text, bool, enum or time"},
		}) {
		app: App
		problem := open(&app, c.contract)
		testing.expectf(t, strings.has_suffix(problem, c.problem), "expected %q, got %q", c.problem, problem)
	}
}
