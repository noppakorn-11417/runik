#+build !freestanding
package runik

import "base:runtime"
import "core:fmt"
import "core:net"
import "core:strconv"
import "core:strings"
import "core:sync"
import "core:testing"
import "core:thread"
import "core:time"
import "live"

@(private = "file")
Nobody :: struct {now: Time}
@(private = "file")
Item :: struct {text: string `rule:"min=1 max=8"`, count: i64 `default:"1"`}
@(private = "file")
Taken :: struct {lines, sum: i64, first, last: string}
@(private = "file")
Items :: struct {lines: []Item `from:"stream"`}
@(private = "file")
Texts :: struct {
	least: i64 `from:"query" default:"0"`,
	lines: []string `from:"stream"`,
}
@(private = "file")
Raw :: struct {data: Bytes `from:"stream"`}
@(private = "file")
So_Far :: struct($T: typeid) {now: Time, so_far: T}
@(private = "file")
Bad_Item :: distinct Failure(409)
@(private = "file")
Item_Error :: union {Bad_Item}

@(private = "file")
take_items :: proc(caps: ^So_Far(Taken), input: Items) -> (taken: Taken, err: Item_Error) {
	taken = caps.so_far
	for item, i in input.lines {
		if item.text == "bad" {
			return {}, Bad_Item{"no such item"}
		}
		if taken.lines == 0 && i == 0 {
			taken.first = item.text
		}
		taken.last = item.text
		taken.sum += item.count
	}
	taken.lines += i64(len(input.lines))
	switch taken.last {
	case "signal":
		sync.atomic_add(&signals, 1)
	case "arrived":
		sync.atomic_add(&arrivals, 1)
	}
	return
}
// For the two tests that have to know when a piece was taken.
@(private = "file")
signals: int
@(private = "file")
arrivals: int

@(private = "file")
take_texts :: proc(caps: ^So_Far(string), input: Texts) -> string {
	return strings.concatenate({caps.so_far, "|" if len(input.lines) > 0 && caps.so_far != "" else "", strings.join(input.lines, "|")})
}
@(private = "file")
take_bytes :: proc(caps: ^So_Far(i64), input: Raw) -> i64 {
	sum := caps.so_far
	for b in input.data {
		sum = sum * 31 + i64(b) + 1
	}
	return sum
}
@(private = "file")
drop_bytes :: proc(caps: ^Nobody, input: Raw) {}
// keep returns as many bytes for the next piece as its first line says.
@(private = "file")
keep :: proc(caps: ^So_Far(string), input: Texts) -> string {
	if caps.so_far != "" || len(input.lines) == 0 {
		return "ok"
	}
	return strings.repeat("x", strconv.parse_int(input.lines[0]) or_else 0)
}
@(private = "file")
small :: proc(caps: ^Nobody, input: Item) -> string {
	return input.text
}

@(private = "file")
Row :: struct {id: i64, text: string}
@(private = "file")
Which :: struct {
	sizes: string, // of the texts, as in "60*200 4000*3"
	key:   int,
}
@(private = "file")
Sending :: struct($T: typeid) {now: Time, sent: Sent(T)}
@(private = "file")
No_More :: distinct Failure(410)
@(private = "file")
No_More_Error :: union {No_More}

@(private = "file")
made: [16]int // how many pieces a test has had made, by its key

@(private = "file")
give_rows :: proc(caps: ^Sending(Row), input: Which) -> []Row {
	sync.atomic_add(&made[input.key], 1)
	rows: [dynamic]Row
	sizes, id := input.sizes, i64(0)
	assert(caps.sent.count == caps.sent.last.id, "the last row is not the one that went out last")
	for part in strings.split_iterator(&sizes, " ") {
		size, _, count := strings.partition(part, "*")
		for _ in 0 ..< (strconv.parse_int(count) or_else 0) {
			id += 1
			if id > caps.sent.last.id && len(rows) < caps.sent.room {
				append(&rows, Row{id, strings.repeat("x", strconv.parse_int(size) or_else 0)})
			}
		}
	}
	return rows[:]
}
@(private = "file")
How_Many :: struct {rows: i64, key: int}
@(private = "file")
give_texts :: proc(caps: ^Sending(string), input: How_Many) -> []string {
	sync.atomic_add(&made[input.key], 1)
	rows := make([]string, min(i64(caps.sent.room), input.rows - caps.sent.count))
	for &row, i in rows {
		row = fmt.aprintf("%d,ข้าว", caps.sent.count + i64(i))
	}
	return rows
}
@(private = "file")
give_empty_lines :: proc(caps: ^Sending(string), input: How_Many) -> []string {
	return make([]string, min(i64(caps.sent.room), input.rows - caps.sent.count))
}
@(private = "file")
give_bytes :: proc(caps: ^Sending(Bytes), input: How_Many) -> Bytes {
	sync.atomic_add(&made[input.key], 1)
	data := make(Bytes, min(i64(caps.sent.room), input.rows - caps.sent.count))
	for &b, i in data {
		b = u8(caps.sent.count + i64(i))
	}
	return data
}
// fail_after gives so many rows, one for each piece, and then goes wrong in the way that `how` says.
@(private = "file")
Fails :: struct {rows: i64, how: string}
@(private = "file")
fail_after :: proc(caps: ^Sending(string), input: Fails) -> ([]string, No_More_Error) {
	rows := make([]string, 1)
	rows[0] = "row"
	if caps.sent.count >= input.rows {
		switch input.how {
		case "failure":
			return nil, No_More{"no more"}
		case "line":
			rows[0] = "two\nlines"
		case "zero":
			rows[0] = "a\x00b"
		}
	}
	return rows, nil
}

@(private = "file")
contract_with_streams :: proc(app: ^App) {
	route(app, "POST /items", type_of(take_items), take_items, max_size = 1 << 20)
	route(app, "POST /texts", type_of(take_texts), take_texts, max_size = 1 << 20)
	route(app, "POST /bytes", type_of(take_bytes), take_bytes, max_size = 100 << 20)
	route(app, "POST /drop", type_of(drop_bytes), drop_bytes, max_size = 100 << 20)
	route(app, "POST /keep", type_of(keep), keep, max_size = 1 << 20)
	route(app, "POST /small", type_of(small), small, max_size = 40)
	route(app, "POST /seldom", type_of(take_texts), take_texts, max_size = 1 << 20, at_most = {2, "1h", "least"})
	route(app, "GET /rows", type_of(give_rows), give_rows)
	route(app, "GET /texts", type_of(give_texts), give_texts, content = "text/csv; charset=utf-8", says = {{"content-disposition", `attachment; filename="a.csv"`}})
	route(app, "GET /bytes", type_of(give_bytes), give_bytes)
	route(app, "GET /fails", type_of(fail_after), fail_after)
}

@(private = "file")
status_of :: proc(answer: string) -> string {
	return answer[len("HTTP/1.1 "):][:3] if len(answer) > 12 else answer
}

// body_of takes the chunks of an answer apart. Without the last one, which is empty, it is not whole.
@(private = "file")
body_of :: proc(answer: string) -> (body: string, is_whole: bool) {
	_, _, rest := strings.partition(answer, "\r\n\r\n")
	if header(answer, "Transfer-Encoding") != "chunked" {
		return rest, true
	}
	b := strings.builder_make(context.temp_allocator)
	for {
		size, end, behind := strings.partition(rest, "\r\n")
		n, is_size := strconv.parse_int(size, 16)
		if end == "" || !is_size || len(behind) < n + 2 {
			return strings.to_string(b), false
		}
		if n == 0 {
			return strings.to_string(b), true
		}
		strings.write_string(&b, behind[:n])
		rest = behind[n + 2:]
	}
}

// post sends a body in chunks of these sizes, one after the other, or with its length when there are none.
@(private = "file")
post :: proc(port: int, target, body: string, sizes: []int = nil, more := "") -> string {
	b := strings.builder_make(context.temp_allocator)
	fmt.sbprintf(&b, "POST %s HTTP/1.1\r\nHost: x\r\nConnection: close\r\n%s", target, more)
	if len(sizes) == 0 {
		fmt.sbprintf(&b, "Content-Length: %d\r\n\r\n%s", len(body), body)
		return exchange(port, strings.to_string(b))
	}
	strings.write_string(&b, "Transfer-Encoding: chunked\r\n\r\n")
	rest := body
	for i := 0; rest != ""; i += 1 {
		n := min(sizes[i % len(sizes)], len(rest))
		fmt.sbprintf(&b, "%x\r\n%s\r\n", n, rest[:n])
		rest = rest[n:]
	}
	strings.write_string(&b, "0\r\n\r\n")
	return exchange(port, strings.to_string(b))
}

