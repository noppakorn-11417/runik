package postgres

// A database far away: a proxy that holds everything it passes on for a while, in both directions. It can also stand still:
// then every connection stays open, a new one is taken, and nothing gets through.

import "core:fmt"
import "core:net"
import "core:strconv"
import "core:strings"
import "core:sync"
import "core:thread"
import "core:time"

Far :: struct {
	listener: net.TCP_Socket,
	server:   net.Endpoint,
	delay:    time.Duration, // in each direction, of the connections from now on. Atomic
	is_still: bool, // atomic
	cuts:     bool, // atomic: the connection breaks in place of the next thing that the server says
}

// far_away starts a proxy for the server of `url`, and gives the address of the database through it.
far_away :: proc(url: string, delay: time.Duration) -> (far: ^Far, far_url: string) {
	context.allocator = heap() // its thread may end after the test, whose memory is free by then
	host_at := strings.index_byte(url, '@') + 1
	port_at := host_at + strings.index_byte(url[host_at:], ':') + 1
	port_end := port_at + strings.index_byte(url[port_at:], '/')
	port, _ := strconv.parse_int(url[port_at:port_end])
	far = new(Far)
	far.server = {net.IP4_Loopback, port}
	far.delay = delay
	far.listener, _ = net.listen_tcp({net.IP4_Loopback, 0})
	bound, _ := net.bound_endpoint(far.listener)
	far_url = fmt.aprintf("%s%d%s", url[:port_at], bound.port, url[port_end:])
	thread.run_with_poly_data(far, proc(far: ^Far) {
		for {
			client, _, err := net.accept_tcp(far.listener)
			if err != nil {
				return
			}
			server, dial_err := net.dial_tcp_from_endpoint(far.server)
			if dial_err != nil {
				net.close(client)
				continue
			}
			for ends in ([][2]net.TCP_Socket{{client, server}, {server, client}}) {
				pipe := new(Pipe)
				pipe^ = {far = far, client = client, from = ends[0], to = ends[1], delay = sync.atomic_load(&far.delay)}
				thread.run_with_poly_data(pipe, read_pipe)
				thread.run_with_poly_data(pipe, write_pipe)
			}
		}
	})
	return
}

stop_far :: proc(far: ^Far) {
	net.close(far.listener)
}

// Pipe is one direction of a connection. What comes in goes out `delay` later, in order.
@(private = "file")
Pipe :: struct {
	far:      ^Far,
	client:   net.TCP_Socket,
	from, to: net.TCP_Socket,
	delay:    time.Duration,
	lock:     sync.Mutex,
	arrived:  sync.Cond,
	chunks:   [dynamic]Chunk,
	is_over:  bool,
}

@(private = "file")
Chunk :: struct {
	due:  time.Tick,
	data: []byte,
}

@(private = "file")
read_pipe :: proc(pipe: ^Pipe) {
	for {
		buffer := make([]byte, 64 * 1024)
		n, err := net.recv_tcp(pipe.from, buffer)
		sync.guard(&pipe.lock)
		if n <= 0 || err != nil {
			pipe.is_over = true
			sync.cond_signal(&pipe.arrived)
			return
		}
		append(&pipe.chunks, Chunk{time.tick_add(time.tick_now(), pipe.delay), buffer[:n]})
		sync.cond_signal(&pipe.arrived)
	}
}

@(private = "file")
write_pipe :: proc(pipe: ^Pipe) {
	for {
		chunk: Chunk
		{
			sync.guard(&pipe.lock)
			for len(pipe.chunks) == 0 && !pipe.is_over {
				sync.cond_wait(&pipe.arrived, &pipe.lock)
			}
			if len(pipe.chunks) == 0 {
				net.close(pipe.to)
				return
			}
			chunk = pipe.chunks[0]
			ordered_remove(&pipe.chunks, 0)
		}
		if wait := time.tick_diff(time.tick_now(), chunk.due); wait > 0 {
			time.sleep(wait)
		}
		if pipe.to == pipe.client && sync.atomic_load(&pipe.far.cuts) {
			net.shutdown(pipe.to, .Both)
			net.shutdown(pipe.from, .Both)
		}
		for sync.atomic_load(&pipe.far.is_still) {
			time.sleep(5 * time.Millisecond)
		}
		net.send_tcp(pipe.to, chunk.data)
		delete(chunk.data)
	}
}
