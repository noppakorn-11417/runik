#+build !freestanding
package runik

import "core:fmt"
import "core:net"
import "core:os"
import "core:strconv"
import "core:strings"
import "core:sync"
import "core:testing"
import "core:time"
import "paseto"
import "ws"

@(private = "file")
Member :: struct {user: i64, name: string}
@(private = "file")
Nobody_Asks :: struct {now: Time}
@(private = "file")
Known :: struct {now: Time, caller: Member}
@(private = "file")
Find :: struct {
	team:  i64,
	most:  i32 `from:"query" rule:"min=1" default:"3"`,
	title: string `rule:"min=1 max=8"`,
}
@(private = "file")
Found :: struct {team: i64, most: i32, title: string}
@(private = "file")
No_Such_Title :: distinct Failure(404)
@(private = "file")
Find_Error :: union {No_Such_Title}
@(private = "file")
Text :: struct {text: string `from:"body"`}
@(private = "file")
Number :: struct {number: i64 `from:"body"`}
@(private = "file")
Raw :: struct {data: Bytes `from:"body"`}

@(private = "file")
find :: proc(caps: ^Nobody_Asks, input: Find) -> (Found, Find_Error) {
	switch input.title {
	case "gone":
		return {}, No_Such_Title{"no such title"}
	case "fault":
		return {title = "\x00"}, nil // cannot be written, and that is a fault of the handler
	}
	return {input.team, input.most, input.title}, nil
}
@(private = "file")
shout :: proc(caps: ^Nobody_Asks, input: Text) -> string {
	return strings.to_upper(input.text)
}
@(private = "file")
double :: proc(caps: ^Nobody_Asks, input: Number) -> i64 {
	return input.number * 2
}
@(private = "file")
give_back :: proc(caps: ^Nobody_Asks, input: Raw) -> Bytes {
	return input.data
}
@(private = "file")
take :: proc(caps: ^Nobody_Asks, input: Find) {}
@(private = "file")
tick :: proc(caps: ^Nobody_Asks) {}
@(private = "file")
what_time :: proc(caps: ^Nobody_Asks) -> i64 {
	return i64(caps.now)
}
@(private = "file")
who_am_i :: proc(caps: ^Known) -> Member {
	return caps.caller
}

// Every handler is there twice: for a request, and for the messages of a WebSocket.
@(private = "file")
contract_with_messages :: proc(app: ^App) {
	route(app, "WS /ws/now", type_of(what_time), what_time)
	route(app, "POST /find/:team", type_of(find), find)
	route(app, "WS /ws/find/:team", type_of(find), find)
	route(app, "POST /shout", type_of(shout), shout)
	route(app, "WS /ws/shout", type_of(shout), shout)
	route(app, "POST /double", type_of(double), double)
	route(app, "WS /ws/double", type_of(double), double)
	route(app, "POST /raw", type_of(give_back), give_back)
	route(app, "WS /ws/raw", type_of(give_back), give_back)
	route(app, "POST /take/:team", type_of(take), take)
	route(app, "WS /ws/take/:team", type_of(take), take)
	route(app, "POST /tick", type_of(tick), tick)
	route(app, "WS /ws/tick", type_of(tick), tick)
	route(app, "WS /ws/seldom/:team", type_of(take), take, at_most = {2, "1h", "title"})
	route(app, "WS /ws/slow", type_of(shout), shout)
}

// slow_database has no rows, and takes its time. Here a turn that wants a database runs on a thread of its own, so with
// this one there is something to wait for.
@(private)
slow_database := Adapter {
	close  = proc(app: ^App) {},
	begin  = proc(t: ^Turn) -> Step {
		time.sleep(2 * time.Millisecond)
		return .Done
	},
	finish = proc(t: ^Turn, keep: bool) -> Step {return .Done},
}

// gets_database gives it to one operation of an app that is open.
@(private)
gets_database :: proc(app: ^App, pattern: string, adapter: ^Adapter) {
	app.adapter = adapter
	for &r in app.routes {
		r.stores = r.pattern == pattern
	}
}

