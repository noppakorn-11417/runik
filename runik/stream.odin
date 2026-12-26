#+build !freestanding
package runik

// A body that comes piece by piece, and an answer that goes out like that. Every piece is a turn of the operation:
//
//	POST /notes/import    {"title":"eggs"}\n{"title":"milk"}\n…    a turn gets the lines that have come, and `caps.so_far` is
//	                      what the one before it has returned. The last one gets none, and what it returns is the answer
//	GET /notes/export     a turn returns the next rows, and `caps.sent` knows the last one before them and how many there were.
//	                      The answer is over when a turn returns none
//
// A turn starts again when the database lets it wait, and then it has its own piece once more, and nothing before it. The next
// piece is read when this one is saved, and the next one is made when the client has taken this one. So nothing piles up on
// the way, and no transaction is open while somebody waits for a client.

import "base:runtime"
import "core:bytes"
import "core:encoding/base64"
import "core:fmt"
import http "http"
import "core:mem"
import "core:slice"
import "core:strconv"
import "core:strings"
import "core:time"
import "core:unicode/utf8"

// How much goes into one turn. The first piece is a guess. Then it follows how many questions the handler asks for so many
// lines, and how large the rows are that it answers with.
@(private = "file")
LINES_AT_FIRST :: 500
@(private = "file")
ROWS_AT_FIRST :: 100
@(private = "file")
MOST_ELEMENTS :: 5000
@(private = "file")
A_PIECE :: 256 * mem.Kilobyte

// So long a piece may take, because others may wait for what it holds in the database.
@(private = "file")
A_WHILE :: 250 * time.Millisecond

// What a handler may keep from one piece to the next. A long stream would fill the memory in this way otherwise.
@(private)
MOST_BETWEEN :: 64 * mem.Kilobyte

// Flow is a request with a stream, from one of its turns to the next.
@(private)
Flow :: struct {
	app:      ^App,
	route:    ^Route,
	input:    rawptr, // of the request. A piece of its body comes into a copy of it
	id:       u64,
	now:      Time, // of the request, and of all its turns: a record has one line for them, and that has one time
	since:    time.Tick,
	seed:     Seed, // of their random numbers, when somebody has said it
	seeded:   bool,
	cut:      Cut,
	state:    rawptr, // what the handler gets as caps.so_far or caps.sent
	next:     rawptr, // what the turn after this one gets
	kept:     [2]Memory, // `state` is in one of them, and `next` goes into the other
	which:    int,
	text:     []byte, // of the body, which has come and nobody has read yet
	is_end:   bool, // nothing comes behind it
	rest:     [dynamic]byte, // the beginning of a line whose end has not come
	lines:    int, // so many were read
	come:     runtime.Raw_Slice, // what the next turns get: lines or bytes. So many of them are saved:
	at:       int,
	count:    int, // how many the turn that runs has of them, or how many rows it may return
	rows:     int, // that it has returned
	room:     int, // how many the next one gets
	turns:    int, // that are over
	is_last:  bool, // the turn that runs is the one at the end of the body
	has_store: bool, // it has the store of --record for itself, until it is over
	// What all of its turns have done together, for a store to try things in.
	all:      Memory,
	writes:   [dynamic]Write,
	tells:    [dynamic]Telling,
	body:     runtime.Raw_Slice, // what has come of it, for a record
	body_room: int,
	response: strings.Builder, // what went out
}

@(private)
Cut :: enum u8 {
	As_It_Comes,
	Growing, // 1, 2, 4, 8 and so on. A handler that takes the first piece for everything does not get through a story
	Whole, // one piece, as far as a turn may have so much
}

@(private)
open_flow :: proc(flow: ^Flow) {
	r := flow.route
	switch {
	case flow.cut == .Growing:
		flow.room = 1
	case flow.cut == .Whole || r.pieces == .Bytes:
		flow.room = most_of(r)
	case:
		flow.room = LINES_AT_FIRST if r.stream == .In else ROWS_AT_FIRST
	}
	flow.rest.allocator = runtime.heap_allocator()
	for &kept in flow.kept {
		kept.arena.minimum_block_size = 256
	}
	if type := state_type(r); type != nil {
		context.allocator = allocator_of(&flow.kept[0])
		flow.state = new_value(type)
	}
}

