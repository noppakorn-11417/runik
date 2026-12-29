#+build !freestanding
package runik

import "core:fmt"
import "core:net"
import "core:slice"
import "core:strings"
import "core:sync"
import "core:testing"
import "core:thread"
import "core:time"

@(private = "file")
Nobody :: struct {now: Time}
@(private = "file")
Somebody :: struct {user: i64, name: string}
@(private = "file")
Caller :: struct {now: Time, caller: Somebody}
@(private = "file")
Two :: struct {a, b: i64}
@(private = "file")
Greeting :: struct {
	name: string,
	word: string `from:"header"`,
}
@(private = "file")
Greeted :: struct {name, word: string}
@(private = "file")
Text :: struct {text: string}
@(private = "file")
Whole_Text :: struct {text: string `from:"body"`}
@(private = "file")
Lines_In :: struct {lines: []string `from:"body"`}
@(private = "file")
How_Many :: struct {count: i64}
@(private = "file")
Nothing_More :: distinct Failure(410)
@(private = "file")
Rows_Error :: union {Nothing_More}
@(private = "file")
Rows_Caps :: struct {now: Time, sent: Sent(i64)}
@(private = "file")
Tagged_Text :: struct {
	etag: string `from:"header"`,
	text: string,
}

@(private = "file")
add :: proc(caps: ^Nobody, input: Two) -> i64 {
	return input.a + input.b
}
@(private = "file")
greet :: proc(caps: ^Nobody, input: Greeting) -> Greeted {
	return {input.name, input.word}
}
@(private = "file")
give_back :: proc(caps: ^Nobody, input: Whole_Text) -> string {
	return input.text
}
@(private = "file")
shout :: proc(caps: ^Nobody, input: Text) -> Text {
	return {strings.to_upper(input.text)}
}
@(private = "file")
how_long :: proc(caps: ^Nobody, input: Text) -> i64 {
	return i64(len(input.text))
}
@(private = "file")
tagged :: proc(caps: ^Nobody) -> Tagged_Text {
	return {`"v1"`, strings.repeat("eggs and milk. ", 200)}
}
@(private = "file")
who :: proc(caps: ^Caller, input: Text) -> Text {
	return {fmt.aprintf("%s: %d", caps.caller.name, len(input.text))}
}
@(private = "file")
nothing :: proc(caps: ^Nobody) {}