@(private = "file")
Nobody_Left :: distinct Failure(401)
@(private = "file")
Look_Error :: union {Nobody_Left}
@(private = "file")
Whose :: struct {user: i64}

// The members of the app with logins. The step that looks one up finds a name with the number of the look in it.
@(private = "file")
looks: [10]int
@(private = "file")
has_left: [10]bool

@(private = "file")
look_up_member :: proc(caps: ^Nobody_Asks, input: Whose) -> (Member, Look_Error) {
	count := sync.atomic_add(&looks[input.user], 1) + 1
	if sync.atomic_load(&has_left[input.user]) {
		return {}, Nobody_Left{"log in again"}
	}
	return {input.user, fmt.aprintf("looked up %d", count)}, nil
}

@(private = "file")
contract_with_members :: proc(app: ^App, every: string) {
	token(app, Member, "30d")
	step(app, "step sessionOf", type_of(look_up_member), look_up_member, every = every)
	route(app, "GET /me", type_of(who_am_i), who_am_i, takes = {.Bearer})
	route(app, "WS /ws/me", type_of(who_am_i), who_am_i, takes = {.Bearer})
}

// Client is one end of a WebSocket.
@(private)
Client :: struct {
	socket: net.TCP_Socket,
	codec:  ws.Decoder,
	buf:    [256 * 1024]u8,
}

// wish_for asks for a WebSocket, and does not wait for the answer. `more` are lines of the header.
@(private)
wish_for :: proc(port: int, target: string, more := "") -> (c: ^Client) {
	HANDSHAKE :: "Connection: Upgrade\r\nUpgrade: websocket\r\nSec-WebSocket-Version: 13\r\nSec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\n"
	c = new(Client, context.temp_allocator)
	err: net.Network_Error
	c.socket, err = net.dial_tcp(net.IP4_Loopback, port)
	fmt.assertf(err == nil, "%v", err)
	_ = net.set_option(c.socket, .Receive_Timeout, 10 * time.Second)
	net.send_tcp(c.socket, transmute([]u8)fmt.tprintf("GET %s HTTP/1.1\r\nHost: localhost:8080\r\n%s%s\r\n", target, HANDSHAKE, more))
	return
}

// head_of_answer is what comes before the body, or before the first frame.
@(private)
head_of_answer :: proc(c: ^Client) -> string {
	head := strings.builder_make(context.temp_allocator)
	for !strings.has_suffix(strings.to_string(head), "\r\n\r\n") {
		one: [1]u8
		if n, _ := net.recv_tcp(c.socket, one[:]); n == 0 {
			break
		}
		strings.write_byte(&head, one[0])
	}
	c.codec = {buf = raw_data(c.buf[:]), cap = len(c.buf), flags = {.Client}}
	return strings.to_string(head)
}

// ask_for asks for a WebSocket, and gives the answer when it gets none.
@(private)
ask_for :: proc(port: int, target: string, more := "") -> (c: ^Client, answer: string) {
	c = wish_for(port, target, more)
	if answer = head_of_answer(c); strings.has_prefix(answer, "HTTP/1.1 101 ") {
		return
	}
	size := 0
	for r in header(answer, "Content-Length") {
		size = size * 10 + int(r - '0')
	}
	body := make([]u8, size, context.temp_allocator)
	for got := 0; got < size; {
		n, _ := net.recv_tcp(c.socket, body[got:])
		if n == 0 {
			break
		}
		got += n
	}
	net.close(c.socket)
	return nil, strings.concatenate({answer, string(body)}, context.temp_allocator)
}

@(private)
open_socket :: proc(t: ^testing.T, port: int, target: string, more := "", loc := #caller_location) -> ^Client {
	c, answer := ask_for(port, target, more)
	fmt.assertf(c != nil, "%s: %s", target, answer, loc = loc)
	return c
}

