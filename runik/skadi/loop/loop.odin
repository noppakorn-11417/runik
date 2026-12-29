// package skadi_loop is what goes round on one thread: it sleeps until something happens, and then calls whoever wanted to know.
//
//	next       after this round
//	after      when so much time has passed
//	wait_for   when a descriptor can be read, or written: once, and perhaps not later than some time
//	watch      each time that it can, until it is taken back
//	take_back  one of these four. From then on nobody is called for it
//	tell       from another thread: call this on yours
//
// Every round is the same. First comes what was put off until now. Then the guest hands to the kernel what it wants, which is the HTTP server:
// it speaks in the requests and completions of ../io, and not in calls. The thread sleeps, until something happens or a time is up. Then come
// the descriptors, the times, the guest, and what other threads have to tell.
//
// So nobody is ever called from inside of something else, and whoever puts something off knows that everybody else in this round comes first.
// But for `tell` and `ring` everything here belongs to the thread that has made the loop. For each descriptor one may wait to read and one to write,
// with `wait_for` or with `watch`. Whoever does something else has a mistake in his program, and it ends there and says so.
package skadi_loop

import "base:intrinsics"
import "base:runtime"
import "core:sync"
import "core:time"
import engine "../engine"
import io "../io"

NEVER   :: max(i64)
AGAIN   :: time.Millisecond // so long the loop waits before it asks a second time to end a wait
LONGEST :: 60_000_000       // in one go nobody sleeps for longer than a minute. A kernel counts from now on, and for ever is more than it can add

// Bug is a mistake that the simulation puts in, and has to find. See PLANTED in ../core.
Bug :: enum {
	None,
	Taken_Back_And_Called,         // it was taken back, and the kernel has said already that it can be read
	Slot_The_Kernel_Still_Has,     // the next one gets a place, and then the last word for the one before comes there
	Time_Of_The_Round,             // a time is counted from the beginning of the round, so it is up too early
	Time_Of_Somebody_Else,         // he is gone, the next one has his place, and is called at his time
	Late_Without_A_Look,           // the limit is up, and nobody asks whether something has come meanwhile
	Next_In_The_Same_Round,        // whoever puts something off again and again keeps everybody else out
	Asleep_With_Work,              // something was put off, and the thread sleeps before it
	Asleep_With_Mail,              // the same with what another thread has told
	Nobody_Rings,
	Mail_From_The_Back,
	Watched_Once,
	Watched_After_The_End,         // it was taken back while it was called
	Only_The_Time_Of_The_Guest,
	Heap_With_Two_Children,        // it has four
	Swept_And_Not_Sorted,          // the times of those who are gone go too, and what is left is no heap any more
	Told_After_The_End,            // nobody reads that any more, and whoever has told it thinks otherwise
	Ended_Once,                    // the kernel has not begun with a wait when it is to end it, and nobody asks a second time
	Ended_Without_A_Pause,         // it is asked for that again and again, and nothing else happens meanwhile
}
PLANTED :: #config(SKADI_SIM, false)
planted :: #force_inline proc "contextless" (l: ^Loop, bug: Bug) -> bool { when PLANTED { return l.bug == bug } else { return false } }

@(private) FEW :: 2 when PLANTED else 16       // so many times of those who are gone do not matter

Way :: enum u8 { In, Out }     // to read, and to write

Event :: enum u8 {
	Ready,      // it is worth a try. Now and then there is nothing after all, so whoever reads may not do it in a way that waits
	Late,       // the limit is up, and there was nothing
	Failed,     // the kernel cannot wait for this descriptor, for instance because it is closed
}

// Ref names something that will be called, until that has happened or it was taken back. {} is nothing.
Ref :: bit_field u64 { slot: u32 | 32, gen: u32 | 32 }

// Call is a procedure with what it gets, which is 16 bytes at most. It needs no memory of its own.
Call :: struct { run: proc(c: ^Call, e: Event), what: rawptr, args: [2]uintptr }

@(private)
State :: enum u8 { Free, Next, Time, Wait, Watch, Ending }

@(private)
Slot :: struct {
	call:  Call,
	gen:   u32,
	order: u32,       // of its time. An entry with another number is for somebody who is gone
	fd:    i32,
	state: State,
	way:   Way,
	armed: bool,      // the kernel has it, and has not said its last word. Until then the slot is nobody else's
	timed: bool,
}
#assert(size_of(Slot) == 48)

// Guest is whoever speaks with the kernel for itself.
Guest :: struct {
	data: rawptr,
	wake: proc(data: rawptr),                              // the first thing in a round
	hand: proc(data: rawptr),                              // it hands over what it wants
	next: proc(data: rawptr) -> i64,                       // when it wants to be asked again, also if nothing happens
	hear: proc(data: rawptr, done: []io.Completion),
}

