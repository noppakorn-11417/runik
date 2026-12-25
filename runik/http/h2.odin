#+vet explicit-allocators
// HTTP/2 over libnghttp2 (TLS via ALPN "h2", or cleartext prior-knowledge "PRI * HTTP/2.0").
// A stream is a Connection without a socket: its request comes from nghttp2 callbacks and its
// response goes out through the parent HTTP/2 connection. Handlers see no difference from HTTP/1.1.
package http_server

import "base:runtime"

import "core:c"
import "core:container/queue"
import "core:dynlib"
import "core:log"
import "core:mem"
import "core:nbio"
import nbio_tls "nbio_tls"
import "core:os"
import "quic"
import "core:strconv"
import "core:strings"
import "core:sync"
import "core:time"

@(private="file")
Frame_Header :: struct {
	length:    c.size_t,
	stream_id: i32,
	type:      u8,
	flags:     u8,
	reserved:  u8,
}

@(private="file")
Setting :: struct {
	id:    i32,
	value: u32,
}

@(private="file")
Data_Provider :: struct {
	source: rawptr,
	read:   proc "c" (session: rawptr, stream_id: i32, buf: [^]u8, length: c.size_t, flags: ^u32, source: ^rawptr, h: ^_H2) -> int,
}

@(private="file") DATA              :: 0
@(private="file") HEADERS           :: 1
@(private="file") PRIORITY          :: 2
@(private="file") NO_ERROR          :: 0
@(private="file") PROTOCOL_ERROR    :: 1
@(private="file") STREAM_CLOSED     :: 5
@(private="file") CANCEL            :: 8
@(private="file") ENHANCE_YOUR_CALM :: 11
@(private="file") END_STREAM        :: 0x01
@(private="file") END_HEADERS       :: 0x04
@(private="file") FLAG_EOF          :: 0x01
@(private="file") FLAG_NO_COPY      :: 0x04
@(private="file") NV_NO_COPY        :: 0x02 | 0x04
@(private="file") ERR_DEFERRED      :: -508
@(private="file") ERR_TEMPORAL      :: -521
@(private="file") ERR_CALLBACK      :: -902
@(private="file") MAX_STREAMS       :: 128

// Memory attributed to an HTTP/2 connection itself (input buffer + nghttp2 session + HPACK tables).
@(private="file")
H2_HOLDS :: 48 * mem.Kilobyte

// Cap on unsent response bytes queued on one HTTP/2 connection before new streams are refused (VU#885548).
@(private="file")
MAX_QUEUED_RESPONSE :: 256 * mem.Kilobyte

// Cap on tiny-DATA-frame framing excess per stream (CVE-2026-84304).
@(private="file")
MAX_H2_DATA_EXCESS :: 32 * mem.Kilobyte

// The part of libnghttp2 that is used, loaded once when the server opens.
// Uses the pre-1.60 symbol names (mem_recv, mem_send, submit_response) so Ubuntu 24.04 (1.59) works too.
@(private="file")
Nghttp2 :: struct {
	callbacks_new:                                  proc "c" (cbs: ^rawptr) -> c.int,
	callbacks_set_on_begin_frame_callback:          proc "c" (cbs: rawptr, cb: rawptr),
	callbacks_set_on_begin_headers_callback:        proc "c" (cbs: rawptr, cb: rawptr),
	callbacks_set_on_header_callback:               proc "c" (cbs: rawptr, cb: rawptr),
	callbacks_set_on_data_chunk_recv_callback:      proc "c" (cbs: rawptr, cb: rawptr),
	callbacks_set_on_frame_recv_callback:           proc "c" (cbs: rawptr, cb: rawptr),
	callbacks_set_on_frame_send_callback:           proc "c" (cbs: rawptr, cb: rawptr),
	callbacks_set_on_stream_close_callback:         proc "c" (cbs: rawptr, cb: rawptr),
	callbacks_set_send_data_callback:               proc "c" (cbs: rawptr, cb: rawptr),
	server_new2:                                    proc "c" (session: ^rawptr, cbs: rawptr, user_data: rawptr, option: rawptr) -> c.int,
	del:                                            proc "c" (session: rawptr),
	mem_recv:                                       proc "c" (session: rawptr, data: [^]u8, n: c.size_t) -> int,
	mem_send:                                       proc "c" (session: rawptr, data: ^[^]u8) -> int,
	want_read:                                      proc "c" (session: rawptr) -> c.int,
	want_write:                                     proc "c" (session: rawptr) -> c.int,
	set_stream_user_data:                           proc "c" (session: rawptr, stream_id: i32, data: rawptr) -> c.int,
	get_stream_user_data:                           proc "c" (session: rawptr, stream_id: i32) -> rawptr,
	resume_data:                                    proc "c" (session: rawptr, stream_id: i32) -> c.int,
	terminate_session2:                             proc "c" (session: rawptr, last: i32, error_code: u32) -> c.int,
	consume:                                        proc "c" (session: rawptr, stream_id: i32, size: c.size_t) -> c.int,
	consume_connection:                             proc "c" (session: rawptr, size: c.size_t) -> c.int,
	get_last_proc_stream_id:                        proc "c" (session: rawptr) -> i32,
	get_remote_settings:                            proc "c" (session: rawptr, id: i32) -> u32,
	get_remote_window_size:                         proc "c" (session: rawptr) -> i32,
	__handle:                                       dynlib.Library,
}

@(private="file")
Nghttp2_Option :: struct {
	new:                        proc "c" (opt: ^rawptr) -> c.int,
	del:                        proc "c" (opt: rawptr),
	set_no_auto_window_update:  proc "c" (opt: rawptr, val: c.int),
	__handle:                   dynlib.Library,
}

@(private="file")
Nghttp2_Submit :: struct {
	settings:        proc "c" (session: rawptr, flags: u8, iv: [^]Setting, n: c.size_t) -> c.int,
	response:        proc "c" (session: rawptr, stream_id: i32, nva: [^]quic.Name_Value, n: c.size_t, data: ^Data_Provider) -> c.int,
	rst_stream:      proc "c" (session: rawptr, flags: u8, stream_id: i32, error_code: u32) -> c.int,
	shutdown_notice: proc "c" (session: rawptr) -> c.int,
	goaway:          proc "c" (session: rawptr, flags: u8, last_stream_id: i32, error_code: u32, opaque_data: [^]u8, opaque_data_len: c.size_t) -> c.int,
	__handle:        dynlib.Library,
}

@(private="file")
ng: Nghttp2
@(private="file")
ng_opt: Nghttp2_Option
@(private="file")
submit: Nghttp2_Submit
@(private="file")
callbacks: rawptr
@(private="file")
session_option: rawptr
@(private="file")
once: sync.Once

