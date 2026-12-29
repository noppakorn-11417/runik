#+build !freestanding
package runik

import "core:fmt"
import "core:net"
import "core:os"
import "core:strings"
import "core:sync"
import "core:sys/posix"
import "core:testing"
import "core:thread"
import "core:time"
import "paseto"

@(private = "file")
Role :: enum {member, admin}
@(private = "file")
Somebody :: struct {user: i64, role: Role, nick: Maybe(string)}
@(private = "file")
Known :: struct {now: Time, caller: Somebody}
@(private = "file")
Everybody :: struct {now: Time}
@(private = "file")
Nick :: struct {nick: string}
@(private = "file")
Page :: struct {number: i64}

@(private = "file")
log_in :: proc(caps: ^Everybody, input: Nick) -> Somebody {
	return {user = 1, role = .admin, nick = input.nick}
}
@(private = "file")
renew :: proc(caps: ^Known) -> Somebody {
	return caps.caller
}
// everything_it_gets says all that a handler has in its hands.
@(private = "file")
everything_it_gets :: proc(caps: ^Known, input: Page) -> string {
	return fmt.aprintf("%#v %#v", caps^, input)
}
@(private = "file")
upload :: proc(caps: ^Known, input: Nick) {}
@(private = "file")
open_door :: proc(caps: ^Everybody) -> string {
	return "come in"
}
@(private = "file")
by_number :: proc(caps: ^Everybody, input: Page) -> Somebody {
	return {user = input.number}
}

@(private = "file")
contract_with_logins :: proc(app: ^App) {
	token(app, Somebody, "30d")
	route(app, "POST /login", type_of(log_in), log_in, gives = .Bearer)
	route(app, "PUT /login", type_of(renew), renew, takes = {.Bearer}, gives = .Bearer)
	route(app, "GET /me/:number", type_of(everything_it_gets), everything_it_gets, takes = {.Bearer})
	route(app, "POST /upload", type_of(upload), upload, takes = {.Bearer})
	route(app, "GET /door", type_of(open_door), open_door)
}

@(private = "file")
Logged_Out :: distinct Failure(401)
@(private = "file")
Look_Up_Error :: union {
	Logged_Out,
}
@(private = "file")
Whose :: struct {user: i64}

@(private = "file")
looked_up: [10]int // how often for each user

// session_of is the step that looks a login up again. Users 8 and 9 have logged out, and all others are admins by now.
@(private = "file")
session_of :: proc(caps: ^Everybody, input: Whose) -> (Somebody, Look_Up_Error) {
	sync.atomic_add(&looked_up[input.user], 1)
	if input.user >= 8 {
		return {}, Logged_Out{"log in again"}
	}
	return {user = input.user, role = .admin}, nil
}

@(private = "file")
contract_that_looks_again :: proc(app: ^App) {
	token(app, Somebody, "30d")
	step(app, "step sessionOf", type_of(session_of), session_of, every = "5m")
	route(app, "PUT /login", type_of(renew), renew, takes = {.Bearer}, gives = .Bearer, before = {"sessionOf"})
	route(app, "GET /me/:number", type_of(everything_it_gets), everything_it_gets, takes = {.Bearer})
	route(app, "GET /sure/:number", type_of(everything_it_gets), everything_it_gets, takes = {.Bearer}, before = {"sessionOf"})
}

// With_Keys is an app with logins that serves, and the file of its keys.
@(private)
With_Keys :: struct {
	app:     App,
	server:  ^Served,
	is_open: sync.Sema,
	thread:  ^thread.Thread,
	dir:     string,
	path:    string,
	record:  string, // of what it was asked, "" when it keeps none
}

@(private = "file")
write_keys :: proc(w: ^With_Keys, keys: ..paseto.Local_Key) {
	context.allocator = context.temp_allocator
	b := strings.builder_make()
	for &key in ([]paseto.Local_Key)(keys) {
		fmt.sbprintln(&b, paseto.write_key(&key))
	}
	_ = os.write_entire_file(w.path, b.buf[:])
}

@(private)
start_with_keys :: proc(t: ^testing.T, w: ^With_Keys, keys: ..paseto.Local_Key, contract := contract_with_logins, records := false) {
	w.dir, _ = os.make_directory_temp("", "runik-keys-*", context.allocator)
	w.path = fmt.aprintf("%s/keys", w.dir)
	write_keys(w, ..keys)
	w.app.tries = records
	testing.expect_value(t, open(&w.app, contract), "")
	if records {
		w.record = fmt.aprintf("%s/record.tsv", w.dir)
		testing.expect_value(t, restore(&w.app, w.record), "")
	}
	w.app.quiet = true
	w.thread = thread.create_and_start_with_poly_data(w, proc(w: ^With_Keys) {
		@(thread_local) mine: ^With_Keys
		mine = w
		problem := serve(&w.app, nil, 0, proc(server: ^Served) {
			mine.server = server
			sync.post(&mine.is_open)
		}, token_keys = w.path)
		fmt.assertf(problem == "", "%s", problem)
	})
	sync.wait(&w.is_open)
	sync.one_shot_event_wait(&w.server.guest.serve) // it is open before it has its threads, and some tests look into them
}

