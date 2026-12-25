#+vet explicit-allocators
// HTTP/3 over libngtcp2, libnghttp3, and OpenSSL 3.5+.
// Every TLS listener gets a UDP endpoint per thread (SO_REUSEPORT on Linux; thread 1 elsewhere).
// Streams share Connection and _H2_Stream with HTTP/2 so handlers see no difference from HTTP/1.1.
package http_server

import "base:intrinsics"
import "base:runtime"

import "core:c"
import "core:crypto"
import "core:crypto/hash"
import "core:crypto/hmac"
import "core:log"
import "core:mem"
import "core:nbio"
import "core:net"
import "core:os"
import "core:slice"
import "core:strconv"
import "core:sync"
import "core:sys/posix"
import "core:time"
import "quic"

@(private="file") ID              :: 8 // bytes in server-chosen connection ids
@(private="file") H3_MAX_STREAMS  :: 128
@(private="file") UNI_STREAMS     :: 8 // client control stream, QPACK streams, plus unknown uni streams
@(private="file") MAX_HANDSHAKES  :: 4096 // per-thread cap (also capped server-wide)
@(private="file") FREE_HANDSHAKES :: 256 // above this, require Retry address validation
@(private="file") HANDSHAKE_TIME  :: 10 * quic.SECOND
@(private="file") IDLE_TIME       :: 30 * quic.SECOND
@(private="file") STREAM_WINDOW   :: 256 * mem.Kilobyte
@(private="file") WINDOW          :: 1 * mem.Megabyte
@(private="file") ROUNDS          :: 8 // receive rounds before yielding to other event-loop work
@(private="file") KERNEL_BUFFER   :: 8 * mem.Megabyte
@(private="file") MAX_CLOSING     :: 1024 // closing connections retained for 3*PTO per thread
@(private="file") QUIC_HOLDS      :: 48 * mem.Kilobyte // per-connection memory attributed to _td.held
@(private="file") H3_MAX_QUEUED   :: 256 * mem.Kilobyte // unsent/unacked response bytes cap per connection
@(private="file") MAX_H3_INBOX    :: 1024 // max migrated datagrams queued per thread
@(private="file") H3_SHUTDOWN_GRACE :: 2 * quic.SECOND // max wait to drain in-flight H3 requests on shutdown

@(private="file") qng := &quic.ng
@(private="file") qh3 := &quic.h3

// Client-chosen initial destination connection id: length + up to 20 bytes.
@(private="file")
First :: distinct [21]u8

// A migrated QUIC datagram received on another thread's UDP socket and forwarded to the owning thread.
@(private)
_H3_Forwarded :: struct {
	listener: u8,
	from:     quic.Sockaddr,
	local:    quic.Local_Addr,
	data:     []u8,
}

// Per-thread HTTP/3 UDP endpoint for one TLS listener.
@(private)
_H3 :: struct {
	ctx:           runtime.Context,
	listener:      u8,
	shutting_down: bool,
	socket:        nbio.UDP_Socket,
	local:         quic.Sockaddr,
	input:         quic.Receiver,
	output:        quic.Sender,
	by_id:         map[u64]^_Quic,
	by_first:      map[First]^_Quic,
	touched:       [dynamic]^_Quic,
	timers:        [dynamic]^_Quic, // min-heap by expiry
	timer:         ^nbio.Operation,
	timer_at:      u64,
	readable:      ^nbio.Operation,
	writable:      ^nbio.Operation,
	now:           u64,
	later:         ^nbio.Operation,
	is_busy:       bool,
	count:         int,
	handshakes:    int,
	closing:       int,
	reset_key:     [32]u8,
	retry_key:     quic.Retry_Key,
	refused:       int,
}

// One QUIC + HTTP/3 connection. Once closed (`conn == nil`), only closing state (`goodbye`) remains for 3*PTO.
@(private)
_Quic :: struct {
	using tls:         quic.Tls, // MUST be first field: package quic casts user_data to ^Tls
	e:                 ^_H3,
	h3:                quic.H3,
	remote:            nbio.Endpoint,
	local_addr:        quic.Local_Addr, // destination IP from IP_PKTINFO / IPV6_PKTINFO
	first:             First,
	ids:               [dynamic]u64,
	streams:           ^Connection, // doubly-linked list of live stream Connections on this QUIC conn
	finished:          [dynamic]^Connection,
	ready:             [dynamic]^Connection,
	active_handlers:   int,
	queued_bytes:      int, // unsent/unacked response bytes held across streams
	expiry:            u64,
	shutdown_deadline: u64,
	slot:              int, // 1-based index in e.timers
	is_touched:        bool,
	is_over:           bool,
	is_quiet:          bool,
	is_nothing:        bool,
	is_shaken:         bool,
	shutting_down:     bool,
	error:             quic.Ccerr,
	control:           quic.Control_Stream,
	control_id:        i64,
	goodbye:           []u8,
	last:              quic.Sockaddr,
	heard:             uint,
}

@(private="file") h3_conn_callbacks: quic.Callbacks
@(private="file") h3_callbacks: quic.H3_Callbacks
@(private="file") h3_cb_once: sync.Once
@(private="file") dtable := 0 // QPACK dynamic table off by default (avoids OpenSSL 3.5 curl stall + 7% faster)
@(private="file") is_talking := false
@(private="file") free_handshakes := FREE_HANDSHAKES
@(private="file") congestion := 1 // CUBIC; 0=Reno, 2=BBR

// h3_load says whether libngtcp2, libnghttp3, and OpenSSL 3.5+ QUIC symbols are available.
h3_load :: proc() -> bool {
	return quic.load()
}

// _h3_alt_svc_header returns the pre-formatted Alt-Svc value (e.g. `h3=":8443"; ma=86400`) when HTTP/3 is open on listener `l`.
@(private)
_h3_alt_svc_header :: proc(s: ^Server, l: int) -> string {
	if l < 0 || l >= MAX_LISTENERS {
		return ""
	}
	n := sync.atomic_load_explicit(&s._h3_alt_svc_len[l], .Acquire)
	if n == 0 {
		return ""
	}
	return string(s._h3_alt_svc_buf[l][:n])
}

// _h3_open opens UDP sockets matching every TLS listener on this thread when the QUIC/H3 libraries are available.
@(private)
_h3_open :: proc(td: ^Thread) {
	s := td.s
	if s.opts.tls.vtable == nil || s.opts.tls.vtable.quic_session == nil || os.get_env("H3", context.temp_allocator) == "0" {
		return
	}
	if !quic.CAN_BATCH && td.id != 1 {
		return
	}
	has_tls := false
	for l in 0 ..< s.listener_count {
		if s.listeners[l].is_tls {
			has_tls = true
			break
		}
	}
	if !has_tls {
		return
	}
	if !quic.load() {
		if td.id == 1 {
			log.info("http3: libngtcp2, libnghttp3 or OpenSSL 3.5+ not found; HTTP/3 disabled")
		}
		return
	}
	sync.once_do(&h3_cb_once, h3_set_callbacks)
	sync.once_do_with_data(&s._h3_cid_once, proc(data: rawptr) {
		srv := (^Server)(data)
		b: [1]u8
		crypto.rand_bytes(b[:])
		srv._h3_cid_mask = b[0]
	}, s)
	td.h3_inbox.allocator = s.allocator
	for l in 0 ..< s.listener_count {
		if !s.listeners[l].is_tls {
			continue
		}
		td.h3[l] = h3_open_one(td, l, s.listeners[l].endpoint)
	}
}