@(private = "file")
items_of :: proc(count: int) -> string {
	b := strings.builder_make(context.temp_allocator)
	for i in 0 ..< count {
		fmt.sbprintf(&b, "{{\"text\":\"n%d\",\"count\":%d}}\n", i, i)
	}
	return strings.to_string(b)
}

// Wherever the network cuts a body, and however it says how long that is, the handler comes to the same.
@(test)
a_body_comes_piece_by_piece :: proc(t: ^testing.T) {
	@(static) w: With_Keys
	start_with_keys(t, &w, contract = contract_with_streams)
	defer stop_with_keys(&w)
	context.allocator = context.temp_allocator
	port := w.server.endpoint.port
	CUTS := [][]int{nil, {1 << 20}, {1, 2, 3}, {7, 1000, 1}, {40_000, 3}}
	for count in ([]int{0, 1, 2, 499, 500, 501, 2500}) {
		body := items_of(count)
		want := fmt.tprintf(`{{"lines":%d,"sum":%d,"first":"%s","last":"%s"}}`, count, count * (count - 1) / 2, "n0" if count > 0 else "", fmt.tprintf("n%d", count - 1) if count > 0 else "")
		for cuts in CUTS {
			answer := post(port, "/items", body, cuts)
			got, _ := body_of(answer)
			testing.expectf(t, status_of(answer) == "200" && got == want && header(answer, "Content-Type") == "application/json", "%d lines, cut at %v: %s", count, cuts, answer)
		}
		out, _ := call(&w.app, "POST", "/items", body)
		testing.expect_value(t, out.response, want)
	}
	// A line of JSON that has nothing in it is none, the last one needs no end, and a mark of UTF-8 may stand in front.
	for c in ([][2]string {
			{"\ufeff{\"text\":\"a\"}\r\n\r\n  \n{\"text\":\"b\"}", `{"lines":2,"sum":2,"first":"a","last":"b"}`},
			{"\n\n\n", `{"lines":0,"sum":0,"first":"","last":""}`},
			{` { "text" : "a" , "count" : 5 } `, `{"lines":1,"sum":5,"first":"a","last":"a"}`},
		}) {
		for cuts in CUTS {
			got, _ := body_of(post(port, "/items", c[0], cuts))
			testing.expectf(t, got == c[1], "%q: %s", c[0], got)
		}
	}
	// A text is all of its line.
	for c in ([][2]string {
			{"", ""},
			{"a", "a"},
			{"\ufeffข้าว\r\n b \n\n\"c\"\n", `ข้าว| b ||"c"`},
			{"a\n\n", "a|"},
			{"a\rb\r\r\n", "a\rb\r"},
		}) {
		for cuts in CUTS {
			answer := post(port, "/texts", c[0], cuts)
			got, _ := body_of(answer)
			testing.expectf(t, got == c[1] && status_of(answer) == "200", "%q: %s", c[0], answer)
		}
	}
	// And bytes are what came.
	data := make([]byte, 700_000)
	sum := i64(0)
	for &b, i in data {
		b = u8(i * i >> 3)
		sum = sum * 31 + i64(b) + 1
	}
	for cuts in ([][]int{nil, {1 << 20}, {5000, 1, 300_000}}) {
		got, _ := body_of(post(port, "/bytes", string(data), cuts))
		testing.expect_value(t, got, fmt.tprint(sum))
	}
	gone := post(port, "/drop", string(data))
	testing.expect(t, status_of(gone) == "204" && strings.has_suffix(gone, "\r\n\r\n"), gone)
}

// Whoever sends a wrong line hears which one it is, wherever that is in its piece.
@(test)
a_wrong_line_has_its_number :: proc(t: ^testing.T) {
	@(static) w: With_Keys
	start_with_keys(t, &w, contract = contract_with_streams)
	defer stop_with_keys(&w)
	context.allocator = context.temp_allocator
	port := w.server.endpoint.port
	long := strings.repeat("x", 256 * 1024)
	for c in ([]struct {target, before, line, says: string} {
			{"/items", "", `{}`, "text: missing"},
			{"/items", "{\"text\":\"a\"}\n\n", `{"text":""}`, "text: min=1"},
			{"/items", items_of(700), `{"text":"much too long"}`, "text: max=8"},
			{"/items", items_of(1200), `{"text":"a","more":1}`, "more: unknown field"},
			{"/items", items_of(3), `{"text":1}`, "text: wrong type"},
			{"/items", items_of(3), `{"text":"a"`, "not valid JSON"},
			{"/items", items_of(3), `{"text":"a"}{"text":"b"}`, "not valid JSON"},
			{"/items", items_of(3), "\"\xff\"", "not valid JSON"},
			{"/items", items_of(3), `null`, "wrong type"},
			{"/texts", "a\n\n", "a\x00b", "not a text that can be stored"},
			{"/texts", "a\n", "\xff", "not a text that can be stored"},
			{"/texts", "a\n", strings.concatenate({long, "y"}), "it has more than 256 KB"},
		}) {
		for end in ([]string{"", "\n", "\n{\"text\":\"b\"}\n"}) {
			for cuts in ([][]int{nil, {1 << 20}, {90, 3}}) {
				if len(cuts) == 2 && len(c.line) > 1000 {
					continue
				}
				answer := post(port, c.target, strings.concatenate({c.before, c.line, end}), cuts)
				got, _ := body_of(answer)
				want := fmt.tprintf(`{{"error":"invalid","message":"line %d: %s"}}`, strings.count(c.before, "\n") + 1, c.says)
				testing.expectf(t, status_of(answer) == "400" && got == want, "%d lines and %q: %s", strings.count(c.before, "\n"), c.line[:min(len(c.line), 40)], answer)
			}
		}
	}
	whole, _ := body_of(post(port, "/bytes", long))
	testing.expect(t, whole != "")
	kept := post(port, "/keep", strings.concatenate({"3\n", long, "\n"}))
	testing.expect(t, status_of(kept) == "200", kept)
	// What is wrong with the rest of the request is said before anybody reads the body.
	for line in ([]string{"/texts?least=x", "/texts?more=1", "/items?a=1"}) {
		answer := post(port, line, items_of(3))
		testing.expect(t, status_of(answer) == "400" && !strings.contains(answer, "line "), answer)
	}
	bad := post(port, "/items", strings.concatenate({items_of(2000), `{"text":"bad"}`}))
	testing.expect(t, status_of(bad) == "409" && strings.has_suffix(bad, `{"error":"bad_item","message":"no such item"}`), bad)
}

// Of a line nobody knows how long it gets before it ends. When it is too long already, nobody waits for the rest of it.
@(test)
a_line_that_never_ends_is_refused :: proc(t: ^testing.T) {
	@(static) w: With_Keys
	start_with_keys(t, &w, contract = contract_with_streams)
	defer stop_with_keys(&w)
	context.allocator = context.temp_allocator
	socket, _ := net.dial_tcp(net.IP4_Loopback, w.server.endpoint.port)
	_ = net.set_option(socket, .Receive_Timeout, 10 * time.Second)
	net.send_tcp(socket, transmute([]byte)fmt.tprintf("POST /texts HTTP/1.1\r\nHost: x\r\nConnection: close\r\nContent-Length: %d\r\n\r\na\n%s", 1 << 20, strings.repeat("x", 300 << 10)))
	answer := rest_of(socket)
	testing.expect(t, status_of(answer) == "400" && strings.has_suffix(answer, `"message":"line 2: it has more than 256 KB"}`), answer)
}

// The contract says how much a body may have, and so much is all right, whether it comes piece by piece or at once.
@(test)
a_body_has_its_size :: proc(t: ^testing.T) {
	@(static) w: With_Keys
	start_with_keys(t, &w, contract = contract_with_streams)
	defer stop_with_keys(&w)
	context.allocator = context.temp_allocator
	port := w.server.endpoint.port
	fits := strings.repeat("x\n", 1 << 19)
	for cuts in ([][]int{nil, {50_000}}) {
		testing.expect_value(t, status_of(post(port, "/items", strings.repeat("\n", 1 << 20), cuts)), "200")
		testing.expect_value(t, status_of(post(port, "/texts", fits, cuts)), "500") // it keeps all of them
		testing.expect_value(t, status_of(post(port, "/items", strings.repeat("\n", 1 << 20 + 1), cuts)), "413")
		testing.expect_value(t, status_of(post(port, "/small", `{"text":"eggs","count":10000000000000001}`, cuts)), "413")
		answer := post(port, "/small", `{"text":"eggs","count":1000000000000001}`, cuts)
		testing.expect(t, status_of(answer) == "200" && strings.has_suffix(answer, "eggs"), answer)
	}
}