@(private)
stop_with_keys :: proc(w: ^With_Keys) {
	end_serving(w.server)
	is_over_with_keys(w)
}

// is_over_with_keys is for a server that somebody has ended already.
@(private)
is_over_with_keys :: proc(w: ^With_Keys) {
	thread.join(w.thread)
	thread.destroy(w.thread)
	close(&w.app)
	os.remove_all(w.dir)
	delete(w.path)
	delete(w.dir)
	delete(w.record)
}

// sealed_with makes a token as the app would, or with one thing in it that is not as it should be.
@(private)
sealed_with :: proc(key: paseto.Local_Key, claims := `{"user":7,"role":"member"`, from: time.Duration = 0, life := 30 * 24 * time.Hour, kind := "runik.Somebody") -> string {
	key := key
	context.allocator = context.temp_allocator
	now := time_now() + Time(from / time.Microsecond)
	made, _ := time_text(now)
	ends, _ := time_text(now + Time(life / time.Microsecond))
	return paseto.seal(&key, fmt.aprintf(`%s,"iat":"%s","exp":"%s"}}`, claims, made, ends), fmt.aprintf(`{{"kid":"%s"}}`, paseto.id_of(&key)), kind)
}

@(private = "file")
ask_with :: proc(w: ^With_Keys, line, token: string) -> string {
	return ask_on(w.server.endpoint.port, fmt.tprintf("%s\r\nAuthorization: Bearer %s", line, token))
}

@(private = "file")
is_let_in :: proc(w: ^With_Keys, token: string) -> bool {
	return strings.has_prefix(ask_with(w, "GET /me/1", token), "HTTP/1.1 200 ")
}

// without_date takes the time out of an answer, which is all that may differ between two strangers.
@(private = "file")
without_date :: proc(answer: string) -> string {
	date := fmt.tprintf("\r\nDate: %s", header(answer, "Date"))
	without, _ := strings.replace_all(answer, date, "", context.temp_allocator)
	return without
}

// Whatever is wrong with a token, the client hears the same, to the byte. So nobody learns anything from it.
@(test)
every_stranger_hears_the_same :: proc(t: ^testing.T) {
	@(static) w: With_Keys
	key, other := new_key(), new_key()
	start_with_keys(t, &w, key)
	defer stop_with_keys(&w)
	port := w.server.endpoint.port
	good := sealed_with(key)

	expected := ask_on(port, "GET /me/1")
	testing.expect(t, strings.has_prefix(expected, "HTTP/1.1 401 "), expected)
	testing.expect(t, strings.has_suffix(expected, `{"error":"unauthenticated","message":"log in first"}`), expected)
	testing.expect_value(t, header(expected, "WWW-Authenticate"), "Bearer")
	last := "A" if good[len(good) - 20] != 'A' else "B"
	for c in ([][2]string {
		{"changed", strings.concatenate({good[:len(good) - 20], last, good[len(good) - 19:]}, context.temp_allocator)},
		{"cut", good[:len(good) - 1]},
		{"over", sealed_with(key, from = -31 * 24 * time.Hour)},
		{"over by a second", sealed_with(key, from = -time.Hour - time.Second, life = time.Hour)},
		{"of another key", sealed_with(other)},
		{"of another app", sealed_with(key, kind = "shop.Somebody")},
		{"of another kind", sealed_with(key, kind = "runik.Renewal")},
		{"with a field less", sealed_with(key, `{"user":7`)},
		{"with a field more", sealed_with(key, `{"user":7,"role":"member","team":3`)},
		{"with another role", sealed_with(key, `{"user":7,"role":"king"`)},
		{"signed", "v4.public.AAAA.AAAA"},
		{"no token", "eggs"},
		{"nothing", ""},
		{"very long", strings.repeat("A", 6000, context.temp_allocator)},
	}) {
		testing.expectf(t, without_date(ask_with(&w, "GET /me/1", c[1])) == without_date(expected), "%s: %q", c[0], ask_with(&w, "GET /me/1", c[1]))
	}
	basic := ask_on(port, fmt.tprintf("GET /me/1\r\nAuthorization: Basic %s", good))
	testing.expect_value(t, without_date(basic), without_date(expected))
	// Who has no login does not hear what else is wrong.
	testing.expect_value(t, without_date(ask_on(port, "GET /me/one")), without_date(expected))

	answer := ask_with(&w, "GET /me/1", good)
	testing.expect(t, strings.has_prefix(answer, "HTTP/1.1 200 ") && strings.contains(answer, "user = 7"), answer)
	testing.expect_value(t, header(answer, "Cache-Control"), "private, no-cache")
	testing.expect(t, strings.has_prefix(ask_on(port, fmt.tprintf("GET /me/1\r\nauthorization: bearer %s", good)), "HTTP/1.1 200 "))
	testing.expect(t, strings.has_prefix(ask_with(&w, "HEAD /me/1", good), "HTTP/1.1 200 "))
	testing.expect(t, strings.has_prefix(ask_with(&w, "GET /me/one", good), "HTTP/1.1 400 "))
	// An open door asks nobody, and what is not there is not there for anybody.
	door := ask_on(port, "GET /door")
	testing.expect(t, strings.has_prefix(door, "HTTP/1.1 200 ") && header(door, "Cache-Control") == "", door)
	testing.expect(t, strings.has_prefix(ask_with(&w, "GET /door", "eggs"), "HTTP/1.1 200 "))
	testing.expect(t, strings.has_prefix(ask_on(port, "GET /nowhere"), "HTTP/1.1 404 "))
	testing.expect(t, strings.has_prefix(ask_on(port, "GET /upload"), "HTTP/1.1 405 "))
}