@(private = "file")
contract_of_everything :: proc(app: ^App) {
	token(app, Somebody, "30d")
	route(app, "GET /add", type_of(add), add)
	route(app, "POST /add", type_of(add), add)
	route(app, "GET /greet/:name", type_of(greet), greet)
	route(app, "POST /back", type_of(give_back), give_back)
	route(app, "POST /shout", type_of(shout), shout)
	route(app, "POST /small", type_of(how_long), how_long, max_size = 40)
	route(app, "POST /large", type_of(how_long), how_long, max_size = 1 << 20)
	route(app, "GET /tagged", type_of(tagged), tagged)
	route(app, "GET /me", type_of(who), who, takes = {.Cookie})
	route(app, "POST /me", type_of(who), who, takes = {.Cookie})
	route(app, "DELETE /nothing", type_of(nothing), nothing)
	route(app, "GET /teams/:name/live", type_of(greet_team), greet_team)
	route(app, "WS /ws/shout", type_of(shout), shout)
	web(app, "web", {{"index.html", transmute([]byte)string("<p>hello</p>")}, {"long.js", #load("turn.odin")}})
}
@(private = "file")
Team :: struct {name: string}
@(private = "file")
greet_team :: proc(caps: ^Nobody, input: Team) -> Greeted {
	return {input.name, "team"}
}

// as_a_client_sees_it is an answer, or several, without what depends on the time and on the order and the letters of the names of
// headers. No body here has the start of another answer in it.
@(private = "file")
as_a_client_sees_it :: proc(answers: string) -> string {
	context.allocator = context.temp_allocator
	b := strings.builder_make()
	rest := answers
	for part in strings.split_iterator(&rest, "HTTP/1.1 ") {
		if part == "" {
			continue
		}
		head, _, body := strings.partition(part, "\r\n\r\n")
		status, _, more := strings.partition(head, "\r\n")
		lines := strings.split(more, "\r\n")
		for &line in lines {
			name, _, value := strings.partition(line, ":")
			line = "" if strings.equal_fold(name, "date") else strings.concatenate({strings.to_lower(name), ":", value})
		}
		slice.sort(lines)
		fmt.sbprintfln(&b, "%s\n%s\n(%d bytes) %s", status, strings.trim_space(strings.join(lines, "\n")), len(body), body[:min(len(body), 300)])
	}
	return strings.to_string(b)
}

// What a client sees does not depend on which of the two servers has read its request.
@(test)
both_servers_answer_the_same :: proc(t: ^testing.T) {
	@(static) both: [2]With_Keys
	key := new_key()
	for &w, i in both {
		w.app.alone = i == 1
		w.app.compress = true
		w.app.origins = {"https://friend.example"}
		start_with_keys(t, &w, key, contract = contract_of_everything)
	}
	defer for &w in both {
		stop_with_keys(&w)
	}
	testing.expect(t, both[0].server.host != nil && both[1].server.host == nil)
	context.allocator = context.temp_allocator
	long := strings.repeat("x", 100_000)
	cookie := fmt.aprintf("Cookie: a=1; %s=%s", cookie_name(&both[0].app), sealed_with(key, `{"user":7,"name":"ann"`, kind = "runik.Somebody"))
	last := "Connection: close\n"
	for request in ([]string{ 	// what is before the empty line has \n for the end of each line
			"GET /add?a=1&b=2 HTTP/1.1\nHost: x\n%\n",
			"HEAD /add?a=1&b=2 HTTP/1.1\nHost: x\n%\n",
			"OPTIONS /add HTTP/1.1\nHost: x\n%\n",
			"OPTIONS * HTTP/1.1\nHost: x\n%\n",
			"GET /add?a=x&b=2 HTTP/1.1\nHost: x\n%\n",
			"GET /add?a=1 HTTP/1.1\nHost: x\n%\n",
			"GET /add?a=1&b=%zz HTTP/1.1\nHost: x\n%\n",
			"GET /add?a=1&b=2&c=3 HTTP/1.1\nHost: x\n%\n",
			"GET /greet/a%2Fb%20c?x= HTTP/1.1\nHost: x\nWord: hi\n%\n",
			"GET /greet/a%2Fb%20c HTTP/1.1\nHost: x\nWord: hi\n%\n",
			"GET /greet/ann HTTP/1.1\nHost: x\nword:\n%\n",
			"GET /greet/ann HTTP/1.1\nHost: x\nWORD: \t to be \t\nX: y\n%\n",
			"GET /greet/ann HTTP/1.1\nHost: x\nWord: one\nWord: two\n%\n",
			"GET /greet/ann HTTP/1.1\nHost: x\n%\n",
			"GET /greet/\"<ann>\" HTTP/1.1\nHost: x\nWord: hi\n%\n",
			"GET //add?a=1&b=2 HTTP/1.1\nHost: x\n%\n",
			"GET /add/?a=1&b=2 HTTP/1.1\nHost: x\n%\n",
			"GET /nowhere HTTP/1.1\nHost: x\n%\n",
			"POST /nowhere HTTP/1.1\nHost: x\nContent-Length: 2\n%\n{}",
			"POST /nowhere HTTP/1.1\nHost: x\nTransfer-Encoding: chunked\n%\n2\n{}\n0\n\n",
			"PATCH /add HTTP/1.1\nHost: x\n%\n",
			"BREW /add HTTP/1.1\nHost: x\n%\n",
			"get /add?a=1&b=2 HTTP/1.1\nHost: x\n%\n",
			"GET http://y/add?a=1&b=2 HTTP/1.1\nHost: x\n%\n",
			"GET http://y HTTP/1.1\nHost: x\n%\n",
			"GET http://y?a=1 HTTP/1.1\nHost: x\n%\n",
			"POST /add HTTP/1.1\nHost: x\nContent-Type: application/json\nContent-Length: 13\n%\n{\"a\":1,\"b\":2}",
			"POST /add HTTP/1.1\nHost: x\nContent-Length: 13\n%\n{\"a\":1,\"b\":2}",
			"POST /add HTTP/1.1\nHost: x\nContent-Length: 7\n%\n{\"a\":1,",
			"POST /add HTTP/1.1\nHost: x\nContent-Length: 0\n%\n",
			"POST /add HTTP/1.1\nHost: x\n%\n",
			"POST /add HTTP/1.1\nHost: x\nContent-Type: text/csv\nContent-Length: 13\n%\n{\"a\":1,\"b\":2}",
			"POST /add HTTP/1.1\nHost: x\nContent-Encoding: gzip\nContent-Length: 13\n%\n{\"a\":1,\"b\":2}",
			"POST /add HTTP/1.1\nHost: x\nExpect: 100-continue\nContent-Length: 13\n%\n{\"a\":1,\"b\":2}",
			"POST /shout HTTP/1.1\nHost: x\nTransfer-Encoding: chunked\n%\n9\n{\"text\":\"\n3;x=y\nabc\n2\n\"}\n0\nMore: 1\n\n",
			"POST /shout HTTP/1.1\nHost: x\nTransfer-Encoding: chunked\n%\nz\n{\"text\":\"\n0\n\n",
			"POST /shout HTTP/1.1\nHost: x\nTransfer-Encoding: chunked\nContent-Length: 3\n%\n0\n\n",
			"POST /shout HTTP/1.1\nHost: x\nContent-Length: 3\nContent-Length: 4\n%\nabc",
			"POST /shout HTTP/1.1\nHost: x\nContent-Length: -3\n%\nabc",
			"POST /back HTTP/1.1\nHost: x\nContent-Type: text/plain\nContent-Length: 100000\n%\n" + "LONG",
			"POST /small HTTP/1.1\nHost: x\nContent-Length: 13\n%\n{\"text\":\"ab\"}",
			"POST /small HTTP/1.1\nHost: x\nTransfer-Encoding: chunked\n%\nd\n{\"text\":\"ab\"}\n0\n\n",
			"POST /small HTTP/1.1\nHost: x\nContent-Length: 100011\n%\n{\"text\":\"" + "LONG" + "\"}",
			"POST /large HTTP/1.1\nHost: x\nContent-Length: 100011\n%\n{\"text\":\"" + "LONG" + "\"}",
			"GET /tagged HTTP/1.1\nHost: x\nAccept-Encoding: gzip\n%\n",
			"GET /tagged HTTP/1.1\nHost: x\nIf-None-Match: \"v1\"\n%\n",
			"GET / HTTP/1.1\nHost: x\n%\n",
			"HEAD / HTTP/1.1\nHost: x\n%\n",
			"GET /long.js HTTP/1.1\nHost: x\nAccept-Encoding: br, gzip\n%\n",
			"GET /long.js HTTP/1.1\nHost: x\n%\n",
			"GET /long.js HTTP/1.1\nHost: x\nRange: bytes=10-19\n%\n",
			"GET /long.js HTTP/1.1\nHost: x\nRange: bytes=10-19,30-39\n%\n",
			"GET /long.js HTTP/1.1\nHost: x\nRange: bytes=99999999-\n%\n",
			"GET /me?text=ab HTTP/1.1\nHost: x\nCOOKIE\n%\n",
			"GET /me?text=ab HTTP/1.1\nHost: x\n%\n",
			"POST /me HTTP/1.1\nHost: x\nCOOKIE\nContent-Length: 13\n%\n{\"text\":\"ab\"}",
			"POST /me HTTP/1.1\nHost: x\nContent-Length: 13\n%\n{\"text\":\"ab\"}",
			"POST /me HTTP/1.1\nHost: x\nContent-Length: 100011\n%\n{\"text\":\"" + "LONG" + "\"}",
			"POST /me HTTP/1.1\nHost: x\nCOOKIE\nOrigin: https://friend.example\nContent-Length: 13\n%\n{\"text\":\"ab\"}",
			"POST /me HTTP/1.1\nHost: x\nCOOKIE\nOrigin: https://evil.example\nContent-Length: 13\n%\n{\"text\":\"ab\"}",
			"OPTIONS /me HTTP/1.1\nHost: x\nOrigin: https://friend.example\nAccess-Control-Request-Method: POST\n%\n",
			"OPTIONS /me HTTP/1.1\nHost: x\nOrigin: https://evil.example\nAccess-Control-Request-Method: POST\n%\n",
			"DELETE /nothing HTTP/1.1\nHost: x\n%\n",
			"GET /teams/red/live HTTP/1.1\nHost: x\n%\n",
			"GET /add?a=1&c=" + "9000" + " HTTP/1.1\nHost: x\n%\n",
			"GET /add?a=1&c=" + "LONG" + " HTTP/1.1\nHost: x\n%\n",
			"GET /add?a=1&b=2 HTTP/1.1\nHost: x\nA: 9000\n%\n",
			"GET /add?a=1&b=2 HTTP/1.1\nHost: x\nA: 9000\nB: 9000\n%\n",
			"GET /add?a=1&b=2 HTTP/1.1\nHost: x\n126 LINES%\n",
			"GET /add?a=1&b=2 HTTP/1.1\nHost: x\n127 LINES%\n",
			"GET /add?a=1&b=2 HTTP/1.0\n\n",
			"GET /add?a=1&b=2 HTTP/1.0\nHost: x\nConnection: keep-alive\n\nGET /add?a=2&b=2 HTTP/1.0\n\n",
			"GET /add?a=1&b=2 HTTP/1.1\n%\n",
			"GET /add?a=1&b=2 HTTP/1.1\nHost: x\nHost: y\n%\n",
			"GET /add?a=1&b=2 HTTP/1.1\nHost: x\nBad name: 1\n%\n",
			"GET /add?a=1&b=2 HTTP/1.1\nHost: x\nA: b\n c\n%\n",
			"GET /add?a=1&b=2 HTTP/1.1\nHost : x\n%\n",
			"GET /add?a=1&b=2#here HTTP/1.1\nHost: x\n%\n",
			"GET /add?a=1&b=2\nHost: x\n%\n",
			"GET /add?a=1&b=2 HTTP/2.0\nHost: x\n%\n",
			"GET /add?a=1&b=2 HTTP/1.1\nHost: x\nUpgrade: websocket\nConnection: Upgrade\n\nGET / HTTP/1.1\nHost: x\n%\n",
			"GET /add?a=1&b=2 HTTP/1.1\nHost: x\n\nGET /add?a=3&b=4 HTTP/1.1\nHost: x\n\nGET /nowhere HTTP/1.1\nHost: x\n%\n",
			"POST /back HTTP/1.1\nHost: x\nContent-Type: text/plain\nContent-Length: 3\n\nabcPOST /large HTTP/1.1\nHost: x\nContent-Length: 100011\n\n{\"text\":\"" + "LONG" + "\"}GET / HTTP/1.1\nHost: x\n%\n",
		}) {
		said, _ := strings.replace_all(request, "%\n", strings.concatenate({last, "\n"}))
		said, _ = strings.replace_all(said, "\n", "\r\n")
		said, _ = strings.replace_all(said, "COOKIE", cookie)
		said, _ = strings.replace_all(said, "LONG", long)
		said, _ = strings.replace_all(said, "9000", long[:9000])
		said, _ = strings.replace_all(said, "126 LINES", strings.repeat("Line: x\r\n", 126)) // with the two others it has as many as there may be
		said, _ = strings.replace_all(said, "127 LINES", strings.repeat("Line: x\r\n", 127))
		of: [2]string
		for &w, i in both {
			of[i] = as_a_client_sees_it(exchange(w.server.endpoint.port, said))
		}
		testing.expectf(t, of[0] == of[1] && of[0] != "", "\n%s\n---- with skadi in front\n%s\n---- alone\n%s", request, of[0], of[1])
	}
}

// A database that has to be waited for, until somebody opens its gate.
@(private = "file")
Gate :: struct {
	seen: int, // atomic: so many turns have come to it
	open: sync.Sema,
}
@(private = "file")
gated_database := Adapter {
	close  = proc(app: ^App) {},
	begin  = proc(t: ^Turn) -> Step {
		gate := (^Gate)(t.app.held)
		sync.atomic_add(&gate.seen, 1)
		sync.wait(&gate.open)
		return .Done
	},
	finish = proc(t: ^Turn, keep: bool) -> Step {return .Done},
}

@(private = "file")
gets_gate :: proc(w: ^With_Keys, gate: ^Gate, patterns: ..string) {
	w.app.adapter, w.app.held = &gated_database, gate
	for &r in w.app.routes {
		r.stores = slice.contains(patterns, r.pattern)
	}
}

@(private = "file")
send :: proc(port: int, text: string) -> net.TCP_Socket {
	socket, err := net.dial_tcp(net.IP4_Loopback, port)
	fmt.assertf(err == nil, "%v", err)
	_ = net.set_option(socket, .Receive_Timeout, 10 * time.Second)
	said, _ := strings.replace_all(text, "\n", "\r\n", context.temp_allocator)
	net.send_tcp(socket, transmute([]byte)said)
	return socket
}

// comes_to waits until a number that others change is as it should be, and gives what it is after ten seconds otherwise.
@(private = "file")
comes_to :: proc(it: ^int, is_right: proc(n: int) -> bool) -> (n: int) {
	for _ in 0 ..< 2000 {
		if n = sync.atomic_load(it); is_right(n) {
			return
		}
		time.sleep(5 * time.Millisecond)
	}
	return
}

// The handler of a request that waits comes to its words when skadi has long read others into the same place.
@(test)
a_request_that_waits_keeps_its_words :: proc(t: ^testing.T) {
	@(static) w: With_Keys
	@(static) gate: Gate
	w.app.threads = 1
	start_with_keys(t, &w, new_key(), contract = contract_of_everything)
	defer stop_with_keys(&w)
	gets_gate(&w, &gate, "GET /greet/:name", "POST /shout")
	context.allocator = context.temp_allocator
	port := w.server.endpoint.port
	asks := send(port, "GET /greet/ann HTTP/1.1\nHost: x\nWord: the first one\nConnection: close\n\n")
	brings := send(port, "POST /shout HTTP/1.1\nHost: x\nConnection: close\nContent-Length: 25\n\n{\"text\":\"what it brings\"}")
	testing.expect_value(t, comes_to(&gate.seen, proc(n: int) -> bool {return n == 1}), 1) // the other one is behind it in the line
	others := fmt.tprintf("GET /add?a=1&b=2\r\nX: %s", strings.repeat("z", 7000))
	for _ in 0 ..< 600 { // 4 MB, and so much more than skadi reads into before it begins again at the start
		answer := ask_on(port, others)
		testing.expect(t, strings.has_suffix(answer, "\r\n\r\n3"), answer)
	}
	sync.post(&gate.open, 2)
	asked, brought := rest_of(asks), rest_of(brings)
	testing.expect(t, strings.has_suffix(asked, `{"name":"ann","word":"the first one"}`), asked)
	testing.expect(t, strings.has_suffix(brought, `{"text":"WHAT IT BRINGS"}`), brought)
}

// Who does not wait for the answer to its handshake has said something already when the connection goes to the other server.
@(test)
the_first_messages_come_with_the_handshake :: proc(t: ^testing.T) {
	@(static) w: With_Keys
	w.app.threads = 1
	start_with_keys(t, &w, new_key(), contract = contract_of_everything)
	defer stop_with_keys(&w)
	context.allocator = context.temp_allocator
	MESSAGES :: 2000
	said := strings.builder_make()
	strings.write_string(&said, "GET /ws/shout HTTP/1.1\nHost: x\nConnection: Upgrade\nUpgrade: websocket\nSec-WebSocket-Version: 13\nSec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\n\n")
	for i in 0 ..< MESSAGES {
		text := fmt.tprintf(`{{"text":"n%4d"}}`, i)
		strings.write_bytes(&said, {0x81, 0x80 | u8(len(text)), 0, 0, 0, 0}) // with a key of zeros, a client says it as it is
		strings.write_string(&said, text)
	}
	c := new(Client)
	c.socket = send(w.server.endpoint.port, strings.to_string(said))
	defer net.close(c.socket)
	testing.expect(t, strings.has_prefix(head_of_answer(c), "HTTP/1.1 101 "))
	for i in 0 ..< MESSAGES {
		heard := hear(c)
		if expected := fmt.tprintf(`text {{"text":"N%4d"}}`, i); heard != expected {
			testing.expectf(t, false, "%d: %s and not %s", i, heard, expected)
			break
		}
	}
}

// What skadi keeps for its clients counts as what this program does, and goes when they go.
@(test)
half_a_body_is_counted :: proc(t: ^testing.T) {
	@(static) w: With_Keys
	w.app.threads = 1
	start_with_keys(t, &w, new_key(), contract = contract_of_everything)
	defer stop_with_keys(&w)
	context.allocator = context.temp_allocator
	held := &w.server.guest.threads[0].held
	ask_on(w.server.endpoint.port, "GET /add?a=1&b=2") // now it has what it keeps for the next ones
	@(static) before: int
	before = sync.atomic_load(held)
	half: [20]net.TCP_Socket
	for &socket in half {
		socket = send(w.server.endpoint.port, "")
	}
	// The one from before is still there for a moment.
	silent := comes_to(held, proc(n: int) -> bool {return n >= before + 19 * 8192})
	testing.expectf(t, silent >= before + 19 * 8192, "%d bytes are counted for 20 who say nothing", silent - before)
	for socket in half {
		net.close(socket)
	}
	for &socket in half { // as much as skadi reads itself in an app with logins
		socket = send(w.server.endpoint.port, strings.concatenate({"POST /back HTTP/1.1\nHost: x\nContent-Type: text/plain\nContent-Length: 16000\n\n", strings.repeat("x", 15_000)}))
	}
	most := comes_to(held, proc(n: int) -> bool {return n >= before + 20 * (8192 + 15_000)})
	testing.expectf(t, most >= before + 20 * (8192 + 15_000), "%d bytes are counted for 300,000 and 20 connections", most - before)
	for socket in half {
		net.close(socket)
	}
	least := comes_to(held, proc(n: int) -> bool {return n <= before})
	testing.expectf(t, least <= before, "%d bytes stay", least - before)
}

// A connection that went to the other server is still one of its thread. So whoever comes goes to the thread where fewer are, also when
// all of them are WebSockets.
@(test)
who_comes_goes_where_fewer_are :: proc(t: ^testing.T) {
	@(static) w: With_Keys
	w.app.threads = 2
	start_with_keys(t, &w, new_key(), contract = contract_of_everything)
	defer stop_with_keys(&w)
	context.allocator = context.temp_allocator
	port := w.server.endpoint.port
	on_first :: proc() -> int {
		return sync.atomic_load(&w.server.host.server.crew.members[0].others)
	}
	// opens one, waits until it is counted, and says whether it is on the first thread.
	opens :: proc(t: ^testing.T, port: int) -> (c: ^Client, is_first: bool) {
		before := on_first()
		c = open_socket(t, port, "/ws/shout")
		say_over(c, `{"text":"a"}`)
		testing.expect_value(t, hear(c), `text {"text":"A"}`)
		return c, on_first() > before
	}
	first, second: [dynamic]^Client
	for _ in 0 ..< 8 {
		c, is_first := opens(t, port)
		append(&first if is_first else &second, c)
	}
	testing.expectf(t, len(first) == 4 && len(second) == 4, "%d are on one thread, and %d on the other", len(first), len(second))
	for c in first {
		net.close(c.socket)
	}
	for _ in 0 ..< 1000 {
		if on_first() == 0 {
			break
		}
		time.sleep(5 * time.Millisecond)
	}
	for i in 0 ..< 4 {
		_, is_first := opens(t, port)
		testing.expectf(t, is_first, "%d: it is where four are, and not where %d are", i, on_first())
	}
}

// The server ends when everybody has the answer that he waits for: also who waits for a database, and who has not said everything yet,
// whichever of the two is first. Whoever has said nothing is let go.
@(test)
the_end_waits_for_the_last_answer :: proc(t: ^testing.T) {
	@(static) ends: [2]With_Keys
	@(static) gates: [2]Gate
	for &w, i in ends {
		gate := &gates[i]
		w.app.threads = 1
		start_with_keys(t, &w, new_key(), contract = contract_of_everything)
		gets_gate(&w, gate, "GET /greet/:name")
		lasting := context.allocator
		context.allocator = context.temp_allocator
		port := w.server.endpoint.port
		silent := send(port, "")
		waits := send(port, "GET /greet/ann HTTP/1.1\nHost: x\nWord: hi\n\n")
		testing.expect_value(t, comes_to(&gate.seen, proc(n: int) -> bool {return n == 1}), 1)
		slow := send(port, "POST /shout HTTP/1.1\nHost: x\nContent-Length: 13\n\n{\"text\"")
		ask_on(port, "GET /add?a=1&b=2") // the thread has seen the others when it answers this one
		end_serving(w.server)
		testing.expect_value(t, rest_of(silent), "") // from here on it ends
		for step in 0 ..< 2 {
			if step == i {
				sync.post(&gate.open)
				waited := rest_of(waits)
				testing.expect(t, strings.has_suffix(waited, `{"name":"ann","word":"hi"}`), waited)
			} else {
				net.send_tcp(slow, transmute([]byte)string(`:"ab"}`))
				came := rest_of(slow)
				testing.expect(t, strings.has_suffix(came, `{"text":"AB"}`), came)
			}
			if step == 0 {
				testing.expect(t, !thread.is_done(w.thread), "it ends without the last one")
			}
		}
		for _ in 0 ..< 1000 {
			if thread.is_done(w.thread) {
				break
			}
			time.sleep(10 * time.Millisecond)
		}
		context.allocator = lasting
		if !testing.expect(t, thread.is_done(w.thread), "it does not end") {
			return
		}
		is_over_with_keys(&w)
	}
}
