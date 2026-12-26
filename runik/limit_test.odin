#+build !freestanding
package runik

import "base:runtime"
import "core:fmt"
import http "http"
import "core:strings"
import "core:sync"
import "core:testing"
import "core:thread"
import "core:time"

@(private = "file")
Try :: struct {
	email: string,
	number: i64,
	note:  Maybe(string),
}
@(private = "file")
Caps :: struct {
	now: Time,
}
@(private = "file")
try :: proc(caps: ^Caps, input: Try) -> string {
	return input.email
}
@(private = "file")
look :: proc(caps: ^Caps) -> string {
	return "looked"
}

@(private = "file")
limit_on :: proc(field: string, times: int, window: time.Duration) -> Limit {
	fields := runtime.type_info_base(type_info_of(Try)).variant.(^runtime.Type_Info_Struct)
	i := field_named(fields, field)
	return {times = times, window = window, at = fields.offsets[i], type = fields.types[i], counters = make([]u64, COUNTERS, context.temp_allocator)}
}

// The eleventh in a minute is one too many, and one after that minute is not.
@(test)
the_eleventh_in_a_minute_is_too_many :: proc(t: ^testing.T) {
	limit := limit_on("email", 10, time.Minute)
	ask :: proc(l: ^Limit, email: string, at: time.Duration) -> int {
		input := Try{email = email}
		seconds, is_over := one_too_many(l, &input, at)
		return seconds if is_over else 0
	}
	START :: 5 * time.Second
	for i in 0 ..< 10 {
		testing.expect_value(t, ask(&limit, "ann@example.com", START + time.Duration(i) * time.Second), 0)
	}
	testing.expect_value(t, ask(&limit, "ann@example.com", START + 10 * time.Second), 50)
	testing.expect_value(t, ask(&limit, "ANN@Example.com", START + 10 * time.Second), 50) // the same one
	testing.expect_value(t, ask(&limit, "anna@example.com", START + 10 * time.Second), 0) // and another one
	testing.expect_value(t, ask(&limit, "", START + 10 * time.Second), 0)
	testing.expect_value(t, ask(&limit, "ann@example.com", START + 59_999 * time.Millisecond), 1)
	for i in 0 ..< 10 { // whoever was refused did not make it longer
		testing.expect_value(t, ask(&limit, "ann@example.com", START + time.Minute + time.Duration(i) * time.Second), 0)
	}
	testing.expect_value(t, ask(&limit, "ann@example.com", START + time.Minute + 10 * time.Second), 50)

	// A long text counts to its end, and a number by its value.
	long := strings.repeat("e", 1000, context.temp_allocator)
	limit = limit_on("email", 1, time.Hour)
	testing.expect_value(t, ask(&limit, long, 0), 0)
	testing.expect_value(t, ask(&limit, long, 0), 3600)
	testing.expect_value(t, ask(&limit, long[:999], 0), 0)
	limit = limit_on("number", 1, time.Hour)
	for number, i in ([]i64{7, -7, 7}) {
		input := Try{number = number}
		_, is_over := one_too_many(&limit, &input, 0)
		testing.expect_value(t, is_over, i == 2)
	}
}

// Whoever knew which addresses share a counter could keep somebody out with another address. So each time that an app
// opens, and for each operation, a key that nobody knows picks the counter.
@(test)
nobody_knows_who_shares_a_counter :: proc(t: ^testing.T) {
	keys: [4]type_of(Limit{}.key)
	for i in 0 ..< 2 {
		app: App
		testing.expect_value(t, open(&app, proc(app: ^App) {
			route(app, "POST /try", type_of(try), try, at_most = {1, "1h", "email"})
			route(app, "POST /again", type_of(try), try, at_most = {1, "1h", "email"})
		}), "")
		keys[2 * i], keys[2 * i + 1] = app.routes[0].limit.key, app.routes[1].limit.key
		close(&app)
	}
	for key, i in keys {
		testing.expect(t, key != {}, "anybody knows this key")
		for other in keys[:i] {
			testing.expect(t, key != other, "two keys are the same")
		}
	}
}