// A client that announces 10 MB and has no login gets its answer before it has sent a byte of them.
@(test)
a_body_waits_for_the_login :: proc(t: ^testing.T) {
	@(static) w: With_Keys
	key := new_key()
	start_with_keys(t, &w, key)
	defer stop_with_keys(&w)
	for more in ([]string{"Content-Length: 10000000", "Content-Length: 10000000\r\nExpect: 100-continue", "Transfer-Encoding: chunked"}) {
		since := time.tick_now()
		answer := exchange(w.server.endpoint.port, fmt.tprintf("POST /upload HTTP/1.1\r\nHost: x\r\n%s\r\n\r\n", more))
		testing.expectf(t, strings.has_prefix(answer, "HTTP/1.1 401 "), "with %q: %q", more, answer)
		testing.expect_value(t, header(answer, "Connection"), "close")
		testing.expect(t, time.tick_since(since) < 5 * time.Second, "it waited for the body")
	}
	// Where nothing is, nobody needs a body either.
	for c in ([][2]string{{"POST /nowhere", "404"}, {"PUT /upload", "405"}, {"OPTIONS /upload", "200"}}) {
		since := time.tick_now()
		answer := exchange(w.server.endpoint.port, fmt.tprintf("%s HTTP/1.1\r\nHost: x\r\nContent-Length: 10000000\r\n\r\n", c[0]))
		testing.expectf(t, strings.has_prefix(answer, fmt.tprintf("HTTP/1.1 %s ", c[1])) && header(answer, "Connection") == "close", "%s: %q", c[0], answer)
		testing.expectf(t, time.tick_since(since) < 5 * time.Second, "%s waited for the body", c[0])
	}
	// With a login the body is read, and one that is too large is refused as ever.
	good := sealed_with(key)
	answer := ask_with(&w, "POST /upload\r\nContent-Length: 0", good)
	testing.expect(t, strings.has_prefix(answer, "HTTP/1.1 400 "), answer)
	fits := exchange(w.server.endpoint.port, fmt.tprintf("POST /upload HTTP/1.1\r\nHost: x\r\nConnection: close\r\nAuthorization: Bearer %s\r\nContent-Length: 12\r\n\r\n{{\"nick\":\"a\"}}", good))
	testing.expect(t, strings.has_prefix(fits, "HTTP/1.1 204 "), fits)
}

// A body can take hours to come. When the login is over by then, nothing is done with it. Somebody looks at the login of a long one
// before it comes, and at that of a short one only then.
@(test)
a_login_is_over_before_its_body_is_there :: proc(t: ^testing.T) {
	@(static) w: With_Keys
	old, new := new_key(), new_key()
	start_with_keys(t, &w, old)
	defer stop_with_keys(&w)
	lasting := context.allocator
	defer context.allocator = lasting // before stop_with_keys, which gives back what start_with_keys took
	context.allocator = context.temp_allocator
	short, long := sealed_with(old, life = 2 * time.Second), sealed_with(old) // the first one ends by itself
	sockets: [4]net.TCP_Socket
	ends := [4]string{`:"a"}`, `:"a"}`, strings.concatenate({`:"a"}`, strings.repeat(" ", 20_000)}), ""}
	ends[3] = ends[2]
	for token, i in ([]string{short, long, short, long}) {
		sockets[i], _ = net.dial_tcp(net.IP4_Loopback, w.server.endpoint.port)
		net.send_tcp(sockets[i], transmute([]byte)fmt.tprintf("POST /upload HTTP/1.1\r\nHost: x\r\nConnection: close\r\nAuthorization: Bearer %s\r\nContent-Length: %d\r\n\r\n{{\"nick\"", token, 7 + len(ends[i])))
	}
	time.sleep(100 * time.Millisecond) // until the two with a long body are let in
	write_keys(&w, new)
	for i := 0; i < 200 && (is_let_in(&w, short) || is_let_in(&w, long)); i += 1 {
		time.sleep(50 * time.Millisecond)
	}
	for socket, i in sockets {
		net.send_tcp(socket, transmute([]byte)ends[i])
		answer := rest_of(socket)
		testing.expectf(t, strings.has_prefix(answer, "HTTP/1.1 401 "), "body %d: %s", i, answer)
	}
}

