package http_server

// The hook for the fuzzer: feeds one connection with bytes, on the thread that calls, without a listener. build.sh puts it
// into a copy of runik/http.

import "core:container/xar"
import "core:nbio"
import "core:sys/posix"

foreign import fuzz_libc "system:c"
@(private = "file")
foreign fuzz_libc {
	socketpair :: proc "c" (domain, type, protocol: i32, sv: [^]i32) -> i32 ---
	read :: proc "c" (fd: i32, p: rawptr, n: uint) -> int ---
	write :: proc "c" (fd: i32, p: rawptr, n: uint) -> int ---
	close :: proc "c" (fd: i32) -> i32 ---
	@(link_name="shutdown") shutdown_fd :: proc "c" (fd: i32, how: i32) -> i32 ---
}

fuzz_open :: proc(s: ^Server) {
	s.allocator = context.allocator
	_options_apply_defaults(&s.opts)
	if nbio.acquire_thread_event_loop() != nil {
		panic("no event loop")
	}
	s.threads = make([]Thread, 1, s.allocator)
	t := &s.threads[0]
	xar.init(&t.connections, s.allocator)
	t.s, t.id = s, 1
	t.event_loop = nbio.current_thread_event_loop()
	_td = t
	date_write(t.date[:], nbio.now())
}

Fuzz_End :: enum {
	Closed, // the server ended the connection after the client had no more to say
	Waits, // it still holds the connection
	Leaks, // it holds it even after the client is gone
}

// fuzz_one is a client that sends `data` in pieces, and then nothing more.
fuzz_one :: proc(data: []byte, piece: int, out: ^[dynamic]byte) -> (end: Fuzz_End) {
	NON_BLOCKING :: 4 when ODIN_OS == .Darwin else 0x800 // O_NONBLOCK
	pair: [2]i32
	if socketpair(1, 1, 0, raw_data(pair[:])) != 0 {
		panic("no socket pair")
	}
	posix.fcntl(posix.FD(pair[0]), .SETFL, i32(NON_BLOCKING))
	posix.fcntl(posix.FD(pair[1]), .SETFL, i32(NON_BLOCKING))
	t := _td
	c, err := xar.push(&t.connections, Connection{socket = nbio.TCP_Socket(pair[1])})
	if err != nil {
		panic("no memory")
	}
	t.active_connections += 1
	_serve_connection(c)

	written, idle := 0, 0
	is_open, has_ended := true, len(data) == 0
	if has_ended {
		shutdown_fd(pair[0], 1)
	}
	buf: [16384]byte
	for idle < 60 {
		if written < len(data) {
			n := write(pair[0], raw_data(data[written:]), uint(min(piece, len(data) - written)))
			if n > 0 {
				written += n
				idle = 0
			} else if idle > 20 {
				break // the server does not take it any more
			}
		}
		if written == len(data) && !has_ended {
			has_ended = true
			shutdown_fd(pair[0], 1)
		}
		if nbio.tick(timeout = 0) != nil {
			panic("tick")
		}
		free_all(context.temp_allocator)
		idle += 1
		for {
			n := read(pair[0], &buf, len(buf))
			if n > 0 {
				append(out, ..buf[:n])
				idle = 0
				continue
			}
			if n == 0 {
				is_open = false
			}
			break
		}
		if !is_open || t.active_connections == 0 {
			break
		}
	}
	end = .Waits if is_open && t.active_connections > 0 else .Closed
	close(pair[0])
	for i := 0; t.active_connections > 0; i += 1 {
		if i == 200 {
			return .Leaks
		}
		nbio.tick(timeout = 0)
		free_all(context.temp_allocator)
	}
	return
}
