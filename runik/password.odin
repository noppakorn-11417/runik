#+build !freestanding
package runik

import "base:runtime"
import "core:container/queue"
import "core:crypto"
import "core:crypto/argon2id"
import "core:encoding/base64"
import "core:fmt"
import "core:mem"
import "core:nbio"
import "core:strconv"
import "core:strings"
import "core:sync"
import "core:thread"
import "core:time"

// The hash of a password is one of Argon2id, as a text that says how it was made. So the settings can grow one day, and
// old hashes go on working:
//
//	$argon2id$v=19$m=19456,t=2,p=1$<salt>$<tag>
//
// To work one out is slow on purpose, for whoever gets hold of a table and tries many passwords. It takes about 10 ms
// and 19 MB. So two threads of the app do that and nothing else, and no thread that answers requests waits for them.
//
// A turn waits with empty hands. By the time that it asks for a hash it may have read a row, and so it holds a connection,
// or in some databases the only one that may write. That ends here without keeping anything, as if the turn had failed.
// When the hash is there the turn starts from nothing, asks the same again, and has the answer at once.

// How many hashes one turn may ask for.
@(private)
MOST_HASHES :: 10

@(private)
HASH_THREADS :: 2

// The smallest settings that OWASP recommends: 19 MB and two passes.
@(private = "file")
SETTINGS := argon2id.PARAMS_OWASP

@(private = "file")
SALT_SIZE :: argon2id.RECOMMENDED_SALT_SIZE
@(private = "file")
TAG_SIZE :: argon2id.RECOMMENDED_TAG_SIZE

// A hash that needs more than this to look at was not made by an app of Runik.
@(private = "file")
MOST_MEMORY :: 256 * 1024 // in KB
@(private = "file")
MOST_PASSES :: 32

// Every hash of Argon2id begins with this.
@(private)
HASH_BEGINS :: "$argon2id$"

// In a store to try things in a hash is this in front of the password, so whoever writes a story can read it. An app that
// serves takes no such hash.
@(private = "file")
PLAIN :: "plain:"

// Hashed is what a turn has asked about a password, with the answer. The turn keeps it when it starts from nothing.
@(private)
Hashed :: struct {
	verb:       Verb, // Hash or Fits
	hash, text: string,
	made:       string, // what Hash made, which is in `room`
	is_right:   bool, // what Fits says
	is_strange: bool, // the hash was none that this app can read
	room:       [128]byte,
}

@(private)
Hasher :: struct {
	lock:    sync.Mutex, // of all of it
	arrived: sync.Cond,
	waiting: queue.Queue(^Turn),
	threads: [HASH_THREADS]^thread.Thread, // they begin with the first hash
	is_over: bool,
	pace:    time.Duration, // how long one takes, in the middle of the last few
	full:    Last_Said, // when the log heard that the line is too long
}

// ask_of_hash is runik.hash and runik.fits. It is a question like the others, and only its answer comes from here.
@(private)
ask_of_hash :: proc(t: ^Turn, verb: Verb, hash, text: string) -> (answer: ^Hashed, goes_on: bool) {
	if t.stop != .No {
		return nil, false // only a handler in this program gets this far
	}
	asked := Hashed{verb = verb, hash = hash, text = text}
	q := Ask{verb = verb, value = &asked, by = t.place}
	n := t.asked
	t.asked += 1
	if n < len(t.heard) {
		if !same_question(t.heard[n]^, q) {
			fail(t, SOMETHING_ELSE)
			t.stop = .Over
			return nil, false
		}
		return (^Hashed)(t.heard[n].value), true
	}
	if n >= MOST_QUESTIONS {
		fail_too_large(t, fmt.aprintf("it asks more than %d questions", MOST_QUESTIONS))
		t.stop = .Over
		return nil, false
	}
	// Two hashes of one text are two, each with a salt of its own.
	before := 0
	for heard in t.heard {
		before += int((heard.verb == .Hash || heard.verb == .Fits) && same_hashed((^Hashed)(heard.value), &asked))
	}
	for known in t.hashed {
		if same_hashed(known, &asked) {
			if before == 0 {
				answer = known
				break
			}
			before -= 1
		}
	}
	if answer == nil {
		if len(t.hashed) == MOST_HASHES {
			fail_too_large(t, fmt.aprintf("it asks about passwords more than %d times", MOST_HASHES))
			t.stop = .Over
			return nil, false
		}
		if t.hashed.allocator.procedure == nil {
			t.hashed.allocator = t.memory
		}
		answer = new(Hashed, t.memory)
		answer.verb, answer.hash, answer.text = verb, strings.clone(hash, t.memory), strings.clone(text, t.memory)
		append(&t.hashed, answer)
		if !t.app.tries {
			t.stop = .Hashes // this run ends here, see let_go
			return nil, false
		}
		answer.made = strings.concatenate({PLAIN, text}, t.memory)
		answer.is_right = hash == answer.made
	}
	if answer.is_strange {
		add_warning(t, "the hash of a password in the database is none that this app can read, so no password fits it")
	}
	q.value = answer
	append(&t.heard, new_clone(q, t.memory))
	return answer, true
}

