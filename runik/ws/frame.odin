// Package ws reads and writes the frames of RFC 6455. It does no I/O and allocates nothing: the caller receives
// into a buffer of its own, and `next` says what is in it.
package ws

import "base:intrinsics"

Opcode :: enum u8 {
	Continuation = 0x0,
	Text         = 0x1,
	Binary       = 0x2,
	Close        = 0x8,
	Ping         = 0x9,
	Pong         = 0xA,
}

NORMAL         :: 1000
GOING_AWAY     :: 1001
PROTOCOL_ERROR :: 1002
INVALID_DATA   :: 1007
POLICY         :: 1008
TOO_BIG        :: 1009

Event_Kind :: enum u8 {
	More,    // nothing is complete: receive more
	Message,
	Ping,
	Pong,
	Close,   // answer it. What comes behind it is thrown away
	Failed,  // the other side broke the protocol. Close with `code`
}

Event :: struct {
	// Lies in the buffer: the one of a message until the buffer is moved or received into again, the one of a ping, pong
	// or close only until the next call of `next`, because later fragments move over it.
	payload: []u8,
	kind:    Event_Kind,
	opcode:  Opcode, // of a message, .Text or .Binary
	code:    u16,    // the one that came with a .Close, 0 for none
}

// Everything that has to be known between two receives. The buffer looks like this:
//
//	| done | the message so far | headers and control frames that are done | not read yet | free |
//	       msg_start            msg_end                                    head           tail   cap
Decoder :: struct {
	buf:       [^]u8,
	cap:       u32,
	head:      u32,
	tail:      u32,
	msg_start: u32,
	msg_end:   u32,
	left:      u32,    // how much of the payload of this frame is still to come
	key:       u32,    // turned to the next byte of the payload
	utf8:      u8,     // where the text of the message so far stands
	message:   Opcode, // .Continuation when no message has begun
	flags:     bit_set[Flag; u8],
}

Flag :: enum u8 {
	Client,     // the other side is a server, which does not mask
	In_Payload, // of a data frame
	Fin,
	Failed,
	Closed,
}

next :: proc "contextless" (d: ^Decoder, max_message: u32) -> Event #no_bounds_check {
	fail :: #force_inline proc "contextless" (d: ^Decoder, code: u16) -> Event {
		d.flags += {.Failed}
		d.left = u32(code)
		return {kind = .Failed, code = code}
	}

	if .Failed in d.flags {
		return {kind = .Failed, code = u16(d.left)}
	}

	if .Closed in d.flags {
		d.head = d.tail
		return {}
	}

	// `int(...)` around the indexes: `p[i:]` of a multi-pointer takes a u32 from 2^31 on for a negative number
	// (dev-2026-12, Odin issue 5746).
	for {
		if .In_Payload in d.flags {
			n := min(d.left, d.tail - d.head)
			if n > 0 {
				// The payload of a later fragment moves next to the one before it on the way.
				dst := d.buf[int(d.msg_end):]
				if .Client not_in d.flags {
					d.key = unmask(dst, d.buf[int(d.head):], int(n), d.key)
				} else if d.msg_end != d.head {
					intrinsics.mem_copy(dst, d.buf[int(d.head):], int(n))
				}
				d.head += n
				d.msg_end += n
				d.left -= n
				if d.message == .Text {
					d.utf8 = utf8_validate(d.utf8, dst[:n])
					if d.utf8 == UTF8_REJECT {
						return fail(d, INVALID_DATA)
					}
				}
			}
			if d.left > 0 {
				return {}
			}
			d.flags -= {.In_Payload}
			if .Fin in d.flags {
				if d.message == .Text && d.utf8 != UTF8_ACCEPT {
					return fail(d, INVALID_DATA)
				}
				event := Event{kind = .Message, opcode = d.message, payload = d.buf[d.msg_start:d.msg_end]}
				d.message = .Continuation
				return event
			}
		}

		have := d.tail - d.head
		if have < 2 {
			return {}
		}
		p := d.buf[int(d.head):]
		first, second := p[0], p[1]
		opcode := first & 0x0F
		fin := first & 0x80 != 0
		masked := second & 0x80 != 0
		length := u64(second & 0x7F)
		if first & 0x70 != 0 || masked == (.Client in d.flags) {
			return fail(d, PROTOCOL_ERROR)
		}

		size: u32 = 6 if masked else 2 // of the header
		if opcode >= 8 {
			if opcode > 0xA || !fin || length > 125 {
				return fail(d, PROTOCOL_ERROR)
			}
			total := size + u32(length)
			if have < total {
				return {}
			}
			payload := p[size:total]
			if masked {
				unmask(raw_data(payload), raw_data(payload), len(payload), intrinsics.unaligned_load((^u32)(p[2:])))
			}
			d.head += total
			switch opcode {
			case 0x9: return {kind = .Ping, payload = payload}
			case 0xA: return {kind = .Pong, payload = payload}
			}
			if length == 0 {
				d.flags += {.Closed}
				return {kind = .Close}
			}
			if length == 1 {
				return fail(d, PROTOCOL_ERROR)
			}
			code := u16(payload[0]) << 8 | u16(payload[1])
			if !valid_close_code(code) {
				return fail(d, PROTOCOL_ERROR)
			}
			if utf8_validate(UTF8_ACCEPT, payload[2:]) != UTF8_ACCEPT {
				return fail(d, INVALID_DATA)
			}
			d.flags += {.Closed}
			return {kind = .Close, code = code, payload = payload[2:]}
		}

		// A continuation needs a message that has begun, and a new message needs the one before to be complete.
		if opcode > 0x2 || (opcode == 0) == (d.message == .Continuation) {
			return fail(d, PROTOCOL_ERROR)
		}
		switch length {
		case 126:
			size += 2
			if have < size {
				return {}
			}
			length = u64(p[2]) << 8 | u64(p[3])
			if length < 126 {
				return fail(d, PROTOCOL_ERROR)
			}
		case 127:
			size += 8
			if have < size {
				return {}
			}
			length = intrinsics.byte_swap(intrinsics.unaligned_load((^u64)(p[2:])))
			if length <= 0xFFFF || length >> 63 != 0 {
				return fail(d, PROTOCOL_ERROR)
			}
		case:
			if have < size {
				return {}
			}
		}
		so_far := d.msg_end - d.msg_start if opcode == 0 else 0
		if length > u64(max_message - min(max_message, so_far)) {
			return fail(d, TOO_BIG)
		}

		if masked {
			d.key = intrinsics.unaligned_load((^u32)(p[size - 4:]))
		}
		d.head += size
		d.left = u32(length)
		d.flags += {.In_Payload}
		if fin {
			d.flags += {.Fin}
		} else {
			d.flags -= {.Fin}
		}
		if opcode != 0 {
			d.message = Opcode(opcode)
			d.msg_start = d.head
			d.msg_end = d.head
			d.utf8 = UTF8_ACCEPT
		}
	}
}