// What a handler keeps from piece to piece stays small, or a long body would fill the memory.
@(test)
a_handler_keeps_little_between_two_pieces :: proc(t: ^testing.T) {
	@(static) w: With_Keys
	start_with_keys(t, &w, contract = contract_with_streams)
	defer stop_with_keys(&w)
	context.allocator = context.temp_allocator
	for c in ([][2]string{{"0", "200"}, {"65520", "200"}, {"65521", "500"}, {"66560", "500"}, {"3000000", "500"}}) {
		answer := post(w.server.endpoint.port, "/keep", c[0])
		testing.expectf(t, status_of(answer) == c[1], "%s bytes: %s", c[0], answer)
	}
}

@(private = "file")
expect_rows :: proc(t: ^testing.T, answer, sizes: string, loc := #caller_location) {
	body, is_whole := body_of(answer)
	testing.expectf(t, status_of(answer) == "200" && is_whole && header(answer, "Content-Type") == "application/jsonl", "%s", answer[:min(len(answer), 300)], loc = loc)
	id := 0
	rest := sizes
	for part in strings.split_iterator(&rest, " ") {
		size, _, count := strings.partition(part, "*")
		text := strings.repeat("x", strconv.parse_int(size) or_else 0)
		for _ in 0 ..< (strconv.parse_int(count) or_else 0) {
			id += 1
			line, _ := strings.split_iterator(&body, "\n")
			if want := fmt.tprintf(`{{"id":%d,"text":"%s"}}`, id, text); line != want {
				testing.expectf(t, false, "%s: row %d is %s", sizes, id, line[:min(len(line), 80)], loc = loc)
				return
			}
		}
	}
	testing.expectf(t, body == "", "%s: more than its rows: %s", sizes, body[:min(len(body), 80)], loc = loc)
}

// All rows go out, small ones and large ones and whichever come first. A piece follows their size, so many small ones
// are few pieces, also behind a large one.
@(test)
an_answer_goes_out_piece_by_piece :: proc(t: ^testing.T) {
	@(static) w: With_Keys
	start_with_keys(t, &w, contract = contract_with_streams)
	defer stop_with_keys(&w)
	context.allocator = context.temp_allocator
	port := w.server.endpoint.port
	for c, i in ([]struct {sizes: string, most: int} {
			{"60*0", 1},
			{"60*1", 2},
			{"60*100", 2},
			{"60*101", 3},
			{"60*20000", 14},
			{"4000*1000", 25},
			{"60*300 4000*100 300000*5 60*5000", 25},
			{"300000*5 60*5000 4000*100", 25},
			{"4000*100 300000*5 60*5000", 25},
		}) {
		sync.atomic_store(&made[i], 0)
		expect_rows(t, ask_on(port, fmt.tprintf("GET /rows?sizes=%s&key=%d", strings.join(strings.split(c.sizes, " "), "+"), i)), c.sizes)
		testing.expectf(t, sync.atomic_load(&made[i]) <= c.most, "%s took %d pieces, and not %d", c.sizes, made[i], c.most)
	}
	for rows in ([]int{0, 1, 100, 6001}) {
		answer := ask_on(port, fmt.tprintf("GET /texts?rows=%d&key=9", rows))
		body, is_whole := body_of(answer)
		testing.expectf(t, is_whole && strings.count(body, "\n") == rows && (rows == 0 || strings.has_suffix(body, fmt.tprintf("\n%d,ข้าว\n", rows - 1)) || rows == 1 && body == "0,ข้าว\n"), "%d rows: %s", rows, body[max(0, len(body) - 60):])
		testing.expect(t, header(answer, "Content-Type") == "text/csv; charset=utf-8" && header(answer, "content-disposition") == `attachment; filename="a.csv"` && header(answer, "X-Content-Type-Options") == "nosniff", answer[:min(len(answer), 400)])
	}
	for size in ([]int{0, 1, 262_144, 262_145, 1_000_000}) {
		answer := ask_on(port, fmt.tprintf("GET /bytes?rows=%d&key=9", size))
		body, is_whole := body_of(answer)
		is_right := is_whole && len(body) == size
		for b, i in transmute([]byte)body {
			is_right &&= b == u8(i)
		}
		testing.expectf(t, is_right && header(answer, "Content-Type") == "application/octet-stream", "%d bytes: %d came", size, len(body))
	}
	// An old client does not know chunks, and a HEAD hears no body and no length.
	old := exchange(port, "GET /bytes?rows=300000&key=9 HTTP/1.0\r\n\r\n")
	_, _, body := strings.partition(old, "\r\n\r\n")
	testing.expect_value(t, len(body), 300_000)
	sync.atomic_store(&made[10], 0)
	head := ask_on(port, "HEAD /bytes?rows=3000000&key=10")
	testing.expect(t, status_of(head) == "200" && strings.has_suffix(head, "\r\n\r\n") && header(head, "Content-Length") == "" && header(head, "Transfer-Encoding") == "chunked", head)
	testing.expect_value(t, sync.atomic_load(&made[10]), 1)
	out, _ := call(&w.app, "GET", "/texts?rows=3&key=9", "")
	testing.expect_value(t, out.page, "0,ข้าว\n1,ข้าว\n2,ข้าว\n")
}

// The first piece can fail like any other answer. After that the client has a 200 already, so it only notices that the end is
// missing.
@(test)
an_answer_that_goes_wrong_breaks_off :: proc(t: ^testing.T) {
	@(static) w: With_Keys
	start_with_keys(t, &w, contract = contract_with_streams)
	defer stop_with_keys(&w)
	context.allocator = context.temp_allocator
	for c in ([][2]string{{"failure", "410"}, {"line", "500"}, {"zero", "500"}}) {
		first := ask_on(w.server.endpoint.port, fmt.tprintf("GET /fails?rows=0&how=%s", c[0]))
		_, is_whole := body_of(first)
		testing.expect(t, status_of(first) == c[1] && is_whole && header(first, "Content-Type") == "application/json", first)
		later := ask_on(w.server.endpoint.port, fmt.tprintf("GET /fails?rows=3&how=%s", c[0]))
		body: string
		body, is_whole = body_of(later)
		testing.expect(t, status_of(later) == "200" && !is_whole && body == "row\nrow\nrow\n", later)
		// HTTP/1.0 has no chunks, and an answer is whole there when the connection ends in order. So it must not.
		socket, _ := net.dial_tcp(net.IP4_Loopback, w.server.endpoint.port)
		defer net.close(socket)
		net.send_tcp(socket, transmute([]byte)fmt.tprintf("GET /fails?rows=3&how=%s HTTP/1.0\r\n\r\n", c[0]))
		room: [1024]byte
		for {
			n, err := net.recv_tcp(socket, room[:])
			if err != nil {
				break
			}
			if !testing.expectf(t, n > 0, "%s: a client of HTTP/1.0 takes what it has for the whole answer", c[0]) {
				break
			}
		}
	}
}

// largest_chunk is the number of bytes in the largest piece of an answer.
@(private = "file")
largest_chunk :: proc(answer: string) -> (largest: int) {
	_, _, rest := strings.partition(answer, "\r\n\r\n")
	for rest != "" {
		size, _, behind := strings.partition(rest, "\r\n")
		n := strconv.parse_int(size, 16) or_else 0
		largest = max(largest, n)
		rest = behind[min(n + 2, len(behind)):]
	}
	return
}

// The first piece has a hundred rows, whatever is in them. When that is too much to keep for a client, it is made again.
@(test)
a_piece_of_large_rows_gets_smaller :: proc(t: ^testing.T) {
	@(static) w: With_Keys
	start_with_keys(t, &w, contract = contract_with_streams)
	defer stop_with_keys(&w)
	context.allocator = context.temp_allocator
	answer := ask_on(w.server.endpoint.port, "GET /rows?sizes=100000*30&key=13")
	body, is_whole := body_of(answer)
	testing.expectf(t, is_whole && strings.count(body, "\n") == 30, "%d of 30 rows, whole: %v", strings.count(body, "\n"), is_whole)
	testing.expectf(t, largest_chunk(answer) <= 512 * 1024, "a piece has %d bytes", largest_chunk(answer))
	at := 0
	for line in strings.split_lines_iterator(&body) {
		at += 1
		testing.expectf(t, strings.has_prefix(line, fmt.tprintf(`{{"id":%d,`, at)), "row %d is %s", at, line[:min(20, len(line))])
	}
	// One row goes out, however large it is.
	alone := ask_on(w.server.endpoint.port, "GET /rows?sizes=2000000*2&key=13")
	body, is_whole = body_of(alone)
	testing.expectf(t, is_whole && len(body) > 4_000_000 && strings.count(body, "\n") == 2, "%d bytes, whole: %v", len(body), is_whole)
}

// settles waits until what the thread of the server holds stays between these for a while, and gives the last that it has seen. In
// the middle of a turn it can be anything.
@(private = "file")
settles :: proc(w: ^With_Keys, least, most: int) -> (held: int, ok: bool) {
	good := 0
	for _ in 0 ..< 2000 {
		held = sync.atomic_load(&w.server.guest.threads[0].held)
		good = good + 1 if held >= least && held <= most else 0
		if good == 30 {
			return held, true
		}
		time.sleep(20 * time.Millisecond)
	}
	return held, false
}

