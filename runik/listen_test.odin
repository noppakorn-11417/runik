#+build !freestanding
package runik

import "core:fmt"
import "core:net"
import "core:os"
import "core:strings"
import "core:sync"
import "core:testing"
import "core:time"
import "paseto"

@(private = "file")
Reader_Of :: struct {user: i64}
@(private = "file")
Nobody :: struct {now: Time}
@(private = "file")
Known :: struct {now: Time, caller: Reader_Of}
@(private = "file")
Team :: struct {team: i64}
@(private = "file")
Note_Made :: struct {team: i64, title: string}
@(private = "file")
New_Note :: struct {team: i64, title: string, times: Maybe(i32)}
@(private = "file")
Tells :: struct {now: Time, note_made: Tell(Note_Made)}
@(private = "file")
Room :: struct {name: string, number: i32}
@(private = "file")
Said :: struct {number: i32, name: string, text: string}
@(private = "file")
Words :: struct {name: string, number: i32, text: string}
@(private = "file")
Says :: struct {said: Tell(Said)}
@(private = "file")
Bad_Title :: distinct Failure(409)
@(private = "file")
Make_Error :: union {Bad_Title}
@(private = "file")
Not_Yours :: distinct Failure(403)
@(private = "file")
Member_Error :: union {Not_Yours}
@(private = "file")
Gone :: distinct Failure(401)
@(private = "file")
Look_Error :: union {Gone}
@(private = "file")
Whose :: struct {user: i64}

@(private = "file")
notes_of :: proc(caps: ^Nobody, input: Team) -> []string {
	notes := make([]string, 2)
	notes[0], notes[1] = "notes", fmt.aprint(input.team)
	return notes
}
@(private = "file")
make_note :: proc(caps: ^Tells, input: New_Note) -> (string, Make_Error) {
	times := input.times.? or_else 1
	for _ in 0 ..< times {
		tell(&caps.note_made, Note_Made{input.team, input.title})
	}
	switch input.title {
	case "bad":
		return "", Bad_Title{"no such title, please"}
	case "fault":
		return "\x00", nil
	}
	return "made", nil
}
@(private = "file")
listen_in_room :: proc(caps: ^Nobody, input: Room) -> string {
	return fmt.aprintf("%s %d", input.name, input.number)
}
@(private = "file")
say_in_room :: proc(caps: ^Says, input: Words) {
	tell(&caps.said, Said{input.number, input.name, input.text})
}
@(private = "file")
slow_notes :: proc(caps: ^Nobody, input: Team) -> string {
	return "slowly"
}
@(private = "file")
Slow_Made :: struct {team: i64, count: i64}
@(private = "file")
Counts :: struct {slow_made: Tell(Slow_Made)}
@(private = "file")
count_up :: proc(caps: ^Counts, input: Slow_Made) {
	tell(&caps.slow_made, input)
}

@(private = "file")
contract_with_rooms :: proc(app: ^App) {
	route(app, "GET /teams/:team/live", type_of(notes_of), notes_of, hears = {Note_Made})
	route(app, "POST /teams/:team", type_of(make_note), make_note)
	route(app, "WS /teams/:team/make", type_of(make_note), make_note)
	route(app, "GET /rooms/:name/:number", type_of(listen_in_room), listen_in_room, hears = {Said})
	route(app, "POST /rooms/:name/:number", type_of(say_in_room), say_in_room)
	route(app, "GET /slow/:team", type_of(slow_notes), slow_notes, hears = {Slow_Made})
	route(app, "POST /slow/:team", type_of(count_up), count_up)
}

// What is true of the users of the app with logins by now.
@(private = "file")
has_left_app: [10]bool
@(private = "file")
has_left_team: [10]bool
@(private = "file")
is_broken: [10]bool // nobody can say whether they are in the team