@(private = "file")
most_of :: proc(r: ^Route) -> int {
	return A_PIECE if r.pieces == .Bytes else MOST_ELEMENTS
}

@(private)
close_flow :: proc(flow: ^Flow) {
	free_memory(&flow.kept[0])
	free_memory(&flow.kept[1])
	free_memory(&flow.all)
	delete(flow.rest)
}

// state_type is what a turn leaves for the next one: how far an answer has come, or what the handler has returned.
@(private = "file")
state_type :: proc(r: ^Route) -> ^runtime.Type_Info {
	id := r.state if r.stream == .Out else r.data
	return type_info_of(id) if id != nil else nil
}

// A line is never longer than this, because all of it has to be there.
@(private = "file")
LONGEST_LINE :: 256 * mem.Kilobyte

// read_on takes the next lines out of what has come of a body, or the next bytes, into context.allocator. The texts of a
// line are still where they came. When something is wrong with a line, the client hears which it is.
@(private)
read_on :: proc(flow: ^Flow) -> (problem: string) {
	r := flow.route
	flow.come, flow.at = {}, 0
	if r.pieces == .Bytes {
		flow.come, flow.text = transmute(runtime.Raw_Slice)flow.text, nil
		return ""
	}
	list := runtime.Type_Info_Slice {
		elem      = r.piece,
		elem_size = r.piece.size,
	}
	size := 0
	for flow.come.len < flow.room {
		line: []byte
		end := bytes.index_byte(flow.text, '\n')
		switch {
		case end >= 0:
			line, flow.text = flow.text[:end], flow.text[end + 1:]
		case !flow.is_end:
			append(&flow.rest, ..flow.text)
			flow.text = nil
			if len(flow.rest) > LONGEST_LINE {
				return wrong_line(flow.lines + 1, TOO_LONG)
			}
			return ""
		case len(flow.rest) + len(flow.text) == 0:
			return ""
		case:
			line, flow.text = flow.text, nil // the last one needs no end
		}
		if len(flow.rest) > 0 {
			append(&flow.rest, ..line)
			line = slice.clone(flow.rest[:])
			clear(&flow.rest)
			shrink(&flow.rest) // the next one is not that long, or not there for hours
		}
		flow.lines += 1
		if len(line) > LONGEST_LINE {
			return wrong_line(flow.lines, TOO_LONG)
		}
		text := string(line)
		if r.pieces == .Texts {
			text = strings.trim_suffix(text, "\r")
			if flow.lines == 1 {
				text = strings.trim_prefix(text, "\ufeff")
			}
			if !utf8.valid_string(text) || strings.index_byte(text, 0) >= 0 {
				return wrong_line(flow.lines, "not a text that can be stored")
			}
			(^string)(room_for_next(&flow.come, &size, &list))^ = text
		} else {
			if strings.trim_space(text) == "" {
				continue // it counts, and has nothing in it
			}
			row := room_for_next(&flow.come, &size, &list)
			if problem = read_into(text, r.piece, row); problem == "" && r.ruled {
				problem = broken_rule({row, r.piece.id})
			}
			if problem != "" {
				return wrong_line(flow.lines, problem)
			}
		}
		flow.come.len += 1
	}
	return ""

	TOO_LONG :: "it has more than 256 KB"
	wrong_line :: proc(number: int, problem: string) -> string {
		return fmt.aprintf("line %d: %s", number, problem)
	}
}

// next_turn makes the turn of the next piece, in context.allocator. After the last piece of a body that is one with nothing.
@(private)
next_turn :: proc(flow: ^Flow) -> ^Turn {
	r := flow.route
	input := flow.input
	flow.count, flow.rows = flow.room, 0
	if r.stream == .In {
		type := request_type(r)
		input = new_value(type)
		mem.copy(input, flow.input, type.size)
		flow.count = min(flow.room, flow.come.len - flow.at)
		flow.is_last = flow.count == 0
		(^runtime.Raw_Slice)(uintptr(input) + r.stream_at)^ = {rawptr(uintptr(flow.come.data) + uintptr(flow.at * r.piece.size)), flow.count}
	} else {
		(^Sent_Before)(flow.state).room = flow.room
	}
	t := new(Turn)
	t.app, t.route, t.flow, t.input = flow.app, r, flow, input
	t.id, t.now, t.since = flow.id, flow.now, flow.since
	t.seed, t.seeded = flow.seed, flow.seeded
	t.memory = context.allocator
	return t
}