// What a stream keeps for its client counts with the memory of the requests: a line whose end has not come, and a piece that nobody
// takes. So many slow clients cannot fill it, and nothing of it stays when they are gone. When there is no room, new ones are turned
// away, and whoever has begun gets everything.
@(test)
what_a_stream_keeps_is_counted :: proc(t: ^testing.T) {
	@(static) w: With_Keys
	w.app.threads = 1
	start_with_keys(t, &w, contract = contract_with_streams)
	defer stop_with_keys(&w)
	context.allocator = context.temp_allocator
	when SANITIZED {
		return // there nobody knows how much it is
	}
	// Nobody is sent away for being slow, however busy this machine is, or for what the kernel of Linux keeps for them.
	w.server.guest.opts.body_limits.min, w.server.guest.opts.response_limits.min = time.Hour, time.Hour
	w.server.guest.opts.kept_by_kernel = nil
	clients: [40]net.TCP_Socket
	come :: proc(w: ^With_Keys, clients: []net.TCP_Socket, text: string) {
		for &client in clients {
			client, _ = net.dial_tcp(net.IP4_Loopback, w.server.endpoint.port)
			net.set_option(client, .Receive_Timeout, 60 * time.Second)
			net.send_tcp(client, transmute([]byte)text)
		}
	}
	leave :: proc(clients: []net.TCP_Socket) {
		for &client in clients {
			if client != {} {
				net.close(client)
			}
			client = {}
		}
	}
	are_forgotten :: proc(t: ^testing.T, w: ^With_Keys, clients: []net.TCP_Socket) -> bool {
		leave(clients)
		held, has_room := settles(w, 0, 1 << 20)
		return testing.expectf(t, has_room, "%d KB are still held when all have gone", held / 1024)
	}
	defer leave(clients[:])

	BEGUN :: 100_000 // bytes of a line
	head := "POST /texts HTTP/1.1\r\nHost: x\r\nConnection: close\r\nContent-Length: 1000000\r\n\r\n"
	come(&w, clients[:], strings.concatenate({head, strings.repeat("x", BEGUN)}))
	held, is_so := settles(&w, len(clients) * BEGUN, max(int))
	if !testing.expectf(t, is_so, "%d clients have sent %d KB of a line each, and %d KB are counted", len(clients), BEGUN / 1000, held / 1024) || !are_forgotten(t, &w, clients[:]) {
		return
	}

	LIMIT :: 4 << 20
	ROWS :: 1000 // of 20 KB each, which is more than the buffers of the system take
	ASKS :: "GET /rows?sizes=20000*%d&key=12 HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n"
	w.server.guest.opts.memory = LIMIT
	come(&w, clients[:], fmt.tprintf(ASKS, ROWS))
	first: [len(clients)][12]byte
	served := 0
	for client, i in clients {
		net.recv_tcp(client, first[i][:]) // and nothing of the rest
		served += int(string(first[i][:]) == "HTTP/1.1 200")
	}
	// Each of them has a row at least on its way, which nobody takes.
	held, is_so = settles(&w, min(served * 20_000, LIMIT / 4), LIMIT)
	if !testing.expectf(t, is_so && served > 0 && served < len(clients), "%d clients of %d were let in, %d KB are held, and %d KB are the limit", served, len(clients), held / 1024, LIMIT / 1024) {
		return
	}
	// Now they hold more than the half that a new one needs to be free, and less than three quarters.
	w.server.guest.opts.memory = held / 10 * 14
	for &client, i in clients {
		if string(first[i][:]) == "HTTP/1.1 200" {
			runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD() // it is 20 MB, several times
			socket := client
			client = {} // rest_of closes it. A second time it could be the socket of somebody else
			body, is_whole := body_of(strings.concatenate({string(first[i][:]), rest_of(socket)}))
			if !testing.expectf(t, is_whole && strings.count(body, "\n") == ROWS, "one that was let in got %d of %d rows, whole: %v", strings.count(body, "\n"), ROWS, is_whole) {
				return
			}
		}
	}
	if !are_forgotten(t, &w, clients[:]) {
		return
	}

	// All of these have begun, and then there is less room than they hold. When they go on some have to end, and not all of them.
	w.server.guest.opts.memory = 1 << 30
	come(&w, clients[:], fmt.tprintf(ASKS, 3 * ROWS)) // and nobody takes all of it below
	held, is_so = settles(&w, 2 * LIMIT, max(int))
	if !testing.expectf(t, is_so, "%d clients take nothing, and %d KB are held", len(clients), held / 1024) {
		return
	}
	w.server.guest.opts.memory = LIMIT
	taken := make([]byte, 64 * 1024)
	for round := 0; round < 200 && sync.atomic_load(&w.server.guest.threads[0].held) > LIMIT; round += 1 {
		for client in clients {
			net.recv_tcp(client, taken)
		}
	}
	held, is_so = settles(&w, LIMIT / 4, LIMIT)
	if testing.expectf(t, is_so, "those that are left hold %d KB, and %d KB are the limit", held / 1024, LIMIT / 1024) {
		are_forgotten(t, &w, clients[:])
	}
}

// ---- people who come with a password each

@(private = "file")
Hashing :: struct {now: Time, so_far: i64, passwords: Passwords(No_Failure)}
@(private = "file")
bring_people :: proc(caps: ^Hashing, input: Texts) -> i64 {
	for line in input.lines {
		_ = hash(&caps.passwords, line)
	}
	return caps.so_far + i64(len(input.lines))
}

// A turn may make ten hashes. A piece with more of them is made again with fewer.
@(test)
people_come_with_a_password_each :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	app: App
	testing.expect_value(t, open(&app, proc(app: ^App) {
			route(app, "POST /people", type_of(bring_people), bring_people, max_size = 1 << 20)
		}), "")
	defer close(&app)
	out, _ := call(&app, "POST", "/people", strings.repeat("secret\n", 11))
	testing.expectf(t, out.status == 200 && out.page == "11", "%v", out)
}

// wait_for waits until something is so, and says whether it came to that.
@(private = "file")
wait_for :: proc(it: ^int, least: int) -> bool {
	for _ in 0 ..< 2000 {
		if sync.atomic_load(it) >= least {
			return true
		}
		time.sleep(5 * time.Millisecond)
	}
	return false
}

// Nothing is made for a client that takes nothing. When it goes on, so does the answer, and it is all there.
@(test)
nothing_piles_up_for_a_slow_client :: proc(t: ^testing.T) {
	@(static) w: With_Keys
	w.app.threads = 1
	start_with_keys(t, &w, contract = contract_with_streams)
	defer stop_with_keys(&w)
	context.allocator = context.temp_allocator
	SIZE :: 60_000_000
	KEY :: 11
	sync.atomic_store(&made[KEY], 0)
	socket, _ := net.dial_tcp(net.IP4_Loopback, w.server.endpoint.port)
	net.send_tcp(socket, transmute([]byte)fmt.tprintf("GET /bytes?rows=%d&key=%d HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n", SIZE, KEY))
	testing.expect(t, wait_for(&made[KEY], 1))
	for before := -1; sync.atomic_load(&made[KEY]) != before; {
		before = sync.atomic_load(&made[KEY]) // until the buffers of the system are full
		time.sleep(100 * time.Millisecond)
	}
	ahead := sync.atomic_load(&made[KEY])
	held := sync.atomic_load(&w.server.guest.threads[0].held)
	testing.expectf(t, ahead < SIZE / (256 * 1024) / 2, "%d pieces were made for a client that takes none", ahead)
	testing.expectf(t, held < 1 << 20, "%d bytes are kept for it", held)
	body, is_whole := body_of(rest_of(socket))
	testing.expect(t, is_whole && len(body) == SIZE)
}

// A gate that a handler waits at, on the thread for handlers in this program.
@(private = "file")
Gate :: struct {
	seen: int, // pieces that have come to it
	open: sync.Sema,
}
@(private = "file")
gate: Gate
@(private = "file")
wait_at_gate :: proc(caps: ^So_Far(i64), input: Raw) -> i64 {
	sync.atomic_add(&gate.seen, 1)
	sync.wait(&gate.open)
	return caps.so_far + i64(len(input.data))
}