// A new key comes as the second line, moves to the first, and the old one goes. Nobody who has a login notices, until
// their key is gone.
@(test)
keys_change_while_the_app_runs :: proc(t: ^testing.T) {
	@(static) w: With_Keys
	old, new := new_key(), new_key()
	start_with_keys(t, &w, old)
	defer stop_with_keys(&w)
	lasting := context.allocator
	defer context.allocator = lasting // before stop_with_keys, which gives back what start_with_keys took
	context.allocator = context.temp_allocator
	soon :: proc(w: ^With_Keys, token: string, is_in: bool) -> bool {
		for _ in 0 ..< 100 {
			if is_let_in(w, token) == is_in {
				return true
			}
			time.sleep(50 * time.Millisecond)
		}
		return false
	}
	with_old, with_new := sealed_with(old), sealed_with(new)
	testing.expect(t, is_let_in(&w, with_old) && !is_let_in(&w, with_new))

	write_keys(&w, old, new)
	testing.expect(t, soon(&w, with_new, true), "the second key opens")
	testing.expect(t, is_let_in(&w, with_old))
	testing.expect_value(t, key_of_a_new_token(&w), paseto.id_of(&old))

	write_keys(&w, new, old)
	for _ in 0 ..< 100 {
		if key_of_a_new_token(&w) == paseto.id_of(&new) {
			break
		}
		time.sleep(50 * time.Millisecond)
	}
	testing.expect_value(t, key_of_a_new_token(&w), paseto.id_of(&new))
	testing.expect(t, is_let_in(&w, with_old))

	// A file that is no good changes nothing.
	_ = os.write_entire_file(w.path, "k4.local.half")
	time.sleep(1500 * time.Millisecond)
	testing.expect(t, is_let_in(&w, with_old) && is_let_in(&w, with_new))

	write_keys(&w, new)
	testing.expect(t, soon(&w, with_old, false), "the old key is gone")
	testing.expect(t, is_let_in(&w, with_new))
}

// A file of keys that is gone or that nobody may read changes nothing. The log says so, and says it once.
@(test)
keys_that_are_gone_are_missed :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	dir, _ := os.make_directory_temp("", "runik-keys-*", context.allocator)
	defer os.remove_all(dir)
	key := new_key()
	app := App {
		memory = context.temp_allocator,
	}
	f := Key_File {
		app  = &app,
		path = fmt.tprintf("%s/keys", dir),
	}
	write :: proc(f: ^Key_File, key: paseto.Local_Key) {
		key := key
		_ = os.write_entire_file(f.path, paseto.write_key(&key))
	}
	write(&f, key)
	testing.expect_value(t, open_keys(&f), "")
	testing.expect_value(t, look_at_keys(&f), "")

	says :: proc(t: ^testing.T, f: ^Key_File, start: string, loc := #caller_location) {
		line := look_at_keys(f)
		testing.expectf(t, strings.has_prefix(line, start), "%q", line, loc = loc)
		testing.expect_value(t, look_at_keys(f), "", loc)
	}
	_ = os.remove(f.path)
	says(t, &f, "the keys for tokens stay as they were: ")
	testing.expect_value(t, len(app.keys.list), 1)
	write(&f, new_key())
	says(t, &f, "took over the keys for tokens in ")
	// It is looked at while it is empty, and gets its key in the same tick of the clock.
	tick := time.unix(1_798_000_000, 0)
	_ = os.write_entire_file(f.path, "")
	_ = os.chtimes(f.path, tick, tick)
	says(t, &f, "the keys for tokens stay as they were: ")
	write(&f, new_key())
	_ = os.chtimes(f.path, tick, tick)
	says(t, &f, "took over the keys for tokens in ")
	if posix.geteuid() != 0 { // root may read everything
		_ = os.chmod(f.path, {})
		says(t, &f, "the keys for tokens stay as they were: ")
	}
	testing.expect(t, app.keys.list[0].key != key)
}

// key_of_a_new_token logs in, and gives the id of the key that sealed the token.
@(private = "file")
key_of_a_new_token :: proc(w: ^With_Keys) -> string {
	context.allocator = context.temp_allocator
	answer := exchange(w.server.endpoint.port, "POST /login HTTP/1.1\r\nHost: x\r\nConnection: close\r\nContent-Length: 12\r\n\r\n{\"nick\":\"a\"}")
	_, _, token := strings.partition(answer, "\r\n\r\n")
	footer, _ := paseto.footer_of(token)
	return strings.trim_suffix(strings.trim_prefix(footer, `{"kid":"`), `"}`)
}

// Somebody who logs in gets a token that lets them in, and nobody keeps or compresses the answer.
@(test)
a_login_answers_with_a_token :: proc(t: ^testing.T) {
	@(static) w: With_Keys
	start_with_keys(t, &w, new_key())
	defer stop_with_keys(&w)
	log_in_as :: proc(w: ^With_Keys, nick: string) -> string {
		body := fmt.tprintf(`{{"nick":"%s"}}`, nick)
		return exchange(w.server.endpoint.port, fmt.tprintf("POST /login HTTP/1.1\r\nHost: x\r\nConnection: close\r\nContent-Length: %d\r\n\r\n%s", len(body), body))
	}
	answer := log_in_as(&w, "ann")
	head, _, token := strings.partition(answer, "\r\n\r\n")
	testing.expect(t, strings.has_prefix(head, "HTTP/1.1 200 ") && strings.has_prefix(token, "v4.local."), answer)
	testing.expect_value(t, header(answer, "Content-Type"), "text/plain; charset=utf-8")
	testing.expect_value(t, header(answer, "Cache-Control"), "no-store")
	me := ask_with(&w, "GET /me/1", token)
	testing.expect(t, strings.contains(me, "user = 1") && strings.contains(me, `role = "admin"`), me)

	again := ask_with(&w, "PUT /login\r\nContent-Length: 0", token)
	_, _, renewed := strings.partition(again, "\r\n\r\n")
	testing.expect_value(t, header(again, "Cache-Control"), "no-store")
	testing.expect(t, renewed != token && is_let_in(&w, renewed), again)

	// A token has to fit into a cookie. One that gets too long is a fault of the handler.
	testing.expect(t, strings.has_prefix(log_in_as(&w, strings.repeat("a", 2700, context.temp_allocator)), "HTTP/1.1 200 "))
	testing.expect(t, strings.has_prefix(log_in_as(&w, strings.repeat("a", 2900, context.temp_allocator)), "HTTP/1.1 500 "))
}