// Sent_Before is how every runik.Sent begins, whatever its rows are.
@(private = "file")
Sent_Before :: struct {
	count: i64,
	room:  int,
}
#assert(offset_of(Sent_Before, room) == offset_of(Sent(int), room) && offset_of(Sent_Before, count) == offset_of(Sent(int), count))

// take_piece takes what the handler has returned for a piece. For a body the next turn gets it as caps.so_far, and for an
// answer these are the next rows. At the end of a body it is the answer of the request too, which goes out like any other.
@(private)
take_piece :: proc(t: ^Turn, data: rawptr) -> (is_answer: bool) {
	flow, r := t.flow, t.route
	if r.stream == .In && (flow.is_last || data == nil) {
		return flow.is_last
	}
	kept := &flow.kept[1 - flow.which]
	empty_memory(kept) // an earlier run of this turn may have been here
	if r.stream == .In {
		type := type_info_of(r.data)
		if size := type.size + size_behind(data, type); size > MOST_BETWEEN {
			fail(t, fmt.aprintf("it keeps %d KB for the next piece in what it returns, and %d KB are the most", (size + 1023) / 1024, MOST_BETWEEN / 1024))
			return false
		}
		context.allocator = allocator_of(kept)
		flow.next = copy_of(data, type)
		return false
	}
	rows := (^runtime.Raw_Slice)(data)^
	if t.out.page = write_piece(t, rows); t.out.fault != "" {
		return false
	}
	if flow.cut == .As_It_Comes && r.pieces != .Bytes && len(t.out.page) > 2 * A_PIECE && rows.len > 1 && flow.count > 1 {
		fail_too_large(t, "its rows are large") // so nobody hears of this, and it is made again with fewer of them
		return false
	}
	t.out.content = content_of(r)
	flow.rows = rows.len
	context.allocator = allocator_of(kept)
	flow.next = new_value(type_info_of(r.state))
	(^Sent_Before)(flow.next).count = (^Sent_Before)(flow.state).count + i64(rows.len)
	if rows.len > 0 && r.pieces != .Bytes {
		sent := runtime.type_info_base(type_info_of(r.state)).variant.(^runtime.Type_Info_Struct)
		last := copy_of(rawptr(uintptr(rows.data) + uintptr((rows.len - 1) * r.piece.size)), r.piece)
		mem.copy(rawptr(uintptr(flow.next) + sent.offsets[2]), last, r.piece.size)
	}
	return false
}

// write_piece writes the rows as they go out: a line for each, or the bytes as they are.
@(private = "file")
write_piece :: proc(t: ^Turn, rows: runtime.Raw_Slice) -> string {
	r := t.route
	if r.pieces == .Bytes {
		return string(([^]byte)(rows.data)[:rows.len])
	}
	b := strings.builder_make(0, 4 * mem.Kilobyte)
	for i in 0 ..< rows.len {
		row := rawptr(uintptr(rows.data) + uintptr(i * r.piece.size))
		if r.pieces == .Texts {
			text := (^string)(row)^
			switch {
			case strings.index_byte(text, '\n') >= 0:
				fail(t, "a text in its stream is a line, and this one has a line break in it")
				return ""
			case !utf8.valid_string(text) || strings.index_byte(text, 0) >= 0:
				fail(t, "the response holds " + UNWRITABLE)
				return ""
			}
			strings.write_string(&b, text)
		} else if !write_json(&b, row, r.piece) {
			fail(t, "the response holds " + UNWRITABLE)
			return ""
		}
		strings.write_byte(&b, '\n')
	}
	return strings.to_string(b)
}

@(private)
content_of :: proc(r: ^Route) -> string {
	if r.content != "" {
		return r.content
	}
	switch r.pieces {
	case .Lines:
		return "application/jsonl"
	case .Texts:
		return PLAIN_TEXT
	case .Bytes:
		return "application/octet-stream"
	}
	unreachable()
}