@(private)
say_over :: proc(c: ^Client, text: string, opcode := ws.Opcode.Text) {
	out := make([dynamic]u8, 0, len(text) + 14, context.temp_allocator)
	append(&out, 0x80 | u8(opcode))
	if len(text) < 126 {
		append(&out, 0x80 | u8(len(text)))
	} else {
		append(&out, 0x80 | 126, u8(len(text) >> 8), u8(len(text)))
	}
	key := [4]u8{1, 2, 3, 4}
	append(&out, ..key[:])
	for b, i in transmute([]u8)text {
		append(&out, b ~ key[i & 3])
	}
	net.send_tcp(c.socket, out[:])
}

// hear gives the next message in a short form: "text <what it says>", "binary <…>", "closed 1000", or "gone" when the
// connection ends without a word.
@(private)
hear :: proc(c: ^Client) -> string {
	for {
		event := ws.next(&c.codec, len(c.buf))
		#partial switch event.kind {
		case .Message:
			return fmt.tprintf("%s %s", "text" if event.opcode == .Text else "binary", string(event.payload))
		case .Close:
			return fmt.tprintf("closed %d", event.code)
		case .Failed:
			return fmt.tprintf("failed %d", event.code)
		case .More:
			ws.move_to(&c.codec, raw_data(c.buf[:]), len(c.buf)) // makes room behind what is left
			n, _ := net.recv_tcp(c.socket, c.buf[c.codec.tail:])
			if n <= 0 {
				return "gone"
			}
			c.codec.tail += u32(n)
		}
	}
}

@(private)
hang_up :: proc(c: ^Client) {
	net.close(c.socket)
}

// A message is what the body of a POST is. So both get the same answer, whatever is in them. Where an answer has no place
// for a failure, the status is in the close frame.
@(test)
a_message_gets_the_answer_of_a_request :: proc(t: ^testing.T) {
	@(static) w: With_Keys
	start_with_keys(t, &w, contract = contract_with_messages)
	defer stop_with_keys(&w)
	context.allocator = context.temp_allocator
	port := w.server.endpoint.port
	JSON_INPUTS := []string {
		`{"title":"egg"}`, `{"title":"ไข่"}`, ` { "title" : "egg" } `, `{"title":"a\nb"}`,
		"", "  ", "{}", "[]", "{", "null", "egg", `"egg"`, `{"title":"egg"`, `{"title":"egg"}x`, `{"title":1}`, `{"title":null}`,
		`{"title":""}`, `{"title":"much too long"}`, `{"title":"egg","title":"egg"}`,
		`{"title":"egg","team":8}`, `{"title":"egg","most":2}`, `{"title":"egg","more":2}`,
		`{"title":"gone"}`, `{"title":"fault"}`,
	}
	for c in ([]struct {
			target:  string,
			inputs:  []string,
			is_bare: bool, // the answer is a text or bytes
		} {
			{"/find/7", JSON_INPUTS, false},
			{"/find/-7?most=5", JSON_INPUTS, false},
			{"/find/%37?most=%35", JSON_INPUTS, false},
			{"/take/7", JSON_INPUTS, false},
			{"/tick", {"", "{}", "[]", `{"title":"egg"}`}, false},
			{"/shout", {"", "egg", "ไข่", "a\nb", "\x00", `"egg"`}, true},
			{"/double", {"", "4", "-4", "4.5", "four", " 4", "9223372036854775807"}, true},
			{"/raw", {"", "egg", "ไข่", "a\x00b"}, true},
		}) {
		client := open_socket(t, port, fmt.tprintf("/ws%s", c.target))
		for input in c.inputs {
			answer := exchange(port, fmt.tprintf("POST %s HTTP/1.1\r\nHost: x\r\nConnection: close\r\nContent-Length: %d\r\n\r\n%s", c.target, len(input), input))
			head, _, body := strings.partition(answer, "\r\n\r\n")
			status := head[len("HTTP/1.1 "):][:3]
			want := fmt.tprintf("text %s", body)
			if c.is_bare && status != "200" {
				want = fmt.tprintf("closed 4%s", status)
			}
			say_over(client, input)
			got := hear(client)
			testing.expectf(t, got == want, "%s %q: a message gets %q, and a request %s %q", c.target, input, got, status, body)
			if strings.has_prefix(want, "closed") {
				hang_up(client)
				client = open_socket(t, port, fmt.tprintf("/ws%s", c.target))
			}
		}
		hang_up(client)
	}
}