@(private)
same_hashed :: proc(a, b: ^Hashed) -> bool {
	return a.verb == b.verb && a.hash == b.hash && a.text == b.text
}

// let_go ends what a turn has begun, before it waits for a hash.
@(private)
let_go :: proc(t: ^Turn) {
	if !t.begun {
		wait_for_hash(t)
		return
	}
	t.kept, t.phase = false, .Lets_Go
	take_step(t, t.app.adapter.finish(t, false))
}

// wait_for_hash puts a turn in the line for the last thing that it has asked. When that line takes longer than a question
// to the database may, the client hears so now, and not after it has waited.
@(private)
wait_for_hash :: proc(t: ^Turn) {
	t.begun = false
	h := &t.app.hasher
	is_full: bool
	{
		sync.guard(&h.lock)
		if h.threads[0] == nil {
			context.allocator = t.app.memory
			queue.init(&h.waiting)
			for &worker in h.threads {
				worker = thread.create_and_start_with_poly_data(h, work_out_hashes)
			}
		}
		patience := t.app.patience if t.app.patience > 0 else PATIENCE
		is_full = time.Duration(queue.len(h.waiting) / HASH_THREADS) * h.pace > patience
		if !is_full {
			context.allocator = t.app.memory
			queue.push_back(&h.waiting, t)
			sync.cond_signal(&h.arrived)
		}
	}
	if is_full {
		TOO_MANY :: "too many passwords wait to be looked at"
		unavailable(t, TOO_MANY)
		say_once(&h.full, t.now, t.id, t.route, t.out.status, TOO_MANY)
		finished(t)
	}
}

// work_out_hashes is one of the threads that do nothing else.
@(private = "file")
work_out_hashes :: proc(h: ^Hasher) {
	memory: One_Block
	defer mem.free_bytes(memory.bytes, memory.from)
	memory.from = runtime.heap_allocator()
	for {
		t: ^Turn
		{
			sync.guard(&h.lock)
			for queue.len(h.waiting) == 0 {
				if h.is_over {
					return
				}
				sync.cond_wait(&h.arrived, &h.lock)
			}
			t = queue.pop_front(&h.waiting)
		}
		since := time.tick_now()
		work_out(t.hashed[len(t.hashed) - 1], {one_block, &memory})
		took := time.tick_since(since)
		{
			sync.guard(&h.lock)
			h.pace = took if h.pace == 0 else (7 * h.pace + took) / 8
		}
		call_there(t.home, t, proc(_: ^nbio.Operation, t: ^Turn) {
			context.allocator, context.temp_allocator = t.memory, t.memory
			from_nothing(t)
		})
	}
}

// One_Block is the memory of such a thread, which stays: Argon2 wants one block at a time, and that is a large one.
@(private = "file")
One_Block :: struct {
	bytes: []byte,
	from:  runtime.Allocator,
}

@(private = "file")
one_block :: proc(data: rawptr, mode: runtime.Allocator_Mode, size, alignment: int, _: rawptr, _: int, _ := #caller_location) -> (bytes: []byte, err: runtime.Allocator_Error) {
	memory := (^One_Block)(data)
	#partial switch mode {
	case .Alloc_Non_Zeroed:
		if len(memory.bytes) < size {
			mem.free_bytes(memory.bytes, memory.from)
			memory.bytes = nil
			memory.bytes = mem.alloc_bytes_non_zeroed(size, alignment, memory.from) or_return
		}
		return memory.bytes[:size], nil
	case .Free:
		return nil, nil
	}
	return nil, .Mode_Not_Implemented
}

