package live

import "base:runtime"
import "core:mem"
import "core:nbio"
import "core:strings"
import "core:sync"
import "core:sys/posix"
import "core:thread"

import "../ws"

// A room is a name, and everybody who listens there. What is told in it goes to all of them, on every thread, and to
// everybody in the same order. Whoever cannot be given everything is sent away, so nobody misses something without knowing.
//
//	News     a frame that many get
//	Seat     somebody who listens. They have a connection once their WebSocket is open
//	Table    those in one room who are on one thread. Only that thread looks at who they are
//	Inbox    what a thread was told, by itself or by others, and has not passed on yet
//
// A Hub has one lock for all of its rooms. News goes into the inboxes under it, and that makes the order. Nobody writes a
// frame, wakes a thread or sends anything while they have it.

// News is a message on its way to everybody in a room, or the end for all of them. The last one who holds it frees it.
@(private)
News :: struct {
	holders: int, // atomic
	code:    u16, // of the end, or 0
	frame:   []u8, // of the message. It lies behind this struct
}

// Seat is somebody who listens. Its memory belongs to whoever sits down, until they stand up. All of it is only for the
// thread where that was.
Seat :: struct {
	c:            ^Connection, // nil before the WebSocket is open
	waits:        bool, // what is told is kept for them
	late:         u16, // the code to leave with, once they have missed something
	most:         int, // so many bytes may wait for them. A large first message counts extra
	kept:         [dynamic]^News,
	bytes:        int, // in it
	table:        ^Table,
	next, before: ^Seat,
}

@(private)
Table :: struct {
	inbox: ^Inbox,
	first: ^Seat, // who has been here longest. The kernel put their sockets into memory in this order as well
	last:  ^Seat,
	// The rest is under Hub.lock.
	room:  ^Room, // nil when the last one has stood up. Then nobody finds it any more
	posts: int, // news for it that was not passed on yet
}

@(private)
Room :: struct {
	name:   string,
	tables: [dynamic]^Table,
}

@(private)
Post :: struct {
	table: ^Table,
	news:  ^News,
}

@(private)
Inbox :: struct {
	hub:     ^Hub,
	loop:    ^nbio.Event_Loop,
	tables:  [dynamic]^Table, // only for its thread, and so is the next one
	reading: [dynamic]Post,
	waking:  int, // atomic: how many threads wake this one at the moment
	// The rest is under Hub.lock.
	posts:   [dynamic]Post,
	bytes:   int, // in them
	is_over: bool, // more came than it may keep, so everybody here has missed something
}

MOST_IN_INBOX :: 16 * mem.Megabyte // so much may be told to a thread that has no time to pass it on

@(private = "file")
TOGETHER :: 16 // so many news for one room go out in one send

@(private = "file")
LOOKS_AHEAD :: 64 // and so far apart they may be. Whoever looked through all of them would take long when many rooms are told

// Telling is a message for everybody in a room. With a code it is the end for all of them.
Telling :: struct {
	room: string,
	text: string,
	code: u16,
}

// is_heard is a quick look for whoever could tell something. Mostly nobody listens anywhere.
is_heard :: proc(hub: ^Hub) -> bool {
	return sync.atomic_load(&hub.listeners) > 0
}

// tell gives everybody in these rooms what is for them. All of one call goes in together: what somebody else tells comes
// before it or after it. Any thread may do this.
tell :: proc(hub: ^Hub, tellings: []Telling) {
	context.allocator = context.temp_allocator
	news := make([]^News, len(tellings))
	is_there := make([]bool, len(tellings))
	{
		sync.guard(&hub.lock)
		for telling, i in tellings {
			is_there[i] = telling.room in hub.rooms
		}
	}
	for telling, i in tellings {
		if is_there[i] {
			news[i] = make_news(telling.text, telling.code)
		}
	}

	asleep: [dynamic]^Inbox
	{
		sync.guard(&hub.lock)
		for telling, i in tellings {
			room := hub.rooms[telling.room]
			if room == nil || !is_there[i] {
				continue // who has come since then finds what was told in the database
			}
			for table in room.tables {
				inbox := table.inbox
				if inbox.is_over {
					continue
				}
				if len(inbox.posts) == 0 {
					sync.atomic_add(&inbox.waking, 1)
					append(&asleep, inbox)
				}
				if news[i] == nil || inbox.bytes + len(news[i].frame) > MOST_IN_INBOX {
					inbox.is_over = true
					continue
				}
				inbox.bytes += len(news[i].frame)
				table.posts += 1
				append(&inbox.posts, Post{table, hold_news(news[i])})
			}
		}
	}
	// Only the first news in an empty inbox wakes its thread. Two threads that woke each other for everything could wait for
	// each other for ever, because the queue of nbio has 128 places.
	for inbox in asleep {
		nbio.next_tick_poly(inbox, proc(_: ^nbio.Operation, inbox: ^Inbox) {pass_on(inbox)}, l = inbox.loop)
		sync.atomic_sub(&inbox.waking, 1)
	}
	for one in news {
		let_go_of(one)
	}
}