// Neither the record of an app nor what a handler gets has anything of a token or a key in it.
@(test)
a_token_stays_at_the_door :: proc(t: ^testing.T) {
	@(static) w: With_Keys
	key := new_key()
	start_with_keys(t, &w, key, records = true)
	defer stop_with_keys(&w)
	lasting := context.allocator
	defer context.allocator = lasting // before stop_with_keys, which gives back what start_with_keys took
	context.allocator = context.temp_allocator
	answer := exchange(w.server.endpoint.port, "POST /login HTTP/1.1\r\nHost: x\r\nConnection: close\r\nContent-Length: 14\r\n\r\n{\"nick\":\"ann\"}")
	_, _, token := strings.partition(answer, "\r\n\r\n")
	all := ask_with(&w, "GET /me/4", token)

	record, lines := lines_of_record(&w)
	testing.expect_value(t, len(lines), 2)
	testing.expect_value(t, lines[0][1], "-")
	testing.expect_value(t, lines[0][5], `{"user":1,"role":"admin","nick":"ann"}`)
	testing.expect_value(t, lines[1][1], `{"user":1,"role":"admin","nick":"ann"}`)
	testing.expect(t, strings.contains(all, "user = 1") && strings.contains(all, "number = 4"), all)
	for place in ([]string{record, all}) {
		for secret in ([]string{"v4.", "k4.", token[20:60], paseto.write_key(&key)[9:]}) {
			testing.expectf(t, !strings.contains(place, secret), "%q is in %q", secret, place)
		}
	}
	// What was recorded plays again, and needs no key for that.
	again: App
	testing.expect_value(t, open_to_try(&again, contract_with_logins, nil), "")
	defer close(&again)
	testing.expect_value(t, replay(&again, "record", record), 0)
}

// lines_of_record reads what an app has kept so far, as a whole and with the columns of each line.
@(private)
lines_of_record :: proc(w: ^With_Keys) -> (record: string, lines: [][]string) {
	data, _ := os.read_entire_file(w.record, context.allocator)
	texts := strings.split_lines(strings.trim_space(string(data)))
	lines = make([][]string, len(texts))
	for &line, i in lines {
		line = strings.split(texts[i], "\t")
	}
	return string(data), lines
}

// What an old token says is looked up again before the handler runs, and a fresh one is believed. When the login is
// gone, the handler does not run at all.
@(test)
an_old_token_is_looked_up_again :: proc(t: ^testing.T) {
	@(static) w: With_Keys
	key := new_key()
	start_with_keys(t, &w, key, contract = contract_that_looks_again)
	defer stop_with_keys(&w)
	ME, SURE, LOGIN :: "GET /me/1", "GET /sure/1", "PUT /login\r\nContent-Length: 0"
	MEMBER, ADMIN :: `role = "member"`, `role = "admin"`
	OUT, STRANGER :: `{"error":"logged_out","message":"log in again"}`, `{"error":"unauthenticated","message":"log in first"}`
	GONE :: `{"user":9,"role":"member"`
	OLD :: -5 * time.Minute - time.Second
	for c in ([]struct {
			what, line, token: string,
			looks:             int, // how often the step runs
			status, says:      string,
		} {
			{"fresh", ME, sealed_with(key), 0, "200", MEMBER},
			{"not old yet", ME, sealed_with(key, from = -5 * time.Minute + 10 * time.Second), 0, "200", MEMBER},
			{"old", ME, sealed_with(key, from = OLD), 1, "200", ADMIN},
			// A clock may be wrong by a minute. What comes from further ahead would stay fresh for too long.
			{"a bit ahead", ME, sealed_with(key, from = 30 * time.Second), 0, "200", MEMBER},
			{"ahead", ME, sealed_with(key, from = 2 * time.Minute), 1, "200", ADMIN},
			// The step fills in what a version of the app with another model did not know, when it finds its input.
			{"with a field less", ME, sealed_with(key, `{"user":7`), 1, "200", ADMIN},
			{"with a field more", ME, sealed_with(key, `{"user":7,"role":"member","team":3`), 1, "200", ADMIN},
			{"with another role", ME, sealed_with(key, `{"user":7,"role":"king"`), 1, "200", ADMIN},
			{"without a user", ME, sealed_with(key, `{"role":"member"`), 0, "401", STRANGER},
			{"with another user", ME, sealed_with(key, `{"user":"ann","role":"member"`), 0, "401", STRANGER},
			{"over", ME, sealed_with(key, from = -31 * 24 * time.Hour), 0, "401", STRANGER},
			// An operation can be sure of it, and one that gives a token has to be.
			{"fresh, and sure", SURE, sealed_with(key), 1, "200", ADMIN},
			{"old, and sure", SURE, sealed_with(key, from = OLD), 1, "200", ADMIN},
			{"fresh, for a token", LOGIN, sealed_with(key), 1, "200", "v4.local."},
			{"gone, and fresh", ME, sealed_with(key, GONE), 0, "200", MEMBER},
			{"gone, and old", ME, sealed_with(key, GONE, from = OLD), 1, "401", OUT},
			{"gone, and sure", SURE, sealed_with(key, GONE), 1, "401", OUT},
			{"gone, for a token", LOGIN, sealed_with(key, GONE), 1, "401", OUT},
		}) {
		before := looked_up
		answer := ask_with(&w, c.line, c.token)
		looks := looked_up[7] - before[7] + looked_up[9] - before[9]
		testing.expectf(t, strings.has_prefix(answer[len("HTTP/1.1 "):], c.status) && strings.contains(answer, c.says) && looks == c.looks, "%s: %d times, %s", c.what, looks, answer)
		testing.expectf(t, header(answer, "WWW-Authenticate") == ("Bearer" if c.status == "401" else ""), "%s: %s", c.what, answer)
	}
	// What the step returns goes into a new token, and not what the old one said.
	_, _, renewed := strings.partition(ask_with(&w, LOGIN, sealed_with(key)), "\r\n\r\n")
	testing.expect(t, strings.contains(ask_with(&w, ME, renewed), ADMIN))
}