@(private = "file")
look_up_reader :: proc(caps: ^Nobody, input: Whose) -> (Reader_Of, Look_Error) {
	if sync.atomic_load(&has_left_app[input.user]) {
		return {}, Gone{"log in again"}
	}
	return {input.user}, nil
}
@(private = "file")
member :: proc(caps: ^Known, input: Team) -> (string, Member_Error) {
	if sync.atomic_load(&has_left_team[caps.caller.user]) {
		return "", Not_Yours{"this is not your team"}
	}
	return "\x00" if sync.atomic_load(&is_broken[caps.caller.user]) else "in", nil
}
@(private = "file")
Member_Caps :: struct {caller: Reader_Of, member: string}
// members_live answers with what the step gave it. A text with a zero in it cannot be written, so that is a 500.
@(private = "file")
members_live :: proc(caps: ^Member_Caps, input: Team) -> string {
	return caps.member
}
@(private = "file")
contract_with_readers :: proc(app: ^App, every: string) {
	token(app, Reader_Of, "30d")
	step(app, "step sessionOf", type_of(look_up_reader), look_up_reader, every = every)
	step(app, "step member", type_of(member), member)
	route(app, "GET /teams/:team/live", type_of(members_live), members_live, takes = {.Bearer}, hears = {Note_Made}, before = {"member"})
	route(app, "POST /teams/:team", type_of(make_note), make_note)
}

@(private = "file")
post :: proc(w: ^With_Keys, target, body: string) -> string {
	return exchange(w.server.endpoint.port, fmt.tprintf("POST %s HTTP/1.1\r\nHost: x\r\nConnection: close\r\nContent-Length: %d\r\n\r\n%s", target, len(body), body))
}

// hears_nothing says that nothing comes for a while.
@(private = "file")
hears_nothing :: proc(c: ^Client) -> bool {
	_ = net.set_option(c.socket, .Receive_Timeout, 150 * time.Millisecond)
	defer _ = net.set_option(c.socket, .Receive_Timeout, 10 * time.Second)
	one: [1]u8
	_, err := net.recv_tcp(c.socket, one[:])
	return c.codec.head == c.codec.tail && (err == .Timeout || err == .Would_Block)
}

// there_are waits until so many listen.
@(private = "file")
there_are :: proc(w: ^With_Keys, count: int) -> bool {
	for _ in 0 ..< 5000 {
		if sync.atomic_load(&w.app.hub.listeners) == count {
			return true
		}
		time.sleep(time.Millisecond)
	}
	return false
}

// Everybody at an address hears what is told there, after its answer and in order. Others do not, and nobody hears of an
// operation that failed.
@(test)
who_listens_hears_what_is_told :: proc(t: ^testing.T) {
	@(static) w: With_Keys
	start_with_keys(t, &w, contract = contract_with_rooms)
	defer stop_with_keys(&w)
	context.allocator = context.temp_allocator
	port := w.server.endpoint.port
	first, second, other := open_socket(t, port, "/teams/7/live"), open_socket(t, port, "/teams/%37/live"), open_socket(t, port, "/teams/8/live")
	for client in ([]^Client{first, second}) {
		testing.expect_value(t, hear(client), `text ["notes","7"]`)
	}
	testing.expect_value(t, hear(other), `text ["notes","8"]`)

	testing.expect(t, strings.has_suffix(post(&w, "/teams/7", `{"title":"eggs"}`), "\r\n\r\nmade"))
	testing.expect(t, strings.has_prefix(post(&w, "/teams/7", `{"title":"bad"}`), "HTTP/1.1 409 "))
	testing.expect(t, strings.has_prefix(post(&w, "/teams/7", `{"title":"fault"}`), "HTTP/1.1 500 "))
	testing.expect(t, strings.has_suffix(post(&w, "/teams/8", `{"title":"milk","times":3}`), "\r\n\r\nmade"))
	writer := open_socket(t, port, "/teams/7/make")
	say_over(writer, `{"title":"bread"}`)
	testing.expect_value(t, hear(writer), "text made")
	for client in ([]^Client{first, second}) {
		testing.expect_value(t, hear(client), `text {"team":7,"title":"eggs"}`)
		testing.expect_value(t, hear(client), `text {"team":7,"title":"bread"}`)
	}
	for _ in 0 ..< 3 {
		testing.expect_value(t, hear(other), `text {"team":8,"title":"milk"}`)
	}
	// Who only listens says nothing.
	say_over(other, "hello")
	testing.expect_value(t, hear(other), "closed 1008")
	for client in ([]^Client{first, second, other, writer}) {
		hang_up(client)
	}
}