// What an HTTP/2 connection has besides its socket.
@(private)
_H2 :: struct {
	c:               ^Connection, // which carries it
	session:         rawptr,
	ctx:             runtime.Context,
	input:           []byte,
	output:          [dynamic]byte,
	output_held:     int, // cap(output) currently counted in _td.held
	queued_bytes:    int, // unsent response bytes held across streams on this connection
	active_handlers: int, // live stream Connections (including those reset while a handler still runs)
	finished:        [dynamic]^Connection, // streams that are over, until no callback is on the stack
	ready:           [dynamic]^Connection, // streams whose current send piece drained into output
	streams:         ^Connection, // doubly-linked list of live streams on this connection
	recv:            ^nbio.Operation,
	timer:           ^nbio.Operation,
	timer_at:        time.Time,
	idle_deadline:   time.Time,
	send_deadline:   time.Time,
	in_input:        bool,
	is_later:        bool, // a flush comes with the next tick
	is_sending:      bool,
	receiving:       bool,
	is_over:         bool, // the client is gone, or broke the protocol
	is_broken:       bool, // the connection below is, so nobody hears a goodbye
	shutting_down:   bool, // graceful shutdown initiated
	goaway_sent:     bool, // final GOAWAY submitted
	highest:         i32, // the last stream that the client began
	skipped:         [4][2]i32, // the streams that it left out on the way, from and to. The oldest entry gives way
	skips:           int,
	early_rst:       [4]i32, // streams we early-reset with NO_ERROR (client DATA in flight is ignored per RFC 9113 §5.1)
	early_rsts:      int,
}

// What an HTTP/2 or HTTP/3 stream has besides its request and its answer.
// Stored inside Connection's `_idle_buf` union so `size_of(Connection)` does not grow.
@(private)
_H2_Stream :: struct {
	using _: struct #raw_union {
		h: ^_H2, // nil once the parent HTTP/2 connection is torn down
		q: ^_Quic, // nil once the parent HTTP/3 connection is torn down
	},
	id:            i64, // stream id for H2 (odd >= 1) and H3 (>= 0)
	prev, next:    ^Connection,
	names:         [dynamic]quic.Name_Value,
	head:          int, // bytes in the fields of the request, unpacked
	body:          [dynamic]byte, // buffered request body bytes before body() starts (or while paused)
	body_read:     int, // bytes already delivered from `body`
	body_total:    int, // total request body bytes received
	body_consumed: int, // bytes reported to flow-control window
	bufs:          [4][]byte, // of the answer
	left:          int, // bytes in them
	piece_bytes:   int, // bytes in the current dispatch piece (or held bytes on H3)
	on_sent:       Send_Callback,
	deadline:      time.Time,
	last_activity: time.Time,
	data_excess:   i32, // tiny-DATA-frame overhead accumulator (CVE-2026-84304)
	is_begun:      bool, // the heading of the answer is out
	in_flight:     bool, // a dispatch piece is active
	ready:         bool, // queued in ready list to fire _on_sent
	headers_done:  bool, // initial HEADERS block completed
	body_started:  bool, // handler called body()
	body_eof:      bool, // END_STREAM received from client
	stream_closed: bool, // transport closed the stream (handler may still be finishing)
	failed:        bool,
}

#assert(size_of(_H2_Stream) <= _IDLE_BUF_SIZE)

// h2_load says whether libnghttp2 is available. If LIBNGHTTP2 is set in the environment, only that path is tried.
h2_load :: proc() -> bool {
	sync.once_do(&once, proc() {
		NAME :: "libnghttp2.14.dylib" when ODIN_OS == .Darwin else "libnghttp2.so.14"
		env := os.get_env("LIBNGHTTP2", context.temp_allocator)
		defaults := [?]string{NAME, "/opt/homebrew/opt/libnghttp2/lib/" + NAME}
		env_only := [?]string{env}
		paths := env_only[:] if env != "" else defaults[:]
		for path in paths {
			if path == "" {
				continue
			}
			n, ok := dynlib.initialize_symbols(&ng, path, "nghttp2_session_")
			if !ok || n < 24 {
				ng.server_new2 = nil
				continue
			}
			if o, ok_opt := dynlib.initialize_symbols(&ng_opt, path, "nghttp2_option_"); !ok_opt || o < 3 {
				ng.server_new2 = nil
				continue
			}
			if m, fine := dynlib.initialize_symbols(&submit, path, "nghttp2_submit_"); !fine || m < 5 {
				ng.server_new2 = nil
				continue
			}
			break
		}
		if ng.server_new2 == nil || ng.callbacks_new(&callbacks) != 0 || ng_opt.new(&session_option) != 0 {
			ng.server_new2 = nil
			return
		}
		ng_opt.set_no_auto_window_update(session_option, 1)
		ng.callbacks_set_on_begin_frame_callback(callbacks, rawptr(on_begin_frame))
		ng.callbacks_set_on_begin_headers_callback(callbacks, rawptr(on_begin_headers))
		ng.callbacks_set_on_header_callback(callbacks, rawptr(on_header))
		ng.callbacks_set_on_data_chunk_recv_callback(callbacks, rawptr(on_data))
		ng.callbacks_set_on_frame_recv_callback(callbacks, rawptr(on_frame))
		ng.callbacks_set_on_frame_send_callback(callbacks, rawptr(on_frame_send))
		ng.callbacks_set_on_stream_close_callback(callbacks, rawptr(on_stream_close))
		ng.callbacks_set_send_data_callback(callbacks, rawptr(on_send_data))
	})
	return ng.server_new2 != nil
}

// _h2_library_handle returns the loaded libnghttp2 handle (used by tests to drive nghttp2's client side).
@(private)
_h2_library_handle :: proc() -> dynlib.Library {
	_ = h2_load()
	return ng.__handle
}

@(private="file")
_h2_sync_output_held :: proc(h: ^_H2) {
	c := cap(h.output)
	if c != h.output_held {
		_td.held += c - h.output_held
		h.output_held = c
	}
}

@(private)
_h2_limit_timeout :: proc(l: Limits) -> time.Duration {
	if l.min > 0 {
		return l.min
	}
	if l.max > 0 {
		return l.max
	}
	return 0
}

@(private)
_h2_deadline_after :: proc(d: time.Duration) -> time.Time {
	if d <= 0 {
		return {}
	}
	return time.time_add(_now(), d)
}

@(private)
_h2_budget_deadline :: proc(b: ^Budget) -> time.Time {
	if b.timeout <= 0 {
		return {}
	}
	return time.time_add(_now(), b.timeout)
}

