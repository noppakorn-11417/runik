package ws

import "base:intrinsics"
import "core:simd"

// Where a text stands after its last byte: `UTF8_ACCEPT` between two characters, `UTF8_REJECT` when it is no
// UTF-8, and something else in the middle of a character. It fits in a byte, and goes from one piece of a message
// to the next.
UTF8_ACCEPT :: 0
UTF8_REJECT :: 12

// Copyright (c) 2008-2010 Bjoern Hoehrmann <bjoern@hoehrmann.de>
// See http://bjoern.hoehrmann.de/utf-8/decoder/dfa/ for details, and utf8.LICENSE. The first 256 entries give the class
// of a byte, the other 108 the state that comes after a state and a class.
@(rodata)
UTF8_DFA := [364]u8 {
	0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0, 0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,
	0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0, 0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,
	0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0, 0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,
	0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0, 0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,
	1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1, 9,9,9,9,9,9,9,9,9,9,9,9,9,9,9,9,
	7,7,7,7,7,7,7,7,7,7,7,7,7,7,7,7, 7,7,7,7,7,7,7,7,7,7,7,7,7,7,7,7,
	8,8,2,2,2,2,2,2,2,2,2,2,2,2,2,2, 2,2,2,2,2,2,2,2,2,2,2,2,2,2,2,2,
	10,3,3,3,3,3,3,3,3,3,3,3,3,4,3,3, 11,6,6,6,5,8,8,8,8,8,8,8,8,8,8,8,

	0,12,24,36,60,96,84,12,12,12,48,72, 12,12,12,12,12,12,12,12,12,12,12,12,
	12,0,12,12,12,12,12,0,12,0,12,12, 12,24,12,12,12,12,12,24,12,24,12,12,
	12,12,12,12,12,12,12,24,12,12,12,12, 12,24,12,12,12,12,12,12,12,24,12,12,
	12,12,12,12,12,12,12,36,12,36,12,12, 12,36,12,12,12,12,12,36,12,36,12,12,
	12,36,12,12,12,12,12,12,12,12,12,12,
}