// Without the wish for a WebSocket it is a GET like any other, and one that fails gives no WebSocket.
@(test)
a_live_address_is_a_get :: proc(t: ^testing.T) {
	@(static) w: With_Keys
	start_with_keys(t, &w, contract = contract_with_rooms)
	defer stop_with_keys(&w)
	context.allocator = context.temp_allocator
	port := w.server.endpoint.port
	plain := ask_on(port, "GET /teams/7/live")
	testing.expectf(t, strings.has_prefix(plain, "HTTP/1.1 200 ") && strings.has_suffix(plain, `["notes","7"]`), "%s", plain)
	// A text goes out as it is. A WebSocket has no Content-Type that could say so, and gets JSON.
	text := ask_on(port, "GET /rooms/ab/1")
	testing.expectf(t, strings.has_prefix(header(text, "Content-Type"), "text/plain") && strings.has_suffix(text, "\r\n\r\nab 1"), "%s", text)
	from_elsewhere := ask_on(port, "GET /teams/7/live\r\nOrigin: http://evil.example")
	testing.expectf(t, strings.has_prefix(from_elsewhere, "HTTP/1.1 200 "), "%s", from_elsewhere)
	for c in ([][3]string {
		{"/teams/seven/live", "", "400"},
		{"/teams/7/live", "Origin: http://evil.example\r\n", "403"},
		{"/teams/7/nowhere", "", "404"},
	}) {
		client, answer := ask_for(port, c[0], c[1])
		testing.expectf(t, client == nil && strings.has_prefix(answer, fmt.tprintf("HTTP/1.1 %s ", c[2])), "%s: %s", c[0], answer)
	}
	wrong := ask_on(port, "GET /teams/7/live\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\nSec-WebSocket-Version: 8")
	testing.expectf(t, strings.has_prefix(wrong, "HTTP/1.1 426 ") && header(wrong, "Sec-WebSocket-Version") == "13", "%s", wrong)
	testing.expect_value(t, sync.atomic_load(&w.app.hub.listeners), 0)
}

// A room is what the parameters are, and not how somebody writes them.
@(test)
a_room_is_named_by_its_values :: proc(t: ^testing.T) {
	@(static) w: With_Keys
	start_with_keys(t, &w, contract = contract_with_rooms)
	defer stop_with_keys(&w)
	context.allocator = context.temp_allocator
	port := w.server.endpoint.port
	same := [3]^Client{open_socket(t, port, "/rooms/ab/1"), open_socket(t, port, "/rooms/a%62/1"), open_socket(t, port, "/rooms/%61b/%31")}
	others := [4]^Client{open_socket(t, port, "/rooms/ab/2"), open_socket(t, port, "/rooms/a/1"), open_socket(t, port, "/rooms/ab%2F1/1"), open_socket(t, port, "/rooms/AB/1")}
	for client in same {
		testing.expect_value(t, hear(client), `text "ab 1"`)
	}
	for client in others {
		hear(client)
	}
	post(&w, "/rooms/a%62/1", `{"text":"hello"}`)
	for target in ([]string{"/rooms/ab/2", "/rooms/a/1", "/rooms/ab%2F1/1", "/rooms/AB/1"}) {
		post(&w, target, `{"text":"to the others"}`)
	}
	for client in same {
		testing.expect_value(t, hear(client), `text {"number":1,"name":"ab","text":"hello"}`)
		hang_up(client)
	}
	for client in others {
		testing.expect(t, strings.has_suffix(hear(client), `"text":"to the others"}`))
		hang_up(client)
	}
}