@(private="file")
h3_open_one :: proc(td: ^Thread, listener: int, ep: Endpoint) -> ^_H3 {
	s := td.s
	e, err := new(_H3, s.allocator)
	if err != nil {
		return nil
	}
	e.ctx = context
	e.listener = u8(listener)
	e.by_id.allocator, e.by_first.allocator = s.allocator, s.allocator
	e.touched.allocator, e.timers.allocator = s.allocator, s.allocator
	crypto.rand_bytes(e.reset_key[:])
	crypto.rand_bytes(e.retry_key[:])

	family := nbio.Address_Family.IP4
	is_v6 := false
	if _, ok := ep.address.(net.IP6_Address); ok {
		family = .IP6
		is_v6 = true
	}
	socket, problem := nbio.create_udp_socket(family)
	if problem != nil {
		log.warnf("http3: cannot make UDP socket: %v", problem)
		free(e, s.allocator)
		return nil
	}
	e.socket = socket
	quic.share(socket)
	_ = quic.enable_pktinfo(socket, is_v6)
	got := quic.buffers(socket, KERNEL_BUFFER)
	if berr := net.bind(socket, ep); berr != nil {
		log.warnf("http3: cannot bind UDP %v: %v", ep, berr)
		net.close(socket)
		free(e, s.allocator)
		return nil
	}
	length := posix.socklen_t(size_of(e.local.data))
	posix.getsockname(posix.FD(socket), (^posix.sockaddr)(&e.local.data), &length)
	e.local.len = u32(length)

	mode := quic.mode_from_environment()
	if !quic.receiver_init(&e.input, mode, socket, s.allocator) || !quic.sender_init(&e.output, mode, s.allocator) {
		net.close(socket)
		free(e, s.allocator)
		return nil
	}
	e.timer_at = quic.NEVER
	if td.id == 1 {
		// Pre-format `Alt-Svc` once for this TLS listener (zero allocations on HTTPS responses).
		alt := &s._h3_alt_svc_buf[listener]
		n := copy(alt[:], `h3=":`)
		digits: [16]byte
		port_str := strconv.write_int(digits[:], i64(ep.port), 10)
		n += copy(alt[n:], port_str)
		n += copy(alt[n:], `"; ma=86400`)
		sync.atomic_store_explicit(&s._h3_alt_svc_len[listener], u8(n), .Release)
		log.infof("http3: udp %v, %v, %M in the kernel", ep, e.input.mode, got)
	}
	h3_wait(e)
	return e
}

// _h3_shutdown initiates graceful HTTP/3 shutdown (GOAWAY) on all open QUIC connections on this thread.
@(private)
_h3_shutdown :: proc(td: ^Thread) {
	now_ns := quic.now()
	for e in td.h3 {
		if e == nil {
			continue
		}
		e.shutting_down = true
		e.now = now_ns
		// Snapshot timers before mutating the heap while dropping idle connections.
		active := make([dynamic]^_Quic, 0, len(e.timers), context.temp_allocator)
		for q in e.timers {
			if q.conn != nil {
				append(&active, q)
			}
		}
		for q in active {
			if q.is_over {
				continue
			}
			q.shutting_down = true
			q.shutdown_deadline = now_ns + H3_SHUTDOWN_GRACE
			if q.h3 != nil {
				_ = qh3.conn_submit_shutdown_notice(q.h3)
				_ = qh3.conn_shutdown(q.h3)
			}
			if q.active_handlers == 0 && (q.h3 == nil || qh3.conn_is_drained(q.h3) != 0) {
				// Flush GOAWAY first, then close cleanly with H3_NO_ERROR.
				if q.h3 != nil {
					_ = h3_write(e, q)
				}
				qng.ccerr_set_application_error(&q.error, quic.H3_NO_ERROR, nil, 0)
				q.is_over = true
				q.is_nothing = true
			}
			h3_touch(e, q)
		}
		h3_round(e)
	}
}

// _h3_has_active says whether any HTTP/3 connection on this thread is still draining during shutdown.
@(private)
_h3_has_active :: proc(td: ^Thread) -> bool {
	for e in td.h3 {
		if e != nil && e.count > 0 {
			return true
		}
	}
	return false
}

// _h3_close closes all HTTP/3 connections, UDP endpoints, and forwarded inbox on this thread.
@(private)
_h3_close :: proc(td: ^Thread) {
	sync.mutex_lock(&td.h3_inbox_mu)
	td.h3_closed = true
	for item in td.h3_inbox {
		delete(item.data, td.s.allocator)
	}
	delete(td.h3_inbox)
	td.h3_inbox = {}
	sync.atomic_store_explicit(&td.h3_inbox_pending, false, .Release)
	sync.mutex_unlock(&td.h3_inbox_mu)

	for &e in td.h3 {
		if e == nil {
			continue
		}
		h3_close_one(td, e)
		e = nil
	}
}

// _h3_drain_inbox processes QUIC datagrams forwarded from other threads after client network migration.
@(private)
_h3_drain_inbox :: proc(td: ^Thread) {
	batch: [dynamic]_H3_Forwarded
	batch.allocator = context.temp_allocator
	sync.mutex_lock(&td.h3_inbox_mu)
	sync.atomic_store_explicit(&td.h3_inbox_pending, false, .Release)
	if len(td.h3_inbox) > 0 {
		append(&batch, ..td.h3_inbox[:])
		clear(&td.h3_inbox)
	}
	sync.mutex_unlock(&td.h3_inbox_mu)
	if len(batch) == 0 {
		return
	}
	now_ns := quic.now()
	touched: [MAX_LISTENERS]bool
	for &item in batch {
		l := int(item.listener)
		if l >= 0 && l < MAX_LISTENERS && td.h3[l] != nil {
			e := td.h3[l]
			e.now, e.is_busy = now_ns, true
			h3_take(e, &item.from, item.local, item.data, allow_forward = false)
			touched[l] = true
		}
		delete(item.data, td.s.allocator)
	}
	for l in 0 ..< MAX_LISTENERS {
		if touched[l] && td.h3[l] != nil {
			h3_round(td.h3[l])
		}
	}
}

@(private="file")
h3_close_one :: proc(td: ^Thread, e: ^_H3) {
	for op in ([?]^nbio.Operation{e.readable, e.writable, e.timer, e.later}) {
		if op != nil {
			nbio.remove(op)
		}
	}
	e.now = quic.now()
	for len(e.timers) > 0 {
		q := e.timers[0]
		if q.conn == nil {
			h3_forget(e, q)
			continue
		}
		qng.ccerr_set_application_error(&q.error, quic.H3_NO_ERROR, nil, 0)
		q.is_nothing = true
		h3_drop(e, q)
	}
	quic.send(&e.output, e.socket)
	net.close(e.socket)
	a := td.s.allocator
	delete(e.by_id)
	delete(e.by_first)
	delete(e.touched)
	delete(e.timers)
	delete(e.input.buf, a)
	delete(e.output.buf, a)
	free(e, a)
}

@(private="file")
h3_wait :: proc(e: ^_H3) {
	e.readable = nbio.poll_poly(e.socket, {.Receive}, e, proc(op: ^nbio.Operation, e: ^_H3) {
		e.readable = nil
		if op.canceled {
			return
		}
		e.now, e.is_busy = quic.now(), true
		for _ in 0 ..< ROUNDS {
			n := quic.receive(&e.input, e.socket)
			for i in 0 ..< n {
				train := e.input.buf[i * e.input.size:][:e.input.len[i]]
				for len(train) > 0 {
					size := min(len(train), max(e.input.segment[i], 1))
					h3_take(e, &e.input.from[i], e.input.local[i], train[:size], allow_forward = true)
					train = train[size:]
				}
			}
			if n < e.input.mode.most_in {
				break
			}
		}
		h3_round(e)
		h3_wait(e)
	})
}