// With @every("0s") the step says who is calling at every request, also when the clock of the server that made the token
// is ahead of this one.
@(test)
a_token_can_be_looked_up_every_time :: proc(t: ^testing.T) {
	@(static) w: With_Keys
	key := new_key()
	start_with_keys(t, &w, key, contract = proc(app: ^App) {
		token(app, Somebody, "30d")
		step(app, "step sessionOf", type_of(session_of), session_of, every = "0s")
		route(app, "GET /me/:number", type_of(everything_it_gets), everything_it_gets, takes = {.Bearer})
	})
	defer stop_with_keys(&w)
	for from in ([]time.Duration{-time.Hour, -2 * time.Second, 0, 30 * time.Second, 2 * time.Minute}) {
		is_there := ask_with(&w, "GET /me/1", sealed_with(key, `{"user":1,"role":"member"`, from = from))
		testing.expectf(t, strings.contains(is_there, `role = "admin"`), "made %v from now: %s", from, is_there)
		is_gone := ask_with(&w, "GET /me/1", sealed_with(key, `{"user":8,"role":"member"`, from = from))
		testing.expectf(t, strings.has_prefix(is_gone, "HTTP/1.1 401 "), "made %v from now, and gone: %s", from, is_gone)
		// So it is at every message of a WebSocket, whose token was opened with its request.
		now := time_now()
		who := Admitted{made = now + Time(from / time.Microsecond), ends = now + 60 * MINUTE, footer = w.app.keys.list[0].footer}
		is_old, holds := still_holds(&w.app, &who, now)
		testing.expectf(t, is_old && holds, "a message, made %v from now", from)
	}
}

// In a record a caller is who the handler got to know, and one whose login was gone has a line of the step. So a record
// with old tokens in it plays again, although every caller in it counts as fresh.
@(test)
a_record_with_old_tokens_plays_again :: proc(t: ^testing.T) {
	@(static) w: With_Keys
	key := new_key()
	start_with_keys(t, &w, key, contract = contract_that_looks_again, records = true)
	defer stop_with_keys(&w)
	lasting := context.allocator
	defer context.allocator = lasting // before stop_with_keys, which gives back what start_with_keys took
	context.allocator = context.temp_allocator
	OLD :: -time.Hour
	HERE, GONE :: `{"user":5,"role":"member"`, `{"user":8,"role":"member"`
	ask_with(&w, "GET /me/1", sealed_with(key, HERE))
	ask_with(&w, "GET /me/2", sealed_with(key, HERE, from = OLD))
	ask_with(&w, "GET /me/3", sealed_with(key, GONE, from = OLD))
	ask_with(&w, "GET /sure/4", sealed_with(key, GONE, from = OLD))
	ask_with(&w, "GET /sure/5", sealed_with(key, HERE))

	record, lines := lines_of_record(&w)
	MEMBER, ADMIN :: HERE + "}", `{"user":5,"role":"admin"}`
	for expected, i in ([][4]string {
		{MEMBER, "GET /me/:number", `{"number":1}`, "200"},
		{ADMIN, "GET /me/:number", `{"number":2}`, "200"},
		{"-", "step sessionOf", `{"user":8}`, "401"},
		{GONE + "}", "GET /sure/:number", `{"number":4}`, "401"},
		{ADMIN, "GET /sure/:number", `{"number":5}`, "200"},
	}) {
		testing.expect_value(t, [4]string{lines[i][1], lines[i][2], lines[i][3], lines[i][4]}, expected)
	}
	again: App
	testing.expect_value(t, open_to_try(&again, contract_that_looks_again, nil), "")
	defer close(&again)
	testing.expect_value(t, replay(&again, "record", record), 0)
}