// What is told while the first answer is worked out comes behind it. So there is no moment at which somebody who listens
// could miss something.
@(test)
what_is_told_meanwhile_comes_behind_the_answer :: proc(t: ^testing.T) {
	@(static) w: With_Keys
	@(static) goes_on: sync.Sema // a turn of /slow/:team gets no answer of its database before this
	database := Adapter {
		close  = proc(app: ^App) {},
		begin  = proc(t: ^Turn) -> Step {
			sync.wait(&goes_on)
			return .Done
		},
		finish = proc(t: ^Turn, keep: bool) -> Step {return .Done},
	}
	start_with_keys(t, &w, contract = contract_with_rooms)
	defer stop_with_keys(&w)
	gets_database(&w.app, "GET /slow/:team", &database)
	context.allocator = context.temp_allocator
	for _ in 0 ..< 3 {
		client := wish_for(w.server.endpoint.port, "/slow/7")
		if !testing.expect(t, there_are(&w, 1), "nobody listens before the answer is there") {
			sync.post(&goes_on)
			hang_up(client)
			return
		}
		for count in 1 ..= 5 {
			post(&w, "/slow/7", fmt.tprintf(`{{"count":%d}}`, count))
		}
		sync.post(&goes_on)
		testing.expect(t, strings.has_prefix(head_of_answer(client), "HTTP/1.1 101 "))
		testing.expect_value(t, hear(client), `text "slowly"`)
		for count in 1 ..= 5 {
			testing.expect_value(t, hear(client), fmt.tprintf(`text {{"team":7,"count":%d}}`, count))
		}
		hang_up(client)
		testing.expect(t, there_are(&w, 0))
	}
}

// Whoever listens is looked at again, although they send nothing: whether they have logged out, whether they are still in
// the team, and whether their key is there. When nobody can say, they get nothing until somebody can.
@(test)
who_listens_is_looked_at_again :: proc(t: ^testing.T) {
	@(static) w: With_Keys
	key, other := new_key(), new_key()
	w.app.looks = {
		usually  = SECOND,
		at_least = 200 * MILLISECOND,
		soon     = 100 * MILLISECOND,
		patience = 700 * MILLISECOND,
	}
	start_with_keys(t, &w, key, contract = proc(app: ^App) {contract_with_readers(app, "0s")})
	defer stop_with_keys(&w)
	context.allocator = context.temp_allocator
	port := w.server.endpoint.port
	listen :: proc(t: ^testing.T, port: int, key: paseto.Local_Key, user: int) -> ^Client {
		token := sealed_with(key, fmt.tprintf(`{{"user":%d`, user), kind = "runik.Reader_Of")
		client := open_socket(t, port, "/teams/7/live", fmt.tprintf("Authorization: Bearer %s\r\n", token))
		testing.expect_value(t, hear(client), `text "in"`)
		return client
	}
	stays, leaves_app, leaves_team, breaks, breaks_for_good := listen(t, port, key, 1), listen(t, port, key, 2), listen(t, port, key, 3), listen(t, port, key, 4), listen(t, port, key, 5)

	sync.atomic_store(&has_left_app[2], true)
	testing.expect_value(t, hear(leaves_app), "closed 4401")
	sync.atomic_store(&has_left_team[3], true)
	testing.expect_value(t, hear(leaves_team), "closed 4403")

	// Nobody can say, so what is told waits. Then somebody can.
	sync.atomic_store(&is_broken[4], true)
	sync.atomic_store(&is_broken[5], true)
	time.sleep(300 * time.Millisecond)
	post(&w, "/teams/7", `{"title":"eggs"}`)
	testing.expect_value(t, hear(stays), `text {"team":7,"title":"eggs"}`)
	testing.expect(t, hears_nothing(breaks))
	sync.atomic_store(&is_broken[4], false)
	testing.expect_value(t, hear(breaks), `text {"team":7,"title":"eggs"}`)
	testing.expect_value(t, hear(breaks_for_good), "closed 4503")

	// The key goes away.
	post(&w, "/teams/7", `{"title":"milk"}`)
	testing.expect_value(t, hear(stays), `text {"team":7,"title":"milk"}`)
	testing.expect_value(t, hear(breaks), `text {"team":7,"title":"milk"}`)
	_ = os.write_entire_file(w.path, paseto.write_key(&other))
	testing.expect_value(t, hear(stays), "closed 4401")
	testing.expect_value(t, hear(breaks), "closed 4401")
	for client in ([]^Client{stays, leaves_app, leaves_team, breaks, breaks_for_good}) {
		hang_up(client)
	}
}