// close_all tells every local listener to reconnect because this process may have missed messages.
close_all :: proc(hub: ^Hub, code: u16) {
	names := make([dynamic]string, 0, context.temp_allocator)
	{
		sync.guard(&hub.lock)
		for name in hub.rooms {
			append(&names, name)
		}
	}
	tellings := make([]Telling, len(names))
	for name, i in names {
		tellings[i] = {room = name, code = code}
	}
	tell(hub, tellings)
}

// make_news is nil when there is no memory for it.
@(private)
make_news :: proc(text: string, code: u16 = 0) -> ^News {
	header := ws.header_size(len(text))
	memory, err := mem.alloc_bytes_non_zeroed(size_of(News) + header + len(text), align_of(News), runtime.heap_allocator())
	if err != nil {
		return nil
	}
	news := (^News)(raw_data(memory))
	news^ = {
		holders = 1,
		code    = code,
		frame   = memory[size_of(News):],
	}
	ws.put_header(raw_data(news.frame), .Text, len(text))
	copy(news.frame[header:], text)
	return news
}

@(private)
hold_news :: proc(news: ^News) -> ^News {
	sync.atomic_add(&news.holders, 1)
	return news
}

@(private)
let_go_of :: proc(news: ^News) {
	if news != nil && sync.atomic_sub(&news.holders, 1) == 1 {
		mem.free(news, runtime.heap_allocator())
	}
}

// sit_down lets somebody listen in a room. From here on they miss nothing that is told there. It is kept for them until
// `give`.
sit_down :: proc(hub: ^Hub, seat: ^Seat, name: string) {
	context.allocator = runtime.heap_allocator()
	w := &worker
	if w.inbox == nil {
		// Whoever tells something adds to the posts, and has another allocator.
		w.inbox = new_clone(Inbox{
			hub     = hub,
			loop    = nbio.current_thread_event_loop(),
			posts   = make([dynamic]Post),
			reading = make([dynamic]Post),
		})
	}
	seat^ = {
		waits = true,
	}

	sync.guard(&hub.lock)
	room := hub.rooms[name]
	if room == nil {
		room = new_clone(Room{name = strings.clone(name)})
		map_insert(&hub.rooms, room.name, room)
	}
	for table in room.tables {
		if table.inbox == w.inbox {
			seat.table = table
		}
	}
	if seat.table == nil {
		seat.table = new_clone(Table{inbox = w.inbox, room = room})
		append(&room.tables, seat.table)
		append(&w.inbox.tables, seat.table)
	}
	table := seat.table
	if seat.before = table.last; seat.before != nil {
		seat.before.next = seat
	} else {
		table.first = seat
	}
	table.last = seat
	sync.atomic_add(&hub.listeners, 1)
}

// stand_up is the end of that.
stand_up :: proc(seat: ^Seat) {
	context.allocator = runtime.heap_allocator()
	forget_kept(seat)
	table := seat.table
	if seat.before != nil {
		seat.before.next = seat.next
	} else {
		table.first = seat.next
	}
	if seat.next != nil {
		seat.next.before = seat.before
	} else {
		table.last = seat.before
	}
	seat.table = nil
	hub := table.inbox.hub
	sync.atomic_sub(&hub.listeners, 1)
	if table.first != nil {
		return
	}

	remove(&table.inbox.tables, table)
	sync.guard(&hub.lock)
	room := table.room
	remove(&room.tables, table)
	if len(room.tables) == 0 {
		delete_key(&hub.rooms, room.name)
		delete(room.tables)
		delete(room.name)
		free(room)
	}
	table.room = nil
	if table.posts == 0 {
		free(table)
	}

	remove :: proc(tables: ^[dynamic]^Table, table: ^Table) {
		for one, i in tables {
			if one == table {
				unordered_remove(tables, i)
				return
			}
		}
	}
}

// give lets somebody have what was kept for them, after a first message if there is one. From here on they get what is
// told at once.
give :: proc(seat: ^Seat, first: Maybe(string) = nil) {
	c := seat.c
	seat.waits = false
	if text, is_there := first.?; is_there {
		put(c, .Text, transmute([]u8)text)
		c.sent += 1
		seat.most = max(MOST_WAITING, waiting(c) + MOST_WAITING / 2)
	}
	for news in seat.kept {
		put_news(c, news)
	}
	forget_kept(seat)
	if seat.late != 0 {
		leave(c, seat.late)
	}
	if worker.current != c {
		flush(c)
	}
}