// In a story the caller stands in its column. A line without one gets what a stranger gets.
@(test)
a_story_says_who_is_calling :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	app: App
	testing.expect_value(t, open_to_try(&app, contract_with_logins, nil), "")
	defer close(&app)
	line :: proc(caller, route, input, status, response: string) -> string {
		return strings.join({"2026-12-25T09:00:00Z", caller, route, input, status, response, "-"}, "\t")
	}
	ANN :: `{"user":1,"role":"member"}`
	for c in ([]struct {
			line:    string,
			problem: string,
		} {
			{line(ANN, "PUT /login", "{}", "200", ANN), ""},
			{line(ANN, "POST /upload", `{"nick":"a"}`, "204", "-"), ""},
			{line("-", "POST /login", `{"nick":"ann"}`, "200", `{"user":1,"role":"admin","nick":"ann"}`), ""},
			{line("-", "PUT /login", "{}", "401", `{"error":"unauthenticated","message":"log in first"}`), ""},
			{line("-", "POST /upload", `{"no":1}`, "401", `{"error":"unauthenticated","message":"log in first"}`), ""},
			{line(ANN, "POST /upload", `{"no":1}`, "400", `{"error":"invalid","message":"no: unknown field"}`), ""},
			{line(ANN, "GET /door", "{}", "200", `"come in"`), "everybody may call GET /door, and it does not know who does: write - for the caller"},
			{line(`{"user":1}`, "PUT /login", "{}", "200", ANN), "the caller: role: missing"},
			{line("ann", "PUT /login", "{}", "200", ANN), "the caller: not valid JSON"},
			{line(ANN, "-", "-", "-", "-"), "a line without a route only has the rows that are there, in the last column"},
		}) {
		told, problem := read_told(&app, c.line)
		testing.expectf(t, problem == c.problem, "%s\n  expected %q\n  got      %q", c.line, c.problem, problem)
		if c.problem == "" {
			_, got := retell(&app, &told, "a line")
			testing.expect_value(t, got, told.expected)
		}
	}
}

@(test)
what_goes_wrong_with_keys_is_said :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	nothing :: proc(app: ^App) {}
	testing.expect_value(t, serve_command(contract_with_logins, {native = true}), "this app has logins, so it needs a key for its tokens: --token-keys <file>, with a line that the command `key` of this program prints")
	testing.expect_value(t, serve_command(nothing, {native = true, token_keys = "keys"}), "this app has no logins: its contract has no @token, so there is nothing to make a key for")
	_, problem := token_command(nothing, "key", {})
	testing.expect_value(t, problem, "this app has no logins: its contract has no @token, so there is nothing to make a key for")

	key := new_key()
	text := paseto.write_key(&key)
	dir, _ := os.make_directory_temp("", "runik-keys-*", context.allocator)
	defer os.remove_all(dir)
	path := fmt.aprintf("%s/keys", dir)
	read :: proc(path, text: string) -> (keys: ^Keys, problem: string) {
		_ = os.write_entire_file(path, text)
		return read_keys(path)
	}
	keys: ^Keys
	keys, problem = read(path, fmt.aprintf("# of 2026\n\n%s\r\n", text))
	testing.expect(t, problem == "" && len(keys.list) == 1 && keys.list[0].key == key, problem)
	_, problem = read(path, fmt.aprintf("%s\n%s\n", text, text[:40]))
	testing.expect_value(t, problem, fmt.aprintf("%s:2: a key looks like k4.local. and 43 characters behind it", path))
	_, problem = read(path, "# nothing yet\n")
	testing.expect_value(t, problem, fmt.aprintf("%s has no key in it", path))

	// A token of the command opens as one that the app gave out.
	app: App
	testing.expect_value(t, open(&app, contract_with_logins), "")
	defer close(&app)
	app.keys, _ = read(path, text)
	made: string
	made, problem = token_command(contract_with_logins, "token", {argument = `{"user":3,"role":"admin"}`, token_keys = path})
	testing.expect_value(t, problem, "")
	claims, _, stranger := open_token(&app, made, time_now())
	testing.expect_value(t, stranger, Stranger.None)
	testing.expect_value(t, (^Somebody)(claims.caller).user, 3)
	_, _, stranger = open_token(&app, made, time_now() + 30 * 24 * 60 * MINUTE + SECOND)
	testing.expect_value(t, stranger, Stranger.Over)
	_, problem = token_command(contract_with_logins, "token", {argument = `{"user":3}`, token_keys = path})
	testing.expect_value(t, problem, "who the token is for: role: missing")
}