// is_made_again says whether the piece of a turn that failed goes into smaller ones. Nothing of it is saved and nothing has gone
// out, so nobody has to hear of this.
@(private)
is_made_again :: proc(t: ^Turn) -> bool {
	return t.flow != nil && t.is_too_large && t.flow.count > 1
}

@(private)
Settled :: enum u8 {
	Goes_On, // with the next piece
	Again, // with less
	Over, // the turn has the answer of the request, or none comes any more
	Failed,
}

// settle takes over what the turn of a piece has come to.
@(private)
settle :: proc(flow: ^Flow, t: ^Turn) -> Settled {
	r := flow.route
	if is_made_again(t) {
		flow.room = max(flow.count / 4, 1)
		return .Again
	}
	if !succeeded(t) {
		return .Failed
	}
	flow.turns += 1
	if flow.app.tries {
		gather_piece(flow, t)
	}
	if r.stream == .In && flow.is_last || r.stream == .Out && flow.rows == 0 {
		return .Over
	}
	if flow.next != nil {
		flow.state, flow.next, flow.which = flow.next, nil, 1 - flow.which
		empty_memory(&flow.kept[1 - flow.which]) // it would be there for as long as the client takes
	}
	if r.stream == .In {
		flow.at += flow.count
	}
	flow.room = clamp(room_after(flow, t), 1, most_of(r))
	return .Goes_On
}

// room_after says how much the next piece may have, after what this one took: half of the questions of a turn at most, half of
// the work and the memory, a quarter of a second, and an answer of the usual size. It grows slowly, because the next rows can be
// larger than these.
@(private = "file")
room_after :: proc(flow: ^Flow, t: ^Turn) -> (room: int) {
	r := flow.route
	room = most_of(r) if flow.cut == .Whole else (2 if flow.cut == .Growing else 4) * flow.room
	if t.out.strain > 10 { // what a turn takes that does nothing is less
		room = min(room, flow.count * 50 / t.out.strain)
	}
	if flow.cut != .As_It_Comes || r.pieces == .Bytes {
		return
	}
	if took := time.tick_diff(t.began, tick_now()); took > A_WHILE {
		room = min(room, int(i64(flow.count) * i64(A_WHILE) / i64(took)))
	}
	if r.stream == .Out {
		return min(room, flow.rows * A_PIECE / len(t.out.page))
	}
	if asked := t.asked + t.told; asked > 0 {
		room = min(room, flow.count * MOST_QUESTIONS / 2 / asked)
	}
	if len(t.hashed) > 0 {
		room = min(room, flow.count * MOST_HASHES / 2 / len(t.hashed))
	}
	return
}

// call_in_pieces is `call` for an operation with a stream. All of the body has come, and all of the answer is taken at once.
@(private)
call_in_pieces :: proc(app: ^App, r: ^Route, input, caller: rawptr, is_old: bool, body: string) -> (out: Outcome) {
	flow := Flow {
		app    = app,
		route  = r,
		input  = input,
		now    = time_now(),
		id     = next_request(),
		text   = transmute([]byte)body,
		is_end = true,
	}
	open_flow(&flow)
	defer close_flow(&flow)
	page := strings.builder_make()
	for {
		if r.stream == .In && flow.at == flow.come.len {
			if problem := read_on(&flow); problem != "" {
				return refuse(400, "invalid", problem)
			}
		}
		t := next_turn(&flow)
		t.caller, t.is_old = caller, is_old
		play(t)
		switch settle(&flow, t) {
		case .Again:
		case .Goes_On:
			strings.write_string(&page, t.out.page)
		case .Over:
			if r.stream == .Out {
				t.out.page = strings.to_string(page)
			}
			return t.out
		case .Failed:
			return t.out
		}
	}
}

// ---- of a contract