@(private="file")
_h2_earliest_deadline :: proc(h: ^_H2) -> time.Time {
	earliest: time.Time
	pick :: proc(earliest: ^time.Time, cand: time.Time) {
		if cand == {} {
			return
		}
		if earliest^ == {} || time.diff(earliest^, cand) < 0 {
			earliest^ = cand
		}
	}
	if h.streams == nil {
		pick(&earliest, h.idle_deadline)
	}
	if h.is_sending {
		pick(&earliest, h.send_deadline)
	}
	for s := h.streams; s != nil; s = s._stream.next {
		if !s._stream.stream_closed {
			pick(&earliest, s._stream.deadline)
		}
	}
	return earliest
}

@(private="file")
_h2_arm_timer :: proc(h: ^_H2) {
	if h.is_over {
		return
	}
	target := _h2_earliest_deadline(h)
	if target == {} {
		return
	}
	if h.timer != nil {
		// Only re-arm if the new deadline is earlier than what is already scheduled.
		if time.diff(h.timer_at, target) >= 0 {
			return
		}
		nbio.remove(h.timer)
		h.timer = nil
	}
	wait := max(time.Millisecond, time.diff(_now(), target))
	h.timer_at = target
	h.timer = nbio.timeout_poly(wait, h, _h2_on_timer)
}

@(private="file")
_h2_on_timer :: proc(_: ^nbio.Operation, h: ^_H2) {
	h.timer = nil
	h.timer_at = {}
	if h.is_over {
		end(h)
		return
	}
	now := _now()

	// Stalled TCP/TLS write (client stopped reading socket).
	if h.is_sending && h.send_deadline != {} && time.diff(h.send_deadline, now) >= 0 {
		h.is_broken = true
		h.is_over = true
		end(h)
		return
	}

	// Idle HTTP/2 connection with no active streams.
	if h.streams == nil {
		if h.idle_deadline != {} && time.diff(h.idle_deadline, now) >= 0 {
			submit.goaway(h.session, 0, ng.get_last_proc_stream_id(h.session), NO_ERROR, nil, 0)
			h.shutting_down = true
			h.goaway_sent = true
			flush(h)
			if h.is_over {
				end(h)
			}
			return
		}
		_h2_arm_timer(h)
		return
	}

	// Inspect streams for expired header, body, or response deadlines.
	s := h.streams
	for s != nil {
		next := s._stream.next
		st := &s._stream
		if !st.stream_closed && st.deadline != {} && time.diff(st.deadline, now) >= 0 {
			st.deadline = {}
			if !st.headers_done {
				// Client never finished HEADERS / CONTINUATION: HPACK state is stuck, close the connection.
				ng.terminate_session2(h.session, h.highest, PROTOCOL_ERROR)
				break
			} else if !st.is_begun && !st.body_eof {
				// Client promised a body (!END_STREAM) and stopped sending it.
				if s.res._state == .Handling || s.res._state == .None {
					context.temp_allocator = temp_allocator(s)
					_invalid_request(s, .Request_Timeout)
				} else {
					submit.rst_stream(h.session, 0, i32(st.id), CANCEL)
				}
			} else if st.is_begun {
				// Client stopped consuming response data (e.g. window == 0, VU#885548).
				submit.rst_stream(h.session, 0, i32(st.id), CANCEL)
			}
		}
		s = next
	}

	flush(h)
	if h.is_over {
		end(h)
		return
	}
	_h2_arm_timer(h)
}

// _h2_start turns `c` into a connection of HTTP/2. Its first line ("PRI * HTTP/2.0") is read already.
@(private)
_h2_start :: proc(c: ^Connection) {
	if _td.held + H2_HOLDS > _td.s.opts.memory {
		_say_full()
		_connection_destroy(c)
		return
	}
	h, err := new(_H2, _td.s.allocator)
	if err != nil {
		_invalid_request(c, .Internal_Server_Error)
		return
	}
	h.c, h.ctx = c, context
	h.input, _ = make([]byte, 16 * mem.Kilobyte, _td.s.allocator)
	h.output.allocator = _td.s.allocator
	h.finished.allocator = _td.s.allocator
	h.ready.allocator = _td.s.allocator
	if h.input == nil || ng.server_new2(&h.session, callbacks, h, session_option) != 0 {
		delete(h.input, _td.s.allocator)
		free(h, _td.s.allocator)
		_invalid_request(c, .Internal_Server_Error)
		return
	}

	// Copy any unread bytes before overwriting `_idle_buf` via `c._h2 = h`.
	first := "PRI * HTTP/2.0\r\n"
	rest := c.scanner.buf[c.scanner.read_head:c.scanner.write_head]
	saved_rest: []byte
	if len(rest) > 0 {
		saved_rest, _ = make([]byte, len(rest), _td.s.allocator)
		if saved_rest != nil {
			copy(saved_rest, rest)
		}
	}
	c.scanner.buf, c.scanner.allocator = {}, nil
	c.scanner.read_head, c.scanner.write_head = 0, 0
	_temp_allocator_destroy(c)
	_transaction_allocator_destroy(c)

	c._proto = .H2
	c._h2 = h
	c.holds += H2_HOLDS
	_td.held += H2_HOLDS
	c.res._state = .Handling // so that nobody takes it for an idle connection of HTTP/1.1
	h.idle_deadline = _h2_deadline_after(_h2_limit_timeout(_td.s.opts.request_limits))

	settings := [?]Setting{{3, MAX_STREAMS}}
	submit.settings(h.session, 0, &settings[0], len(settings))

	n := copy(h.input, first)
	take(h, h.input[:n])
	if !h.is_over && len(saved_rest) > 0 {
		take(h, saved_rest)
	}
	delete(saved_rest, _td.s.allocator)

	if sync.atomic_load(&_td.s.shutting_down) {
		_h2_shutdown(h)
		return
	}

	flush(h)
	if h.is_over {
		end(h)
		return
	}
	_h2_arm_timer(h)
	receive(h)
}

// _h2_shutdown initiates graceful HTTP/2 shutdown per RFC 9113 §6.8:
// idle connections receive GOAWAY immediately; active ones get shutdown notice, then GOAWAY, and drain.
@(private)
_h2_shutdown :: proc(h: ^_H2) {
	if h == nil || h.is_over || h.shutting_down {
		return
	}
	h.shutting_down = true
	if h.streams == nil && h.active_handlers == 0 {
		h.goaway_sent = true
		submit.goaway(h.session, 0, ng.get_last_proc_stream_id(h.session), NO_ERROR, nil, 0)
	} else {
		submit.shutdown_notice(h.session)
	}
	flush(h)
	if h.is_over {
		end(h)
	}
}

