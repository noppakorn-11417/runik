#+build !freestanding
package runik

import "base:runtime"
import "core:fmt"
import "core:nbio"
import "core:os"
import "core:strings"
import "core:sync"
import "core:time"
import "skadi"

// A handler writes with core:log, as any Odin code does. The lines of a turn wait in the turn until it is
// over, and then come out together with how it ended, also when it failed. A handler that starts again,
// after it waited for an answer or because another turn was in the way, writes each line once: the lines of
// a run that did not end are dropped, and the next run writes them again.
//
// Whoever runs the app gets them on stderr, a line each, with the time of the turn, the id of the request,
// its operation and its status. serve then writes a line for the request itself:
//
//	2026-12-23T09:00:01.512Z 4k2-a17 PATCH /notes/:id 409 warn notes/notes.odin:40: note 1 has this title
//	2026-12-23T09:00:01.512Z 4k2-a17 PATCH /notes/:id 409 1.4ms
//
// A story or a record shows them under a line that does not answer what it should, and has no id.

// log_in_turn is context.logger of a handler in this program.
@(private)
log_in_turn :: proc(data: rawptr, level: runtime.Logger_Level, text: string, _: runtime.Logger_Options, location := #caller_location) {
	add_line((^Turn)(data), level, text, location.file_path, int(location.line))
}

// add_line keeps a line of the handler of a turn: "warn notes/notes.odin:40: the text". It is false for a level
// that core:log does not have.
@(private)
add_line :: proc(t: ^Turn, level: runtime.Logger_Level, text, file: string, line: int) -> bool {
	word := level_word(level)
	if word == "" {
		return false
	}
	b := &t.logged
	if b.buf.allocator.procedure == nil {
		b.buf.allocator = t.memory
	}
	// The folder of the app and the file are enough to find it, wherever the program was built.
	place := file
	if slash := strings.last_index_byte(file, '/'); slash > 0 {
		place = file[strings.last_index_byte(file[:slash], '/') + 1:]
	}
	fmt.sbprintf(b, "%s %s:%d: ", word, place, line)
	write_one_line(b, text)
	strings.write_byte(b, '\n')
	return true
}

// add_warning keeps a line of the framework itself next to those of the handler: "warn runik: the text".
@(private)
add_warning :: proc(t: ^Turn, text: string) {
	b := &t.logged
	if b.buf.allocator.procedure == nil {
		b.buf.allocator = t.memory
	}
	fmt.sbprintfln(b, "warn runik: %s", text)
}

@(private = "file")
level_word :: proc(level: runtime.Logger_Level) -> string {
	switch level {
	case .Debug:
		return "debug"
	case .Info:
		return "info"
	case .Warning:
		return "warn"
	case .Error:
		return "error"
	case .Fatal:
		return "fatal"
	}
	return ""
}

// write_one_line keeps a text in its line, so that what a client sent cannot look like the line of another
// request.
@(private = "file")
write_one_line :: proc(b: ^strings.Builder, text: string) {
	rest := text
	for at := strings.index_any(rest, "\r\n"); at >= 0; at = strings.index_any(rest, "\r\n") {
		write_without_hashes(b, rest[:at])
		strings.write_string(b, `\n` if rest[at] == '\n' else `\r`)
		rest = rest[at + 1:]
	}
	write_without_hashes(b, rest)
}

// write_without_hashes leaves out what comes behind the beginning of the hash of a password. A handler that writes a row
// to the log with %v does not think of the one in it, and more people read a log than a table.
@(private = "file")
write_without_hashes :: proc(b: ^strings.Builder, text: string) {
	rest := text
	for at := strings.index(rest, HASH_BEGINS); at >= 0; at = strings.index(rest, HASH_BEGINS) {
		end := at + len(HASH_BEGINS)
		strings.write_string(b, rest[:end])
		strings.write_string(b, "...")
		for end < len(rest) {
			switch rest[end] {
			case 'a' ..= 'z', 'A' ..= 'Z', '0' ..= '9', '+', '/', '=', ',', '$':
				end += 1
				continue
			}
			break
		}
		rest = rest[end:]
	}
	strings.write_string(b, rest)
}

// logged_lines shows the log of a turn under a line of a story that it belongs to, as replay prints it.
@(private)
logged_lines :: proc(log: string) -> string {
	b := strings.builder_make()
	rest := log
	for line in strings.split_lines_iterator(&rest) {
		fmt.sbprintfln(&b, "  %-8s  %s", "logged" if len(b.buf) == 0 else "", line)
	}
	return strings.to_string(b)
}

@(private)
in_one_line_log :: proc(log: string) -> string {
	if log == "" {
		return NOTHING
	}
	text, _ := strings.replace_all(strings.trim_right(log, "\n"), "\n", " | ")
	return text
}