// The time of a turn is when its message came, although nobody looks at the clock for each one.
@(test)
a_message_has_its_time :: proc(t: ^testing.T) {
	@(static) w: With_Keys
	start_with_keys(t, &w, contract = contract_with_messages)
	defer stop_with_keys(&w)
	context.allocator = context.temp_allocator
	client := open_socket(t, w.server.endpoint.port, "/ws/now")
	defer hang_up(client)
	for _ in 0 ..< 5 {
		before := i64(time_now())
		say_over(client, "")
		got := hear(client)
		after := i64(time_now())
		told, _ := strconv.parse_i64(strings.trim_prefix(got, "text "))
		testing.expectf(t, told >= before - 2 && told <= after + 2, "it came between %d and %d, and its turn says %s", before, after, got)
		time.sleep(3 * time.Millisecond)
	}
}

// Bytes come back as what they came as, and where nobody expects any the connection ends.
@(test)
text_stays_text_and_bytes_stay_bytes :: proc(t: ^testing.T) {
	@(static) w: With_Keys
	start_with_keys(t, &w, contract = contract_with_messages)
	defer stop_with_keys(&w)
	context.allocator = context.temp_allocator
	port := w.server.endpoint.port
	raw := open_socket(t, port, "/ws/raw")
	defer hang_up(raw)
	say_over(raw, "egg")
	say_over(raw, "egg", .Binary)
	say_over(raw, "\xff\x00\xfe", .Binary)
	say_over(raw, "", .Binary)
	for want in ([]string{"text egg", "binary egg", "binary \xff\x00\xfe", "binary "}) {
		testing.expect_value(t, hear(raw), want)
	}
	for target in ([]string{"/ws/find/7", "/ws/shout", "/ws/double", "/ws/tick"}) {
		client := open_socket(t, port, target)
		say_over(client, `{"title":"egg"}`, .Binary)
		testing.expect_value(t, hear(client), "closed 1003")
		hang_up(client)
	}
}

// Whoever gets no WebSocket gets an answer that says why.
@(test)
a_wrong_address_gets_no_websocket :: proc(t: ^testing.T) {
	@(static) w: With_Keys
	start_with_keys(t, &w, contract = contract_with_messages)
	defer stop_with_keys(&w)
	context.allocator = context.temp_allocator
	port := w.server.endpoint.port
	for c in ([][3]string {
		{"/ws/find/seven", "400", `{"error":"invalid","message":"team: wrong type"}`},
		{"/ws/find/7?most=0", "400", `{"error":"invalid","message":"most: min=1"}`},
		{"/ws/find/7?most=many", "400", `{"error":"invalid","message":"most: wrong type"}`},
		{"/ws/find/7?title=egg", "400", `{"error":"invalid","message":"title: this comes in the body, not in the query"}`},
		{"/ws/find/7?more=1", "400", `{"error":"invalid","message":"more: unknown field"}`},
		{"/ws/find/%zz", "400", `{"error":"invalid","message":"the URL is not valid percent-encoding"}`},
		{"/ws/raw?a=1", "400", `{"error":"invalid","message":"this route takes no query"}`},
		{"/ws/nowhere", "404", `{"error":"not_found","message":"no such route"}`},
		{"/tick", "405", `{"error":"method_not_allowed","message":"GET"}`},
	}) {
		client, answer := ask_for(port, c[0])
		testing.expectf(t, client == nil && strings.has_prefix(answer, fmt.tprintf("HTTP/1.1 %s ", c[1])) && strings.has_suffix(answer, c[2]), "%s: %s", c[0], answer)
	}
	// It is a GET that asks for the WebSocket, and one that does not ask hears what this is.
	plain := ask_on(port, "GET /ws/tick")
	testing.expectf(t, strings.has_prefix(plain, "HTTP/1.1 426 ") && strings.has_suffix(plain, `{"error":"upgrade_required","message":"this address is a WebSocket"}`), "%s", plain)
	testing.expect_value(t, header(plain, "Upgrade"), "websocket")
	other := ask_on(port, "GET /ws/tick\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\nSec-WebSocket-Version: 8")
	testing.expectf(t, strings.has_prefix(other, "HTTP/1.1 426 ") && header(other, "Sec-WebSocket-Version") == "13", "%s", other)
	lost := ask_on(port, "GET /ws/tick\r\nSec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\nSec-WebSocket-Version: 13")
	testing.expectf(t, strings.has_prefix(lost, "HTTP/1.1 400 ") && strings.contains(lost, "a proxy has to pass on"), "%s", lost)
	posted := ask_on(port, "POST /ws/tick\r\nContent-Length: 0")
	testing.expectf(t, strings.has_prefix(posted, "HTTP/1.1 405 ") && header(posted, "Allow") == "GET, HEAD, OPTIONS", "%s", posted)
}