// _h2_stream_released runs from `_connection_release` when a stream Connection is freed.
@(private)
_h2_stream_released :: proc(s: ^Connection) {
	h := s._stream.h
	if h == nil {
		return
	}
	if s._stream.prev != nil {
		s._stream.prev._stream.next = s._stream.next
	} else {
		h.streams = s._stream.next
	}
	if s._stream.next != nil {
		s._stream.next._stream.prev = s._stream.prev
	}
	s._stream.prev, s._stream.next = nil, nil
	s._stream.h = nil
	h.active_handlers -= 1
	assert(h.active_handlers >= 0)
	if h.streams == nil && !h.is_over {
		h.idle_deadline = _h2_deadline_after(_h2_limit_timeout(_td.s.opts.request_limits))
		if h.shutting_down {
			flush_later(h)
		} else {
			_h2_arm_timer(h)
		}
	}
}

@(private="file")
take :: proc(h: ^_H2, data: []byte) {
	if h.is_over || ng.want_read(h.session) == 0 {
		return
	}
	h.in_input = true
	n := ng.mem_recv(h.session, raw_data(data), len(data))
	h.in_input = false
	if n < 0 {
		h.is_over = true
	}
}

@(private="file")
receive :: proc(h: ^_H2) {
	if h.is_over || h.receiving {
		return
	}
	h.receiving = true
	if t := h.c._tls; t != nil {
		t.receiving = true
		nbio_tls.recv(&t.conn, h.input, proc(_: ^nbio_tls.Connection, n: int, err: nbio_tls.Error, h: rawptr) {
			h := (^_H2)(h)
			h.c._tls.receiving = false
			received(h, n, err != nil && err != nbio_tls.Error(nbio_tls.TLS_Error.Close_Notify))
		}, h, nbio.NO_TIMEOUT)
		return
	}
	h.recv = nbio.recv_poly(h.c.socket, {h.input}, h, proc(op: ^nbio.Operation, h: ^_H2) {
		_submit_early(op.l)
		h.recv = nil
		received(h, op.recv.received, op.canceled || op.recv.err != nil)
	})
}

@(private="file")
received :: proc(h: ^_H2, n: int, failed: bool) {
	h.receiving = false
	if n == 0 || failed {
		h.is_broken |= failed && !h.is_over // `end` stops a receive as well
		h.is_over = true
	} else {
		if h.streams == nil {
			h.idle_deadline = _h2_deadline_after(_h2_limit_timeout(_td.s.opts.request_limits))
		}
		take(h, h.input[:n])
	}
	flush(h)
	if h.is_over {
		end(h)
		return
	}
	_h2_arm_timer(h)
	receive(h)
}

// flush gives everything that is ready to the kernel at once.
@(private="file")
flush :: proc(h: ^_H2) {
	if h.is_sending || h.in_input {
		return
	}
	for !h.is_over && len(h.output) < 128 * mem.Kilobyte {
		data: [^]u8
		n := ng.mem_send(h.session, &data)
		if n < 0 {
			h.is_over = true
		}
		if n <= 0 {
			break
		}
		append(&h.output, ..data[:n])
		_h2_sync_output_held(h)
	}
	finish(h)
	if h.is_over {
		return
	}
	if len(h.output) == 0 {
		finish_ready(h)
		if h.shutting_down && !h.goaway_sent {
			h.goaway_sent = true
			submit.goaway(h.session, 0, ng.get_last_proc_stream_id(h.session), NO_ERROR, nil, 0)
			flush(h)
			return
		}
		if h.shutting_down && h.goaway_sent && h.streams == nil && h.active_handlers == 0 {
			h.is_over = true
			return
		}
		h.is_over = ng.want_read(h.session) == 0 && ng.want_write(h.session) == 0
		return
	}
	h.is_sending = true
	h.send_deadline = _h2_deadline_after(_h2_limit_timeout(_td.s.opts.response_limits))
	_h2_arm_timer(h)
	if t := h.c._tls; t != nil {
		nbio_tls.send(&t.conn, {h.output[:]}, proc(_: ^nbio_tls.Connection, n: int, err: nbio_tls.Error, h: rawptr) {
			sent((^_H2)(h), err != nil)
		}, h, nbio.NO_TIMEOUT)
		return
	}
	nbio.send_poly(h.c.socket, {h.output[:]}, h, proc(op: ^nbio.Operation, h: ^_H2) {
		_submit_early(op.l)
		sent(h, op.send.err != nil)
	}, all = true)
}

@(private="file")
sent :: proc(h: ^_H2, failed: bool) {
	h.is_sending = false
	h.send_deadline = {}
	clear(&h.output)
	if failed || h.is_over {
		h.is_broken |= failed && !h.is_over
		h.is_over = true
		end(h)
		return
	}
	finish_ready(h)
	if h.shutting_down && !h.goaway_sent {
		h.goaway_sent = true
		submit.goaway(h.session, 0, ng.get_last_proc_stream_id(h.session), NO_ERROR, nil, 0)
	}
	flush(h)
	if h.is_over {
		end(h)
		return
	}
	_h2_arm_timer(h)
}

@(private="file")
flush_later :: proc(h: ^_H2) {
	if h.is_later || h.is_sending || h.in_input {
		return
	}
	h.is_later = true
	nbio.next_tick_poly(h, proc(_: ^nbio.Operation, h: ^_H2) {
		h.is_later = false
		flush(h)
		if h.is_over {
			end(h)
		}
	})
}

// finish ends the streams that are over. Only here does a stream go away.
@(private="file")
finish :: proc(h: ^_H2) {
	for len(h.finished) > 0 {
		s := pop(&h.finished)
		over(s)
	}
}

// finish_ready completes intermediate send pieces (streaming sends, send_file) once output is flushed.
@(private="file")
finish_ready :: proc(h: ^_H2) {
	for len(h.ready) > 0 {
		s := h.ready[0]
		ordered_remove(&h.ready, 0)
		if !s._stream.ready {
			continue
		}
		s._stream.ready = false
		n := s._stream.piece_bytes
		_on_sent(s, s._stream.on_sent, n, n, nil, nil)
	}
}

@(private)
_stream_over :: proc(s: ^Connection) {
	context.temp_allocator = temp_allocator(s)
	err: Send_Error
	if s._stream.failed {
		err = nbio.TCP_Send_Error.Connection_Closed
	}
	_finish_send(s, s._stream.on_sent, err, skip_graceful_override = true)
}

over :: _stream_over