@(private = "file")
said_hello, said_goodbye: int // how often these two have run
@(private = "file")
hello :: proc(caps: ^Known, input: Team) -> string {
	sync.atomic_add(&said_hello, 1)
	return "hello"
}
@(private = "file")
goodbye :: proc(caps: ^Nobody, input: Team) {
	sync.atomic_add(&said_goodbye, 1)
}

// A look at somebody who listens goes as far as the handler. A step after it does not run once more, and what the handler
// returns for such a step has a place all the same.
@(test)
a_look_ends_with_the_handler :: proc(t: ^testing.T) {
	@(static) w: With_Keys
	key := new_key()
	w.app.looks = {
		usually  = 50 * MILLISECOND,
		at_least = 50 * MILLISECOND,
		soon     = 50 * MILLISECOND,
		patience = SECOND,
	}
	start_with_keys(t, &w, key, contract = proc(app: ^App) {
		token(app, Reader_Of, "30d")
		step(app, "step goodbye", type_of(goodbye), goodbye)
		route(app, "GET /teams/:team/live", type_of(hello), hello, takes = {.Bearer}, hears = {Note_Made}, after = {"goodbye"})
		route(app, "POST /teams/:team", type_of(make_note), make_note)
	})
	defer stop_with_keys(&w)
	context.allocator = context.temp_allocator
	token := sealed_with(key, `{"user":1`, kind = "runik.Reader_Of")
	client := open_socket(t, w.server.endpoint.port, "/teams/7/live", fmt.tprintf("Authorization: Bearer %s\r\n", token))
	defer hang_up(client)
	testing.expect_value(t, hear(client), `text "hello"`)
	for since := time.tick_now(); sync.atomic_load(&said_hello) < 3 && time.tick_since(since) < 5 * time.Second; {
		time.sleep(time.Millisecond)
	}
	testing.expect(t, sync.atomic_load(&said_hello) >= 3, "nobody looks again")
	testing.expect_value(t, sync.atomic_load(&said_goodbye), 1)
	post(&w, "/teams/7", `{"title":"eggs"}`)
	testing.expect_value(t, hear(client), `text {"team":7,"title":"eggs"}`)
}

// In an app without logins the request for a WebSocket goes back to the door, and comes in a second time. It is one request.
@(test)
a_wish_for_a_socket_counts_once :: proc(t: ^testing.T) {
	@(static) w: With_Keys
	start_with_keys(t, &w, contract = proc(app: ^App) {
		route(app, "GET /teams/:team/live", type_of(notes_of), notes_of, hears = {Note_Made}, at_most = {3, "1h", "team"})
		route(app, "POST /teams/:team", type_of(make_note), make_note)
	})
	defer stop_with_keys(&w)
	context.allocator = context.temp_allocator
	port := w.server.endpoint.port
	for _ in 0 ..< 3 {
		client := open_socket(t, port, "/teams/7/live")
		testing.expect_value(t, hear(client), `text ["notes","7"]`)
		hang_up(client)
	}
	client, answer := ask_for(port, "/teams/7/live", "")
	testing.expectf(t, client == nil && strings.has_prefix(answer, "HTTP/1.1 429 "), "%s", answer)
}