// report writes the lines of a live turn, and a fault after them. The first time that an operation comes
// close to a limit of the sandbox it says so too, also in a story: tests have little data, and tables grow.
// All of it goes out in one piece, so that the lines of two turns do not mix.
@(private)
report :: proc(t: ^Turn) {
	is_live := t.at == "" // a story or a record shows the rest where it is played
	// The next piece of a stream is smaller then, and nobody has to do anything.
	is_strained := t.out.fault == "" && t.out.strain > 50 && t.flow == nil && !sync.atomic_exchange(&t.route.strained, true)
	if !is_strained && (!is_live || (t.out.log == "" && t.out.fault == "")) {
		return
	}
	now, _ := time_text(t.now)
	head := fmt.aprintf("%s %s %s %d", now, request_id(t.id), t.route.pattern, t.out.status)
	b := strings.builder_make()
	if is_live {
		lines := t.out.log
		for line in strings.split_lines_iterator(&lines) {
			fmt.sbprintfln(&b, "%s %s", head, line)
		}
		if t.out.fault != "" {
			// The client only learns that the handler failed. A record has the request.
			fmt.sbprintfln(&b, "%s error runik: %s", head, t.out.fault)
		}
	}
	if is_strained {
		fmt.sbprintfln(&b, "%s warn runik: this request used %d%% of what a handler may use, and at 100%% it fails. It should read fewer rows, or ask fewer questions one after the other", head, t.out.strain)
	}
	write_out(b.buf[:])
}

// request_line is what serve writes when the answer to a request is known. It names the operation and not the
// path, and leaves out the input: both can hold what a client typed. The status is 0 when the client went away before
// there was one.
@(private)
request_line :: proc(now: Time, id: u64, method: string, r: ^Route, status: int, since: time.Tick, tries: int, behind := "") {
	took := time.tick_diff(since, tick_now())
	// Without fmt, which would take longer than the rest of the line together.
	b := strings.builder_make(0, 96)
	write_time(&b, now)
	strings.write_byte(&b, ' ')
	write_id(&b, id)
	strings.write_byte(&b, ' ')
	if r != nil {
		strings.write_string(&b, r.pattern)
	} else {
		strings.write_string(&b, method)
		strings.write_string(&b, " -")
	}
	strings.write_byte(&b, ' ')
	if status > 0 {
		strings.write_int(&b, status)
	} else {
		strings.write_byte(&b, '-')
	}
	strings.write_byte(&b, ' ')
	if took < time.Millisecond {
		strings.write_i64(&b, i64(took / time.Microsecond))
		strings.write_string(&b, "µs")
	} else {
		tenths := i64(took / (100 * time.Microsecond))
		strings.write_i64(&b, tenths / 10)
		strings.write_byte(&b, '.')
		strings.write_i64(&b, tenths % 10)
		strings.write_string(&b, "ms")
	}
	if tries > 0 {
		strings.write_string(&b, ", started ")
		strings.write_int(&b, tries + 1)
		strings.write_string(&b, " times")
	}
	strings.write_string(&b, behind)
	strings.write_byte(&b, '\n')
	write_out(b.buf[:])
}

// talk_line is the last line of a WebSocket. The first one is that of its request, with a 101, and has the same id.
@(private)
talk_line :: proc(now: Time, id: u64, r: ^Route, code: u16, took: time.Duration, ins, outs: u32) {
	b := strings.builder_make()
	defer strings.builder_destroy(&b)
	write_time(&b, now)
	strings.write_byte(&b, ' ')
	write_id(&b, id)
	tenths := i64(took / (100 * time.Millisecond))
	fmt.sbprintf(&b, " %s closed %d after %d.%ds, messages: %d in, %d out\n", r.pattern, code, tenths / 10, tenths % 10, ins, outs)
	write_out(b.buf[:])
}

// Every live request has an id: three letters and digits that name this run of the program, letters for the
// thread that took it, and a number that counts the requests of that thread, as in 4k2-a17. Each thread counts
// its own, so that no line of the processor is written by all of them for every request.
@(private)
next_request :: proc() -> u64 {
	if mine.thread == 0 {
		mine.thread = u64(sync.atomic_add(&threads, 1) + 1)
	}
	mine.requests += 1
	return mine.thread << 40 | mine.requests
}

@(private = "file", thread_local)
mine: struct {
	thread:   u64, // counting from 1
	requests: u64,
}

@(private = "file")
threads: int // that took a request

@(private = "file")
run_name: [3]byte

@(private = "file", init)
name_this_run :: proc "contextless" () {
	digits := "0123456789abcdefghijklmnopqrstuvwxyz"
	seconds := time.time_to_unix(time.now())
	for i in 0 ..< len(run_name) {
		run_name[len(run_name) - 1 - i] = digits[seconds % 36]
		seconds /= 36
	}
}

@(private)
request_id :: proc(number: u64) -> string {
	b := strings.builder_make(0, 24)
	write_id(&b, number)
	return strings.to_string(b)
}