// note_stream finds the stream of an operation in the types of its handler, once when the app opens.
@(private)
note_stream :: proc(r: ^Route) -> (problem: string) {
	has_whole := false
	if fields, is_struct := runtime.type_info_base(request_type(r)).variant.(^runtime.Type_Info_Struct); is_struct {
		for i in 0 ..< int(fields.field_count) {
			switch place_of(fields, i) {
			case "body":
				has_whole = true
			case "stream":
				if r.stream != .None {
					return fmt.aprintf("%s: a body has one stream", fields.names[i])
				}
				r.stream, r.stream_at, r.piece = .In, fields.offsets[i], fields.types[i]
			}
		}
	}
	sent, has_sent := runtime.type_info_base(type_info_of(r.state if r.state != nil else typeid_of(int))).variant.(^runtime.Type_Info_Struct)
	is_out := has_sent && sent.field_count == 3 && sent.names[1] == "room" && sent.names[2] == "last" && r.state != r.data
	switch {
	case is_out && r.stream == .In:
		return "it has a stream in and one out, and a request has one of them"
	case is_out && r.data == nil:
		return "it returns the next rows of its answer, and nothing else"
	case is_out:
		r.stream, r.piece = .Out, type_info_of(r.data)
	case r.stream == .None && r.state != nil:
		return "its caps say what the pieces before have come to, and it has no stream"
	case r.stream == .None:
		return "" if r.max_size == 0 || has_body(r) && !r.messages && !r.is_step && r.max_size > 0 && r.max_size <= http.DEFAULT_BODY_LIMITS.max_size else "how large a body may be is a number of bytes, up to 10 MB, for an operation that has one"
	case r.state != nil && r.state != r.data:
		return "caps.so_far is what it has returned for the pieces before, so it has that type"
	}
	list, is_list := runtime.type_info_base(r.piece).variant.(^runtime.Type_Info_Slice)
	if !is_list {
		return "the pieces of a stream are a list, or runik.Bytes"
	}
	switch {
	case r.piece.id == Bytes:
		r.pieces = .Bytes
	case is_text(list.elem):
		r.pieces = .Texts
	}
	r.piece = list.elem
	switch {
	case is_out && r.pieces != .Bytes && sent.types[2].id != r.piece.id || is_out && r.pieces == .Bytes && sent.types[2].id != Bytes:
		return "caps.sent has the last row that went out, so it has the type of a row"
	case r.is_step || r.messages || r.hears != nil || r.form || r.file != "" || r.gives != .None:
		return "a stream is the body of an ordinary request or its answer, and not that of a step, a WebSocket, a form, a page or a token"
	case r.stream == .Out && r.method != "GET":
		return "an answer goes out piece by piece only for a GET, which changes nothing"
	case r.stream == .Out && r.status != 0 && r.status != 200:
		return "an answer that goes out piece by piece has the status 200"
	case r.stream == .In && (!has_body(r) || has_whole):
		return "a stream comes in the body of a request, and is all of it"
	case r.stream == .In && r.max_size <= 0:
		return "a body that comes piece by piece needs a number of bytes that it may have: max_size"
	case r.stream == .Out && r.max_size != 0:
		return "it has no body, so nobody needs to know how large that may be"
	}
	return ""
}

// ---- a store to try things in

// gather_piece adds what a turn has done to what the ones before it have done. A line of a story or a record has all of it.
@(private = "file")
gather_piece :: proc(flow: ^Flow, t: ^Turn) {
	context.allocator = allocator_of(&flow.all)
	next: for write in t.writes {
		row := copy_of(write.row, type_info_of(write.table.type)) if write.row != nil else nil
		for &before in flow.writes {
			if before.table == write.table && before.id == write.id {
				before.row, before.json = row, strings.clone(write.json)
				continue next
			}
		}
		append(&flow.writes, Write{table = write.table, id = write.id, row = row, json = strings.clone(write.json)})
	}
	for telling in t.tells[:t.told] {
		append(&flow.tells, Telling{telling.at, telling.room, strings.clone(telling.text)})
	}
	if flow.route.stream == .Out {
		strings.write_string(&flow.response, t.out.page)
	} else if flow.app.record != nil && flow.count > 0 {
		// Its texts lie in a piece of the body that is over soon.
		list := runtime.Type_Info_Slice {
			elem      = flow.route.piece,
			elem_size = flow.route.piece.size,
		}
		at := uintptr(flow.come.data) + uintptr(flow.at * list.elem_size)
		for i in 0 ..< flow.count {
			row := room_for_next(&flow.body, &flow.body_room, &list)
			mem.copy(row, copy_of(rawptr(at + uintptr(i * list.elem_size)), list.elem), list.elem_size)
			flow.body.len += 1
		}
	}
}