@(private="file")
h3_forward_to_owner :: proc(e: ^_H3, owner: int, from: ^quic.Sockaddr, local: quic.Local_Addr, data: []u8) -> bool {
	s := _td.s
	if owner < 0 || owner >= len(s.threads) || owner == _td.id - 1 {
		return false
	}
	dst := &s.threads[owner]
	copied, aerr := slice.clone(data, s.allocator)
	if aerr != nil {
		return false
	}
	sync.mutex_lock(&dst.h3_inbox_mu)
	if dst.h3_closed || len(dst.h3_inbox) >= MAX_H3_INBOX {
		sync.mutex_unlock(&dst.h3_inbox_mu)
		delete(copied, s.allocator)
		return false
	}
	append(&dst.h3_inbox, _H3_Forwarded{listener = e.listener, from = from^, local = local, data = copied})
	sync.atomic_store_explicit(&dst.h3_inbox_pending, true, .Release)
	sync.mutex_unlock(&dst.h3_inbox_mu)
	if dst.event_loop != nil {
		nbio.wake_up(dst.event_loop)
	}
	return true
}

@(private="file")
h3_take :: proc(e: ^_H3, from: ^quic.Sockaddr, local: quic.Local_Addr, data: []u8, allow_forward: bool) {
	vc: quic.Version_Cid
	switch qng.pkt_decode_version_cid(&vc, raw_data(data), len(data), ID) {
	case 0:
	case quic.ERR_VERSION_NEGOTIATION:
		h3_say_versions(e, from, local, &vc, len(data))
		return
	case:
		return
	}
	q: ^_Quic
	is_new := false
	if vc.dcid_len == ID {
		q = e.by_id[intrinsics.unaligned_load((^u64)(vc.dcid))]
	}
	if q == nil {
		// Non-Initial packet (Handshake or 1-RTT short-header) carries the server-chosen 8-byte SCID
		// whose byte 0 encodes the owning thread index. Forward to owner when SO_REUSEPORT hashed elsewhere.
		is_server_cid_pkt := len(data) > 0 && ((data[0] & 0x80) == 0 || ((data[0] >> 4) & 3) == 2)
		if allow_forward && is_server_cid_pkt && vc.dcid_len == ID && len(_td.s.threads) > 1 && len(_td.s.threads) <= 255 {
			owner := int(vc.dcid[0] ~ _td.s._h3_cid_mask)
			if owner != _td.id - 1 && owner < len(_td.s.threads) {
				if h3_forward_to_owner(e, owner, from, local, data) {
					return
				}
			}
		}
		if vc.version == 0 {
			h3_reset(e, from, local, &vc, len(data))
			return
		}
		if e.shutting_down {
			return
		}
		q = e.by_first[h3_first_of(vc.dcid[:vc.dcid_len])]
		if q == nil {
			q = h3_open_conn(e, from, local, data)
			is_new = true
		}
		if q == nil {
			return
		}
	}
	if q.conn == nil {
		h3_say_again(e, q, from, local)
		return
	}
	if q.is_over {
		return
	}
	if local.family != 0 {
		q.local_addr = local
	}
	loc_sa := quic.local_sockaddr(e.local, q.local_addr)
	path := quic.Path{local = {&loc_sa.data, loc_sa.len}, remote = {&from.data, from.len}}
	info: quic.Pkt_Info
	rv := qng.conn_read_pkt_versioned(q.conn, &path, quic.V1, &info, raw_data(data), len(data), e.now)
	h3_touch(e, q)
	// When the first datagram of a multi-datagram ClientHello (e.g. ML-KEM) is lost, ask the client to Retry.
	if is_new && (rv == quic.ERR_RETRY || rv == quic.ERR_DROP_CONN) {
		hd: quic.Pkt_Hd
		if qng.accept(&hd, raw_data(data), len(data)) == 0 && hd.token_len == 0 {
			h3_ask_again(e, from, local, &hd)
		}
	}
	if rv != 0 {
		h3_fail(q, rv)
	}
}

@(private="file")
h3_ask_again :: proc(e: ^_H3, from: ^quic.Sockaddr, local: quic.Local_Addr, hd: ^quic.Pkt_Hd) {
	dest := quic.room(&e.output, from, 256, local)
	if dest == nil {
		return
	}
	id := quic.Cid{len = ID}
	crypto.rand_bytes(id.data[:ID])
	if n := quic.write_retry(dest, hd, &id, from, &e.retry_key, e.now); n > 0 {
		quic.add(&e.output, from, n, local)
	}
}

@(private="file")
h3_fail :: proc(q: ^_Quic, rv: c.int) {
	q.is_over = true
	if is_talking {
		theirs := qng.conn_get_ccerr(q.conn)
		log.warnf("http3: %v: %s (%d), alert %d, error %v, theirs %v %q", q.remote, qng.strerror(rv), rv, qng.conn_get_tls_alert(q.conn), q.error, theirs^, string(theirs.reason[:theirs.reason_len]))
	}
	switch rv {
	case quic.ERR_DRAINING:
		q.is_quiet = true
	case quic.ERR_DROP_CONN, quic.ERR_RETRY, quic.ERR_IDLE_CLOSE, quic.ERR_HANDSHAKE_TIMEOUT:
		q.is_quiet, q.is_nothing = true, true
	case quic.ERR_CRYPTO:
		qng.ccerr_set_tls_alert(&q.error, qng.conn_get_tls_alert(q.conn), nil, 0)
	case:
		if q.error.error_code == 0 {
			qng.ccerr_set_liberr(&q.error, rv, nil, 0)
		}
	}
}

@(private="file")
h3_open_conn :: proc(e: ^_H3, from: ^quic.Sockaddr, local: quic.Local_Addr, data: []u8) -> ^_Quic {
	hd: quic.Pkt_Hd
	if qng.accept(&hd, raw_data(data), len(data)) != 0 || hd.version != quic.V1 {
		return nil
	}
	first := hd.dcid
	came_back := false
	if hd.token_len > 0 {
		if id, ok := quic.read_retry(&hd, from, &e.retry_key, e.now); ok {
			first, came_back = id, true
		}
	}
	global_hs := sync.atomic_load_explicit(&_td.s._h3_handshakes, .Relaxed)
	max_global_free := free_handshakes * max(1, len(_td.s.threads))
	if (e.handshakes >= free_handshakes || global_hs >= max_global_free) && !came_back {
		h3_ask_again(e, from, local, &hd)
		return nil
	}
	if e.handshakes >= MAX_HANDSHAKES || global_hs >= MAX_HANDSHAKES * max(1, len(_td.s.threads)) {
		e.refused += 1
		return nil
	}
	if _td.held + QUIC_HOLDS > _td.s.opts.memory {
		_say_full()
		e.refused += 1
		return nil
	}
	a := _td.s.allocator
	q, err := new(_Quic, a)
	if err != nil {
		return nil
	}
	q.e = e
	q.remote = h3_endpoint_of(from)
	q.local_addr = local
	q.first = h3_first_of(hd.dcid.data[:hd.dcid.len])
	q.ids.allocator = a
	q.finished.allocator = a
	q.ready.allocator = a
	qng.ccerr_default(&q.error)

	settings: quic.Settings
	qng.settings_default_versioned(quic.V1, &settings)
	settings.initial_ts = e.now
	settings.cc_algo = c.int(congestion)
	settings.handshake_timeout = HANDSHAKE_TIME

	params: quic.Transport_Params
	qng.transport_params_default_versioned(quic.V1, &params)
	params.initial_max_stream_data_bidi_remote = STREAM_WINDOW
	params.initial_max_stream_data_uni = STREAM_WINDOW
	params.initial_max_data = WINDOW
	params.initial_max_streams_bidi = H3_MAX_STREAMS
	params.initial_max_streams_uni = UNI_STREAMS
	params.max_idle_timeout = IDLE_TIME
	params.max_udp_payload_size = 1500
	params.original_dcid, params.original_dcid_present = first, 1
	if came_back {
		params.retry_scid, params.retry_scid_present = hd.dcid, 1
		settings.token, settings.token_len, settings.token_type = hd.token, hd.token_len, 1
	}

	scid: quic.Cid
	h3_new_id(q, &scid, ID)
	h3_reset_token(e, scid.data[:ID], &params.stateless_reset_token)
	params.stateless_reset_token_present = 1

	loc_sa := quic.local_sockaddr(e.local, local)
	path := quic.Path{local = {&loc_sa.data, loc_sa.len}, remote = {&from.data, from.len}}
	made := qng.conn_server_new_versioned(&q.conn, &hd.scid, &scid, &path, hd.version, quic.V1, &h3_conn_callbacks, quic.V1, &settings, quic.V1, &params, nil, q) == 0
	session: rawptr
	if made {
		session = _td.s.opts.tls.vtable.quic_session(_td.s.opts.tls.ctx)
	}
	if session == nil || !quic.tls_begin(&q.tls, q.conn, session) {
		h3_forget_ids(q)
		if made {
			qng.conn_del(q.conn)
		}
		quic.tls_end(&q.tls)
		delete(q.ids)
		delete(q.finished)
		delete(q.ready)
		free(q, a)
		return nil
	}
	e.by_first[q.first] = q
	e.count += 1
	e.handshakes += 1
	sync.atomic_add_explicit(&_td.s._h3_handshakes, 1, .Relaxed)
	_td.held += QUIC_HOLDS
	h3_set_timer(e, q, quic.NEVER)
	return q
}