valid_close_code :: proc "contextless" (code: u16) -> bool {
	switch code {
	case 1000 ..= 1003, 1007 ..= 1014, 3000 ..= 4999: return true
	}
	return false
}

// Whether the buffer holds nothing that is still needed.
drained :: proc "contextless" (d: ^Decoder) -> bool {
	return d.head == d.tail && d.message == .Continuation
}

// How big a buffer has to be to hold the message so far, the rest of this frame, and a control frame after it.
wanted :: proc "contextless" (d: ^Decoder) -> u64 {
	message := u64(d.msg_end - d.msg_start) if d.message != .Continuation else 0
	left := u64(d.left) if .In_Payload in d.flags else 0
	return HEADROOM + message + u64(d.tail - d.head) + left + 14 + 125
}

// Is left free in front of a message that was moved, so that it can be sent back from where it lies.
HEADROOM :: 16

// Moves what is still needed to the front of `dst`, which is the buffer itself or another one. It has to fit. The
// headroom is there when `cap` is at least what is `wanted`.
move_to :: proc "contextless" (d: ^Decoder, dst: [^]u8, cap: u32) {
	from := u32(HEADROOM) if wanted(d) <= u64(cap) else 0
	message := d.msg_end - d.msg_start if d.message != .Continuation else 0
	unread := d.tail - d.head
	to := from + message
	// When the unread bytes move up they go first, or the message would overwrite them.
	if uintptr(dst) + uintptr(to) > uintptr(d.buf) + uintptr(d.head) {
		intrinsics.mem_copy(dst[int(to):], d.buf[int(d.head):], int(unread))
		intrinsics.mem_copy(dst[int(from):], d.buf[int(d.msg_start):], int(message))
	} else {
		intrinsics.mem_copy(dst[int(from):], d.buf[int(d.msg_start):], int(message))
		intrinsics.mem_copy(dst[int(to):], d.buf[int(d.head):], int(unread))
	}
	d.buf = dst
	d.cap = cap
	d.msg_start = from
	d.msg_end = to
	d.head = to
	d.tail = to + unread
}

MAX_HEADER :: 10 // of a server. The key of a client takes four more

header_size :: proc "contextless" (n: int) -> int {
	return 2 if n < 126 else 4 if n <= 0xFFFF else 10
}

// Writes the header of a frame that is not masked, and says how long it is.
put_header :: proc "contextless" (dst: [^]u8, opcode: Opcode, n: int, fin := true) -> int {
	dst[0] = u8(opcode) | (0x80 if fin else 0)
	switch {
	case n < 126:
		dst[1] = u8(n)
		return 2
	case n <= 0xFFFF:
		dst[1] = 126
		intrinsics.unaligned_store((^u16)(dst[2:]), intrinsics.byte_swap(u16(n)))
		return 4
	}
	dst[1] = 127
	intrinsics.unaligned_store((^u64)(dst[2:]), intrinsics.byte_swap(u64(n)))
	return 10
}