// end lets go of a connection once nothing of it is under way any more.
@(private="file")
end :: proc(h: ^_H2) {
	if h.timer != nil {
		nbio.remove(h.timer)
		h.timer = nil
		h.timer_at = {}
	}
	if h.receiving {
		if h.recv != nil {
			nbio.cancel(h.recv)
		} else if h.c._tls != nil {
			nbio_tls.cancel(&h.c._tls.conn)
		}
		return
	}
	if h.is_sending || h.is_later || h.in_input {
		return
	}
	if h.session != nil {
		ng.del(h.session)
		h.session = nil
		for s := h.streams; s != nil; s = s._stream.next {
			if !s._stream.stream_closed {
				closed(h, s, true)
			}
		}
		finish(h)
		// Detach any remaining streams whose async handlers are still running.
		for s := h.streams; s != nil; {
			next := s._stream.next
			s._stream.h = nil
			s._stream.prev = nil
			s._stream.next = nil
			s = next
		}
		h.streams = nil
		h.active_handlers = 0
	}
	c, is_broken, shutting_down := h.c, h.is_broken, h.shutting_down
	c._h2 = nil
	c._proto = .Http1
	_td.held -= h.output_held
	h.output_held = 0
	delete(h.input, _td.s.allocator)
	delete(h.output)
	delete(h.finished)
	delete(h.ready)
	free(h, _td.s.allocator)
	c.res._sends = 0
	if is_broken || shutting_down {
		if shutting_down && !is_broken && c._tls == nil && c.socket != {} {
			nbio.shutdown(c.socket, .Send)
		}
		_connection_destroy(c)
	} else {
		connection_close(c)
	}
}

// ---- What nghttp2 calls

// on_begin_frame enforces RFC 9113 stream-state rules that newer nghttp2 versions (1.65+) no longer track:
// - PRIORITY on stream 0 is a connection PROTOCOL_ERROR (RFC 9113 §6.3)
// - HEADERS on a skipped stream id is a connection PROTOCOL_ERROR (RFC 9113 §5.1.1)
// - DATA or HEADERS on an already-closed stream id is a connection STREAM_CLOSED error (RFC 9113 §5.1),
//   except DATA arriving after an early server RST_STREAM(NO_ERROR).
@(private="file")
on_begin_frame :: proc "c" (session: rawptr, frame: ^Frame_Header, h: ^_H2) -> c.int {
	id := frame.stream_id
	if frame.type == PRIORITY {
		if id == 0 {
			ng.terminate_session2(session, h.highest, PROTOCOL_ERROR)
		}
		return 0
	}
	if (frame.type != HEADERS && frame.type != DATA) || id & 1 == 0 {
		return 0
	}
	if frame.type == HEADERS && id > h.highest {
		if id > h.highest + 2 {
			h.skipped[h.skips % len(h.skipped)] = {h.highest + 1, id - 1}
			h.skips += 1
		}
		h.highest = id
		return 0
	}
	if id <= h.highest {
		if frame.type == HEADERS {
			for s in h.skipped {
				if s[0] <= id && id <= s[1] {
					ng.terminate_session2(session, h.highest, PROTOCOL_ERROR)
					return 0
				}
			}
		}
		if ng.get_stream_user_data(session, id) == nil {
			if frame.type == DATA {
				for rid in h.early_rst {
					if rid == id {
						return 0
					}
				}
			}
			ng.terminate_session2(session, h.highest, STREAM_CLOSED)
		}
	}
	return 0
}

@(private="file")
on_begin_headers :: proc "c" (session: rawptr, frame: ^Frame_Header, h: ^_H2) -> c.int {
	context = h.ctx
	if frame.type != HEADERS || ng.get_stream_user_data(session, frame.stream_id) != nil {
		return 0
	}
	if h.shutting_down {
		return ERR_TEMPORAL
	}
	// Cap concurrent handlers even when the client resets streams mid-flight (MadeYouReset / CVE-2025-8671).
	if h.active_handlers >= MAX_STREAMS {
		return ERR_TEMPORAL
	}
	// Respect per-thread memory budget across all connections and streams.
	if _td.held > _td.s.opts.memory {
		_say_full()
		return ERR_TEMPORAL
	}
	// Refuse new streams when unsent responses are already piling up on this connection (VU#885548).
	if h.queued_bytes >= MAX_QUEUED_RESPONSE {
		return ERR_TEMPORAL
	}
	s, err := xar_push_stream(h.c.remote, .H2_Stream, i64(frame.stream_id))
	if err != nil {
		return ERR_TEMPORAL
	}
	s._stream.h = h
	ng.set_stream_user_data(session, frame.stream_id, s)
	s._stream.next = h.streams
	if h.streams != nil {
		h.streams._stream.prev = s
	}
	h.streams = s
	h.active_handlers += 1
	s._stream.last_activity = _now()
	s._stream.deadline = _h2_deadline_after(_h2_limit_timeout(_td.s.opts.request_limits))
	_h2_arm_timer(h)
	return 0
}

@(private)
_stream_field :: proc(s: ^Connection, key, val_raw: string) -> bool {
	// Trailers arrive after the initial HEADERS block has completed.
	if s._stream.headers_done {
		if body_req := context_get(&s.ctx, _Body_Request); body_req != nil && !s.req.has_consumed_body {
			if header_allowed_trailer(key) {
				if _td.s.opts.max_headers > 0 && headers_len(s.req.headers) + headers_len(body_req.trailers) >= _td.s.opts.max_headers {
					return true
				}
				allocator := transaction_allocator(s)
				k, kerr := strings.clone(key, allocator)
				v, verr := strings.clone(val_raw, allocator)
				if kerr == nil && verr == nil {
					_ = headers_add(&body_req.trailers, k, v)
				}
			}
		}
		return true
	}
	// Once headers already failed (e.g. HPACK/QPACK bomb exceeded request_limits.max_size), do not allocate more.
	if s.res.status != {} {
		return true
	}
	// A field that was sent once can be named again with one byte, so 12 KB unpack into 32 MB. Count before the copy.
	s._stream.head += len(key) + len(val_raw) + 32
	if most := _td.s.opts.request_limits.max_size; most > 0 && s._stream.head > most {
		s.res.status = .Request_Header_Fields_Too_Large
		return true
	}
	allocator := transaction_allocator(s)
	val, err := strings.clone(val_raw, allocator)
	if err != nil {
		return false
	}
	if len(key) > 0 && key[0] == ':' {
		switch key {
		case ":method":
			known: bool
			if s.req.line.method, known = method_parse(val); !known {
				s.res.status = .Not_Implemented
			}
		case ":path":
			s.req.line.target = val
		case ":authority":
			if existing, has := headers_get(s.req.headers, .Host); has {
				if existing != val {
					s.res.status = .Bad_Request
				}
				return true
			}
			err = headers_add(&s.req.headers, Common_Header.Host, val)
		}
		return err == nil
	}
	if _td.s.opts.max_headers > 0 && headers_len(s.req.headers) >= _td.s.opts.max_headers {
		s.res.status = .Request_Header_Fields_Too_Large
		return true
	}
	if key == "host" {
		if existing, has := headers_get(s.req.headers, .Host); has {
			if existing != val {
				s.res.status = .Bad_Request
			}
			return true
		}
	}
	k: string
	k, err = strings.clone(key, allocator)
	if err == nil {
		err = headers_add(&s.req.headers, k, val)
	}
	return err == nil
}