// Sixteen bytes at a time for every text, not only for ASCII: "Validating UTF-8 In Less Than One Instruction Per Byte",
// John Keiser and Daniel Lemire, 2020. Three table lookups with the high and the low half of a byte and the high half
// of the next one name every pair that cannot stand together.
utf8_validate :: proc "contextless" (state: u8, data: []u8) -> u8 {
	V :: #simd[16]u8

	TOO_SHORT      :: 1 << 0 // a character ends too early
	TOO_LONG       :: 1 << 1 // it goes on after its end
	OVERLONG_3     :: 1 << 2
	TOO_LARGE      :: 1 << 3 // above U+10FFFF
	SURROGATE      :: 1 << 4
	OVERLONG_2     :: 1 << 5
	TOO_LARGE_1000 :: 1 << 6
	OVERLONG_4     :: 1 << 6
	TWO_CONTS      :: 1 << 7 // right only as the third or fourth byte of a character
	CARRY          :: TOO_SHORT | TOO_LONG | TWO_CONTS

	first_high := V{
		TOO_LONG, TOO_LONG, TOO_LONG, TOO_LONG, TOO_LONG, TOO_LONG, TOO_LONG, TOO_LONG,
		TWO_CONTS, TWO_CONTS, TWO_CONTS, TWO_CONTS,
		TOO_SHORT | OVERLONG_2,
		TOO_SHORT,
		TOO_SHORT | OVERLONG_3 | SURROGATE,
		TOO_SHORT | TOO_LARGE | TOO_LARGE_1000 | OVERLONG_4,
	}
	first_low := V{
		CARRY | OVERLONG_3 | OVERLONG_2 | OVERLONG_4,
		CARRY | OVERLONG_2,
		CARRY,
		CARRY,
		CARRY | TOO_LARGE,
		CARRY | TOO_LARGE | TOO_LARGE_1000,
		CARRY | TOO_LARGE | TOO_LARGE_1000,
		CARRY | TOO_LARGE | TOO_LARGE_1000,
		CARRY | TOO_LARGE | TOO_LARGE_1000,
		CARRY | TOO_LARGE | TOO_LARGE_1000,
		CARRY | TOO_LARGE | TOO_LARGE_1000,
		CARRY | TOO_LARGE | TOO_LARGE_1000,
		CARRY | TOO_LARGE | TOO_LARGE_1000,
		CARRY | TOO_LARGE | TOO_LARGE_1000 | SURROGATE,
		CARRY | TOO_LARGE | TOO_LARGE_1000,
		CARRY | TOO_LARGE | TOO_LARGE_1000,
	}
	second_high := V{
		TOO_SHORT, TOO_SHORT, TOO_SHORT, TOO_SHORT, TOO_SHORT, TOO_SHORT, TOO_SHORT, TOO_SHORT,
		TOO_LONG | OVERLONG_2 | TWO_CONTS | OVERLONG_3 | TOO_LARGE_1000 | OVERLONG_4,
		TOO_LONG | OVERLONG_2 | TWO_CONTS | OVERLONG_3 | TOO_LARGE,
		TOO_LONG | OVERLONG_2 | TWO_CONTS | SURROGATE | TOO_LARGE,
		TOO_LONG | OVERLONG_2 | TWO_CONTS | SURROGATE | TOO_LARGE,
		TOO_SHORT, TOO_SHORT, TOO_SHORT, TOO_SHORT,
	}

	check :: #force_inline proc "contextless" (prev, cur, first_high, first_low, second_high: V) -> V {
		before1 := simd.shuffle(prev, cur, 15, 16, 17, 18, 19, 20, 21, 22, 23, 24, 25, 26, 27, 28, 29, 30)
		before2 := simd.shuffle(prev, cur, 14, 15, 16, 17, 18, 19, 20, 21, 22, 23, 24, 25, 26, 27, 28, 29)
		before3 := simd.shuffle(prev, cur, 13, 14, 15, 16, 17, 18, 19, 20, 21, 22, 23, 24, 25, 26, 27, 28)
		special := simd.runtime_swizzle(first_high, simd.shr(before1, V(4)))
		special &= simd.runtime_swizzle(first_low, before1 & V(0x0F))
		special &= simd.runtime_swizzle(second_high, simd.shr(cur, V(4)))
		third  := simd.saturating_sub(before2, V(0xE0 - 0x80))
		fourth := simd.saturating_sub(before3, V(0xF0 - 0x80))
		return ((third | fourth) & V(0x80)) ~ special
	}

	p := raw_data(data)
	n := len(data)
	i := 0
	s := uint(state)

	// The character that the piece before has begun.
	#no_bounds_check for i < n && s != UTF8_ACCEPT {
		if s == UTF8_REJECT {
			return UTF8_REJECT
		}
		s = uint(UTF8_DFA[256 + s + uint(UTF8_DFA[p[i]])])
		i += 1
	}

	if i + 16 <= n {
		prev, wrong: V
		open := false // whether the last character of `prev` may go on
		for ; i + 64 <= n; i += 64 {
			a := intrinsics.unaligned_load((^V)(p[i:]))
			b := intrinsics.unaligned_load((^V)(p[i + 16:]))
			c := intrinsics.unaligned_load((^V)(p[i + 32:]))
			d := intrinsics.unaligned_load((^V)(p[i + 48:]))
			if !open && simd.reduce_max(a | b | c | d) < 0x80 {
				prev = d
				continue
			}
			wrong |= check(prev, a, first_high, first_low, second_high)
			wrong |= check(a, b, first_high, first_low, second_high)
			wrong |= check(b, c, first_high, first_low, second_high)
			wrong |= check(c, d, first_high, first_low, second_high)
			if simd.reduce_max(wrong) != 0 {
				return UTF8_REJECT
			}
			prev = d
			open = simd.extract(d, 15) >= 0xC0 || simd.extract(d, 14) >= 0xE0 || simd.extract(d, 13) >= 0xF0
		}
		for ; i + 16 <= n; i += 16 {
			a := intrinsics.unaligned_load((^V)(p[i:]))
			wrong |= check(prev, a, first_high, first_low, second_high)
			prev = a
		}
		if simd.reduce_max(wrong) != 0 {
			return UTF8_REJECT
		}
		// The last character may go on behind the blocks. Take it again, byte by byte.
		switch {
		case simd.extract(prev, 15) >= 0xC0: i -= 1
		case simd.extract(prev, 14) >= 0xE0: i -= 2
		case simd.extract(prev, 13) >= 0xF0: i -= 3
		}
	}

	#no_bounds_check {
		if i + 8 <= n && intrinsics.unaligned_load((^u64)(p[i:])) & 0x8080_8080_8080_8080 == 0 {
			i += 8
		}
		for ; i < n; i += 1 {
			s = uint(UTF8_DFA[256 + s + uint(UTF8_DFA[p[i]])])
		}
	}
	return u8(s)
}