@(private="file")
h3_drop :: proc(e: ^_H3, q: ^_Quic) {
	if !q.is_quiet {
		route: H3_Route
		if dest := h3_place(e, q, &route); dest != nil {
			info: quic.Pkt_Info
			n := qng.conn_write_connection_close_versioned(q.conn, &route.path, quic.V1, &info, raw_data(dest), len(dest), &q.error, e.now)
			if n > 0 {
				q.goodbye, _ = slice.clone(dest[:n], _td.s.allocator)
				h3_put(e, q, &route, n)
				q.last = route.remote
			}
		}
	}
	if q.is_touched {
		for &other in e.touched {
			if other == q {
				other = nil
			}
		}
	}
	pto := qng.conn_get_pto(q.conn)
	for s := q.streams; s != nil; s = s._stream.next {
		if !s._stream.stream_closed {
			h3_stream_closed(q, s, true)
		}
	}
	h3_finish_streams(q)
	for s := q.streams; s != nil; {
		next := s._stream.next
		s._stream.q = nil
		s._stream.prev = nil
		s._stream.next = nil
		s = next
	}
	q.streams = nil
	q.active_handlers = 0
	q.queued_bytes = 0
	if q.h3 != nil {
		qh3.conn_del(q.h3)
	}
	qng.conn_del(q.conn)
	quic.tls_end(&q.tls)
	q.conn, q.h3 = nil, nil
	delete(q.finished)
	delete(q.ready)
	_td.held -= QUIC_HOLDS
	e.count -= 1
	if !q.is_shaken {
		e.handshakes -= 1
		sync.atomic_sub_explicit(&_td.s._h3_handshakes, 1, .Relaxed)
	}
	is_mute := !q.is_quiet && len(q.goodbye) == 0
	if q.is_nothing || is_mute || e.closing >= MAX_CLOSING {
		h3_forget(e, q)
		return
	}
	e.closing += 1
	h3_set_timer(e, q, e.now + 3 * pto)
}

@(private="file")
h3_forget :: proc(e: ^_H3, q: ^_Quic) {
	h3_stop_timer(e, q)
	h3_forget_ids(q)
	if e.by_first[q.first] == q {
		delete_key(&e.by_first, q.first)
	}
	delete(q.ids)
	delete(q.goodbye, _td.s.allocator)
	free(q, _td.s.allocator)
}

@(private="file")
h3_say_again :: proc(e: ^_H3, q: ^_Quic, from: ^quic.Sockaddr, local: quic.Local_Addr) {
	q.heard += 1
	if len(q.goodbye) == 0 || q.heard & (q.heard - 1) != 0 || string(from.data[:from.len]) != string(q.last.data[:q.last.len]) {
		return
	}
	if dest := quic.room(&e.output, from, len(q.goodbye), local); dest != nil {
		copy(dest, q.goodbye)
		quic.add(&e.output, from, len(q.goodbye), local)
	}
}

@(private="file")
h3_touch :: proc(e: ^_H3, q: ^_Quic) {
	if !q.is_touched {
		q.is_touched = true
		append(&e.touched, q)
	}
}

@(private="file")
h3_finish_streams :: proc(q: ^_Quic) {
	for len(q.finished) > 0 {
		_stream_over(pop(&q.finished))
	}
}

@(private="file")
h3_finish_ready :: proc(q: ^_Quic) {
	for len(q.ready) > 0 {
		s := q.ready[0]
		ordered_remove(&q.ready, 0)
		if !s._stream.ready {
			continue
		}
		s._stream.ready = false
		n := s._stream.piece_bytes
		_on_sent(s, s._stream.on_sent, n, n, nil, nil)
	}
}

@(private="file")
h3_round :: proc(e: ^_H3) {
	if e.writable != nil {
		e.is_busy = false
		return
	}
	e.is_busy = true
	defer e.is_busy = false
	done := 0
	for done < len(e.touched) {
		q := e.touched[done]
		if q != nil {
			q.is_touched = false
			h3_finish_streams(q)
			if !q.is_over && !h3_write(e, q) {
				q.is_touched = true
				break
			}
			if !q.is_over {
				h3_finish_ready(q)
				if q.shutting_down && q.active_handlers == 0 && (q.h3 == nil || qh3.conn_is_drained(q.h3) != 0) {
					qng.ccerr_set_application_error(&q.error, quic.H3_NO_ERROR, nil, 0)
					q.is_over = true
					q.is_nothing = true
				}
			}
			if q.is_over {
				h3_drop(e, q)
			}
		}
		done += 1
	}
	remove_range(&e.touched, 0, done)
	h3_give(e)
	h3_arm(e)
}

@(private="file")
h3_give :: proc(e: ^_H3) -> bool {
	if quic.send(&e.output, e.socket) {
		return true
	}
	if e.writable == nil {
		e.writable = nbio.poll_poly(e.socket, {.Send}, e, proc(op: ^nbio.Operation, e: ^_H3) {
			e.writable = nil
			if op.canceled || !h3_give(e) {
				return
			}
			e.now = quic.now()
			h3_round(e)
		})
	}
	return false
}

@(private="file")
H3_Route :: struct {
	path:          quic.Path,
	local, remote: quic.Sockaddr,
}

@(private="file")
h3_place :: proc(e: ^_H3, q: ^_Quic, route: ^H3_Route) -> []u8 {
	most := int(qng.conn_get_max_tx_udp_payload_size(q.conn))
	dest := quic.room(&e.output, &route.remote, most, q.local_addr)
	if dest == nil && h3_give(e) {
		dest = quic.room(&e.output, &route.remote, most, q.local_addr)
	}
	route.path = {local = {&route.local.data, route.local.len}, remote = {&route.remote.data, route.remote.len}}
	return dest
}

@(private="file")
h3_put :: proc(e: ^_H3, q: ^_Quic, route: ^H3_Route, n: int) {
	route.remote.len = route.path.remote.len
	quic.add(&e.output, &route.remote, n, q.local_addr)
}