@(private = "file")
forget_kept :: proc(seat: ^Seat) {
	for news in seat.kept {
		let_go_of(news)
	}
	delete(seat.kept)
	seat.kept, seat.bytes = nil, 0
}

// pass_on gives everybody on this thread what they were told since the last time. All that is for one room goes out together,
// and mostly from where it lies: ten thousand who listen need no copies of it.
@(private)
pass_on :: proc(inbox: ^Inbox) {
	context.allocator = runtime.heap_allocator()
	w, hub := &worker, inbox.hub
	is_over: bool
	{
		sync.guard(&hub.lock)
		inbox.posts, inbox.reading = inbox.reading, inbox.posts
		inbox.bytes = 0
		is_over, inbox.is_over = inbox.is_over, false
	}
	for post, i in inbox.reading {
		if post.news == nil {
			continue // it went with one before it
		}
		news: [TOGETHER]^News = ---
		pieces: [TOGETHER]posix.iovec = ---
		n, size := 0, 0
		is_end := false
		for &other in inbox.reading[i:][:min(LOOKS_AHEAD, len(inbox.reading) - i)] {
			if other.table == post.table && other.news != nil && n < TOGETHER {
				news[n], other.news = other.news, nil
				pieces[n] = {raw_data(news[n].frame), len(news[n].frame)}
				size += len(news[n].frame)
				is_end ||= news[n].code != 0
				n += 1
			}
		}
		for seat := post.table.first; seat != nil; seat = seat.next {
			if !is_end && !seat.waits && size <= seat.most && can_send_now(seat.c) {
				send_now(seat.c, pieces[:n])
				seat.c.sent += u32(n)
				if waiting(seat.c) > 0 {
					flush(seat.c)
				}
				continue
			}
			for one in news[:n] {
				hand(seat, one)
			}
		}
		for one in news[:n] {
			let_go_of(one)
		}
	}
	if is_over {
		for table in inbox.tables {
			for seat := table.first; seat != nil; seat = seat.next {
				send_away(seat, TOO_SLOW)
			}
		}
	}
	for c in w.told {
		c.flags -= {.Told}
		flush(c)
	}
	clear(&w.told)

	sync.guard(&hub.lock)
	for post in inbox.reading {
		table := post.table
		if table.posts -= 1; table.posts == 0 && table.room == nil {
			free(table)
		}
	}
	clear(&inbox.reading)
}

// hand gives somebody one piece of news, or keeps it for them.
@(private = "file")
hand :: proc(seat: ^Seat, news: ^News) {
	c := seat.c
	switch {
	case seat.late != 0:
	case news.code != 0:
		send_away(seat, news.code)
	case seat.waits:
		if seat.bytes += len(news.frame); seat.bytes > MOST_WAITING {
			send_away(seat, TOO_SLOW)
			return
		}
		append(&seat.kept, hold_news(news))
	case waiting(c) + len(news.frame) > seat.most:
		send_away(seat, TOO_SLOW)
	case:
		put_news(c, news)
		if .Told not_in c.flags {
			c.flags += {.Told}
			append(&worker.told, c)
		}
	}
}

// send_away is for somebody who has missed something. Without a WebSocket yet, they hear it as soon as they have one.
@(private)
send_away :: proc(seat: ^Seat, code: u16) {
	if seat.late == 0 {
		seat.late = code
		if seat.c != nil {
			leave(seat.c, code)
		}
	}
}

@(private = "file")
put_news :: proc(c: ^Connection, news: ^News) {
	if c.flags & {.Must_Leave, .Leaving, .Over} != {} {
		return
	}
	space, ok := make_room_to_send(c, len(news.frame))
	if !ok {
		say_goodbye(c, NO_ROOM)
		return
	}
	mem.copy_non_overlapping(space, raw_data(news.frame), len(news.frame))
	c.out.end += u32(len(news.frame))
	c.sent += 1
}

// close_inbox is for the end of a thread. Everybody here has stood up, so nobody finds a table of it any more. But
// somebody who found one before may still be about to wake its loop.
@(private)
close_inbox :: proc() {
	w := &worker
	if w.inbox == nil {
		return
	}
	for sync.atomic_load(&w.inbox.waking) > 0 {
		thread.yield()
	}
	pass_on(w.inbox)
	context.allocator = runtime.heap_allocator()
	delete(w.inbox.posts)
	delete(w.inbox.reading)
	delete(w.inbox.tables)
	free(w.inbox)
	delete(w.told)
}