// The next piece is read when this one is saved. So a client cannot send faster than that, and the memory stays small.
@(test)
a_client_waits_until_a_piece_is_saved :: proc(t: ^testing.T) {
	@(static) w: With_Keys
	w.app.threads = 1
	start_with_keys(t, &w, contract = proc(app: ^App) {
		route(app, "POST /gate", type_of(wait_at_gate), wait_at_gate, max_size = 100 << 20)
	})
	defer stop_with_keys(&w)
	gets_database(&w.app, "POST /gate", &slow_database)
	context.allocator = context.temp_allocator
	SIZE :: 40 << 20
	@(static) socket: net.TCP_Socket
	socket, _ = net.dial_tcp(net.IP4_Loopback, w.server.endpoint.port)
	net.send_tcp(socket, transmute([]byte)fmt.tprintf("POST /gate HTTP/1.1\r\nHost: x\r\nConnection: close\r\nContent-Length: %d\r\n\r\n", SIZE))
	@(static) sent: int
	sync.atomic_store(&sent, 0)
	sender := thread.create_and_start(proc() {
		some := make([]byte, 1 << 20)
		defer delete(some)
		for _ in 0 ..< SIZE >> 20 {
			if n, err := net.send_tcp(socket, some); err != nil || n < len(some) {
				return
			}
			sync.atomic_add(&sent, 1)
		}
	})
	testing.expect(t, wait_for(&gate.seen, 1))
	for before := -1; sync.atomic_load(&sent) != before; {
		before = sync.atomic_load(&sent)
		time.sleep(100 * time.Millisecond)
	}
	testing.expectf(t, sync.atomic_load(&sent) < SIZE >> 21, "%d MB were taken while the first piece was not saved", sent)
	testing.expect_value(t, sync.atomic_load(&gate.seen), 1)
	testing.expect(t, sync.atomic_load(&w.server.guest.threads[0].held) < 1 << 20)
	sync.post(&gate.open, SIZE) // more than there are pieces
	answer := rest_of(socket)
	thread.join(sender)
	thread.destroy(sender)
	testing.expect(t, strings.has_suffix(answer, fmt.tprint(SIZE)), answer)
}

// A handler that has to wait runs on another thread here. Its pieces find the way back, in both directions, and also when a
// client leaves in the middle.
@(test)
pieces_from_another_thread_come_back :: proc(t: ^testing.T) {
	@(static) w: With_Keys
	w.app.threads = 1
	start_with_keys(t, &w, contract = contract_with_streams)
	defer stop_with_keys(&w)
	w.app.adapter = &slow_database
	for &r in w.app.routes {
		r.stores = true
	}
	context.allocator = context.temp_allocator
	port := w.server.endpoint.port
	body := items_of(1200)
	for i in 0 ..< 12 {
		if i % 2 == 0 { // somebody leaves
			socket, _ := net.dial_tcp(net.IP4_Loopback, port)
			if i % 4 == 0 {
				net.send_tcp(socket, transmute([]byte)fmt.tprintf("POST /items HTTP/1.1\r\nHost: x\r\nContent-Length: %d\r\n\r\n%s", len(body), body[:len(body) / 2]))
			} else {
				net.send_tcp(socket, transmute([]byte)string("GET /bytes?rows=90000000&key=12 HTTP/1.1\r\nHost: x\r\n\r\n"))
				room: [100]byte
				net.recv_tcp(socket, room[:])
			}
			net.close(socket)
		}
		answer := post(port, "/items", body, {5000})
		testing.expect(t, strings.has_suffix(answer, `{"lines":1200,"sum":719400,"first":"n0","last":"n1199"}`), answer)
		expect_rows(t, ask_on(port, "GET /rows?sizes=60*350&key=12"), "60*350")
	}
	bad := post(port, "/items", strings.concatenate({body, `{"text":"bad"}`}))
	testing.expect(t, status_of(bad) == "409", bad)
	_, is_whole := body_of(ask_on(port, "GET /fails?rows=2&how=failure"))
	testing.expect(t, !is_whole)
}

// The memory of a stream goes back piece by piece, and all of it when it is over.
@(test)
a_stream_leaves_nothing_behind :: proc(t: ^testing.T) {
	@(static) w: With_Keys
	w.app.threads = 1
	start_with_keys(t, &w, contract = contract_with_streams)
	defer stop_with_keys(&w)
	context.allocator = context.temp_allocator
	port := w.server.endpoint.port
	// comes_down waits until the server holds no more than this, because an answer arrives before its memory is given back. After
	// ten seconds it says how much it is.
	comes_down :: proc(most: int) -> (held: int) {
		for _ in 0 ..< 1000 {
			if held = sync.atomic_load(&w.server.guest.threads[0].held); held <= most {
				return
			}
			time.sleep(10 * time.Millisecond)
		}
		return
	}
	body := strings.concatenate({items_of(6000), "{\"text\":\"arrived\"}\n"})
	for _ in 0 ..< 10 {
		testing.expect_value(t, status_of(post(port, "/items", body, {30_000})), "200")
		testing.expect_value(t, status_of(ask_on(port, "GET /rows?sizes=60*3000&key=13")), "200")
		testing.expect_value(t, status_of(post(port, "/items", "nonsense")), "400")
		ask_on(port, "GET /fails?rows=2&how=failure")
		// And one who goes away in the middle.
		before := sync.atomic_load(&arrivals)
		gone, _ := net.dial_tcp(net.IP4_Loopback, port)
		net.send_tcp(gone, transmute([]byte)string("POST /items HTTP/1.1\r\nHost: x\r\nContent-Length: 1000\r\n\r\n{\"text\":\"arrived\"}\n"))
		testing.expect(t, wait_for(&arrivals, before + 1))
		net.close(gone)
	}
	testing.expect_value(t, comes_down(0), 0)
	// Whoever takes their time holds little meanwhile.
	before := sync.atomic_load(&arrivals)
	socket, _ := net.dial_tcp(net.IP4_Loopback, port)
	net.send_tcp(socket, transmute([]byte)fmt.tprintf("POST /items HTTP/1.1\r\nHost: x\r\nConnection: close\r\nContent-Length: %d\r\n\r\n%s", len(body) + 1, body))
	testing.expect(t, wait_for(&arrivals, before + 1))
	waiting := comes_down(150 << 10)
	testing.expectf(t, waiting <= 150 << 10, "%d bytes for one who waits", waiting)
	net.send_tcp(socket, transmute([]byte)string("\n"))
	testing.expect(t, strings.has_suffix(rest_of(socket), `"last":"arrived"}`))
	testing.expect_value(t, comes_down(0), 0)
}

@(private = "file")
Member :: struct {user: i64, name: string}
@(private = "file")
Members_In :: struct {now: Time, caller: Member, so_far: i64}
@(private = "file")
Members_Out :: struct {now: Time, caller: Member, sent: Sent(string)}
@(private = "file")
Whose :: struct {user: i64}
@(private = "file")
Nobody_Left :: distinct Failure(401)
@(private = "file")
Look_Error :: union {Nobody_Left}
@(private = "file")
looks: [10]int
@(private = "file")
has_left: [10]bool
@(private = "file")
taken: [10]int // pieces of each user

@(private = "file")
look_up_member :: proc(caps: ^Nobody, input: Whose) -> (Member, Look_Error) {
	count := sync.atomic_add(&looks[input.user], 1) + 1
	if sync.atomic_load(&has_left[input.user]) {
		return {}, Nobody_Left{"log in again"}
	}
	return {input.user, fmt.aprintf("looked up %d", count)}, nil
}
@(private = "file")
take_from_member :: proc(caps: ^Members_In, input: Texts) -> i64 {
	sync.atomic_add(&taken[caps.caller.user], 1)
	return caps.so_far + i64(len(input.lines))
}
// give_to_member gives a row for each piece.
@(private = "file")
give_to_member :: proc(caps: ^Members_Out) -> []string {
	sync.atomic_add(&taken[caps.caller.user], 1)
	if caps.sent.count == 300 { // more than anybody waits for
		return nil
	}
	rows := make([]string, 1)
	rows[0] = fmt.aprintf("%s %s", caps.caller.name, strings.repeat("x", 100_000))
	return rows
}
@(private = "file")
contract_with_members :: proc(app: ^App, every: string) {
	token(app, Member, "30d")
	step(app, "step sessionOf", type_of(look_up_member), look_up_member, every = every)
	route(app, "POST /in", type_of(take_from_member), take_from_member, takes = {.Bearer, .Cookie}, max_size = 1 << 20)
	route(app, "GET /out", type_of(give_to_member), give_to_member, takes = {.Bearer})
}