@(private="file")
on_header :: proc "c" (session: rawptr, frame: ^Frame_Header, name: [^]u8, name_len: c.size_t, value: [^]u8, value_len: c.size_t, _: u8, h: ^_H2) -> c.int {
	context = h.ctx
	s := (^Connection)(ng.get_stream_user_data(session, frame.stream_id))
	if s == nil {
		return 0
	}
	return 0 if _stream_field(s, string(name[:name_len]), string(value[:value_len])) else ERR_TEMPORAL
}

@(private="file")
on_data :: proc "c" (session: rawptr, _: u8, stream_id: i32, data: [^]u8, n: c.size_t, h: ^_H2) -> c.int {
	context = h.ctx
	if n == 0 {
		return 0
	}
	s := (^Connection)(ng.get_stream_user_data(session, stream_id))
	if s == nil || s.res._state == .Sent || s.res._state == .Error {
		ng.consume_connection(session, n)
		return 0
	}
	st := &s._stream
	// Guard against tiny-DATA-frame floods (CVE-2026-84304).
	if n < 16 {
		st.data_excess += i32(16 - int(n))
		if st.data_excess > MAX_H2_DATA_EXCESS {
			ng.consume_connection(session, n)
			st.body_consumed += int(n)
			submit.rst_stream(session, 0, stream_id, ENHANCE_YOUR_CALM)
			return 0
		}
	}
	budget_update(&s.req.budget, int(n), _since(st.last_activity))
	st.last_activity = _now()
	st.deadline = _h2_budget_deadline(&s.req.budget)
	if s.req.budget.timeout == 0 {
		ng.consume_connection(session, n)
		st.body_consumed += int(n)
		if s.res._state == .Handling {
			context.temp_allocator = temp_allocator(s)
			_invalid_request(s, .Request_Timeout)
		}
		return 0
	}
	st.body_total += int(n)
	most := _td.s.opts.body_limits.max_size
	if (most > 0 && st.body_total > most) || !_has_room(s) {
		ng.consume_connection(session, n)
		st.body_consumed += int(n)
		if s.res._state == .Handling {
			context.temp_allocator = temp_allocator(s)
			_invalid_request(s, .Payload_Too_Large if most > 0 && st.body_total > most else .Service_Unavailable)
		} else if s.res._state == .None {
			s.res.status = .Payload_Too_Large
		}
		return 0
	}

	// Start the handler on the first DATA chunk if a streaming request had no Content-Length and no END_STREAM.
	if s.res._state == .None && st.headers_done {
		if _, err := append(&st.body, ..data[:n]); err != nil {
			return ERR_TEMPORAL
		}
		_h2_start_stream(s)
		return 0
	}

	// If the handler is actively consuming body chunks right now, deliver directly without buffering.
	if st.body_started && st.body_read == len(st.body) {
		body_req := context_get(&s.ctx, _Body_Request)
		if body_req != nil && !body_req.paused && !s.req.has_consumed_body {
			context.temp_allocator = temp_allocator(s)
			chunk := data[:n]
			if body_req.retain {
				cloned, aerr := make([]byte, int(n), transaction_allocator(s))
				if aerr != nil {
					_invalid_request(s, .Internal_Server_Error)
					return 0
				}
				copy(cloned, chunk)
				chunk = cloned
			}
			ng.consume(session, stream_id, n)
			st.body_consumed += int(n)
			_ = _body_cb(s, chunk, true)
			return 0
		}
	}

	// Handler has not called body() yet or has paused it: queue in st.body and hold flow-control window.
	if _, err := append(&st.body, ..data[:n]); err != nil {
		return ERR_TEMPORAL
	}
	return 0
}

@(private="file")
on_frame :: proc "c" (session: rawptr, frame: ^Frame_Header, h: ^_H2) -> c.int {
	context = h.ctx
	s := (^Connection)(ng.get_stream_user_data(session, frame.stream_id))
	if s == nil {
		return 0
	}
	st := &s._stream
	if frame.type == HEADERS && !st.headers_done {
		st.headers_done = true
		if frame.flags & END_STREAM != 0 {
			st.body_eof = true
			st.deadline = {}
		} else {
			st.last_activity = _now()
			st.deadline = _h2_deadline_after(_h2_limit_timeout(_td.s.opts.body_limits))
			_h2_arm_timer(h)
		}
		// Start immediately when the request is complete (END_STREAM) or announces a body via Content-Length > 0
		// (so middleware can reject e.g. a 10 MB upload with 401 before the body arrives). Requests without
		// END_STREAM and without Content-Length start on the first DATA chunk or END_STREAM, keeping idle open
		// streams in the open state per RFC 9113.
		clen, has_clen, clen_ok := get_content_length_header(&s.req)
		if st.body_eof || !clen_ok || (has_clen && clen > 0) {
			_h2_start_stream(s)
		}
		return 0
	}
	if (frame.type == DATA || frame.type == HEADERS) && (frame.flags & END_STREAM != 0) {
		st.body_eof = true
		if !st.is_begun {
			st.deadline = {}
		}
		if s.res._state == .None {
			_h2_start_stream(s)
		} else if st.body_started && s.res._state == .Handling {
			context.temp_allocator = temp_allocator(s)
			_h2_body_continue(s)
		}
	}
	return 0
}

@(private)
_stream_start :: proc(s: ^Connection) {
	context.temp_allocator = temp_allocator(s)
	if s.res.status != {} {
		status := s.res.status
		_invalid_request(s, status)
		return
	}
	// RFC 9113 §8.3.1 / RFC 9114 §4.3.1: reject empty or non-origin :path (except OPTIONS *).
	if len(s.req.line.target) == 0 || (s.req.line.target[0] != '/' && !(s.req.line.method == .Options && s.req.line.target == "*")) {
		_invalid_request(s, .Bad_Request)
		return
	}
	_on_headers(s)
}

_h2_start_stream :: _stream_start