@(private = "file")
write_id :: proc(b: ^strings.Builder, number: u64) {
	if number == 0 {
		strings.write_string(b, NOTHING)
		return
	}
	strings.write_bytes(b, run_name[:])
	strings.write_byte(b, '-')
	// The thread in letters, a to z and then two of them, so that the number after it stands apart.
	letters: [4]byte
	at := len(letters)
	for thread := number >> 40; thread > 0; thread = (thread - 1) / 26 {
		at -= 1
		letters[at] = 'a' + byte((thread - 1) % 26)
	}
	strings.write_bytes(b, letters[at:])
	strings.write_u64(b, number & (1 << 40 - 1))
}

// What a thread of serve writes goes out together, when its event loop has done a round or when there is much
// of it. So a busy server does not make a call to the system for every request.
@(private = "file", thread_local)
gathered: struct {
	is_on: bool,
	text:  [dynamic]byte,
	waits: bool, // for the next round
}

@(private = "file")
MOST_GATHERED :: 64 * 1024

// gather is for the threads of serve, which have an event loop that goes round.
@(private)
gather :: proc() {
	gathered.is_on = true
	gathered.text.allocator = runtime.heap_allocator()
}

@(private)
write_out :: proc(text: []byte) {
	if !gathered.is_on {
		os.write(os.stderr, text)
		return
	}
	append(&gathered.text, ..text)
	switch {
	case len(gathered.text) >= MOST_GATHERED:
		write_gathered()
	case !gathered.waits:
		gathered.waits = true
		write :: proc() {
			gathered.waits = false
			write_gathered()
		}
		if l := skadi.here(); l != nil {
			skadi.next(l, write)
		} else {
			nbio.next_tick(proc(_: ^nbio.Operation) {write()})
		}
	}
}

@(private)
write_gathered :: proc() {
	if len(gathered.text) > 0 {
		os.write(os.stderr, gathered.text[:])
		clear(&gathered.text)
	}
}

// Last_Said is when a line was written last that a lot of requests can be the reason for.
@(private)
Last_Said :: struct {
	at:   i64, // on the clock of tick_now, 0 before the first time
	more: int, // requests since then
}

// say_once writes a line about a request, and that once in ten seconds for each `said`: whoever sends a lot of requests
// must not fill the log.
@(private)
say_once :: proc(said: ^Last_Said, now: Time, id: u64, r: ^Route, status: int, why: string) {
	more, is_time := may_say(said, tick_now())
	if !is_time {
		return
	}
	text, _ := time_text(now)
	b := strings.builder_make()
	fmt.sbprintf(&b, "%s %s %s %d warn runik: %s", text, request_id(id), r.pattern, status, why)
	if more > 0 {
		fmt.sbprintf(&b, " (and %d more requests since it said so last)", more)
	}
	strings.write_byte(&b, '\n')
	write_out(b.buf[:])
}

// may_say is whether it is time for such a line again, for one thread of all that ask, and how many requests there were
// since the last one.
@(private)
may_say :: proc(said: ^Last_Said, now: time.Tick) -> (more: int, is_time: bool) {
	last := sync.atomic_load_explicit(&said.at, .Relaxed)
	if last == 0 || time.tick_diff({last}, now) >= 10 * time.Second {
		if _, is_mine := sync.atomic_compare_exchange_strong(&said.at, last, now._nsec); is_mine {
			return sync.atomic_exchange(&said.more, 0), true
		}
	}
	sync.atomic_add_explicit(&said.more, 1, .Relaxed)
	return 0, false
}

// log_of_server is context.logger of the threads of the server outside a turn. Only the server writes
// there, when it cannot take a connection and the like.
@(private)
log_of_server :: proc(_: rawptr, level: runtime.Logger_Level, text: string, _: runtime.Logger_Options, location := #caller_location) {
	more, is_time := may_speak(location, tick_now())
	if !is_time {
		return
	}
	context.allocator = context.temp_allocator
	now, _ := time_text(time_now())
	b := strings.builder_make()
	fmt.sbprintf(&b, "%s server %s: ", now, level_word(level))
	write_one_line(&b, text)
	if more > 0 {
		fmt.sbprintf(&b, " (and %d more times since it said so last)", more)
	}
	strings.write_byte(&b, '\n')
	write_out(b.buf[:])
}

// may_speak lets each line of the server's code speak once in ten seconds on each thread, and says how often it wanted to
// meanwhile. When clients cause it, the server has the same to say for every connection. With 32,000 of them it wrote
// millions of lines, and did nothing else.
@(private)
may_speak :: proc(place: runtime.Source_Code_Location, now: time.Tick) -> (more: int, is_time: bool) {
	Spoke :: struct {
		line: i32,
		file: [^]byte,
		at:   time.Tick,
		more: int,
	}
	@(thread_local) spoke: [8]Spoke
	here := &spoke[0]
	for &s in spoke {
		if s.line == place.line && s.file == raw_data(place.file_path) {
			if time.tick_diff(s.at, now) < 10 * time.Second {
				s.more += 1
				return 0, false
			}
			here, more = &s, s.more
			break
		}
		if time.tick_diff(s.at, here.at) > 0 {
			here = &s // the one that was quiet for the longest
		}
	}
	here^ = {place.line, raw_data(place.file_path), now, 0}
	return more, true
}