// as_one_turn puts all of it into the last turn, as if there had been no other.
@(private)
as_one_turn :: proc(flow: ^Flow, t: ^Turn) {
	context.allocator = t.memory
	sort_rows(flow.writes[:])
	t.writes, t.out.writes = flow.writes[:], write_writes(flow.writes[:], flow.tells[:])
	t.kept = t.kept || t.out.writes != ""
	if flow.route.stream == .Out && succeeded(t) {
		t.out.response = as_list(flow.route.pieces, flow.response.buf[:])
	}

	// as_list is what an answer is in JSON: a list of its rows, or its bytes as base64.
	as_list :: proc(pieces: Pieces, said: []byte) -> string {
		b := strings.builder_make(0, len(said) + 2)
		switch pieces {
		case .Bytes:
			fmt.sbprintf(&b, `"%s"`, base64.encode(said))
		case .Lines, .Texts:
			strings.write_byte(&b, '[')
			line: string
			for rest := string(said); rest != ""; {
				line, _, rest = strings.partition(rest, "\n") // every line has its end, also an empty one
				if len(b.buf) > 1 {
					strings.write_byte(&b, ',')
				}
				if pieces == .Texts {
					write_text(&b, line)
				} else {
					strings.write_string(&b, line)
				}
			}
			strings.write_byte(&b, ']')
		}
		return strings.to_string(b)
	}
}

// sort_rows puts what a stream has written in order of the tables, and of the ids in each of them. In which order it happened
// says only how the body was cut, and nobody who writes a story knows that.
@(private)
sort_rows :: proc(writes: []Write) {
	slice.stable_sort_by(writes, proc(a, b: Write) -> bool {
		if a.told != nil || b.told != nil {
			return a.told == nil && b.told != nil // what it tells stands behind the rows, as it is
		}
		return a.id < b.id if a.table == b.table else a.table.number < b.table.number
	})
}

// retell_stream is retell for an operation with a stream. It runs the line twice, in small pieces that grow and in one, from the
// same rows. When the answer is a success, both have to give the same, or it would depend on how the network cuts a body.
// When it is a failure only the first one counts, because the pieces before that are saved.
@(private)
retell_stream :: proc(app: ^App, told: ^Told, at: string, native := false, attempt := Attempt{}) -> (t: ^Turn, got: string) {
	before := len(app.trail.lines)
	t, got = tell_in_pieces(app, told, at, native, attempt, .Growing)
	written := t.out.writes
	if got == told.expected && succeeded(t) {
		take_back(app, before)
		whole, got_whole := tell_in_pieces(app, told, at, native, attempt, .Whole)
		if succeeded(whole) && whole.out.response == t.out.response && write_writes(whole.writes) == write_writes(t.writes) {
			t.needed, t.attempt.work = max(t.needed, whole.needed), max(t.attempt.work, whole.attempt.work)
		} else {
			t, got = whole, fmt.aprintf("%s, and in one piece %s", got, got_whole)
		}
	}
	if app.adapter != nil {
		// The store goes on from what the line says, as after any other.
		rows := told.wrote
		if told.writes == "?" {
			rows, _ = read_writes(app, written)
		}
		take_back(app, before)
		if problem := put_there(app, rows_in(rows)); problem != "" {
			fmt.eprintfln("%s: the store cannot take what this line wrote: %s", at, problem)
		}
		t.kept = true
	}
	return
}