Loop :: struct {
	engine:  engine.Engine,
	guest:   Guest,
	now:     i64,                 // when this round began, in microseconds
	round:   u64,
	holds:   int,                 // so many want that this goes on. The loop itself only counts them
	inside:  bool,
	over:    bool,                // it takes nothing new
	slots:   [dynamic]Slot,
	free:    [dynamic]u32,
	waits:   [dynamic][Way]u32,   // for each descriptor who waits for it: the slot, and one more
	times:   [dynamic]Entry,
	dead:    int,                 // so many of the times are for nobody any more
	order:   u32,
	later:   [dynamic]Ref,
	turn:    [dynamic]Ref,
	reading: [dynamic]Call,
	bug:     Bug,
	using _: struct #align (64) { mail: Mail },
}

// Mail is what other threads have for this one.
@(private)
Mail :: struct {
	lock:   sync.Mutex,
	asleep: bool,                 // or about to be. Then it has to be woken
	closed: bool,
	count:  int,                  // so much is there. It can be looked at without the lock
	inbox:  [dynamic]Call,
}

@(thread_local, private) mine: ^Loop

// here is the loop of this thread, or nil when it has none.
here :: proc "contextless" () -> ^Loop { return mine }
// stand_in is for the simulation, where one thread pretends to be many.
stand_in :: proc "contextless" (l: ^Loop) -> (before: ^Loop) { before = mine; mine = l; return }

// start makes a loop, and makes it the one of this thread. It may not move. The buffers are for a guest that receives.
start :: proc(l: ^Loop, by_ready, dense: bool, pool: []u8 = nil, size := 0, stride := 0, loc := #caller_location) -> bool {
	assert(mine == nil, "this thread has a loop already", loc)
	l^ = {}
	for a in ([?]^runtime.Allocator{&l.slots.allocator, &l.free.allocator, &l.waits.allocator, &l.times.allocator, &l.later.allocator, &l.turn.allocator, &l.reading.allocator, &l.mail.inbox.allocator}) { a^ = context.allocator }
	if !engine.start(&l.engine, by_ready, dense, pool, size, stride) { return false }
	l.now = engine.clock()
	mine = l
	return true
}

// close: what was told until now and what was put off still happens, and nothing else. From here on the loop takes nothing new, and only
// take_back makes sense.
close :: proc(l: ^Loop) {
	l.over = true
	{ sync.guard(&l.mail.lock); l.mail.closed = true }
	read_mail(l)
	put_off(l)
}

// leave is the last thing on the thread of a loop, after `close`.
leave :: proc(l: ^Loop) { belongs(l); mine = nil }

// destroy gives back what the loop had. Nobody may ring any more.
destroy :: proc(l: ^Loop) {
	engine.destroy(&l.engine)
	delete(l.slots); delete(l.free); delete(l.waits); delete(l.times); delete(l.later); delete(l.turn); delete(l.reading); delete(l.mail.inbox)
	l^ = {}
}

// tick is one round. It sleeps until something happens, and at most so long.
tick :: proc(l: ^Loop, at_most: time.Duration = max(time.Duration), loc := #caller_location) {
	assert(!l.inside, "a round inside of a round: whoever is called by a loop cannot wait for it", loc)
	done: [256]io.Completion = ---
	wait := prepare(l)
	got, _ := engine.take(&l.engine, done[:], min(wait, i64(at_most) / 1000))
	hear(l, got)
}

// prepare is a round until the thread sleeps, and says for how long it may.
prepare :: proc(l: ^Loop) -> (at_most: i64) {
	l.inside = true
	defer l.inside = false
	put_off(l)
	if l.guest.hand != nil { l.guest.hand(l.guest.data) }
	// Whoever has something for this thread from here on rings, or it is seen now.
	intrinsics.atomic_store_explicit(&l.mail.asleep, true, .Relaxed)
	intrinsics.atomic_thread_fence(.Seq_Cst)
	if len(l.later) > 0 && !planted(l, .Asleep_With_Work) { return 0 }
	if intrinsics.atomic_load_explicit(&l.mail.count, .Relaxed) > 0 && !planted(l, .Asleep_With_Mail) { return 0 }
	until := first_time(l) if !planted(l, .Only_The_Time_Of_The_Guest) else NEVER
	if l.guest.next != nil { until = min(until, l.guest.next(l.guest.data)) }
	return clamp(until - engine.clock(), 0, LONGEST) if until != NEVER else LONGEST
}

