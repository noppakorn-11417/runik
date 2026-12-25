// Feeds bytes from libFuzzer to the codec of WebSockets: all at once and in pieces, which has to give the same.
package fuzz_ws

import ws "fuzz_root:runik/ws"
import "base:runtime"
import "core:fmt"
import "core:unicode/utf8"

MAX_MESSAGE :: 4096 // so that TOO_BIG comes up as well

foreign import libc "system:c"
foreign libc {
	malloc :: proc "c" (size: uint) -> rawptr ---
	free   :: proc "c" (p: rawptr) ---
	memcpy :: proc "c" (a, b: rawptr, n: uint) -> rawptr ---
	memcmp :: proc "c" (a, b: rawptr, n: uint) -> i32 ---
}

@(export)
LLVMFuzzerInitialize :: proc "c" (argc: ^i32, argv: ^^cstring) -> i32 {
	context = runtime.default_context()
	#force_no_inline runtime._startup_runtime()
	return 0
}

// Seen is what came out, as one text of bytes, so that two of them are easy to compare.
Seen :: struct {
	bytes: [dynamic]u8,
}

see :: proc(s: ^Seen, event: ws.Event) {
	append(&s.bytes, u8(event.kind), u8(event.opcode), u8(event.code >> 8), u8(event.code), u8(len(event.payload) >> 8), u8(len(event.payload)))
	append(&s.bytes, ..event.payload)
}

// decode reads a stream in pieces: `seed` 0 is all at once. Every buffer is a block of libc with nothing to spare, so
// AddressSanitizer sees a byte that is read or written outside of it.
decode :: proc(stream: []u8, flags: bit_set[ws.Flag; u8], seed: u32) -> (seen: Seen) {
	d := ws.Decoder {
		flags = flags,
		cap   = 1,
		buf   = ([^]u8)(malloc(1)),
	}
	defer free(d.buf)
	chance := seed
	rest := stream
	for {
		for {
			event := ws.next(&d, MAX_MESSAGE)
			if event.kind == .More {
				break
			}
			see(&seen, event)
			if event.kind == .Message {
				look(event)
			}
			if event.kind == .Failed || event.kind == .Close {
				return
			}
		}
		if len(rest) == 0 {
			return
		}
		piece := len(rest)
		if seed != 0 {
			chance = chance * 1664525 + 1013904223
			piece = 1 + int(chance >> 16) % min(len(rest), 1 + int(chance >> 8 & 63))
		}
		room := u32(ws.wanted(&d)) + u32(piece)
		buf := ([^]u8)(malloc(uint(room)))
		old := d.buf
		ws.move_to(&d, buf, room)
		free(old)
		memcpy(&d.buf[int(d.tail)], raw_data(rest), uint(piece))
		d.tail += u32(piece)
		rest = rest[piece:]
	}
}

// look is for a message that is whole: a text is UTF-8, and a frame of the server around it says the same to a client.
look :: proc(event: ws.Event) {
	if event.opcode == .Text && !utf8.valid_string(string(event.payload)) {
		fmt.eprintfln("this was taken for a text: %x", event.payload)
		runtime.trap()
	}
	size := ws.header_size(len(event.payload))
	frame := ([^]u8)(malloc(uint(size + len(event.payload))))
	defer free(frame)
	if ws.put_header(frame, event.opcode, len(event.payload)) != size {
		fmt.eprintfln("a header of another size for %d bytes", len(event.payload))
		runtime.trap()
	}
	memcpy(&frame[size], raw_data(event.payload), uint(len(event.payload)))
	client := ws.Decoder {
		flags = {.Client},
		buf   = frame,
		cap   = u32(size + len(event.payload)),
		tail  = u32(size + len(event.payload)),
	}
	again := ws.next(&client, MAX_MESSAGE)
	if again.kind != .Message || again.opcode != event.opcode || string(again.payload) != string(event.payload) || !ws.drained(&client) {
		fmt.eprintfln("a client reads %v where %v went out", again, event)
		runtime.trap()
	}
}

// The first byte says who sends, and the four behind it how the rest is cut.
@(export)
LLVMFuzzerTestOneInput :: proc "c" (data: [^]u8, size: uint) -> i32 {
	if size < 5 {
		return 0
	}
	context = runtime.default_context()
	flags: bit_set[ws.Flag; u8] = {.Client} if data[0] & 1 != 0 else {}
	seed := u32(data[1]) | u32(data[2]) << 8 | u32(data[3]) << 16 | u32(data[4]) << 24
	stream := data[5:size]

	whole := decode(stream, flags, 0)
	pieces := decode(stream, flags, seed | 1)
	defer delete(whole.bytes)
	defer delete(pieces.bytes)
	if len(whole.bytes) != len(pieces.bytes) || memcmp(raw_data(whole.bytes), raw_data(pieces.bytes), uint(len(whole.bytes))) != 0 {
		fmt.eprintfln("all at once: %x\nin pieces:   %x", whole.bytes, pieces.bytes)
		runtime.trap()
	}
	key: [28]u8
	ws.accept_key(string(stream[:min(24, len(stream))]), &key)
	return 0
}
