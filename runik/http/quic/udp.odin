package quic

import "core:mem"
import "core:net"
import "core:os"
import "core:strconv"
import "core:sync"
import "core:time"

// Datagrams in batches. `receive` takes in what the socket has, and `send` gives away what `add` has collected.

// Sockaddr is the address as the kernel writes it, which is also what ngtcp2 compares.
Sockaddr :: struct #align (8) {
	data: [28]u8,
	len:  u32,
}

// Local_Addr records the destination local IP of an incoming UDP datagram (via IP_PKTINFO / IPV6_PKTINFO)
// so replies on multi-homed hosts leave from the exact address the client sent to.
Local_Addr :: struct {
	family:  u8, // 0 = unset, 4 = IPv4, 6 = IPv6
	ifindex: u32,
	addr:    [16]u8, // IPv4 in [0:4], IPv6 in [0:16]
}

// local_sockaddr builds a Sockaddr using `base`'s port/family and `local`'s IP address when present.
local_sockaddr :: proc(base: Sockaddr, local: Local_Addr) -> (out: Sockaddr) {
	out = base
	l := local
	if l.family == 4 && out.len >= 8 {
		copy(out.data[4:8], l.addr[:4])
	} else if l.family == 6 && out.len >= 24 {
		copy(out.data[8:24], l.addr[:16])
	}
	return
}

// How a socket is used. The environment can change it, to see what each of them brings: UDP_IN and UDP_OUT are the
// datagrams or trains in one call, UDP_GRO and UDP_GSO say whether the kernel puts them together and takes them apart.
Mode :: struct {
	most_in, most_out: int,
	gro, gso:          bool,
}

MOST       :: 64
TRAIN      :: 64 * mem.Kilobyte - 1
DATAGRAM   :: 2 * mem.Kilobyte // more than `max_udp_payload_size` lets a client send
OUT_BUFFER :: 512 * mem.Kilobyte

Receiver :: struct {
	mode:    Mode,
	size:    int, // bytes for each
	buf:     []u8,
	from:    [MOST]Sockaddr,
	local:   [MOST]Local_Addr,
	len:     [MOST]int,
	segment: [MOST]int, // the length of each datagram in a train, but the last may be shorter
	system:  System_In,
	calls, datagrams: int,
}

Out :: struct {
	to:      Sockaddr,
	local:   Local_Addr,
	at, len: int,
	segment: int,
	is_full: bool, // the last one was shorter
}

Sender :: struct {
	mode:   Mode,
	buf:    []u8,
	used:   int,
	outs:   [MOST + 1]Out,
	count:  int,
	sent:   int, // of outs, when the kernel took only some
	system: System_Out,
	calls, datagrams: int,
}

mode_from_environment :: proc() -> (m: Mode) {
	number :: proc(name: string, otherwise: int) -> int {
		text, found := os.lookup_env(name, context.temp_allocator)
		if !found {
			return otherwise
		}
		return strconv.parse_int(text) or_else otherwise
	}
	m.most_in = clamp(number("UDP_IN", 32), 1, MOST)
	m.most_out = clamp(number("UDP_OUT", 32), 1, MOST)
	m.gro = number("UDP_GRO", 1) != 0 && CAN_BATCH
	m.gso = number("UDP_GSO", 1) != 0 && CAN_BATCH
	return
}

receiver_init :: proc(r: ^Receiver, mode: Mode, socket: net.UDP_Socket, allocator := context.allocator) -> bool {
	r.mode = mode
	if r.mode.gro && !allow_gro(socket) {
		r.mode.gro = false
	}
	r.size = TRAIN + 1 if r.mode.gro else DATAGRAM
	buf, err := make([]u8, r.size * r.mode.most_in, allocator)
	r.buf = buf
	return err == nil
}

// allow_trains is for more sockets that share a receiver.
allow_trains :: proc(socket: net.UDP_Socket, mode: Mode) {
	if mode.gro {
		allow_gro(socket)
	}
}

sender_init :: proc(s: ^Sender, mode: Mode, allocator := context.allocator) -> bool {
	s.mode = mode
	buf, err := make([]u8, OUT_BUFFER, allocator)
	s.buf = buf
	return err == nil
}

// room gives the place for the next packet to `to`, or nothing when `send` has to come first.
room :: proc(s: ^Sender, to: ^Sockaddr, most: int, local: Local_Addr = {}) -> []u8 {
	if s.used + most > len(s.buf) || s.count >= s.mode.most_out && !fits(s, to, most, local) {
		return nil
	}
	return s.buf[s.used:][:most]
}

// add takes the `n` bytes that were written to `room`. Packets to one client that have the same length go as a train.
add :: proc(s: ^Sender, to: ^Sockaddr, n: int, local: Local_Addr = {}) {
	if fits(s, to, n, local) && n <= s.outs[s.count - 1].segment {
		out := &s.outs[s.count - 1]
		out.len += n
		out.is_full = n < out.segment
	} else {
		s.outs[s.count] = {to = to^, local = local, at = s.used, len = n, segment = n}
		s.count += 1
	}
	s.used += n
}

@(private="file")
fits :: proc(s: ^Sender, to: ^Sockaddr, n: int, local: Local_Addr) -> bool {
	if !s.mode.gso || s.count == 0 {
		return false
	}
	out := &s.outs[s.count - 1]
	return !out.is_full && out.len + n <= TRAIN - 28 && out.len < 64 * out.segment && out.to == to^ && out.local == local
}

@(private="file")
last_now: u64

// now returns a strictly non-decreasing monotonic timestamp in nanoseconds (ngtcp2 aborts if time goes backwards).
now :: proc "contextless" () -> u64 {
	raw := u64(max(0, time.tick_now()._nsec))
	for {
		prev := sync.atomic_load_explicit(&last_now, .Relaxed)
		if raw <= prev {
			return prev
		}
		if _, ok := sync.atomic_compare_exchange_weak_explicit(&last_now, prev, raw, .Relaxed, .Relaxed); ok {
			return raw
		}
	}
}