@(private)
_stream_is_final_piece :: proc(s: ^Connection) -> bool {
	if s.res._state != .Sent {
		return false
	}
	if s.res._sends > 1 {
		return false
	}
	if q := context_get(&s.ctx, _Send_Queue); q != nil && queue.len(q^) > 0 {
		front := queue.front_ptr(q)
		if f, is_file := front.kind.(_Pending_File); is_file {
			if f.nbytes == SEND_ENTIRE_FILE || f.nbytes > s._stream.piece_bytes {
				return false
			}
		}
	}
	return true
}

_h2_is_final_piece :: _stream_is_final_piece

// on_frame_send runs after nghttp2 finishes serializing a frame. When our response finishes
// (END_STREAM) while the client has not finished sending its request body (e.g. an early 401),
// RFC 9113 §8.1 tells the server to send RST_STREAM with NO_ERROR so the client stops uploading
// and the connection stays usable for further requests.
@(private="file")
on_frame_send :: proc "c" (session: rawptr, frame: ^Frame_Header, h: ^_H2) -> c.int {
	context = h.ctx
	s := (^Connection)(ng.get_stream_user_data(session, frame.stream_id))
	if s == nil {
		return 0
	}
	if (frame.type == HEADERS || frame.type == DATA) && frame.flags & END_STREAM != 0 {
		if !s._stream.body_eof && (s.res.status >= .Bad_Request || headers_has(s.req.headers, .Content_Length) || s._stream.body_total > 0) {
			h.early_rst[h.early_rsts % len(h.early_rst)] = frame.stream_id
			h.early_rsts += 1
			submit.rst_stream(session, 0, frame.stream_id, NO_ERROR)
		}
		return 0
	}
	if frame.type == HEADERS && s._stream.in_flight && s._stream.left == 0 && !_h2_is_final_piece(s) {
		s._stream.in_flight = false
		if !s._stream.ready {
			s._stream.ready = true
			append(&h.ready, s)
		}
	}
	return 0
}

@(private="file")
on_stream_close :: proc "c" (session: rawptr, stream_id: i32, error_code: u32, h: ^_H2) -> c.int {
	context = h.ctx
	s := (^Connection)(ng.get_stream_user_data(session, stream_id))
	if s == nil {
		return 0
	}
	// Release any unconsumed bytes back to the connection-level flow control window.
	if unconsumed := s._stream.body_total - s._stream.body_consumed; unconsumed > 0 {
		ng.consume_connection(session, c.size_t(unconsumed))
		s._stream.body_consumed = s._stream.body_total
	}
	ng.set_stream_user_data(session, stream_id, nil)
	closed(h, s, error_code != 0)
	return 0
}

// closed marks a stream closed by nghttp2. It goes at once, or stays counted in h.streams until its handler finishes.
@(private="file")
closed :: proc(h: ^_H2, s: ^Connection, failed: bool) {
	st := &s._stream
	had_left := st.left > 0
	h.queued_bytes -= st.left
	st.left = 0
	st.stream_closed = true
	st.ready = false
	st.in_flight = false
	st.deadline = {}
	st.failed = failed || had_left
	if s.res._sends > 0 {
		append(&h.finished, s)
	} else if s.res._state == .None {
		s.res._sends = 1 // nobody works on it
		s.res._state = .Error
		append(&h.finished, s)
	} else if st.body_started && !s.req.has_consumed_body && s.res._state == .Handling {
		// Client reset or disconnected while handler was waiting for the request body: clean up like HTTP/1.1 abort.
		s.res._sends = 1
		s.res._state = .Error
		append(&h.finished, s)
	}
}

@(private="file")
on_read :: proc "c" (_: rawptr, _: i32, _: [^]u8, length: c.size_t, flags: ^u32, source: ^rawptr, h: ^_H2) -> int {
	context = h.ctx
	s := (^Connection)(source^)
	n := min(int(length), s._stream.left)
	if n == s._stream.left && _h2_is_final_piece(s) {
		flags^ |= FLAG_EOF
	} else if n == 0 {
		return ERR_DEFERRED
	}
	flags^ |= FLAG_NO_COPY
	return n
}

@(private="file")
on_send_data :: proc "c" (_: rawptr, _: ^Frame_Header, head: [^]u8, length: c.size_t, source: ^rawptr, h: ^_H2) -> c.int {
	context = h.ctx
	s := (^Connection)(source^)
	if _, err := append(&h.output, ..head[:9]); err != nil {
		return ERR_CALLBACK
	}
	left := int(length)
	for &buf in s._stream.bufs {
		n := min(left, len(buf))
		if _, err := append(&h.output, ..buf[:n]); err != nil {
			return ERR_CALLBACK
		}
		buf = buf[n:]
		left -= n
	}
	_h2_sync_output_held(h)
	s._stream.left -= int(length)
	h.queued_bytes -= int(length)
	budget_update(&s.res.budget, int(length), _since(s._stream.last_activity))
	s._stream.last_activity = _now()
	s._stream.deadline = _h2_budget_deadline(&s.res.budget)
	if s._stream.left == 0 && s._stream.in_flight && !_h2_is_final_piece(s) {
		s._stream.in_flight = false
		if !s._stream.ready {
			s._stream.ready = true
			append(&h.ready, s)
		}
	}
	return 0
}

// ---- Bodies on demand for HTTP/2 and HTTP/3 streams

@(private)
_stream_body_start :: proc(c: ^Connection) {
	clen, has_clen, ok := get_content_length_header(&c.req)
	if !ok {
		_invalid_request(c, .Bad_Request)
		return
	}
	if has_clen && c.req.budget.limits != nil && c.req.budget.limits.max_size > 0 && clen > c.req.budget.limits.max_size {
		_invalid_request(c, .Payload_Too_Large)
		return
	}
	c._stream.body_started = true
	_stream_body_continue(c)
}

@(private)
_stream_body_continue :: proc(s: ^Connection) {
	st := &s._stream
	body_req := context_get(&s.ctx, _Body_Request)
	if body_req == nil || body_req.paused || s.req.has_consumed_body {
		return
	}
	if st.body_read < len(st.body) {
		chunk := st.body[st.body_read:]
		n := len(chunk)
		if body_req.retain {
			// Detach so any future append(&st.body, ...) allocates fresh arena memory instead of copying `chunk`.
			st.body = {}
			st.body.allocator = transaction_allocator(s)
			st.body_read = 0
		} else {
			st.body_read = len(st.body)
		}
		if s._proto == .H2_Stream && st.h != nil && !st.stream_closed && st.h.session != nil {
			ng.consume(st.h.session, i32(st.id), c.size_t(n))
			st.body_consumed += n
			flush_later(st.h)
		}
		if _body_cb(s, chunk, true) {
			return
		}
		if !body_req.retain {
			clear(&st.body)
			st.body_read = 0
		}
		if s.res._state == .Sent || s.res._state == .Error || body_req.paused {
			return
		}
	}
	if st.body_eof && !s.req.has_consumed_body {
		_body_cb(s, nil, false)
	}
}