@(private="file")
h3_next_expiry :: proc(q: ^_Quic, now_ns: u64) -> u64 {
	expiry := qng.conn_get_expiry(q.conn)
	if q.shutting_down && q.shutdown_deadline > 0 && q.shutdown_deadline < expiry {
		expiry = q.shutdown_deadline
	}
	now_t: time.Time
	has_now := false
	for s := q.streams; s != nil; s = s._stream.next {
		d := s._stream.deadline
		if d == {} {
			continue
		}
		if !has_now {
			now_t = _now()
			has_now = true
		}
		rem := time.diff(now_t, d)
		at := now_ns + (u64(rem) if rem > 0 else 0)
		if at < expiry {
			expiry = at
		}
	}
	return expiry
}

@(private="file")
h3_write :: proc(e: ^_H3, q: ^_Quic) -> bool {
	defer if !q.is_over {
		qng.conn_update_pkt_tx_time(q.conn, e.now)
		h3_set_timer(e, q, h3_next_expiry(q, e.now))
	}
	route: H3_Route
	quantum := int(qng.conn_get_send_quantum(q.conn))
	for sent := 0; sent < max(quantum, 1); {
		dest := h3_place(e, q, &route)
		if dest == nil {
			return false
		}
		n := h3_packet(e, q, dest, &route)
		if n == 0 {
			break
		}
		h3_put(e, q, &route, n)
		sent += n
	}
	return true
}

@(private="file")
h3_packet :: proc(e: ^_H3, q: ^_Quic, dest: []u8, route: ^H3_Route) -> int {
	info: quic.Pkt_Info
	for {
		id, fin, taken := i64(-1), c.int(0), -1
		vecs: [16]quic.Vec
		count := 0
		if q.h3 != nil && qng.conn_get_max_data_left(q.conn) > 0 {
			count = qh3.conn_writev_stream(q.h3, &id, &fin, &vecs[0], len(vecs))
			if count < 0 {
				h3_broken(q, c.int(count))
				q.is_over = true
				return 0
			}
		}
		flags := u32(quic.FLAG_MORE)
		if fin != 0 {
			flags |= quic.FLAG_FIN
		}
		n := qng.conn_writev_stream_versioned(q.conn, &route.path, quic.V1, &info, raw_data(dest), len(dest), &taken, flags, id, &vecs[0], c.size_t(count), e.now)
		switch n {
		case quic.ERR_WRITE_MORE:
			qh3.conn_add_write_offset(q.h3, id, c.size_t(taken))
			continue
		case quic.ERR_STREAM_DATA_BLOCKED:
			qh3.conn_block_stream(q.h3, id)
			continue
		case quic.ERR_STREAM_SHUT_WR, quic.ERR_STREAM_NOT_FOUND:
			qh3.conn_shutdown_stream_write(q.h3, id)
			continue
		}
		if n < 0 {
			h3_fail(q, c.int(n))
			return 0
		}
		if id >= 0 && taken >= 0 {
			qh3.conn_add_write_offset(q.h3, id, c.size_t(taken))
		}
		return n
	}
}

// ---- One timer heap per endpoint

@(private="file")
h3_set_timer :: proc(e: ^_H3, q: ^_Quic, at: u64) {
	q.expiry = at
	if q.slot == 0 {
		append(&e.timers, q)
		q.slot = len(e.timers)
	}
	h3_sift(e.timers[:], q.slot - 1)
}

@(private="file")
h3_stop_timer :: proc(e: ^_H3, q: ^_Quic) {
	if q.slot == 0 {
		return
	}
	at := q.slot - 1
	q.slot = 0
	last := pop(&e.timers)
	if last != q {
		e.timers[at] = last
		last.slot = at + 1
		h3_sift(e.timers[:], at)
	}
}

@(private="file")
h3_sift :: proc(heap: []^_Quic, at: int) {
	i := at
	q := heap[i]
	for i > 0 && heap[(i - 1) / 2].expiry > q.expiry {
		heap[i] = heap[(i - 1) / 2]
		heap[i].slot = i + 1
		i = (i - 1) / 2
	}
	for {
		child := 2 * i + 1
		if child + 1 < len(heap) && heap[child + 1].expiry < heap[child].expiry {
			child += 1
		}
		if child >= len(heap) || heap[child].expiry >= q.expiry {
			break
		}
		heap[i] = heap[child]
		heap[i].slot = i + 1
		i = child
	}
	heap[i] = q
	q.slot = i + 1
}

@(private="file")
h3_arm :: proc(e: ^_H3) {
	at := e.timers[0].expiry if len(e.timers) > 0 else quic.NEVER
	if at == quic.NEVER || (e.timer != nil && e.timer_at <= at) {
		return
	}
	if e.timer != nil {
		nbio.remove(e.timer)
	}
	e.timer_at = at
	left := at - e.now if at > e.now else 0
	e.timer = nbio.timeout_poly(time.Duration(left), e, proc(_: ^nbio.Operation, e: ^_H3) {
		e.timer = nil
		e.now = quic.now()
		for len(e.timers) > 0 && e.timers[0].expiry <= e.now {
			q := e.timers[0]
			if q.conn == nil {
				e.closing -= 1
				h3_forget(e, q)
				continue
			}
			if q.shutting_down && q.shutdown_deadline > 0 && e.now >= q.shutdown_deadline {
				qng.ccerr_set_application_error(&q.error, quic.H3_NO_ERROR, nil, 0)
				q.is_over = true
				q.is_nothing = true
			}
			if !q.is_over && qng.conn_get_expiry(q.conn) <= e.now {
				if rv := qng.conn_handle_expiry(q.conn, e.now); rv != 0 {
					h3_fail(q, rv)
				}
			}
			if !q.is_over {
				now_t := _now()
				for s := q.streams; s != nil; s = s._stream.next {
					if s._stream.deadline != {} && now_t._nsec >= s._stream.deadline._nsec {
						s._stream.deadline = {}
						if q.h3 != nil {
							qh3.conn_shutdown_stream_write(q.h3, s._stream.id)
							qh3.conn_set_stream_user_data(q.h3, s._stream.id, nil)
						}
						qng.conn_shutdown_stream_read(q.conn, 0, s._stream.id, quic.H3_REQUEST_CANCELLED)
						qng.conn_shutdown_stream_write(q.conn, 0, s._stream.id, quic.H3_REQUEST_CANCELLED)
						if !s._stream.stream_closed {
							h3_stream_closed(q, s, true)
						}
					}
				}
			}
			h3_set_timer(e, q, quic.NEVER)
			h3_touch(e, q)
		}
		h3_round(e)
	})
}

// ---- Connection IDs & stateless resets

@(private="file")
h3_new_id :: proc(q: ^_Quic, cid: ^quic.Cid, n: c.size_t) {
	cid^ = {len = n}
	crypto.rand_bytes(cid.data[:n])
	// Encode the owning thread index in byte 0 so another thread receiving a migrated short-header packet
	// can route it straight to this thread's inbox without a global CID table lock.
	if n == ID && len(_td.s.threads) <= 255 {
		cid.data[0] = u8(_td.id - 1) ~ _td.s._h3_cid_mask
	}
	id := intrinsics.unaligned_load((^u64)(&cid.data))
	q.e.by_id[id] = q
	append(&q.ids, id)
}

@(private="file")
h3_forget_ids :: proc(q: ^_Quic) {
	for id in q.ids {
		delete_key(&q.e.by_id, id)
	}
}

@(private="file")
h3_reset_token :: proc(e: ^_H3, id: []u8, token: ^[16]u8) {
	sum: [32]u8
	hmac.sum(hash.Algorithm.SHA256, sum[:], id, e.reset_key[:])
	copy(token[:], sum[:])
}

@(private="file")
h3_first_of :: proc(id: []u8) -> (f: First) {
	f[0] = u8(len(id))
	copy(f[1:], id)
	return
}