@(private = "file")
Known :: struct {
	settings: argon2id.Parameters,
	salt:     []byte,
	tag:      []byte,
	room:     [128]byte, // for the two
}

// work_out finds the answer. It allocates nothing in the memory of the turn, which belongs to another thread.
@(private)
work_out :: proc(one: ^Hashed, memory: runtime.Allocator) {
	if one.verb == .Hash {
		salt: [SALT_SIZE]byte
		tag: [TAG_SIZE]byte
		crypto.rand_bytes(salt[:])
		ensure(argon2id.derive(&SETTINGS, transmute([]byte)one.text, salt[:], tag[:], allocator = memory) == nil, "no memory for the hash of a password")
		salt_text, tag_text: [64]byte
		in_salt, _ := base64.encode_into_buf(salt_text[:], salt[:], options = {.No_Padding})
		in_tag, _ := base64.encode_into_buf(tag_text[:], tag[:], options = {.No_Padding})
		one.made = fmt.bprintf(one.room[:], HASH_BEGINS + "v=19$m=%d,t=%d,p=%d$%s$%s", SETTINGS.memory_size, SETTINGS.passes, SETTINGS.parallelism, in_salt, in_tag)
		return
	}
	known: Known
	is_hash := read_hash(&known, one.hash)
	if !is_hash {
		// Nothing fits this one. To say so takes as long as for any other, or a client could tell that nobody is there.
		known.settings, known.salt, known.tag = SETTINGS, known.room[:SALT_SIZE], known.room[SALT_SIZE:][:TAG_SIZE]
		one.is_strange = one.hash != ""
	}
	tag: [64]byte
	ensure(argon2id.derive(&known.settings, transmute([]byte)one.text, known.salt, tag[:len(known.tag)], allocator = memory) == nil, "no memory for the hash of a password")
	one.is_right = crypto.compare_constant_time(tag[:len(known.tag)], known.tag) == 1 && is_hash
}

// read_hash reads the text of a hash. It is false for a text that is none, and for one that asks for more than an app of
// Runik ever would.
@(private = "file")
read_hash :: proc(known: ^Known, text: string) -> bool {
	rest := text
	part :: proc(rest: ^string, end: string) -> (string, bool) {
		at := strings.index(rest^, end)
		if at < 0 {
			return "", false
		}
		defer rest^ = rest[at + len(end):]
		return rest[:at], true
	}
	number :: proc(rest: ^string, name, end: string, least, most: u32) -> (value: u32, ok: bool) {
		digits := part(rest, end) or_return
		if !strings.has_prefix(digits, name) {
			return
		}
		digits = digits[len(name):]
		for c in digits {
			if c < '0' || c > '9' {
				return
			}
		}
		if len(digits) == 0 || len(digits) > 9 {
			return
		}
		whole, _ := strconv.parse_uint(digits, 10)
		return u32(whole), u32(whole) >= least && u32(whole) <= most
	}
	if !strings.has_prefix(rest, HASH_BEGINS + "v=19$") {
		return false
	}
	rest = rest[len(HASH_BEGINS + "v=19$"):]
	settings := &known.settings
	settings.memory_size = number(&rest, "m=", ",", 8, MOST_MEMORY) or_return
	settings.passes = number(&rest, "t=", ",", 1, MOST_PASSES) or_return
	settings.parallelism = number(&rest, "p=", "$", 1, settings.memory_size / 8) or_return
	salt := part(&rest, "$") or_return
	err: base64.Error
	if known.salt, err = base64.decode_into_buf(known.room[:64], salt, options = {.No_Padding}); err != nil || len(known.salt) < 8 {
		return false
	}
	known.tag, err = base64.decode_into_buf(known.room[64:], rest, options = {.No_Padding})
	return err == nil && len(known.tag) >= 16
}

@(private)
close_hasher :: proc(h: ^Hasher) {
	if h.threads[0] == nil {
		return
	}
	sync.lock(&h.lock)
	h.is_over = true
	sync.unlock(&h.lock)
	sync.cond_broadcast(&h.arrived)
	for worker in h.threads {
		thread.join(worker)
		thread.destroy(worker)
	}
	queue.destroy(&h.waiting)
}