// A login can end while a stream is under way. Whoever sends hears a 401 for the rest, and whoever gets rows gets no more.
@(test)
a_login_ends_in_the_middle_of_a_stream :: proc(t: ^testing.T) {
	@(static) sure, seldom: With_Keys
	key := new_key()
	start_with_keys(t, &sure, key, contract = proc(app: ^App) {contract_with_members(app, "0s")})
	defer stop_with_keys(&sure)
	start_with_keys(t, &seldom, key, contract = proc(app: ^App) {contract_with_members(app, "5m")})
	defer stop_with_keys(&seldom)
	context.allocator = context.temp_allocator
	begin :: proc(w: ^With_Keys, line, token, body: string) -> net.TCP_Socket {
		socket, _ := net.dial_tcp(net.IP4_Loopback, w.server.endpoint.port)
		net.send_tcp(socket, transmute([]byte)fmt.tprintf("%s HTTP/1.1\r\nHost: x\r\nConnection: close\r\nAuthorization: Bearer %s\r\n%s", line, token, body))
		return socket
	}
	claims :: proc(user: int) -> string {
		return fmt.tprintf(`{{"user":%d,"name":"ann"`, user)
	}
	KIND :: "runik.Member"
	FIRST :: "Content-Length: 4\r\n\r\na\n"

	// The step has let the first piece in, and not the next one.
	socket := begin(&sure, "POST /in", sealed_with(key, claims(1), kind = KIND), FIRST)
	testing.expect(t, wait_for(&taken[1], 1))
	sync.atomic_store(&has_left[1], true)
	net.send_tcp(socket, transmute([]byte)string("b\n"))
	answer := rest_of(socket)
	testing.expect(t, status_of(answer) == "401" && strings.has_suffix(answer, `{"error":"nobody_left","message":"log in again"}`), answer)
	testing.expect_value(t, sync.atomic_load(&taken[1]), 1)

	socket = begin(&sure, "GET /out", sealed_with(key, claims(2), kind = KIND), "\r\n")
	testing.expect(t, wait_for(&taken[2], 1))
	sync.atomic_store(&has_left[2], true)
	answer = rest_of(socket)
	body, is_whole := body_of(answer)
	testing.expect(t, status_of(answer) == "200" && !is_whole && strings.has_prefix(body, "looked up 1 ") && !strings.contains(body, "error"), body[:min(len(body), 200)])

	// The token itself is over. Its times are whole seconds.
	socket = begin(&seldom, "POST /in", sealed_with(key, claims(3), from = -time.Minute, life = time.Minute + 5 * time.Second, kind = KIND), FIRST)
	testing.expect(t, wait_for(&taken[3], 1))
	other := begin(&seldom, "GET /out", sealed_with(key, claims(4), from = -time.Minute, life = time.Minute + 5 * time.Second, kind = KIND), "\r\n")
	testing.expect(t, wait_for(&taken[4], 1))
	time.sleep(5 * time.Second)
	net.send_tcp(socket, transmute([]byte)string("b\n"))
	answer = rest_of(socket)
	testing.expect(t, status_of(answer) == "401" && strings.has_suffix(answer, `{"error":"unauthenticated","message":"log in first"}`), answer)
	testing.expect_value(t, sync.atomic_load(&taken[3]), 1)
	_, is_whole = body_of(rest_of(other))
	testing.expect(t, !is_whole)

	// Who was looked up once is that for all of its pieces, and a browser gets the new cookie with the answer.
	old := sealed_with(key, claims(5), from = -5 * time.Minute - time.Second, kind = KIND)
	answer = post(seldom.server.endpoint.port, "/in", "a\nb\nc\n", {2}, fmt.tprintf("Cookie: %s=%s\r\n", cookie_name(&seldom.app), old))
	testing.expect(t, strings.has_suffix(answer, "\r\n\r\n3") && header(answer, "Set-Cookie") != "" && header(answer, "Cache-Control") == "no-store", answer)
	testing.expect_value(t, sync.atomic_load(&looks[5]), 1)
	fresh := post(seldom.server.endpoint.port, "/in", "a\n", more = fmt.tprintf("Cookie: %s=%s\r\n", cookie_name(&seldom.app), sealed_with(key, claims(6), kind = KIND)))
	testing.expect(t, strings.has_suffix(fresh, "\r\n\r\n1") && header(fresh, "Set-Cookie") == "", fresh)
	stranger := post(seldom.server.endpoint.port, "/in", "a\n")
	testing.expect(t, status_of(stranger) == "401", stranger)
}

// A stream is one request, however many pieces it has.
@(test)
a_stream_counts_once :: proc(t: ^testing.T) {
	@(static) w: With_Keys
	start_with_keys(t, &w, contract = contract_with_streams)
	defer stop_with_keys(&w)
	context.allocator = context.temp_allocator
	for want in ([]string{"200", "200", "429"}) {
		answer := post(w.server.endpoint.port, "/seldom?least=1", "a\nb\nc\nd\n", {2})
		testing.expect(t, status_of(answer) == want && (header(answer, "Retry-After") != "") == (want == "429"), answer)
	}
	testing.expect_value(t, status_of(post(w.server.endpoint.port, "/seldom?least=2", "a\n")), "200")
}

@(private = "file")
Room :: struct {room: i64}
@(private = "file")
Shout :: struct {room: i64, text: string}
@(private = "file")
Shouts :: struct {now: Time, so_far: i64, shout: Tell(Shout)}
@(private = "file")
To_Room :: struct {
	room:  i64,
	lines: []string `from:"stream"`,
}
@(private = "file")
listen_in :: proc(caps: ^Nobody, input: Room) -> string {
	return "hello"
}
@(private = "file")
shout_all :: proc(caps: ^Shouts, input: To_Room) -> i64 {
	for line in input.lines {
		times, _ := strconv.parse_int(line)
		for _ in 0 ..< times {
			tell(&caps.shout, Shout{input.room, line})
		}
	}
	return caps.so_far + i64(len(input.lines))
}

// A piece that is too much for one turn is made again in smaller ones, and nobody notices: nothing of it was saved or told.
@(test)
a_piece_that_is_too_much_gets_smaller :: proc(t: ^testing.T) {
	@(static) w: With_Keys
	start_with_keys(t, &w, contract = proc(app: ^App) {
		route(app, "GET /rooms/:room", type_of(listen_in), listen_in, hears = {Shout})
		route(app, "POST /rooms/:room", type_of(shout_all), shout_all, max_size = 1 << 20)
	})
	defer stop_with_keys(&w)
	context.allocator = context.temp_allocator
	port := w.server.endpoint.port
	client := open_socket(t, port, "/rooms/7")
	defer hang_up(client)
	testing.expect_value(t, hear(client), `text "hello"`)
	// Each line says how often it is told, and a turn may tell a thousand times. The first ones promise nothing bad, so many of the
	// others come at once.
	ONCE, OFTEN, TIMES :: 200, 60, 40
	body := strings.concatenate({strings.repeat("1\n", ONCE), strings.repeat("40\n", OFTEN)})
	answer := post(port, "/rooms/7", body)
	testing.expect(t, strings.has_suffix(answer, fmt.tprintf("\r\n\r\n%d", ONCE + OFTEN)), answer)
	for i in 0 ..< ONCE + OFTEN * TIMES {
		heard := hear(client)
		if heard != (`text {"room":7,"text":"1"}` if i < ONCE else `text {"room":7,"text":"40"}`) {
			testing.expectf(t, false, "message %d: %s", i, heard)
			break
		}
	}
	testing.expect(t, live.is_heard(w.app.hub))
}

// ---- stories and records

// first_piece takes the first piece for all there is, and so_often says how many pieces there were.
@(private = "file")
first_piece :: proc(caps: ^So_Far(Taken), input: Items) -> Taken {
	if caps.so_far.lines > 0 {
		return caps.so_far
	}
	return {lines = i64(len(input.lines))}
}
@(private = "file")
so_often :: proc(caps: ^So_Far(i64), input: Items) -> i64 {
	return caps.so_far + 1
}
// one_page forgets that more rows come than have room.
@(private = "file")
one_page :: proc(caps: ^Sending(string), input: How_Many) -> []string {
	if caps.sent.count > 0 {
		return nil
	}
	rows := make([]string, min(i64(caps.sent.room), input.rows))
	for &row in rows {
		row = "a"
	}
	return rows
}

// all_at_once does not look at how many rows have room.
@(private = "file")
all_at_once :: proc(caps: ^Sending(string), input: How_Many) -> []string {
	if caps.sent.count > 0 {
		return nil
	}
	rows := make([]string, input.rows)
	for &row in rows {
		row = "a"
	}
	return rows
}

// endless finds the same row again and again, or at least for longer than anybody waits.
@(private = "file")
endless :: proc(caps: ^Sending(string)) -> []string {
	if sync.atomic_add(&endless_runs, 1) > 50_000 {
		return nil
	}
	rows := make([]string, 1)
	rows[0] = "a"
	return rows
}
@(private = "file")
endless_runs: int

