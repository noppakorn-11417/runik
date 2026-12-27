package postgres

import runik ".."
import "base:runtime"
import "core:c"
import "core:container/queue"
import "core:encoding/base64"
import "core:fmt"
import "core:hash"
import "core:net"
import "core:strconv"
import "core:strings"
import "core:sync"
import "core:sys/posix"
import "core:thread"
import "core:time"
import "core:unicode/utf8"

LIVE_FRAME_BYTES :: 7600
LIVE_QUEUE_BYTES :: 16 * 1024 * 1024
LIVE_RESYNC :: 4503

Live_Batch :: struct {
	frames: [dynamic]string,
	bytes:  int,
}

Live_Worker :: struct {
	app:       ^runik.App,
	url:       string,
	channel:   string,
	lock:      sync.Mutex,
	queue:     [dynamic]Live_Batch,
	first:     int,
	queued:    int,
	sequence:  i64,
	needs_reset: bool,
	stop:      bool,
	thread:    ^thread.Thread,
}

Live_Assembly :: struct {
	backend:   c.int,
	id:        i64,
	total:     int,
	next:      int,
	room_size: int,
	code:      u16,
	encoded:   [dynamic]byte,
	active:    bool,
}

has_live_routes :: proc(app: ^runik.App) -> bool {
	for route in app.routes {
		if route.hears != nil {
			return true
		}
	}
	return false
}

start_live :: proc(store: ^Store) {
	worker := new(Live_Worker, heap())
	worker^ = {
		app   = store.app,
		url   = store.url,
		channel = store.live_channel,
		queue = make([dynamic]Live_Batch, 0, heap()),
	}
	store.live = worker
	previous := context.allocator
	context.allocator = heap()
	worker.thread = thread.create_and_start_with_poly_data(worker, live_worker)
	context.allocator = previous
}

stop_live :: proc(store: ^Store) {
	worker := store.live
	if worker == nil {
		return
	}
	sync.guard(&worker.lock)
	worker.stop = true
	sync.unlock(&worker.lock)
	if worker.thread != nil {
		thread.destroy(worker.thread)
	}
	for &batch in worker.queue[worker.first:] {
		free_batch(&batch)
	}
	delete(worker.queue)
	store.live = nil
	free(worker, heap())
}

publish :: proc(app: ^runik.App, tellings: []runik.Live_Message) {
	store := (^Store)(app.held)
	if store == nil || store.live == nil || len(tellings) == 0 {
		return
	}
	worker := store.live
	for telling in tellings {
		runik.receive_live(app, telling)
	}
	batch: Live_Batch
	batch.frames = make([dynamic]string, 0, heap())
	for telling in tellings {
		sequence := sync.atomic_add(&worker.sequence, 1) + 1
		if !append_live_message(&batch, telling, sequence) {
			free_batch(&batch)
			reset_live_queue(worker)
			runik.receive_live(app, {code = LIVE_RESYNC})
			fmt.eprintfln("runik: could not encode a Live notification; listeners will reconnect")
			return
		}
	}
	sync.guard(&worker.lock)
	switch {
	case worker.stop:
		sync.unlock(&worker.lock)
		free_batch(&batch)
	case worker.queued + batch.bytes > LIVE_QUEUE_BYTES:
		clear_live_queue(worker)
		worker.needs_reset = true
		sync.unlock(&worker.lock)
		free_batch(&batch)
		runik.receive_live(app, {code = LIVE_RESYNC})
	case:
		append(&worker.queue, batch)
		worker.queued += batch.bytes
		sync.unlock(&worker.lock)
	}
}

publish_live_transaction :: proc(t: ^runik.Turn, h: ^Held) {
	store := h.store
	worker := store.live
	shape := store.live_shape
	if worker == nil || shape == nil || store.live_channel == "" {
		return
	}
	batch: Live_Batch
	batch.frames = make([dynamic]string, 0, heap())
	for telling in runik.live_messages(t) {
		sequence := sync.atomic_add(&worker.sequence, 1) + 1
		if !append_live_message(&batch, telling, sequence) {
			free_batch(&batch)
			fmt.eprintln("runik: could not encode a Live notification; it will be published after the request")
			return
		}
	}
	for frame in batch.frames {
		values := [?][]byte{transmute([]byte)store.live_channel, transmute([]byte)frame}
		nulls := [?]bool{false, false}
		send_statement(h.line, shape, values[:], nulls[:])
		queue.push_back(&h.line.expects, Expected{h, .Order})
	}
	t.live_sent = true
	free_batch(&batch)
}

live_channel_of :: proc(schema: string) -> string {
	return fmt.aprintf("runik_live_%016x", hash.fnv64a(transmute([]byte)schema))
}