_h2_body_continue :: _stream_body_continue

// ---- What the server calls for a stream

// Common response header names already in lower case so `_h2_heading` avoids allocating for them.
@(private="file", rodata)
LOWER_NAMES := [?][2]string {
	{"Accept-Ranges",    "accept-ranges"},
	{"Access-Control-Allow-Origin", "access-control-allow-origin"},
	{"Allow",            "allow"},
	{"Cache-Control",    "cache-control"},
	{"Content-Encoding", "content-encoding"},
	{"Content-Length",   "content-length"},
	{"Content-Range",    "content-range"},
	{"Content-Type",     "content-type"},
	{"Date",             "date"},
	{"ETag",             "etag"},
	{"Last-Modified",    "last-modified"},
	{"Location",         "location"},
	{"Server",           "server"},
	{"Set-Cookie",       "set-cookie"},
	{"Vary",             "vary"},
	{"X-Request-Id",     "x-request-id"},
}

@(private="file")
h2_lower_name :: proc(header: string, allocator: runtime.Allocator) -> (string, runtime.Allocator_Error) {
	has_upper := false
	for b in transmute([]byte)header {
		if b >= 'A' && b <= 'Z' {
			has_upper = true
			break
		}
	}
	if !has_upper {
		return header, nil
	}
	for pair in LOWER_NAMES {
		if header == pair[0] {
			return pair[1], nil
		}
	}
	return strings.to_lower(header, allocator)
}

@(private="file")
h2_clean_value :: proc(value: string, allocator: runtime.Allocator) -> (string, runtime.Allocator_Error) {
	rest := value
	first, ok := header_value_iterator(&rest)
	if !ok {
		return "", nil
	}
	if len(rest) == 0 {
		return first, nil
	}
	b := strings.builder_make(allocator)
	strings.write_string(&b, first)
	for part in header_value_iterator(&rest) {
		strings.write_string(&b, part)
	}
	return strings.to_string(b), nil
}

// _stream_heading is _write_response_heading for an HTTP/2 or HTTP/3 stream.
@(private)
_stream_heading :: proc(ctx: ^Ctx) -> runtime.Allocator_Error {
	c := _connection_of_context(ctx)
	res := &ctx.res
	allocator := transaction_allocator(c)
	names := &c._stream.names
	names.allocator = allocator
	reserve(names, 5 + headers_len(res.headers)) or_return

	add :: proc(names: ^[dynamic]quic.Name_Value, name, value: string) {
		append(names, quic.Name_Value{raw_data(name), raw_data(value), len(name), len(value), NV_NO_COPY})
	}

	digits := make([]byte, 24, allocator) or_return
	status := strconv.write_int(digits[:4], i64(res.status), 10)
	add(names, ":status", status)
	if !headers_has(res.headers, .Date) {
		add(names, "date", strings.clone(string(_td.date[:]), allocator) or_return)
	}
	if c._proto == .H2_Stream && c._stream.h != nil && c._stream.h.c._tls != nil {
		if alt := _h3_alt_svc_header(_td.s, int(c._stream.h.c._listener)); alt != "" && !headers_has(res.headers, "Alt-Svc") {
			add(names, "alt-svc", alt)
		}
	}
	if _response_allows_body(c) && res._content_length > 0 && !headers_has(res.headers, .Content_Length) {
		add(names, "content-length", strconv.write_int(digits[4:], i64(res._content_length - 1), 10))
	}
	if res._content_type != 0 && !headers_has(res.headers, .Content_Type) {
		add(names, "content-type", mime_to_content_type(Mime_Type(res._content_type - 1)))
	}
	for i := 0; header, value in headers_iter(&res.headers, &i) {
		headers_valid_key(header) or_continue
		name := h2_lower_name(header, allocator) or_return
		switch name {
		case "connection", "keep-alive", "transfer-encoding", "upgrade", "proxy-connection":
			continue
		}
		clean := h2_clean_value(value, allocator) or_return
		add(names, name, clean)
	}
	_headers_set_readonly(&res.headers)
	return nil
}

// _stream_dispatch is _dispatch_bufs for an HTTP/2 or HTTP/3 stream. It always ends later, never while caller is on stack.
@(private)
_stream_dispatch :: proc(c: ^Connection, bufs: [][]byte, on_sent: Send_Callback) {
	if c._proto == .H3_Stream {
		_h3_dispatch(c, bufs, on_sent)
		return
	}
	st := &c._stream
	st.on_sent = on_sent
	h := st.h
	if h == nil || st.stream_closed { // the client has gone away meanwhile
		st.failed = true
		nbio.next_tick_poly(c, proc(_: ^nbio.Operation, c: ^Connection) { over(c) })
		return
	}
	assert(len(bufs) <= len(st.bufs))
	st.bufs = {}
	st.left = 0
	for buf, i in bufs {
		st.bufs[i] = buf
		st.left += len(buf)
	}
	h.queued_bytes += st.left
	st.piece_bytes = st.left
	st.in_flight = true
	st.last_activity = _now()
	st.deadline = _h2_budget_deadline(&c.res.budget)
	_h2_arm_timer(h)
	if !st.is_begun {
		st.is_begun = true
		provider := Data_Provider{c, on_read}
		is_empty := st.left == 0 && (c.res._content_length == 1 || !wants_body(&c.ctx) || !_response_allows_body(c))
		if submit.response(h.session, i32(st.id), raw_data(st.names), len(st.names), nil if is_empty else &provider) != 0 {
			log.warn("http2: cannot answer")
			h.is_over = true
		}
	} else {
		ng.resume_data(h.session, i32(st.id))
	}
	flush_later(h)
}

// _stream_finish_response emits the final END_STREAM when respond() is called after streaming sends completed.
@(private)
_stream_finish_response :: proc(c: ^Connection) {
	if c._proto == .H3_Stream {
		_h3_finish_response(c)
		return
	}
	st := &c._stream
	h := st.h
	if h == nil || st.stream_closed || h.session == nil {
		c.res._state = .Error
		return
	}
	c.res._sends = 1
	st.on_sent = nil
	st.bufs = {}
	st.left = 0
	st.piece_bytes = 0
	st.in_flight = true
	ng.resume_data(h.session, i32(st.id))
	flush_later(h)
}