@(private="file")
h3_endpoint_of :: proc(a: ^quic.Sockaddr) -> nbio.Endpoint {
	port := int(a.data[2]) << 8 | int(a.data[3])
	if a.len == size_of(posix.sockaddr_in6) {
		address: net.IP6_Address
		mem.copy(&address, &a.data[8], 16)
		return {address, port}
	}
	return {net.IP4_Address{a.data[4], a.data[5], a.data[6], a.data[7]}, port}
}

@(private="file")
h3_say_versions :: proc(e: ^_H3, to: ^quic.Sockaddr, local: quic.Local_Addr, vc: ^quic.Version_Cid, asked: int) {
	if asked < quic.MIN_PAYLOAD {
		return
	}
	if dest := quic.room(&e.output, to, 128, local); dest != nil {
		random: [1]u8
		crypto.rand_bytes(random[:])
		versions := [?]u32{quic.V1}
		if n := qng.pkt_write_version_negotiation(raw_data(dest), len(dest), random[0], vc.scid, vc.scid_len, vc.dcid, vc.dcid_len, &versions[0], len(versions)); n > 0 {
			quic.add(&e.output, to, n, local)
		}
	}
}

@(private="file")
h3_reset :: proc(e: ^_H3, to: ^quic.Sockaddr, local: quic.Local_Addr, vc: ^quic.Version_Cid, n: int) {
	size := min(n - 1, 43)
	if size < 21 || vc.dcid_len != ID {
		return
	}
	if dest := quic.room(&e.output, to, 64, local); dest != nil {
		crypto.rand_bytes(dest[:size])
		dest[0] = dest[0] & 0x3f | 0x40
		token: [16]u8
		h3_reset_token(e, vc.dcid[:ID], &token)
		copy(dest[size - 16:], token[:])
		quic.add(&e.output, to, size, local)
	}
}

// ---- ngtcp2 callbacks

@(private="file")
h3_set_callbacks :: proc() {
	cb := &h3_conn_callbacks
	quic.set_callbacks(cb)
	cb.handshake_completed = rawptr(h3_on_handshake)
	cb.recv_tx_key = rawptr(h3_on_key)
	cb.recv_stream_data = rawptr(h3_on_stream_data)
	cb.acked_stream_data_offset = rawptr(h3_on_acked)
	cb.stream_close = rawptr(h3_on_stream_close)
	cb.stream_reset = rawptr(h3_on_stream_reset)
	cb.stream_stop_sending = rawptr(h3_on_stop_sending)
	cb.extend_max_remote_streams_bidi = rawptr(h3_on_max_streams)
	cb.extend_max_stream_data = rawptr(h3_on_max_data)
	cb.get_new_connection_id = rawptr(h3_on_new_id)
	cb.remove_connection_id = rawptr(h3_on_old_id)

	h := &h3_callbacks
	h.acked_stream_data = rawptr(h3_on_acked_data)
	h.begin_headers = rawptr(h3_on_begin)
	h.recv_header = rawptr(h3_on_field)
	h.end_headers = rawptr(h3_on_end_headers)
	h.recv_data = rawptr(h3_on_data)
	h.deferred_consume = rawptr(h3_on_consumed)
	h.end_stream = rawptr(h3_on_end)
	h.stream_close = rawptr(h3_on_close)
	h.stop_sending = rawptr(h3_on_do_stop_sending)
	h.reset_stream = rawptr(h3_on_do_reset)

	is_talking = os.get_env("H3_TALK", context.temp_allocator) != ""
	if text, found := os.lookup_env("H3_CC", context.temp_allocator); found {
		congestion = strconv.parse_int(text) or_else congestion
	}
	if text, found := os.lookup_env("H3_FREE", context.temp_allocator); found {
		free_handshakes = strconv.parse_int(text) or_else free_handshakes
	}
	if text, found := os.lookup_env("H3_DTABLE", context.temp_allocator); found {
		dtable = strconv.parse_int(text) or_else dtable
	}
}

@(private="file")
h3_broken :: proc "contextless" (q: ^_Quic, rv: c.int) -> c.int {
	qng.ccerr_set_application_error(&q.error, qh3.err_infer_quic_app_error_code(rv), nil, 0)
	return quic.ERR_CALLBACK_FAILURE
}

@(private="file")
h3_on_handshake :: proc "c" (_: quic.Conn, q: ^_Quic) -> c.int {
	context = q.e.ctx
	q.is_shaken = true
	q.e.handshakes -= 1
	sync.atomic_sub_explicit(&_td.s._h3_handshakes, 1, .Relaxed)
	delete_key(&q.e.by_first, q.first)
	return 0
}

@(private="file")
h3_on_key :: proc "c" (conn: quic.Conn, level: quic.Level, q: ^_Quic) -> c.int {
	if level != .One_Rtt {
		return 0
	}
	context = q.e.ctx
	settings: quic.H3_Settings
	qh3.settings_default_versioned(quic.V1, &settings)
	settings.qpack_max_dtable_capacity = c.size_t(dtable)
	settings.qpack_encoder_max_dtable_capacity = c.size_t(dtable)
	settings.qpack_blocked_streams = 100 if dtable > 0 else 0
	if most := _td.s.opts.request_limits.max_size; most > 0 {
		settings.max_field_section_size = u64(most)
	}
	if qh3.conn_server_new_versioned(&q.h3, quic.V1, &h3_callbacks, quic.V1, &settings, nil, q) != 0 {
		return quic.ERR_CALLBACK_FAILURE
	}
	qh3.conn_set_max_client_streams_bidi(q.h3, H3_MAX_STREAMS)
	ids: [3]i64
	for &id in ids {
		if qng.conn_open_uni_stream(conn, &id, nil) != 0 {
			return quic.ERR_CALLBACK_FAILURE
		}
	}
	if qh3.conn_bind_control_stream(q.h3, ids[0]) != 0 || qh3.conn_bind_qpack_streams(q.h3, ids[1], ids[2]) != 0 {
		return quic.ERR_CALLBACK_FAILURE
	}
	return 0
}

@(private="file")
h3_on_stream_data :: proc "c" (conn: quic.Conn, flags: u32, id: i64, offset: u64, data: [^]u8, n: c.size_t, q: ^_Quic, _: rawptr) -> c.int {
	if q.h3 == nil {
		return 0
	}
	if id & 3 == 2 && n > 0 {
		bytes := data[:n]
		if offset == 0 && bytes[0] == 0 && q.control_id == 0 {
			q.control_id, bytes = id, bytes[1:]
		}
		if id == q.control_id {
			if code := quic.control_read(&q.control, bytes); code != 0 {
				qng.ccerr_set_application_error(&q.error, code, nil, 0)
				return quic.ERR_CALLBACK_FAILURE
			}
		}
	}
	taken := qh3.conn_read_stream(q.h3, id, data, n, 1 if flags & quic.STREAM_DATA_FIN != 0 else 0)
	if taken < 0 {
		return h3_broken(q, c.int(taken))
	}
	qng.conn_extend_max_stream_offset(conn, id, u64(taken))
	qng.conn_extend_max_offset(conn, u64(taken))
	return 0
}

@(private="file")
h3_on_acked :: proc "c" (_: quic.Conn, id: i64, _: u64, n: u64, q: ^_Quic, _: rawptr) -> c.int {
	if q.h3 == nil {
		return 0
	}
	if rv := qh3.conn_add_ack_offset(q.h3, id, n); rv != 0 {
		return h3_broken(q, rv)
	}
	return 0
}