// hear is a round after that. The completions of the guest stay where they are, and the others go.
hear :: proc(l: ^Loop, done: []io.Completion) {
	l.inside = true
	defer l.inside = false
	intrinsics.atomic_store_explicit(&l.mail.asleep, false, .Relaxed)
	l.now = engine.clock()
	l.round += 1
	if l.guest.wake != nil { l.guest.wake(l.guest.data) }
	n := 0
	for c in done {
		#partial switch c.user.kind {
		case .Wait:   waited(l, c)
		case .Unwait: not_ended(l, c)
		case:         done[n] = c; n += 1
		}
	}
	times_up(l)
	if l.guest.hear != nil { l.guest.hear(l.guest.data, done[:n]) }
	read_mail(l)
}

// ---- What is asked for ----

// take_back: nobody is called for this any more. It says whether somebody would have been. Whoever waits for a descriptor does this before
// he closes it.
take_back :: proc(l: ^Loop, ref: Ref) -> bool {
	if !is_there(l, ref) { return false }
	s := &l.slots[ref.slot]
	if s.state == .Wait || s.state == .Watch {
		l.waits[s.fd][s.way] = 0
		if planted(l, .Taken_Back_And_Called) && s.armed { engine.ask(&l.engine, unwait(l, ref.slot)); return true }
	}
	over(l, ref.slot)
	return true
}

// is_there says whether this will still be called.
is_there :: proc(l: ^Loop, ref: Ref) -> bool {
	return int(ref.slot) < len(l.slots) && l.slots[ref.slot].gen == ref.gen && l.slots[ref.slot].state != .Free && l.slots[ref.slot].state != .Ending
}

// hold says that this thread is needed, also when its server has nobody left. let_go takes that back.
hold   :: proc(l: ^Loop) { belongs(l); l.holds += 1 }
let_go :: proc(l: ^Loop, loc := #caller_location) { belongs(l); assert(l.holds > 0, "nobody holds this loop", loc); l.holds -= 1 }

next_call :: proc(l: ^Loop, call: Call) -> Ref {
	belongs(l)
	if l.over { return {} }
	ref := take_slot(l, call, .Next)
	add(&l.later, ref)
	return ref
}

after_call :: proc(l: ^Loop, d: time.Duration, call: Call) -> Ref {
	belongs(l)
	if l.over { return {} }
	ref := take_slot(l, call, .Time)
	set_time(l, ref.slot, d)
	return ref
}

wait_call :: proc(l: ^Loop, fd: i32, way: Way, call: Call, stays: bool, limit: time.Duration, loc := #caller_location) -> Ref {
	belongs(l)
	if l.over { return {} }
	assert(fd >= 0, "that is no descriptor", loc)
	if int(fd) >= len(l.waits) { err := resize(&l.waits, int(fd) + 1); assert(err == nil, "a loop gets no memory", loc) }
	assert(l.waits[fd][way] == 0, "somebody waits for this descriptor already", loc)
	ref := take_slot(l, call, .Watch if stays else .Wait)
	l.waits[fd][way] = ref.slot + 1
	s := &l.slots[ref.slot]
	s.fd, s.way = fd, way
	arm(l, ref.slot)
	if limit > 0 { set_time(l, ref.slot, limit) }
	return ref
}

// tell_call is for every thread. When it says yes, this call happens on the thread of the loop, once. When it says no, the loop has come to
// its end, and whoever called keeps what he wanted to give away.
//
// Both sides write first and then look, with a fence between, so one of them always sees the other: ../sim/bell goes through every order.
// The bell is rung while the lock is held. So nobody rings the bell of a loop that is gone.
tell_call :: proc(l: ^Loop, call: Call) -> bool {
	m := &l.mail
	sync.guard(&m.lock)
	if m.closed && !planted(l, .Told_After_The_End) { return false }
	add(&m.inbox, call)
	intrinsics.atomic_store_explicit(&m.count, len(m.inbox), .Relaxed)
	intrinsics.atomic_thread_fence(.Seq_Cst)
	if intrinsics.atomic_load_explicit(&m.asleep, .Relaxed) && intrinsics.atomic_exchange_explicit(&m.asleep, false, .Relaxed) && !planted(l, .Nobody_Rings) { engine.ring_bell(&l.engine) }
	return true
}

// ring ends the sleep of this loop, from any thread and from a signal. It has to be there still.
ring :: proc "contextless" (l: ^Loop) { engine.ring_bell(&l.engine) }

// ---- Inside ----

@(private)
belongs :: #force_inline proc(l: ^Loop) { assert(l == mine, "only its own thread may ask a loop for something. The others have `tell`") }
@(private)
add :: #force_inline proc(a: ^[dynamic]$T, x: T) { _, err := append(a, x); assert(err == nil, "a loop gets no memory") }

@(private)
name :: #force_inline proc(l: ^Loop, slot: u32, kind: io.Kind) -> io.User { return {kind = kind, slot = slot, gen = l.slots[slot].gen & 0xffffff} }

@(private)
take_slot :: proc(l: ^Loop, call: Call, state: State) -> Ref {
	if len(l.free) == 0 {
		add(&l.slots, Slot{gen = 1})
		add(&l.free, u32(len(l.slots) - 1))
	}
	slot := pop(&l.free)
	s := &l.slots[slot]
	s.call, s.state = call, state
	return {slot = slot, gen = s.gen}
}

@(private)
free_slot :: proc(l: ^Loop, slot: u32) {
	s := &l.slots[slot]
	if s.timed { l.dead += 1 }
	s^ = {gen = s.gen + 1 if s.gen != max(u32) else 1}
	add(&l.free, slot)
}

// over: nobody will be called for this any more. When the kernel has it, the slot stays taken until the kernel has let go.
@(private)
over :: proc(l: ^Loop, slot: u32) {
	s := &l.slots[slot]
	if s.armed && !planted(l, .Slot_The_Kernel_Still_Has) {
		if s.timed { l.dead += 1 }
		s.call, s.state, s.timed = {}, .Ending, false
		engine.ask(&l.engine, unwait(l, slot))
	} else {
		if s.armed { engine.ask(&l.engine, unwait(l, slot)) }
		free_slot(l, slot)
	}
	if l.dead > FEW && 2 * l.dead > len(l.times) { sweep(l) }
}

@(private)
arm :: proc(l: ^Loop, slot: u32) {
	s := &l.slots[slot]
	s.armed = true
	engine.ask(&l.engine, io.Op{kind = .Wait, fd = s.fd, user = name(l, slot, .Wait), out = s.way == .Out, stays = s.state == .Watch})
}
@(private)
unwait :: proc(l: ^Loop, slot: u32) -> io.Op { return {kind = .Unwait, fd = l.slots[slot].fd, user = name(l, slot, .Unwait), target = name(l, slot, .Wait)} }

// waited: the kernel has something to say about a descriptor.
@(private)
waited :: proc(l: ^Loop, c: io.Completion) {
	slot := c.user.slot
	s := &l.slots[slot]
	if s.gen & 0xffffff != c.user.gen && !planted(l, .Slot_The_Kernel_Still_Has) { return }
	if .More not_in c.flags { s.armed = false }
	#partial switch s.state {
	case .Ending: if !s.armed { free_slot(l, slot) }
	case .Wait:
		call := s.call
		l.waits[s.fd][s.way] = 0
		over(l, slot)
		call.run(&call, .Ready if c.res > 0 else .Failed)
	case .Watch:
		call, gen := s.call, s.gen
		if c.res <= 0 {
			l.waits[s.fd][s.way] = 0
			over(l, slot)
			call.run(&call, .Failed)
			return
		}
		call.run(&call, .Ready)
		// By now it may have been taken back, and somebody else can have the place.
		s = &l.slots[slot]
		if s.gen == gen && s.state == .Watch && !s.armed && !planted(l, .Watched_Once) { arm(l, slot) }
		if planted(l, .Watched_After_The_End) && s.gen != gen && s.state == .Free { s.call, s.state, s.fd = call, .Watch, s.fd; arm(l, slot) }
	}
}