@(private = "file")
tell_in_pieces :: proc(app: ^App, told: ^Told, at: string, native: bool, attempt: Attempt, cut: Cut) -> (t: ^Turn, got: string) {
	flow := Flow {
		app    = app,
		route  = told.route,
		now    = told.line.now,
		seed   = told.line.seed.? or_else {},
		seeded = told.line.seed != nil,
		cut    = cut,
	}
	defer close_flow(&flow)
	out: Outcome
	problem: string
	if told.route.caller != nil && told.caller == nil {
		out = unauthenticated()
	} else if flow.input, problem = from_request_json(told.route, told.line.input); problem != "" {
		out = refuse(400, "invalid", as_line(told.route, problem))
	}
	if out.status != 0 {
		t = new(Turn)
		t.app, t.route, t.now, t.caller, t.out = app, told.route, told.line.now, told.caller, out
		return t, line_got(t, told)
	}
	if told.route.stream == .In {
		flow.come = (^runtime.Raw_Slice)(uintptr(flow.input) + told.route.stream_at)^
	}
	open_flow(&flow)
	log := strings.builder_make()
	needed, work := 0, 0 // the most of a turn
	for {
		t = next_turn(&flow)
		t.at, t.ctx, t.caller, t.attempt = at, told, told.caller, attempt
		t.native = native || app.sandbox.ready == nil
		play(t)
		needed, work = max(needed, t.needed), max(work, t.attempt.work)
		settled := settle(&flow, t)
		if settled != .Again {
			strings.write_string(&log, t.out.log)
		}
		if settled == .Over || settled == .Failed {
			break
		}
		// Two mistakes that a client of a small app does not see. A story has to.
		if told.route.stream == .Out && flow.rows > flow.count {
			fail(t, fmt.aprintf("it returns %d %s, and caps.sent.room is %d. One that finds everything at once has no memory for a large table", flow.rows, "bytes" if told.route.pieces == .Bytes else "rows", flow.count))
			break
		}
		if strings.builder_len(flow.response) > len(told.line.response) + 4 * mem.Kilobyte {
			fail(t, "its answer goes on far behind what the line has: a handler returns nothing when there are no more rows")
			break
		}
	}
	as_one_turn(&flow, t)
	t.writes = slice.clone(t.writes)
	for &write in t.writes {
		write.json = strings.clone(write.json) // the flow is closed after this
	}
	t.out.log, t.needed, t.attempt.work = strings.to_string(log), needed, work
	return t, line_got(t, told)
}

// as_line says of a row of a list what a client hears who sends it as a line: `notes.1.title: min=1` is `line 2: title: min=1`.
@(private = "file")
as_line :: proc(r: ^Route, problem: string) -> string {
	if r.stream == .In && r.pieces != .Bytes {
		fields := runtime.type_info_base(request_type(r)).variant.(^runtime.Type_Info_Struct)
		for i in 0 ..< int(fields.field_count) {
			if name := json_name(fields, i); fields.offsets[i] == r.stream_at && strings.has_prefix(problem, name) {
				row := problem[len(name):]
				if end := strings.index_any(row[min(1, len(row)):], ".:"); end > 0 {
					if index, is_number := strconv.parse_int(row[1:][:end], 10); is_number {
						return fmt.aprintf("line %d: %s", index + 1, strings.trim_left_space(row[1:][end + 1:]))
					}
				}
			}
		}
	}
	return problem
}

// Trail is what was done to a store to try things in since it was empty, one thing after the other.
@(private)
Trail :: struct {
	is_kept: bool, // only while a story or a record is played, and only for an app that has a stream
	memory:  Memory,
	lines:   [dynamic]string, // as in the last column of a line
}

@(private)
append_to_trail :: proc(app: ^App, writes: string) {
	if writes != "" {
		context.allocator = allocator_of(&app.trail.memory)
		append(&app.trail.lines, strings.clone(writes))
	}
}

// begin_trail empties the store, before a story or a record is played.
@(private)
begin_trail :: proc(app: ^App) -> (problem: string) {
	if app.adapter == nil {
		return ""
	}
	app.trail.lines = nil
	free_memory(&app.trail.memory)
	for r in app.routes {
		app.trail.is_kept ||= r.stream != .None
	}
	return app.adapter.trying.empty(app)
}

// take_back gives the store the rows that it had when the trail was so long. The next ids are those of then, too.
@(private = "file")
take_back :: proc(app: ^App, length: int) {
	if len(app.trail.lines) == length {
		return
	}
	problem := app.adapter.trying.empty(app)
	for line in app.trail.lines[:length] {
		writes: []Write
		if problem == "" {
			writes, problem = read_writes(app, line)
		}
		if rows := rows_in(writes); problem == "" && len(rows) > 0 {
			problem = app.adapter.trying.apply(app, rows)
		}
	}
	assert(problem == "", problem)
	resize(&app.trail.lines, length)
}