@(test)
bad_logins_are_named :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	List :: struct {teams: []i64}
	Taken_Name :: struct {exp: Time}
	Renamed :: struct {ends: Time `json:"exp"`}
	Any :: struct {what: Json}
	for c in ([]struct {
			contract: proc(app: ^App),
			problem:  string,
		} {
			{proc(app: ^App) {token(app, List, "30d")}, "List.teams: a field of a token is one number, text, bool, enum or time"},
			{proc(app: ^App) {token(app, Any, "30d")}, "Any.what: a field of a token is one number, text, bool, enum or time"},
			{proc(app: ^App) {token(app, Taken_Name, "30d")}, "Taken_Name.exp: PASETO keeps the names iss, sub, aud, exp, nbf, iat, jti for itself"},
			{proc(app: ^App) {token(app, Renamed, "30d")}, "Renamed.ends: PASETO keeps the names iss, sub, aud, exp, nbf, iat, jti for itself"},
			{proc(app: ^App) {token(app, i64, "30d")}, "a token holds a struct that has a name, and i64 is none"},
			{proc(app: ^App) {token(app, Somebody, "30d"); token(app, Known, "30d")}, "an app has one kind of token, and that is Somebody already"},
			{proc(app: ^App) {token(app, Somebody, "30")}, `"30" is not how long a token lives, which looks like 30d, 12h, 15m or 90s`},
			{proc(app: ^App) {route(app, "GET /me", type_of(renew), renew, takes = {.Bearer})}, "GET /me: its caller is a Somebody, and that is not what the tokens of this app hold: say so with runik.token"},
			{proc(app: ^App) {token(app, Somebody, "1d"); route(app, "GET /me", type_of(renew), renew)}, "GET /me: an operation that knows its caller says where the token comes from, and no other one does"},
			{proc(app: ^App) {token(app, Somebody, "1d"); route(app, "GET /door", type_of(open_door), open_door, takes = {.Bearer})}, "GET /door: an operation that knows its caller says where the token comes from, and no other one does"},
			{proc(app: ^App) {token(app, Somebody, "1d"); route(app, "GET /door", type_of(open_door), open_door, gives = .Bearer)}, "GET /door: it gives out a token, so it has to return what one holds"},
			// The step that looks a login up again.
			{proc(app: ^App) {step(app, "step sessionOf", type_of(session_of), session_of, every = "5m")}, "step sessionOf: it says who is calling, so it returns what the tokens of this app hold, and has no caller itself"},
			{proc(app: ^App) {token(app, Somebody, "1d"); step(app, "step renew", type_of(renew), renew, every = "5m")}, "step renew: it says who is calling, so it returns what the tokens of this app hold, and has no caller itself"},
			{proc(app: ^App) {token(app, Somebody, "1d"); step(app, "step openDoor", type_of(open_door), open_door, every = "5m")}, "step openDoor: it says who is calling, so it returns what the tokens of this app hold, and has no caller itself"},
			{proc(app: ^App) {token(app, Somebody, "1d"); step(app, "step sessionOf", type_of(session_of), session_of, every = "5")}, `step sessionOf: "5" is not how old a token may get, which looks like 5m, 90s or 0s`},
			{proc(app: ^App) {token(app, Somebody, "1d"); step(app, "step sessionOf", type_of(session_of), session_of, every = "0s"); step(app, "step again", type_of(session_of), session_of, every = "5m")}, "step again: step sessionOf looks up already who is calling"},
			{proc(app: ^App) {token(app, Somebody, "1d"); step(app, "step byNumber", type_of(by_number), by_number, every = "5m"); route(app, "GET /me", type_of(renew), renew, takes = {.Bearer})}, "GET /me: step byNumber wants a number, and the token has none, or one of another type"},
			{proc(app: ^App) {contract_that_looks_again(app); route(app, "POST /login", type_of(renew), renew, takes = {.Bearer}, gives = .Bearer)}, "POST /login: it gives a token to somebody who has one, so step sessionOf has to run before it. Otherwise a token could be made fresh for ever"},
			{proc(app: ^App) {contract_that_looks_again(app); route(app, "GET /door", type_of(open_door), open_door, before = {"sessionOf"})}, "GET /door: its step sessionOf looks up who is calling, so it needs a caller, and runs before all others"},
			{proc(app: ^App) {contract_that_looks_again(app); route(app, "GET /me", type_of(renew), renew, takes = {.Bearer}, after = {"sessionOf"})}, "GET /me: its step sessionOf looks up who is calling, so it needs a caller, and runs before all others"},
		}) {
		app: App
		problem := open(&app, c.contract)
		testing.expectf(t, strings.has_suffix(problem, c.problem), "expected %q, got %q", c.problem, problem)
	}
	for c in ([]struct {
			text: string,
			time: Time,
		}{{"30d", 30 * 24 * 60 * MINUTE}, {"12h", 12 * 60 * MINUTE}, {"5m", 5 * MINUTE}, {"90s", 90 * SECOND}, {"0s", 0}, {"99999d", 99999 * 24 * 60 * MINUTE}, {"100000d", 0}, {"d", 0}, {"", 0}, {"-1d", 0}, {"1.5h", 0}, {"30 d", 0}, {"30D", 0}, {"1w", 0}}) {
		duration, ok := read_duration(c.text)
		testing.expectf(t, ok == (c.time > 0) && (!ok || duration == c.time), "%q: %v %v", c.text, duration, ok)
	}
}