@(private="file")
h3_on_stream_close :: proc "c" (conn: quic.Conn, flags: u32, id: i64, code: u64, q: ^_Quic, _: rawptr) -> c.int {
	if q.h3 != nil {
		code := code if flags & quic.STREAM_CLOSE_CODE_SET != 0 else quic.H3_NO_ERROR
		if rv := qh3.conn_close_stream(q.h3, id, code); rv != 0 && rv != quic.H3_ERR_STREAM_NOT_FOUND {
			return h3_broken(q, rv)
		}
	}
	if id & 3 == 0 {
		qng.conn_extend_max_streams_bidi(conn, 1)
	}
	return 0
}

@(private="file")
h3_on_stream_reset :: proc "c" (_: quic.Conn, id: i64, _: u64, _: u64, q: ^_Quic, _: rawptr) -> c.int {
	return h3_on_stop_sending(nil, id, 0, q, nil)
}

@(private="file")
h3_on_stop_sending :: proc "c" (_: quic.Conn, id: i64, _: u64, q: ^_Quic, _: rawptr) -> c.int {
	if q.h3 != nil && qh3.conn_shutdown_stream_read(q.h3, id) != 0 {
		return quic.ERR_CALLBACK_FAILURE
	}
	return 0
}

@(private="file")
h3_on_max_streams :: proc "c" (_: quic.Conn, most: u64, q: ^_Quic) -> c.int {
	if q.h3 != nil {
		qh3.conn_set_max_client_streams_bidi(q.h3, most)
	}
	return 0
}

@(private="file")
h3_on_max_data :: proc "c" (_: quic.Conn, id: i64, _: u64, q: ^_Quic, _: rawptr) -> c.int {
	if q.h3 != nil && qh3.conn_unblock_stream(q.h3, id) != 0 {
		return quic.ERR_CALLBACK_FAILURE
	}
	return 0
}

@(private="file")
h3_on_new_id :: proc "c" (_: quic.Conn, cid: ^quic.Cid, token: ^[16]u8, n: c.size_t, q: ^_Quic) -> c.int {
	context = q.e.ctx
	h3_new_id(q, cid, n)
	h3_reset_token(q.e, cid.data[:n], token)
	return 0
}

@(private="file")
h3_on_old_id :: proc "c" (_: quic.Conn, cid: ^quic.Cid, q: ^_Quic) -> c.int {
	context = q.e.ctx
	id := intrinsics.unaligned_load((^u64)(&cid.data))
	delete_key(&q.e.by_id, id)
	for other, i in q.ids {
		if other == id {
			unordered_remove(&q.ids, i)
			break
		}
	}
	return 0
}

// ---- nghttp3 callbacks

@(private="file")
h3_on_begin :: proc "c" (h: quic.H3, id: i64, q: ^_Quic, _: rawptr) -> c.int {
	context = q.e.ctx
	// Refuse new streams once graceful shutdown has begun, or above concurrency / memory / queued-response caps.
	if q.shutting_down || q.active_handlers >= H3_MAX_STREAMS || _td.held + STREAM_HOLDS > _td.s.opts.memory || q.queued_bytes >= H3_MAX_QUEUED {
		if _td.held + STREAM_HOLDS > _td.s.opts.memory {
			_say_full()
		}
		qng.conn_shutdown_stream_read(q.conn, 0, id, quic.H3_REQUEST_REJECTED)
		qng.conn_shutdown_stream_write(q.conn, 0, id, quic.H3_REQUEST_REJECTED)
		return 0
	}
	s, err := xar_push_stream(q.remote, .H3_Stream, id)
	if err != nil {
		qng.conn_shutdown_stream_read(q.conn, 0, id, quic.H3_REQUEST_REJECTED)
		qng.conn_shutdown_stream_write(q.conn, 0, id, quic.H3_REQUEST_REJECTED)
		return 0
	}
	s._stream.q = q
	s._stream.next = q.streams
	if q.streams != nil {
		q.streams._stream.prev = s
	}
	q.streams = s
	q.active_handlers += 1
	s._stream.last_activity = _now()
	s._stream.deadline = _h2_deadline_after(_h2_limit_timeout(_td.s.opts.request_limits))
	qh3.conn_set_stream_user_data(h, id, s)
	return 0
}

@(private="file")
h3_on_acked_data :: proc "c" (_: quic.H3, _: i64, datalen: u64, q: ^_Quic, s: ^Connection) -> c.int {
	if s == nil || datalen == 0 {
		return 0
	}
	context = q.e.ctx
	budget_update(&s.res.budget, int(datalen), _since(s._stream.last_activity))
	s._stream.last_activity = _now()
	s._stream.deadline = _h2_budget_deadline(&s.res.budget)
	return 0
}

@(private="file")
h3_on_field :: proc "c" (_: quic.H3, _: i64, _: i32, name, value: rawptr, _: u8, q: ^_Quic, s: ^Connection) -> c.int {
	if s == nil {
		return 0
	}
	context = q.e.ctx
	n, v := qh3.rcbuf_get_buf(name), qh3.rcbuf_get_buf(value)
	return 0 if _stream_field(s, string(n.base[:n.len]), string(v.base[:v.len])) else quic.H3_ERR_CALLBACK
}

@(private="file")
h3_on_end_headers :: proc "c" (_: quic.H3, _: i64, fin: c.int, q: ^_Quic, s: ^Connection) -> c.int {
	if s == nil {
		return 0
	}
	context = q.e.ctx
	st := &s._stream
	st.headers_done = true
	if fin != 0 {
		st.body_eof = true
		st.deadline = {}
	} else {
		st.last_activity = _now()
		st.deadline = _h2_deadline_after(_h2_limit_timeout(_td.s.opts.body_limits))
	}
	if s.res._state == .None {
		clen, has_clen, clen_ok := get_content_length_header(&s.req)
		if st.body_eof || !clen_ok || (has_clen && clen > 0) || s.res.status != {} {
			_stream_start(s)
		}
	}
	return 0
}

@(private="file")
h3_on_data :: proc "c" (_: quic.H3, id: i64, data: [^]u8, n: c.size_t, q: ^_Quic, s: ^Connection) -> c.int {
	h3_on_consumed(nil, id, n, q, nil)
	if s == nil || n == 0 || s.res._state == .Sent || s.res._state == .Error {
		return 0
	}
	context = q.e.ctx
	st := &s._stream
	budget_update(&s.req.budget, int(n), _since(st.last_activity))
	st.last_activity = _now()
	st.deadline = _h2_budget_deadline(&s.req.budget)
	if s.req.budget.timeout == 0 {
		if s.res._state == .Handling {
			context.temp_allocator = temp_allocator(s)
			_invalid_request(s, .Request_Timeout)
		} else {
			s.res.status = .Request_Timeout
		}
		return 0
	}
	st.body_total += int(n)
	most := _td.s.opts.body_limits.max_size
	if (most > 0 && st.body_total > most) || !_has_room(s) {
		if s.res._state == .Handling {
			context.temp_allocator = temp_allocator(s)
			_invalid_request(s, .Payload_Too_Large if most > 0 && st.body_total > most else .Service_Unavailable)
		} else {
			s.res.status = .Payload_Too_Large
		}
		return 0
	}
	if _, err := append(&st.body, ..data[:n]); err != nil {
		return quic.H3_ERR_CALLBACK
	}
	if s.res._state == .None && st.headers_done {
		_stream_start(s)
		return 0
	}
	// Start streaming body delivery if the handler is already reading.
	if st.body_started && s.res._state == .Handling {
		context.temp_allocator = temp_allocator(s)
		_stream_body_continue(s)
	}
	return 0
}

@(private="file")
h3_on_consumed :: proc "c" (_: quic.H3, id: i64, n: c.size_t, q: ^_Quic, _: rawptr) -> c.int {
	qng.conn_extend_max_stream_offset(q.conn, id, u64(n))
	qng.conn_extend_max_offset(q.conn, u64(n))
	return 0
}