// not_ended: the kernel has not found what it was to end. Mostly it has just come to its end by itself, and says so in a moment. But it may
// not even have begun. So after a pause this asks again.
@(private)
not_ended :: proc(l: ^Loop, c: io.Completion) {
	s := &l.slots[c.user.slot]
	if c.res >= 0 || s.gen & 0xffffff != c.user.gen || s.state != .Ending || !s.armed || s.timed || planted(l, .Ended_Once) { return }
	if planted(l, .Ended_Without_A_Pause) { engine.ask(&l.engine, unwait(l, c.user.slot)); return }
	set_time(l, c.user.slot, AGAIN)
}

@(private)
put_off :: proc(l: ^Loop) {
	for {
		// Only those that are there now. What they put off themselves comes in the next round.
		l.later, l.turn = l.turn, l.later
		for ref in l.turn {
			if !is_there(l, ref) { continue }
			call := l.slots[ref.slot].call
			free_slot(l, ref.slot)
			call.run(&call, .Ready)
		}
		clear(&l.turn)
		if !planted(l, .Next_In_The_Same_Round) || len(l.later) == 0 { return }
	}
}

@(private)
read_mail :: proc(l: ^Loop) {
	m := &l.mail
	if intrinsics.atomic_load_explicit(&m.count, .Relaxed) == 0 { return }
	{
		sync.guard(&m.lock)
		m.inbox, l.reading = l.reading, m.inbox
		intrinsics.atomic_store_explicit(&m.count, 0, .Relaxed)
	}
	if planted(l, .Mail_From_The_Back) { #reverse for &c in l.reading { c.run(&c, .Ready) } } else { for &c in l.reading { c.run(&c, .Ready) } }
	clear(&l.reading)
}