// A line with a stream has all of it, in one list. It is played in small pieces and in one, so a handler that depends on how a
// body is cut does not get through.
@(test)
a_story_has_a_stream_as_a_list :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	app: App
	testing.expect_value(t, open_to_try(&app, proc(app: ^App) {
			contract_with_streams(app)
			route(app, "POST /first", type_of(first_piece), first_piece, max_size = 1000)
			route(app, "POST /often", type_of(so_often), so_often, max_size = 1000)
			route(app, "GET /page", type_of(one_page), one_page)
			route(app, "GET /endless", type_of(endless), endless)
			route(app, "GET /all", type_of(all_at_once), all_at_once)
			route(app, "GET /empty", type_of(give_empty_lines), give_empty_lines)
		}, nil), "")
	defer close(&app)
	AT :: "2026-12-27T09:00:00Z\t-\t"
	for c in ([]struct {line: string, is_right: bool} {
			{`POST /items	{"lines":[]}	200	{"lines":0,"sum":0,"first":"","last":""}	-`, true},
			{`POST /items	{"lines":[{"text":"a"}]}	200	{"lines":1,"sum":1,"first":"a","last":"a"}	-`, true},
			{`POST /items	{"lines":[{"text":"a"},{"text":"b","count":4},{"text":"c"}]}	200	{"lines":3,"sum":6,"first":"a","last":"c"}	-`, true},
			{`POST /items	{"lines":[{"text":"a"},{"text":"bad"},{"text":"c"}]}	409	{"error":"bad_item","message":"no such item"}	-`, true},
			{`POST /items	{"lines":[{"text":"a"},{"text":""}]}	400	{"error":"invalid","message":"line 2: text: min=1"}	-`, true},
			{`POST /items	{"lines":[{"text":"a"},{"text":"b"}]}	200	{"lines":1,"sum":1,"first":"a","last":"a"}	-`, false},
			{`POST /texts	{"least":0,"lines":["a","","ข้าว"]}	200	"a||ข้าว"	-`, true},
			{`POST /drop	{"data":"AP8A"}	204	-	-`, true},
			{`POST /bytes	{"data":"AP8A"}	200	8898	-`, true},
			{`GET /rows	{"sizes":"1*3","key":14}	200	[{"id":1,"text":"x"},{"id":2,"text":"x"},{"id":3,"text":"x"}]	-`, true},
			{`GET /rows	{"sizes":"1*3","key":14}	200	[{"id":1,"text":"x"},{"id":2,"text":"x"}]	-`, false},
			{`GET /texts	{"rows":0,"key":14}	200	[]	-`, true},
			{`GET /texts	{"rows":2,"key":14}	200	["0,ข้าว","1,ข้าว"]	-`, true},
			{`GET /empty	{"rows":1,"key":14}	200	[""]	-`, true},
			{`GET /empty	{"rows":3,"key":14}	200	["","",""]	-`, true},
			{`GET /empty	{"rows":3,"key":14}	200	["",""]	-`, false},
			{`GET /bytes	{"rows":4,"key":14}	200	"AAECAw=="	-`, true},
			{`GET /fails	{"rows":2,"how":"failure"}	410	{"error":"no_more","message":"no more"}	-`, true},
			// These depend on the cut.
			{`POST /first	{"lines":[{"text":"a"},{"text":"b"}]}	200	{"lines":1,"sum":0,"first":"","last":""}	-`, false},
			{`POST /first	{"lines":[{"text":"a"},{"text":"b"}]}	200	{"lines":2,"sum":0,"first":"","last":""}	-`, false},
			{`POST /first	{"lines":[{"text":"a"}]}	200	{"lines":1,"sum":0,"first":"","last":""}	-`, true},
			{`POST /often	{"lines":[{"text":"a"},{"text":"b"}]}	200	3	-`, false},
			{`GET /page	{"rows":3,"key":14}	200	["a"]	-`, false},
			{`GET /page	{"rows":3,"key":14}	200	["a","a","a"]	-`, false},
			{`GET /page	{"rows":1,"key":14}	200	["a"]	-`, true},
			{`GET /endless	{}	200	["a","a","a"]	-`, false},
			{`GET /all	{"rows":1,"key":14}	200	["a"]	-`, true}, // so much has room
			{`GET /all	{"rows":2,"key":14}	200	["a","a"]	-`, false},
		}) {
		got := replay(&app, "story", strings.concatenate({AT, c.line}), native = true)
		testing.expectf(t, (got == 0) == c.is_right, "%s: %d differences", c.line, got)
	}
	testing.expectf(t, endless_runs < 10_000, "an answer without an end was asked for %d times", endless_runs)
}

// A record has one line for a stream, and it can be played again. The app does nothing else until the stream is over. One that
// did not come to its end is no line.
@(test)
a_record_has_one_line_for_a_stream :: proc(t: ^testing.T) {
	@(static) w: With_Keys
	start_with_keys(t, &w, contract = contract_with_streams, records = true)
	defer stop_with_keys(&w)
	context.allocator = context.temp_allocator
	port := w.server.endpoint.port
	socket, _ := net.dial_tcp(net.IP4_Loopback, port)
	net.send_tcp(socket, transmute([]byte)string("POST /items HTTP/1.1\r\nHost: x\r\nConnection: close\r\nContent-Length: 33\r\n\r\n{\"text\":\"signal\"}\n"))
	testing.expect(t, wait_for(&signals, 1))
	other, _ := net.dial_tcp(net.IP4_Loopback, port)
	net.send_tcp(other, transmute([]byte)string("POST /small HTTP/1.1\r\nHost: x\r\nConnection: close\r\nContent-Length: 15\r\n\r\n{\"text\":\"eggs\"}"))
	time.sleep(20 * time.Millisecond)
	net.send_tcp(socket, transmute([]byte)string("{\"text\":\"b\"}\n\n\n"))
	testing.expect(t, strings.has_suffix(rest_of(socket), `"last":"b"}`))
	testing.expect(t, strings.has_suffix(rest_of(other), "eggs"))
	ask_on(port, "GET /texts?rows=2&key=15")
	ask_on(port, "GET /bytes?rows=3&key=15")
	post(port, "/drop", "\x00\xff")
	testing.expect_value(t, status_of(post(port, "/items", "{\"text\":\"a\"}\nnonsense")), "400")
	testing.expect_value(t, status_of(post(port, "/items", `{"text":"bad"}`)), "409")
	ask_on(port, "GET /fails?rows=2&how=failure")
	ask_on(port, "GET /texts?rows=0&key=15")

	record, lines := lines_of_record(&w)
	want := [][4]string {
		{"POST /items", `{"lines":[{"text":"signal","count":1},{"text":"b","count":1}]}`, "200", `{"lines":2,"sum":2,"first":"signal","last":"b"}`},
		{"POST /small", `{"text":"eggs","count":1}`, "200", `"eggs"`},
		{"GET /texts", `{"rows":2,"key":15}`, "200", `["0,ข้าว","1,ข้าว"]`},
		{"GET /bytes", `{"rows":3,"key":15}`, "200", `"AAEC"`},
		{"POST /drop", `{"data":"AP8="}`, "204", "-"},
		{"GET /texts", `{"rows":0,"key":15}`, "200", "[]"},
	}
	testing.expect_value(t, len(lines), len(want))
	for expected, i in want {
		if i < len(lines) && len(lines[i]) == 7 {
			testing.expect_value(t, [4]string{lines[i][2], lines[i][3], lines[i][4], lines[i][5]}, expected)
		}
	}
	again: App
	testing.expect_value(t, open_to_try(&again, contract_with_streams, nil), "")
	defer close(&again)
	testing.expect_value(t, replay(&again, "record", record, native = true), 0)
}

@(private = "file")
Kept_Id :: distinct Id
@(private = "file")
Kept :: struct {id: Kept_Id, text: string}
@(private = "file")
Keeping :: struct {now: Time, so_far: i64, kept: Cap(Kept, Kept_Id, {.Create}, No_Failure)}
@(private = "file")
keep_all :: proc(caps: ^Keeping, input: Texts) -> i64 {
	rows := make([]Kept, len(input.lines))
	for line, i in input.lines {
		rows[i].text = line
	}
	create_many(&caps.kept, rows)
	return caps.so_far + i64(len(rows))
}

// one_table is a store that only makes rows, for one turn at a time, and says which these were.
@(private = "file")
rows_made: int
@(private = "file")
of_this_turn: [dynamic]Write
@(private = "file")
one_table := Adapter {
	close = proc(app: ^App) {},
	begin = proc(t: ^Turn) -> Step {
		of_this_turn = make([dynamic]Write, t.memory)
		return .Done
	},
	ask = proc(t: ^Turn, q: ^Ask) -> Step {
		for i in 0 ..< q.limit {
			row := (^Kept)(uintptr(q.value) + uintptr(i * size_of(Kept)))
			row.id = Kept_Id(sync.atomic_add(&rows_made, 1) + 1)
			append(&of_this_turn, Write{table = q.table, id = Id(row.id), row = row})
		}
		return .Done
	},
	finish = proc(t: ^Turn, keep: bool) -> Step {return .Done},
	trying = &Trying{changed = proc(t: ^Turn) -> []Write {return of_this_turn[:]}},
}