// What a turn tells goes out once, when the database has saved it, however often it had to start. When nothing is saved,
// nobody hears of it. And when nobody can say whether it is, everybody who may have missed it has to come back.
@(test)
what_is_told_is_what_is_saved :: proc(t: ^testing.T) {
	@(static) w: With_Keys
	@(static) begins, ends: Step
	@(static) in_the_way: int // so many turns before this one is saved
	begins, ends, in_the_way = .Done, .Done, 0
	database := Adapter {
		close  = proc(app: ^App) {},
		begin  = proc(t: ^Turn) -> Step {return begins},
		finish = proc(t: ^Turn, keep: bool) -> Step {
			if keep && in_the_way > 0 {
				in_the_way -= 1
				return .Again
			}
			return ends if keep else .Done
		},
		publish = proc(app: ^App, tellings: []Live_Message) {
			for telling in tellings {
				receive_live(app, telling)
			}
		},
	}
	start_with_keys(t, &w, contract = contract_with_rooms)
	defer stop_with_keys(&w)
	gets_database(&w.app, "POST /teams/:team", &database)
	context.allocator = context.temp_allocator
	listens, other := open_socket(t, w.server.endpoint.port, "/teams/7/live"), open_socket(t, w.server.endpoint.port, "/teams/8/live")
	hear(listens)
	hear(other)
	for c in ([]struct {
			begins, ends: Step,
			in_the_way:   int,
			body, status: string,
			times:        int, // that they hear of it
		} {
			{.Done, .Done, 0, `{"title":"eggs"}`, "200", 1},
			{.Done, .Done, 3, `{"title":"eggs","times":2}`, "200", 2},
			{.Done, .Done, 0, `{"title":"bad"}`, "409", 0},
			{.Done, .Done, 0, `{"title":"fault"}`, "500", 0},
			{.Lost, .Done, 0, `{"title":"eggs"}`, "503", 0},
			{.Done, .Taken, 0, `{"title":"eggs"}`, "500", 0}, // the contract has no word for it
			{.Done, .Done, 1000, `{"title":"eggs"}`, "503", 0},
			{.Done, .Refused, 0, `{"title":"eggs"}`, "503", 0}, // surely not saved
		}) {
		begins, ends, in_the_way = c.begins, c.ends, c.in_the_way
		answer := post(&w, "/teams/7", c.body)
		testing.expectf(t, strings.has_prefix(answer, fmt.tprintf("HTTP/1.1 %s ", c.status)), "%v\n%s", c, answer)
		for _ in 0 ..< c.times {
			testing.expect_value(t, hear(listens), `text {"team":7,"title":"eggs"}`)
		}
		testing.expectf(t, hears_nothing(listens), "after %v something more came", c)
	}
	begins, ends, in_the_way = .Done, .Lost, 0
	testing.expect(t, strings.has_prefix(post(&w, "/teams/7", `{"title":"eggs"}`), "HTTP/1.1 503 "))
	testing.expect_value(t, hear(listens), "closed 4503")
	ends = .Done
	post(&w, "/teams/8", `{"title":"milk"}`)
	testing.expect_value(t, hear(other), `text {"team":8,"title":"milk"}`)
	hang_up(listens)
	hang_up(other)
}

// All that one turn tells comes at once, so there is an end to it.
@(test)
nobody_tells_too_much :: proc(t: ^testing.T) {
	@(static) w: With_Keys
	start_with_keys(t, &w, contract = contract_with_rooms)
	defer stop_with_keys(&w)
	context.allocator = context.temp_allocator
	client := open_socket(t, w.server.endpoint.port, "/teams/7/live")
	defer hang_up(client)
	hear(client)
	testing.expect(t, strings.has_prefix(post(&w, "/teams/7", `{"title":"a","times":1001}`), "HTTP/1.1 500 "))
	big := strings.repeat("a", 30_000)
	testing.expect(t, strings.has_prefix(post(&w, "/teams/7", fmt.tprintf(`{{"title":"%s","times":40}}`, big)), "HTTP/1.1 500 "))
	testing.expect(t, strings.has_prefix(post(&w, "/teams/7", fmt.tprintf(`{{"title":"%s","times":30}}`, big)), "HTTP/1.1 200 "))
	for _ in 0 ..< 30 {
		testing.expect_value(t, len(hear(client)), len(`text {"team":7,"title":""}`) + len(big)) or_break
	}
	testing.expect(t, strings.has_prefix(post(&w, "/teams/7", `{"title":"a","times":1000}`), "HTTP/1.1 200 "))
	for _ in 0 ..< 1000 {
		testing.expect_value(t, hear(client), `text {"team":7,"title":"a"}`) or_break
	}
}