append_live_message :: proc(batch: ^Live_Batch, message: runik.Live_Message, sequence: i64) -> bool {
	data := make([]byte, len(message.room) + len(message.text), heap())
	copy(data[:len(message.room)], transmute([]byte)message.room)
	copy(data[len(message.room):], transmute([]byte)message.text)
	encoded_buffer := make([]byte, base64.encoded_len(data), heap())
	encoded, err := base64.encode_into_buf(encoded_buffer, data)
	delete(data, heap())
	if err != nil {
		delete(encoded_buffer, heap())
		return false
	}
	total := max(1, (len(encoded) + LIVE_FRAME_BYTES - 1) / LIVE_FRAME_BYTES)
	for part in 0 ..< total {
		start := part * LIVE_FRAME_BYTES
		end := min(start + LIVE_FRAME_BYTES, len(encoded))
		frame := fmt.aprintf("%d:%d:%d:%d:%d:%s", sequence, part, total, len(message.room), message.code, string(encoded[start:end]), allocator = heap())
		append(&batch.frames, frame)
		batch.bytes += len(frame)
	}
	delete(encoded_buffer, heap())
	return true
}

free_batch :: proc(batch: ^Live_Batch) {
	for frame in batch.frames {
		delete(frame, heap())
	}
	delete(batch.frames)
}

reset_live_queue :: proc(worker: ^Live_Worker) {
	sync.guard(&worker.lock)
	clear_live_queue(worker)
	worker.needs_reset = true
	sync.unlock(&worker.lock)
}

clear_live_queue :: proc(worker: ^Live_Worker) {
	for &batch in worker.queue[worker.first:] {
		free_batch(&batch)
	}
	clear(&worker.queue)
	worker.first, worker.queued = 0, 0
}

live_worker :: proc(worker: ^Live_Worker) {
	context.allocator = heap()
	context.temp_allocator = heap()
	db: Database
	db.url = worker.url
	warned := false
	assembly: Live_Assembly
	for !live_stopping(worker) {
		if db.conn == nil {
			if problem := dial(&db, "runik Live"); problem != "" {
				if !warned {
					fmt.eprintfln("runik: cannot connect to PostgreSQL for Live messages: %s", problem)
					warned = true
				}
				if pq.connectdbParams != nil {
					delete(problem, heap())
				}
				time.sleep(time.Second)
				continue
			}
			if _, err := sql(&db, "listen " + worker.channel); err.message != "" {
				fmt.eprintfln("runik: cannot listen for PostgreSQL Live messages: %s", err.message)
				delete(err.message, heap())
				pq.finish(db.conn)
				db.conn = nil
				runik.receive_live(worker.app, {code = LIVE_RESYNC})
				reset_live_queue(worker)
				time.sleep(time.Second)
				continue
			}
			warned = false
			runik.receive_live(worker.app, {code = LIVE_RESYNC})
			reset_live_queue(worker)
			clear_assembly(&assembly)
		}
		if reset := take_live_reset(worker); reset {
			if problem := send_live_reset(&db, worker.channel); problem != "" {
				fmt.eprintfln("runik: cannot publish PostgreSQL Live resync: %s", problem)
				delete(problem, heap())
				disconnect_live(&db, worker, &assembly)
				continue
			}
		}
		if batch, ok := take_live_batch(worker); ok {
			problem := send_live_batch(&db, worker.channel, &batch)
			free_batch(&batch)
			if problem != "" {
				fmt.eprintfln("runik: cannot publish PostgreSQL Live message: %s", problem)
				delete(problem, heap())
				disconnect_live(&db, worker, &assembly)
				continue
			}
		}
		if !live_poll(&db, 100 * time.Millisecond) {
			disconnect_live(&db, worker, &assembly)
			continue
		}
		for {
			notification := pq.notifies(db.conn)
			if notification == nil {
				break
			}
			if notification.backend != pq.backendPID(db.conn) {
				payload := strings.clone_from_cstring(notification.payload, heap())
				message, complete, ok := accept_live_frame(&assembly, notification.backend, payload)
				if !ok {
					fmt.eprintln("runik: invalid PostgreSQL Live notification; listeners will reconnect")
					runik.receive_live(worker.app, {code = LIVE_RESYNC})
					clear_assembly(&assembly)
				} else if complete {
					runik.receive_live(worker.app, message)
				}
				delete(payload)
			}
			pq.freemem(rawptr(notification))
		}
	}
	if db.conn != nil {
		pq.finish(db.conn)
	}
	clear_assembly(&assembly)
}

live_stopping :: proc(worker: ^Live_Worker) -> bool {
	sync.guard(&worker.lock)
	stop := worker.stop
	sync.unlock(&worker.lock)
	return stop
}

take_live_reset :: proc(worker: ^Live_Worker) -> bool {
	sync.guard(&worker.lock)
	reset := worker.needs_reset
	worker.needs_reset = false
	sync.unlock(&worker.lock)
	return reset
}

take_live_batch :: proc(worker: ^Live_Worker) -> (batch: Live_Batch, ok: bool) {
	sync.guard(&worker.lock)
	if worker.first < len(worker.queue) {
		batch = worker.queue[worker.first]
		worker.first += 1
		worker.queued -= batch.bytes
		ok = true
		if worker.first == len(worker.queue) {
			clear(&worker.queue)
			worker.first = 0
		}
	}
	sync.unlock(&worker.lock)
	return
}