// A page of another site could read what comes over a WebSocket. So it gets none, although these apps have no logins. One
// of them has a friend.
@(test)
a_page_of_another_site_gets_no_websocket :: proc(t: ^testing.T) {
	@(static) alone, friendly: With_Keys
	friendly.app.origins = {"https://www.example.com"}
	start_with_keys(t, &alone, contract = contract_with_messages)
	defer stop_with_keys(&alone)
	start_with_keys(t, &friendly, contract = contract_with_messages)
	defer stop_with_keys(&friendly)
	context.allocator = context.temp_allocator
	for c in ([]struct {
			more:  string,
			is_in: [2]bool, // alone, and with the friend
		} {
			{"", true}, // no browser
			{"Origin: http://localhost:8080\r\n", true},
			{"Origin: https://localhost:8080\r\n", true}, // behind a proxy that has the certificate
			{"Origin: https://www.example.com\r\n", {false, true}}, // --origin
			{"Origin: http://localhost:8081\r\n", false},
			{"Origin: http://evil.example\r\n", false},
			{"Origin: http://localhost:8080.evil.example\r\n", false},
			{"Origin: null\r\n", false},
			{"Sec-Fetch-Site: cross-site\r\n", false},
			{"Sec-Fetch-Site: same-site\r\n", false},
			{"Sec-Fetch-Site: same-origin\r\nOrigin: http://localhost:8080\r\n", true},
		}) {
		for w, i in ([]^With_Keys{&alone, &friendly}) {
			client, answer := ask_for(w.server.endpoint.port, "/ws/tick", c.more)
			if client != nil {
				hang_up(client)
			}
			testing.expectf(t, (client != nil) == c.is_in[i], "%q: %s", c.more, answer)
			testing.expectf(t, client != nil || strings.has_prefix(answer, "HTTP/1.1 403 ") && strings.contains(answer, `"cross_site"`), "%q: %s", c.more, answer)
		}
	}
	// A request that nobody can read the answer of goes the way it always went.
	testing.expect(t, strings.has_prefix(ask_on(alone.server.endpoint.port, "POST /tick\r\nContent-Length: 0\r\nOrigin: http://evil.example"), "HTTP/1.1 204 "))
}