@(private = "file")
looked_at: int // times that the step of the next test but one has run

// A story says what was told, behind the rows. A record has it too, and no line for a look at somebody who listens.
@(test)
what_is_told_stands_in_a_story :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	app: App
	testing.expect_value(t, open_to_try(&app, contract_with_rooms, nil), "")
	defer close(&app)
	line :: proc(route, input, status, response, writes: string) -> string {
		return strings.join({"2026-12-26T09:00:00Z", "-", route, input, status, response, writes}, "\t")
	}
	MADE :: `[["tell","/teams/:team/live",{"team":7,"title":"eggs"}]]`
	for c in ([]struct {
			line:    string,
			problem: string, // with the line
			got:     string, // when the handler does something else
		} {
			{line = line("POST /teams/:team", `{"team":7,"title":"eggs"}`, "200", `"made"`, MADE)},
			{line = line("POST /teams/:team", `{"team":7,"title":"eggs"}`, "200", `"made"`, `[["tell", "/teams/:team/live", {"title":"eggs","team":7}]]`)},
			{line = line("POST /teams/:team", `{"team":7,"title":"eggs"}`, "200", `"made"`, "?")},
			{line = line("POST /teams/:team", `{"team":7,"title":"eggs"}`, "200", `"made"`, "-"), got = `200 "made" ` + MADE},
			{line = line("POST /teams/:team", `{"team":7,"title":"bad"}`, "409", `{"error":"bad_title","message":"no such title, please"}`, "-")},
			{line = line("GET /teams/:team/live", `{"team":7}`, "200", `["notes","7"]`, "-")},
			{line = line("POST /teams/:team", "{}", "200", "-", `[["tell","/teams",{"team":7}]]`), problem = "nobody can listen at /teams"},
			{line = line("POST /teams/:team", "{}", "200", "-", `[["tell","/teams/:team/live",{"team":7}]]`), problem = "title: missing"},
			{line = line("POST /teams/:team", "{}", "200", "-", `[["told","/teams/:team/live",{"team":7}]]`), problem = "no table is called /teams/:team/live"},
			{line = line("-", "-", "-", "-", MADE), problem = "a line without a route only has the rows that are there, in the last column"},
		}) {
		told, problem := read_told(&app, c.line)
		testing.expectf(t, problem == c.problem, "%s\n  expected %q\n  got      %q", c.line, c.problem, problem)
		if c.problem == "" {
			_, got := retell(&app, &told, "a line")
			testing.expect_value(t, got, c.got if c.got != "" else told.expected)
		}
	}
}