send_live_reset :: proc(db: ^Database, channel: string) -> string {
	batch: Live_Batch
	batch.frames = make([dynamic]string, 0, heap())
	defer free_batch(&batch)
	if !append_live_message(&batch, {code = LIVE_RESYNC}, 0) {
		return strings.clone("could not encode resync notification", heap())
	}
	return send_live_batch(db, channel, &batch)
}

send_live_batch :: proc(db: ^Database, channel: string, batch: ^Live_Batch) -> string {
	arena: runtime.Arena
	defer runtime.arena_destroy(&arena)
	previous, previous_temp := context.allocator, context.temp_allocator
	context.allocator = runtime.arena_allocator(&arena)
	context.temp_allocator = context.allocator
	defer {
		context.allocator, context.temp_allocator = previous, previous_temp
	}
	query := strings.builder_make(0, max(64, batch.bytes + len(batch.frames) * 64))
	strings.write_string(&query, "begin;")
	for frame in batch.frames {
		fmt.sbprintf(&query, "select pg_notify('%s', %s);", channel, literal(db, frame))
	}
	strings.write_string(&query, "commit;")
	_, err := sql(db, strings.to_string(query))
	return strings.clone(err.message, heap())
}

live_poll :: proc(db: ^Database, timeout: time.Duration) -> bool {
	wait := posix.pollfd{fd = posix.FD(pq.socket(db.conn)), events = {.IN}}
	if posix.poll(&wait, 1, c.int((timeout + time.Millisecond - 1) / time.Millisecond)) < 0 {
		return pq.consumeInput(db.conn) != 0
	}
	return pq.consumeInput(db.conn) != 0
}

disconnect_live :: proc(db: ^Database, worker: ^Live_Worker, assembly: ^Live_Assembly) {
	if db.conn != nil {
		pq.finish(db.conn)
		db.conn = nil
	}
	clear_assembly(assembly)
	runik.receive_live(worker.app, {code = LIVE_RESYNC})
	reset_live_queue(worker)
	time.sleep(time.Second)
}

accept_live_frame :: proc(assembly: ^Live_Assembly, backend: c.int, payload: string) -> (message: runik.Live_Message, complete, ok: bool) {
	id_text, separator, rest := strings.partition(payload, ":")
	if separator != ":" {
		return {}, false, false
	}
	part_text, separator_2, rest_2 := strings.partition(rest, ":")
	if separator_2 != ":" {
		return {}, false, false
	}
	total_text, separator_3, rest_3 := strings.partition(rest_2, ":")
	if separator_3 != ":" {
		return {}, false, false
	}
	room_text, separator_4, rest_4 := strings.partition(rest_3, ":")
	if separator_4 != ":" {
		return {}, false, false
	}
	code_text, separator_5, encoded := strings.partition(rest_4, ":")
	if separator_5 != ":" {
		return {}, false, false
	}
	id := strconv.parse_int(id_text) or_else -1
	part := strconv.parse_int(part_text) or_else -1
	total := strconv.parse_int(total_text) or_else -1
	room_size := strconv.parse_int(room_text) or_else -1
	code := strconv.parse_int(code_text) or_else -1
	if id < 0 || total < 1 || total > 512 || part < 0 || part >= total || room_size < 0 || room_size > 1<<20 || code < 0 || code > 65535 {
		return {}, false, false
	}
	if part == 0 {
		if assembly.active {
			return {}, false, false
		}
		clear_assembly(assembly)
		assembly^ = {
			backend   = backend,
			id        = i64(id),
			total     = total,
			room_size = room_size,
			code      = u16(code),
			encoded   = make([dynamic]byte, 0, heap()),
			active    = true,
		}
	}
	if !assembly.active || assembly.backend != backend || assembly.id != i64(id) || assembly.total != total ||
	   assembly.room_size != room_size || assembly.code != u16(code) || assembly.next != part {
		return {}, false, false
	}
	if len(assembly.encoded) + len(encoded) > 2 * (1 << 20) {
		return {}, false, false
	}
	append(&assembly.encoded, ..transmute([]byte)encoded)
	assembly.next += 1
	if assembly.next < assembly.total {
		return {}, false, true
	}
	decoded, err := base64.decode(string(assembly.encoded[:]), options = {.Strict})
	if err != nil || len(decoded) < assembly.room_size {
		delete(decoded)
		return {}, false, false
	}
	room := string(decoded[:assembly.room_size])
	text := string(decoded[assembly.room_size:])
	if !utf8.valid_string(text) {
		delete(decoded)
		return {}, false, false
	}
	message = {room = room, text = text, code = assembly.code}
	complete, ok = true, true
	delete(decoded)
	clear_assembly(assembly)
	return
}

clear_assembly :: proc(assembly: ^Live_Assembly) {
	delete(assembly.encoded)
	assembly^ = {}
}