// One too many is an answer too. The next one may come.
@(test)
messages_can_come_too_often :: proc(t: ^testing.T) {
	@(static) w: With_Keys
	start_with_keys(t, &w, contract = contract_with_messages)
	defer stop_with_keys(&w)
	context.allocator = context.temp_allocator
	first, second := open_socket(t, w.server.endpoint.port, "/ws/seldom/1"), open_socket(t, w.server.endpoint.port, "/ws/seldom/2")
	defer hang_up(first)
	defer hang_up(second)
	TOO_MANY :: `text {"error":"too_many","message":"too many requests like this one, try again later"}`
	for c in ([]struct {
			by:           ^Client,
			title, wants: string,
		}{{first, "egg", "text "}, {second, "egg", "text "}, {first, "egg", TOO_MANY}, {second, "egg", TOO_MANY}, {first, "milk", "text "}}) {
		say_over(c.by, fmt.tprintf(`{{"title":%q}}`, c.title))
		testing.expect_value(t, hear(c.by), c.wants)
	}
}

// A turn whose handler has to wait runs on another thread here. Its answer finds the way back, also when somebody else
// has left meanwhile, and to nobody when the client itself has.
@(test)
an_answer_from_another_thread_comes_back :: proc(t: ^testing.T) {
	@(static) w: With_Keys
	w.app.threads = 1 // so that all of them come through the same memory
	start_with_keys(t, &w, contract = contract_with_messages)
	defer stop_with_keys(&w)
	gets_database(&w.app, "WS /ws/slow", &slow_database)
	context.allocator = context.temp_allocator
	port := w.server.endpoint.port
	clients: [12]^Client
	for &client, i in clients {
		client = open_socket(t, port, "/ws/slow")
		say_over(client, fmt.tprintf("eggs of %d", i))
		say_over(client, fmt.tprintf("milk of %d", i))
	}
	for client, i in clients {
		if i % 2 == 1 {
			hang_up(client)
			continue
		}
		say_over(client, fmt.tprintf("bread of %d", i))
		for what in ([]string{"EGGS", "MILK", "BREAD"}) {
			testing.expect_value(t, hear(client), fmt.tprintf("text %s OF %d", what, i))
		}
		hang_up(client)
	}
}

// The login of a WebSocket ends as it ends everywhere: it is over, somebody has logged out, or its key is gone. Each of
// them ends the connection at the next message.
@(test)
a_login_ends_with_the_next_message :: proc(t: ^testing.T) {
	@(static) w: With_Keys
	key, other := new_key(), new_key()
	start_with_keys(t, &w, key, contract = proc(app: ^App) {contract_with_members(app, "5m")})
	defer stop_with_keys(&w)
	context.allocator = context.temp_allocator
	port := w.server.endpoint.port
	of :: proc(token: string) -> string {
		return fmt.tprintf("Authorization: Bearer %s\r\n", token)
	}
	claims :: proc(user: int) -> string {
		return fmt.tprintf(`{{"user":%d,"name":"ann"`, user)
	}
	KIND :: "runik.Member"
	OLD :: -5 * time.Minute - time.Second

	client, answer := ask_for(port, "/ws/me")
	testing.expect(t, client == nil && strings.has_prefix(answer, "HTTP/1.1 401 "), answer)
	client, answer = ask_for(port, "/ws/me", of(sealed_with(other, claims(1), kind = KIND)))
	testing.expect(t, client == nil && strings.has_prefix(answer, "HTTP/1.1 401 "), answer)

	// Who is fresh is believed. Who is not is looked up once, and is that from then on.
	fresh := open_socket(t, port, "/ws/me", of(sealed_with(key, claims(1), kind = KIND)))
	old := open_socket(t, port, "/ws/me", of(sealed_with(key, claims(2), from = OLD, kind = KIND)))
	for _ in 0 ..< 3 {
		say_over(fresh, "")
		testing.expect_value(t, hear(fresh), `text {"user":1,"name":"ann"}`)
		say_over(old, "")
		testing.expect_value(t, hear(old), `text {"user":2,"name":"looked up 1"}`)
	}

	left := open_socket(t, port, "/ws/me", of(sealed_with(key, claims(3), from = OLD, kind = KIND)))
	sync.atomic_store(&has_left[3], true)
	say_over(left, "")
	testing.expect_value(t, hear(left), "closed 4401")

	// The times of a token are whole seconds.
	short := open_socket(t, port, "/ws/me", of(sealed_with(key, claims(4), from = -time.Minute, life = time.Minute + 2 * time.Second, kind = KIND)))
	say_over(short, "")
	testing.expect_value(t, hear(short), `text {"user":4,"name":"ann"}`)
	time.sleep(2 * time.Second + 100 * time.Millisecond) // the time of day can move by some milliseconds against the clock of a sleep
	say_over(short, "")
	testing.expect_value(t, hear(short), "closed 4401")

	// The key goes away. The app notices that within a second or so.
	_ = os.write_entire_file(w.path, paseto.write_key(&other))
	ended := ""
	for _ in 0 ..< 100 {
		say_over(fresh, "")
		if ended = hear(fresh); strings.has_prefix(ended, "closed") {
			break
		}
		time.sleep(50 * time.Millisecond)
	}
	testing.expect_value(t, ended, "closed 4401")
	say_over(old, "")
	testing.expect_value(t, hear(old), "closed 4401")
	for one in ([]^Client{fresh, old, left, short}) {
		hang_up(one)
	}
}