@(private="file")
h3_on_end :: proc "c" (_: quic.H3, _: i64, q: ^_Quic, s: ^Connection) -> c.int {
	if s == nil {
		return 0
	}
	context = q.e.ctx
	st := &s._stream
	st.headers_done = true
	st.body_eof = true
	if !st.is_begun {
		st.deadline = {}
	}
	if s.res._state == .None {
		_stream_start(s)
	} else if st.body_started && s.res._state == .Handling {
		context.temp_allocator = temp_allocator(s)
		_stream_body_continue(s)
	}
	return 0
}

@(private="file")
h3_on_close :: proc "c" (h: quic.H3, id: i64, code: u64, q: ^_Quic, s: ^Connection) -> c.int {
	if s != nil {
		context = q.e.ctx
		qh3.conn_set_stream_user_data(h, id, nil)
		h3_stream_closed(q, s, code != quic.H3_NO_ERROR)
	}
	return 0
}

@(private="file")
h3_stream_closed :: proc(q: ^_Quic, s: ^Connection, failed: bool) {
	st := &s._stream
	had_left := st.left > 0
	q.queued_bytes = max(0, q.queued_bytes - st.body_consumed)
	_td.held = max(0, _td.held - st.body_consumed)
	st.body_consumed = 0
	st.left = 0
	st.stream_closed = true
	st.ready = false
	st.in_flight = false
	st.deadline = {}
	st.failed = failed || had_left
	if s.res._sends > 0 {
		append(&q.finished, s)
	} else if s.res._state == .None {
		s.res._sends = 1
		s.res._state = .Error
		append(&q.finished, s)
	} else if st.body_started && !s.req.has_consumed_body && s.res._state == .Handling {
		s.res._sends = 1
		s.res._state = .Error
		append(&q.finished, s)
	}
}

@(private)
_h3_stream_released :: proc(s: ^Connection) {
	q := s._stream.q
	if q == nil {
		return
	}
	if s._stream.prev != nil {
		s._stream.prev._stream.next = s._stream.next
	} else {
		q.streams = s._stream.next
	}
	if s._stream.next != nil {
		s._stream.next._stream.prev = s._stream.prev
	}
	s._stream.prev, s._stream.next = nil, nil
	s._stream.q = nil
	q.active_handlers -= 1
	assert(q.active_handlers >= 0)
}

@(private="file")
h3_on_do_stop_sending :: proc "c" (_: quic.H3, id: i64, code: u64, q: ^_Quic, _: rawptr) -> c.int {
	return 0 if qng.conn_shutdown_stream_read(q.conn, 0, id, code) == 0 else quic.H3_ERR_CALLBACK
}

@(private="file")
h3_on_do_reset :: proc "c" (_: quic.H3, id: i64, code: u64, q: ^_Quic, _: rawptr) -> c.int {
	return 0 if qng.conn_shutdown_stream_write(q.conn, 0, id, code) == 0 else quic.H3_ERR_CALLBACK
}

// h3_on_read hands response slices to nghttp3 zero-copy; transaction_arena stays alive until h3_on_close.
@(private="file")
h3_on_read :: proc "c" (_: quic.H3, _: i64, vecs: [^]quic.Vec, count: c.size_t, flags: ^u32, q: ^_Quic, s: ^Connection) -> int {
	if s == nil {
		return quic.H3_ERR_WOULDBLOCK
	}
	context = q.e.ctx
	n := 0
	for &buf in s._stream.bufs {
		if len(buf) > 0 && n < int(count) {
			vecs[n] = {raw_data(buf), len(buf)}
			n += 1
			buf = nil
		}
	}
	s._stream.left = 0
	is_final := _stream_is_final_piece(s)
	if is_final {
		flags^ |= quic.H3_FLAG_EOF
		if !s._stream.body_eof && (s.res.status >= .Bad_Request || headers_has(s.req.headers, .Content_Length) || s._stream.body_total > 0) {
			qng.conn_shutdown_stream_read(q.conn, 0, s._stream.id, quic.H3_NO_ERROR)
		}
	} else {
		if s._stream.in_flight {
			s._stream.in_flight = false
			if !s._stream.ready {
				s._stream.ready = true
				append(&q.ready, s)
			}
		}
		if n == 0 {
			return quic.H3_ERR_WOULDBLOCK
		}
	}
	return n
}

// ---- Server dispatch into HTTP/3

@(private)
_h3_dispatch :: proc(c: ^Connection, bufs: [][]byte, on_sent: Send_Callback) {
	st := &c._stream
	st.on_sent = on_sent
	q := st.q
	if q == nil || st.stream_closed || q.h3 == nil {
		st.failed = true
		nbio.next_tick_poly(c, proc(_: ^nbio.Operation, c: ^Connection) { _stream_over(c) })
		return
	}
	assert(len(bufs) <= len(st.bufs))
	st.bufs = {}
	st.left = 0
	for buf, i in bufs {
		if len(buf) == 0 {
			continue
		}
		// Copy streaming pieces into transaction_arena so callers (like _tls_send_file_piece) can reuse their buffer
		// while nghttp3 holds zero-copy pointers until ACK.
		if !_stream_is_final_piece(c) {
			cloned, aerr := make([]byte, len(buf), transaction_allocator(c))
			if aerr != nil {
				st.failed = true
				nbio.next_tick_poly(c, proc(_: ^nbio.Operation, c: ^Connection) { _stream_over(c) })
				return
			}
			copy(cloned, buf)
			st.bufs[i] = cloned
		} else {
			st.bufs[i] = buf
		}
		st.left += len(buf)
	}
	st.piece_bytes = st.left
	st.in_flight = true
	st.last_activity = _now()
	st.deadline = _h2_budget_deadline(&c.res.budget)
	// Track total response bytes held in memory on this QUIC connection and thread until stream close (body_consumed reused as h3_held).
	q.queued_bytes += st.left
	st.body_consumed += st.left
	_td.held += st.left

	is_first := !st.is_begun
	st.is_begun = true
	is_empty := st.left == 0 && (c.res._content_length == 1 || !wants_body(&c.ctx) || !_response_allows_body(c))
	if is_first {
		reader := quic.H3_Data_Reader{rawptr(h3_on_read)}
		if rv := qh3.conn_submit_response(q.h3, st.id, raw_data(st.names), len(st.names), nil if is_empty else &reader); rv != 0 {
			h3_broken(q, rv)
			q.is_over = true
		} else if is_empty && !st.body_eof && (c.res.status >= .Bad_Request || headers_has(c.req.headers, .Content_Length) || st.body_total > 0) {
			qng.conn_shutdown_stream_read(q.conn, 0, st.id, quic.H3_NO_ERROR)
		}
	} else {
		qh3.conn_resume_stream(q.h3, st.id)
	}
	h3_schedule(q)
}

@(private)
_h3_finish_response :: proc(c: ^Connection) {
	st := &c._stream
	q := st.q
	if q == nil || st.stream_closed || q.h3 == nil {
		c.res._state = .Error
		return
	}
	c.res._sends = 1
	st.on_sent = nil
	st.bufs = {}
	st.left = 0
	st.piece_bytes = 0
	st.in_flight = true
	qh3.conn_resume_stream(q.h3, st.id)
	h3_schedule(q)
}

@(private="file")
h3_schedule :: proc(q: ^_Quic) {
	e := q.e
	h3_touch(e, q)
	if !e.is_busy && e.later == nil {
		e.later = nbio.next_tick_poly(e, proc(_: ^nbio.Operation, e: ^_H3) {
			e.later = nil
			e.now = quic.now()
			h3_round(e)
		})
	}
}