@(private = "file")
Looks :: struct {now: Time, kept: Cap(Kept, Kept_Id, {.Create}, No_Failure)}
@(private = "file")
note_look :: proc(caps: ^Looks) {
	looks := make([]Kept, 1) // one_table keeps where they are
	looks[0].text = "look"
	create_many(&caps.kept, looks)
}

// What a stream has saved before it broke off is there, and a record says so. Otherwise the lines after it could not be played
// again.
@(test)
the_rows_of_half_a_stream_are_in_the_record :: proc(t: ^testing.T) {
	@(static) w: With_Keys
	w.app.no_database = true // it gets one below
	start_with_keys(t, &w, contract = proc(app: ^App) {
		table(app, "kept", Kept)
		step(app, "step noteLook", type_of(note_look), note_look)
		route(app, "POST /kept", type_of(keep_all), keep_all, max_size = 1000)
		route(app, "GET /fails", type_of(fail_after), fail_after, after = {"noteLook"})
	}, records = true)
	defer stop_with_keys(&w)
	w.app.adapter, w.app.no_database = &one_table, false
	context.allocator = context.temp_allocator
	port := w.server.endpoint.port
	begin :: proc(port: int) -> net.TCP_Socket {
		socket, _ := net.dial_tcp(net.IP4_Loopback, port)
		net.send_tcp(socket, transmute([]byte)string("POST /kept HTTP/1.1\r\nHost: x\r\nConnection: close\r\nContent-Length: 4\r\n\r\na\n"))
		return socket
	}
	testing.expect(t, strings.has_suffix(post(port, "/kept", "x\ny\n"), "\r\n\r\n2"))
	wrong := begin(port)
	testing.expect(t, wait_for(&rows_made, 3))
	net.send_tcp(wrong, transmute([]byte)string("\xff\n"))
	testing.expect_value(t, status_of(rest_of(wrong)), "400")
	gone := begin(port)
	testing.expect(t, wait_for(&rows_made, 4))
	net.close(gone)
	for _ in 0 ..< 1000 { // until the server has noticed
		if so_far, _ := lines_of_record(&w); strings.count(so_far, "did not come to its end") == 2 {
			break
		}
		time.sleep(10 * time.Millisecond)
	}
	testing.expect_value(t, status_of(post(port, "/kept", "\xff")), "400") // which has saved nothing
	testing.expect(t, strings.has_suffix(post(port, "/kept", "z"), "\r\n\r\n1"))

	record, _ := lines_of_record(&w)
	want := []string {
		`	-	POST /kept	{"least":0,"lines":["x","y"]}	200	2	[["put","kept",{"id":1,"text":"x"}],["put","kept",{"id":2,"text":"y"}]]`,
		"# POST /kept did not come to its end",
		`	-	-	-	-	-	[["put","kept",{"id":3,"text":"a"}]]`,
		"# POST /kept did not come to its end",
		`	-	-	-	-	-	[["put","kept",{"id":4,"text":"a"}]]`,
		`	-	POST /kept	{"least":0,"lines":["z"]}	200	1	[["put","kept",{"id":5,"text":"z"}]]`,
	}
	for expected in want {
		line, _ := strings.split_lines_iterator(&record)
		testing.expectf(t, strings.has_suffix(line, expected), "%s\n  is not  %s", line, expected)
	}
	testing.expect_value(t, record, "")
	// The same goes for an answer that breaks off, and for a HEAD, whose turn is the only one: a step has made rows.
	for c in ([]struct {line: string, rows: int} {
			{"GET /fails?rows=2&how=failure", 2},
			{"HEAD /fails?rows=2&how=failure", 1},
			{"GET /fails?rows=0&how=failure", 0}, // it answers with that failure, and has saved nothing
		}) {
		before, _ := lines_of_record(&w)
		ask_on(port, c.line)
		after, _ := lines_of_record(&w)
		for i := 0; i < 200 && len(after) == len(before) && c.rows > 0; i += 1 {
			time.sleep(5 * time.Millisecond)
			after, _ = lines_of_record(&w)
		}
		testing.expectf(t, strings.count(after[len(before):], `["put","kept"`) == c.rows, "%s has made %d rows, and the record has: %s", c.line, c.rows, after[len(before):])
	}
}

// ---- a contract that somebody wrote by hand

@(private = "file")
Twice :: struct {a: []string `from:"stream"`, b: Bytes `from:"stream"`}
@(private = "file")
Beside :: struct {a: []string `from:"stream"`, b: string `from:"body"`}
@(private = "file")
One_Text :: struct {a: string `from:"stream"`}
@(private = "file")
Other_State :: struct {now: Time, so_far: string}
@(private = "file")
Both :: struct {now: Time, sent: Sent(i64)}

@(test)
a_contract_with_a_wrong_stream_does_not_open :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	twice :: proc(caps: ^Nobody, input: Twice) {}
	beside :: proc(caps: ^Nobody, input: Beside) {}
	one_text :: proc(caps: ^Nobody, input: One_Text) {}
	texts :: proc(caps: ^Nobody, input: Texts) {}
	other_state :: proc(caps: ^Other_State, input: Texts) -> i64 {return 0}
	no_stream :: proc(caps: ^So_Far(i64)) -> i64 {return 0}
	both :: proc(caps: ^Both, input: Texts) -> []i64 {return nil}
	numbers :: proc(caps: ^Both) -> []i64 {return nil}
	other_rows :: proc(caps: ^Both) -> []string {return nil}
	no_rows :: proc(caps: ^Both) {}
	one_row :: proc(caps: ^Both) -> i64 {return 0}
	words :: proc(caps: ^Sending(string)) -> []string {return nil}
	for c in ([]struct {contract: proc(app: ^App), says: string} {
			{proc(app: ^App) {route(app, "POST /a", type_of(twice), twice, max_size = 1)}, "a body has one stream"},
			{proc(app: ^App) {route(app, "POST /a", type_of(beside), beside, max_size = 1)}, "is all of it"},
			{proc(app: ^App) {route(app, "POST /a", type_of(one_text), one_text, max_size = 1)}, "the pieces of a stream are a list"},
			{proc(app: ^App) {route(app, "GET /a", type_of(texts), texts, max_size = 1)}, ""},
			{proc(app: ^App) {route(app, "POST /a", type_of(texts), texts)}, "needs a number of bytes"},
			{proc(app: ^App) {route(app, "POST /a", type_of(texts), texts, max_size = -1)}, "needs a number of bytes"},
			{proc(app: ^App) {route(app, "WS /a", type_of(texts), texts, max_size = 1)}, "not that of a step, a WebSocket"},
			{proc(app: ^App) {route(app, "POST /a", type_of(texts), texts, max_size = 1, form = true)}, ""},
			{proc(app: ^App) {route(app, "POST /a", type_of(other_state), other_state, max_size = 1)}, "caps.so_far is what it has returned"},
			{proc(app: ^App) {route(app, "POST /a", type_of(no_stream), no_stream)}, "it has no stream"},
			{proc(app: ^App) {route(app, "POST /a", type_of(both), both, max_size = 1)}, "a request has one of them"},
			{proc(app: ^App) {route(app, "POST /a", type_of(numbers), numbers)}, "only for a GET"},
			{proc(app: ^App) {route(app, "GET /a", type_of(numbers), numbers, max_size = 1)}, "it has no body"},
			{proc(app: ^App) {route(app, "GET /a", type_of(numbers), numbers, status = 203)}, "has the status 200"},
			{proc(app: ^App) {route(app, "GET /a", type_of(numbers), numbers, content = "text/csv")}, "only a text or bytes can be text/csv"},
			{proc(app: ^App) {route(app, "GET /a", type_of(other_rows), other_rows)}, "the type of a row"},
			{proc(app: ^App) {route(app, "GET /a", type_of(no_rows), no_rows)}, "it returns the next rows"},
			{proc(app: ^App) {route(app, "GET /a", type_of(one_row), one_row)}, "the pieces of a stream are a list"},
			{proc(app: ^App) {route(app, "GET /a", type_of(give_texts), give_texts, hears = {Row})}, "not that of a step, a WebSocket"},
			{proc(app: ^App) {route(app, "POST /a", type_of(small), small, max_size = 11 << 20)}, "up to 10 MB"},
			{proc(app: ^App) {route(app, "GET /a", type_of(small), small, max_size = 11)}, "up to 10 MB"},
			{proc(app: ^App) {route(app, "GET /a", type_of(numbers), numbers); route(app, "GET /b", type_of(words), words, content = "text/csv")}, "-"},
		}) {
		app: App
		problem := open(&app, c.contract)
		testing.expectf(t, c.says == "-" && problem == "" || c.says != "-" && problem != "" && strings.contains(problem, c.says), "expected %q, got %q", c.says, problem)
		close(&app)
	}
}