// An app that is always sure looks before every message, so a logout is noticed with the next one.
@(test)
who_is_looked_up_every_time_is_out_at_once :: proc(t: ^testing.T) {
	@(static) w: With_Keys
	key := new_key()
	start_with_keys(t, &w, key, contract = proc(app: ^App) {contract_with_members(app, "0s")})
	defer stop_with_keys(&w)
	context.allocator = context.temp_allocator
	client := open_socket(t, w.server.endpoint.port, "/ws/me", fmt.tprintf("Authorization: Bearer %s\r\n", sealed_with(key, `{"user":5,"name":"ann"`, kind = "runik.Member")))
	defer hang_up(client)
	for count in 1 ..= 3 {
		say_over(client, "")
		testing.expect_value(t, hear(client), fmt.tprintf(`text {{"user":5,"name":"looked up %d"}}`, count))
	}
	sync.atomic_store(&has_left[5], true)
	say_over(client, "")
	testing.expect_value(t, hear(client), "closed 4401")
}

// In a record every message is a line, as a request is, and it plays again.
@(test)
a_record_has_a_line_for_every_message :: proc(t: ^testing.T) {
	@(static) w: With_Keys
	start_with_keys(t, &w, contract = contract_with_messages, records = true)
	defer stop_with_keys(&w)
	context.allocator = context.temp_allocator
	port := w.server.endpoint.port
	finds, shouts := open_socket(t, port, "/ws/find/7?most=2"), open_socket(t, port, "/ws/shout")
	defer hang_up(finds)
	defer hang_up(shouts)
	say_over(finds, `{"title":"egg"}`)
	testing.expect_value(t, hear(finds), `text {"team":7,"most":2,"title":"egg"}`)
	say_over(finds, `{"title":"gone"}`)
	testing.expect_value(t, hear(finds), `text {"error":"no_such_title","message":"no such title"}`)
	say_over(shouts, "egg")
	testing.expect_value(t, hear(shouts), "text EGG")

	record, lines := lines_of_record(&w)
	for expected, i in ([][4]string {
		{"WS /ws/find/:team", `{"team":7,"most":2,"title":"egg"}`, "200", `{"team":7,"most":2,"title":"egg"}`},
		{"WS /ws/find/:team", `{"team":7,"most":2,"title":"gone"}`, "404", `{"error":"no_such_title","message":"no such title"}`},
		{"WS /ws/shout", `{"text":"egg"}`, "200", `"EGG"`},
	}) {
		testing.expect_value(t, [4]string{lines[i][2], lines[i][3], lines[i][4], lines[i][5]}, expected)
	}
	again: App
	testing.expect_value(t, open_to_try(&again, contract_with_messages, nil), "")
	defer close(&again)
	testing.expect_value(t, replay(&again, "record", record), 0)
}

