package quic

import "core:testing"

@(test)
control_streams :: proc(t: ^testing.T) {
	Case :: struct {
		name, bytes: string,
		code:        u64,
	}
	cases := [?]Case {
		{"nothing", "", 0},
		{"settings", "\x04\x04\x01\x10\x07\x14", 0},
		{"empty settings, then an unknown frame, then a GOAWAY", "\x04\x00\x21\x03abc\x07\x01\x00", 0},
		{"a setting twice", "\x04\x06\x40\x40\x00\x40\x40\x00", H3_SETTINGS_ERROR},
		{"a setting twice with another value", "\x04\x04\x06\x10\x06\x11", H3_SETTINGS_ERROR},
		{"the same number as id and as value", "\x04\x04\x01\x07\x07\x01", 0},
		{"a setting without a value", "\x04\x01\x06", H3_FRAME_ERROR},
		{"a setting that is cut", "\x04\x02\x06\x80", H3_FRAME_ERROR},
		{"CANCEL_PUSH", "\x04\x00\x03\x01\x00", H3_ID_ERROR},
		{"CANCEL_PUSH without an id", "\x04\x00\x03\x00", H3_FRAME_ERROR},
		{"MAX_PUSH_ID goes up and stays", "\x04\x00\x0d\x01\x05\x0d\x01\x05\x0d\x01\x06", 0},
		{"MAX_PUSH_ID goes down", "\x04\x00\x0d\x01\x05\x0d\x01\x03", H3_ID_ERROR},
		{"MAX_PUSH_ID of 0 goes nowhere", "\x04\x00\x0d\x01\x00\x0d\x01\x00", 0},
		{"MAX_PUSH_ID with a byte behind it", "\x04\x00\x0d\x02\x05\x00", H3_FRAME_ERROR},
		{"GOAWAY of a gigabyte", "\x04\x00\x07\xc0\x00\x00\x00\x40\x00\x00\x00", H3_EXCESSIVE_LOAD},
		{"a long unknown frame", "\x04\x00\x21\xc0\x00\x00\x00\x40\x00\x00\x00abc", 0},
		{"left to nghttp3: no settings first", "\x03\x01\x00", 0},
		{"left to nghttp3: settings again", "\x04\x00\x04\x04\x01\x10\x01\x10", 0},
	}
	for c in cases {
		whole: Control_Stream
		testing.expectf(t, control_read(&whole, transmute([]u8)c.bytes) == c.code, "%s, at once", c.name)
		// The answer does not depend on how the bytes are cut
		for size in 1 ..= 3 {
			k: Control_Stream
			code: u64
			for rest := transmute([]u8)c.bytes; len(rest) > 0 && code == 0; rest = rest[min(size, len(rest)):] {
				code = control_read(&k, rest[:min(size, len(rest))])
			}
			testing.expectf(t, code == c.code, "%s, %d bytes at a time: %x", c.name, size, code)
		}
	}
}