@(test)
a_record_has_what_was_told :: proc(t: ^testing.T) {
	@(static) w: With_Keys
	contract :: proc(app: ^App) {
		step(app, "step door", type_of(door), door)
		route(app, "GET /teams/:team/live", type_of(notes_of), notes_of, hears = {Note_Made}, before = {"door"})
		route(app, "POST /teams/:team", type_of(make_note), make_note)
		door :: proc(caps: ^Nobody) {
			sync.atomic_add(&looked_at, 1)
		}
	}
	w.app.looks = {usually = 20 * MILLISECOND, soon = SECOND, patience = SECOND}
	start_with_keys(t, &w, contract = contract, records = true)
	defer stop_with_keys(&w)
	context.allocator = context.temp_allocator
	client := open_socket(t, w.server.endpoint.port, "/teams/7/live")
	defer hang_up(client)
	testing.expect_value(t, hear(client), `text ["notes","7"]`)
	for _ in 0 ..< 5000 {
		if sync.atomic_load(&looked_at) > 3 {
			break
		}
		time.sleep(time.Millisecond)
	}
	testing.expect(t, sync.atomic_load(&looked_at) > 3, "nobody looked at who listens")
	post(&w, "/teams/7", `{"title":"eggs"}`)
	testing.expect_value(t, hear(client), `text {"team":7,"title":"eggs"}`)
	record, lines := lines_of_record(&w)
	testing.expect_value(t, len(lines), 2)
	testing.expect_value(t, [2]string{lines[0][2], lines[0][6]}, [2]string{"GET /teams/:team/live", "-"})
	testing.expect_value(t, [2]string{lines[1][2], lines[1][6]}, [2]string{"POST /teams/:team", `[["tell","/teams/:team/live",{"team":7,"title":"eggs"}]]`})
	again: App
	testing.expect_value(t, open_to_try(&again, contract, nil), "")
	defer close(&again)
	testing.expect_value(t, replay(&again, "record", record), 0)
}

@(test)
bad_rooms_are_named :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	Nothing_Of_It :: struct {text: string}
	Other_Type :: struct {team: string}
	raw :: proc(caps: ^Nobody, input: Team) -> Bytes {return nil}
	reads_and_tells :: proc(caps: ^Tells, input: Team) -> string {return ""}
	step_that_tells :: proc(caps: ^Tells) {}
	look :: proc(caps: ^Nobody, input: Team) -> string {return ""}
	for c in ([]struct {
			contract: proc(app: ^App),
			problem:  string,
		} {
			{proc(app: ^App) {route(app, "POST /a/:team", type_of(make_note), make_note)}, "POST /a/:team: nobody can hear a Note_Made: no operation has it in `hears`"},
			{proc(app: ^App) {route(app, "GET /a/:team", type_of(look), look, hears = {Nothing_Of_It})}, "GET /a/:team: who hears a Nothing_Of_It stands in the path, and it has no field team of the type that this has there"},
			{proc(app: ^App) {route(app, "GET /a/:team", type_of(look), look, hears = {Other_Type})}, "GET /a/:team: who hears a Other_Type stands in the path, and it has no field team of the type that this has there"},
			{proc(app: ^App) {route(app, "POST /a/:team", type_of(look), look, hears = {Note_Made})}, "POST /a/:team: somebody goes on listening after a GET, and its answer is no page and no token"},
			{proc(app: ^App) {route(app, "WS /a/:team", type_of(look), look, hears = {Note_Made})}, "WS /a/:team: the answer to a message is no page and no token, and nothing comes behind it"},
			{proc(app: ^App) {route(app, "GET /a/:team", type_of(raw), raw, hears = {Note_Made})}, "GET /a/:team: the first message is a text, so its answer cannot be bytes"},
			{proc(app: ^App) {route(app, "GET /a/:team", type_of(look), look, hears = {Note_Made}); route(app, "GET /b/:team", type_of(look), look, hears = {Note_Made})}, "GET /b/:team: a Note_Made is heard at GET /a/:team already"},
			{proc(app: ^App) {route(app, "GET /a/:team", type_of(look), look, hears = {Note_Made}); route(app, "GET /b/:team", type_of(reads_and_tells), reads_and_tells)}, "GET /b/:team: it only reads, so it tells nobody anything"},
			{proc(app: ^App) {step(app, "step tells", type_of(step_that_tells), step_that_tells); route(app, "GET /a/:team", type_of(look), look, hears = {Note_Made}, after = {"tells"})}, "GET /a/:team: any page can send a GET, so nothing is told at one, and its step tells does"},
		}) {
		app: App
		problem := open(&app, c.contract)
		testing.expectf(t, strings.has_suffix(problem, c.problem), "expected %q, got %q", c.problem, problem)
	}
}