// The memory of a turn goes back when its message has an answer, and not when the WebSocket is over.
@(test)
a_message_leaves_nothing_behind :: proc(t: ^testing.T) {
	@(static) w: With_Keys
	w.app.threads = 1
	start_with_keys(t, &w, contract = contract_with_messages)
	defer stop_with_keys(&w)
	context.allocator = context.temp_allocator
	client := open_socket(t, w.server.endpoint.port, "/ws/raw")
	defer hang_up(client)
	say_over(client, "egg")
	testing.expect_value(t, hear(client), "text egg")
	time.sleep(20 * time.Millisecond) // an answer arrives before its memory is given back
	before := sync.atomic_load(&w.server.guest.threads[0].held)
	big := strings.repeat("egg", 10_000)
	for _ in 0 ..< 100 {
		say_over(client, big)
		testing.expect(t, hear(client)[len("text "):] == big)
	}
	time.sleep(20 * time.Millisecond)
	testing.expect_value(t, sync.atomic_load(&w.server.guest.threads[0].held), before)
	when DEV {
		// An app can change while a WebSocket is open. The requests of the other tests are over at some moment.
		is_free := false
		for _ in 0 ..< 1000 {
			if is_free = sync.atomic_load(&dev.busy) == 0; is_free {
				break
			}
			time.sleep(5 * time.Millisecond)
		}
		testing.expect(t, is_free, "an open WebSocket keeps ./dev from taking over a change")
	}
}

// When the app ends, everybody hears that, and whoever is waiting for an answer gets it first.
@(test)
the_app_says_goodbye :: proc(t: ^testing.T) {
	@(static) w: With_Keys
	start_with_keys(t, &w, contract = contract_with_messages)
	gets_database(&w.app, "WS /ws/slow", &slow_database)
	lasting := context.allocator // of what stop_with_keys gives back
	context.allocator = context.temp_allocator
	port := w.server.endpoint.port
	idle, busy := open_socket(t, port, "/ws/tick"), open_socket(t, port, "/ws/slow")
	defer hang_up(idle)
	defer hang_up(busy)
	say_over(idle, "")
	testing.expect_value(t, hear(idle), "text ")
	say_over(busy, "eggs")
	{
		context.allocator = lasting
		stop_with_keys(&w)
	}
	testing.expect_value(t, hear(idle), "closed 1001")
	last := hear(busy)
	if last == "text EGGS" { // unless the app ended before it had read the message
		last = hear(busy)
	}
	testing.expect_value(t, last, "closed 1001")
}

@(test)
bad_messages_are_named :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	Oops :: struct {error: string}
	oops :: proc(caps: ^Nobody_Asks) -> Oops {return {}}
	Waits :: struct {wait: Wait}
	waits :: proc(caps: ^Waits) {}
	Team :: struct {team: i64}
	look :: proc(caps: ^Nobody_Asks, input: Team) {}
	for c in ([]struct {
			contract: proc(app: ^App),
			problem:  string,
		} {
			{proc(app: ^App) {route(app, "WS /a", type_of(oops), oops)}, "WS /a: a client knows by the field `error` that a message has failed, and here the answer has one too"},
			{proc(app: ^App) {route(app, "WS /a", type_of(waits), waits)}, "WS /a: an operation with a WebSocket cannot wait"},
			{proc(app: ^App) {token(app, Member, "1d"); route(app, "WS /a", type_of(who_am_i), who_am_i, takes = {.Bearer}, gives = .Bearer)}, "WS /a: the answer to a message is no page and no token, and nothing comes behind it"},
			{proc(app: ^App) {route(app, "WS /a/:team", type_of(look), look); route(app, "GET /a/:team", type_of(look), look)}, "GET /a/:team matches the same requests as WS /a/:team"},
		}) {
		app: App
		problem := open(&app, c.contract)
		testing.expectf(t, strings.has_suffix(problem, c.problem), "expected %q, got %q", c.problem, problem)
	}
}