// Many threads count together, and none of them is lost.
@(test)
threads_count_together :: proc(t: ^testing.T) {
	Shared :: struct {
		limit:  Limit,
		passed: int,
	}
	shared := Shared{limit = limit_on("email", 1000, time.Minute)}
	threads: [8]^thread.Thread
	for &worker in threads {
		worker = thread.create_and_start_with_poly_data(&shared, proc(shared: ^Shared) {
			for _ in 0 ..< 1000 {
				input := Try{email = "ann"}
				if _, is_over := one_too_many(&shared.limit, &input, 0); !is_over {
					sync.atomic_add(&shared.passed, 1)
				}
			}
		})
	}
	for worker in threads {
		thread.join(worker)
		thread.destroy(worker)
	}
	testing.expect_value(t, shared.passed, 1000)
}

// Over HTTP one too many hears when to come back, before its handler runs. What does not fit the contract does not count.
@(test)
one_too_many_gets_a_429 :: proc(t: ^testing.T) {
	Running :: struct {
		app:     App,
		server:  ^http.Server,
		is_open: sync.Sema,
	}
	@(static) running: Running
	testing.expect_value(t, open(&running.app, proc(app: ^App) {
		route(app, "POST /try", type_of(try), try, at_most = {2, "1h", "email"})
		route(app, "GET /look", type_of(look), look)
	}), "")
	running.app.quiet = true
	server := thread.create_and_start(proc() {
		problem := serve(&running.app, nil, 0, proc(server: ^http.Server) {
			running.server = server
			sync.post(&running.is_open)
		})
		fmt.assertf(problem == "", "%s", problem)
	})
	sync.wait(&running.is_open)
	port := running.server.endpoint.port
	post :: proc(port: int, email: string, more := "") -> string {
		body := fmt.tprintf(`{{"email":"%s","number":1%s}}`, email, more)
		return exchange(port, fmt.tprintf("POST /try HTTP/1.1\r\nHost: x\r\nConnection: close\r\nContent-Length: %d\r\n\r\n%s", len(body), body))
	}
	for c in ([][3]string {
		{"ann", `,"no":1`, "400"},
		{"ann", "", "200"},
		{"ann", `,"no":1`, "400"},
		{"Ann", "", "200"},
		{"ann", "", "429"},
		{"ANN", "", "429"},
		{"bob", "", "200"},
	}) {
		answer := post(port, c[0], c[1])
		testing.expectf(t, strings.has_prefix(answer[len("HTTP/1.1 "):], c[2]), "%s: %s", c[0], answer)
		if c[2] == "429" {
			testing.expect(t, strings.has_suffix(answer, `{"error":"too_many","message":"too many requests like this one, try again later"}`), answer)
			seconds := header(answer, "Retry-After")
			testing.expect(t, seconds == "3600" || seconds == "3599", answer)
		}
	}
	testing.expect(t, strings.has_prefix(ask_on(port, "GET /look"), "HTTP/1.1 200"))
	http.shutdown_async(running.server)
	thread.join(server)
	thread.destroy(server)
	close(&running.app)
}

@(test)
bad_limits_are_named :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	LIKE :: `how often somebody may ask looks like {10, "1m", "email"}, and not like `
	FIELD :: ", and its input has no such field, or one that may be missing or holds more than one value"
	for c in ([]struct {
			contract: proc(app: ^App),
			problem:  string,
		} {
			{proc(app: ^App) {route(app, "POST /try", type_of(try), try, at_most = {0, "1m", "email"})}, `POST /try: ` + LIKE + `{0, "1m", "email"}`},
			{proc(app: ^App) {route(app, "POST /try", type_of(try), try, at_most = {1_000_001, "1m", "email"})}, `POST /try: ` + LIKE + `{1000001, "1m", "email"}`},
			{proc(app: ^App) {route(app, "POST /try", type_of(try), try, at_most = {10, "a minute", "email"})}, `POST /try: ` + LIKE + `{10, "a minute", "email"}`},
			{proc(app: ^App) {route(app, "POST /try", type_of(try), try, at_most = {10, "1m", "name"})}, "POST /try: it counts requests with the same name" + FIELD},
			{proc(app: ^App) {route(app, "POST /try", type_of(try), try, at_most = {10, "1m", "note"})}, "POST /try: it counts requests with the same note" + FIELD},
			{proc(app: ^App) {route(app, "GET /look", type_of(look), look, at_most = {10, "1m", "email"})}, "GET /look: it counts requests with the same email" + FIELD},
		}) {
		app: App
		problem := open(&app, c.contract)
		testing.expectf(t, strings.has_suffix(problem, c.problem), "expected %q, got %q", c.problem, problem)
	}
}
