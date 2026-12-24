package sqlite

// `order by name collate th` puts names in the order of Thai, as ICU does, which is what Postgres uses.
//
//	first     the letters, where a vowel that is written before its consonant (เ แ โ ใ ไ) comes after it, as it
//	          is said
//	then      the tone marks and the like (ๆ ็ ่ ้ ๊ ๋ ์ ํ ๎, and ฯ), which count only when the letters are the same
//	at last   the text as it is
//
// It is called for every two names that a sort compares, so it allocates nothing.

import "core:c"
import "core:unicode/utf8"

th_compare :: proc "c" (user: rawptr, a_len: c.int, a: rawptr, b_len: c.int, b: rawptr) -> c.int {
	x := string(([^]u8)(a)[:a_len])
	y := string(([^]u8)(b)[:b_len])
	if d := compare_letters(x, y); d != 0 {
		return d
	}
	if d := compare_marks(x, y); d != 0 {
		return d
	}
	return compare_runes(x, y)
}

@(private = "file")
is_leading_vowel :: proc "contextless" (r: rune) -> bool {
	return r >= 0x0E40 && r <= 0x0E44
}

@(private = "file")
is_consonant :: proc "contextless" (r: rune) -> bool {
	return r >= 0x0E01 && r <= 0x0E2E
}

// mark is the weight of a mark, and 0 for a letter.
@(private = "file")
mark :: proc "contextless" (r: rune) -> rune {
	switch {
	case r == 0x0E46:
		return 1 // ๆ first
	case r >= 0x0E47 && r <= 0x0E4E:
		return r - 0x0E45 // then ็ ่ ้ ๊ ๋ ์ ํ ๎ in the order of Unicode
	case r == 0x0E2F:
		return 16 // ฯ counts as a mark
	}
	return 0
}

// Letters gives the letters of a text one by one, with a leading vowel after its consonant.
@(private = "file")
Letters :: struct {
	rest:    string,
	pending: rune, // a leading vowel that comes next, or 0
}

@(private = "file")
next_letter :: proc "contextless" (l: ^Letters) -> (r: rune, ok: bool) {
	if l.pending != 0 {
		r, l.pending = l.pending, 0
		return r, true
	}
	for len(l.rest) > 0 {
		size: int
		r, size = utf8.decode_rune_in_string(l.rest)
		l.rest = l.rest[size:]
		if mark(r) != 0 {
			continue
		}
		if is_leading_vowel(r) && len(l.rest) > 0 {
			if next, next_size := utf8.decode_rune_in_string(l.rest); is_consonant(next) {
				l.rest = l.rest[next_size:]
				l.pending = r
				return next, true
			}
		}
		return r, true
	}
	return 0, false
}


@(private = "file")
compare_letters :: proc "contextless" (x, y: string) -> c.int {
	a, b := Letters{rest = x}, Letters{rest = y}
	for {
		r, has_r := next_letter(&a)
		s, has_s := next_letter(&b)
		switch {
		case !has_r && !has_s:
			return 0
		case !has_r:
			return -1
		case !has_s:
			return 1
		case r != s:
			return -1 if r < s else 1
		}
	}
}

// compare_marks compares the weight of every character, 0 for a letter, in the order of the text.
@(private = "file")
compare_marks :: proc "contextless" (x, y: string) -> c.int {
	x, y := x, y
	for {
		switch {
		case len(x) == 0 && len(y) == 0:
			return 0
		case len(x) == 0:
			return -1
		case len(y) == 0:
			return 1
		}
		r, r_size := utf8.decode_rune_in_string(x)
		s, s_size := utf8.decode_rune_in_string(y)
		x, y = x[r_size:], y[s_size:]
		if mark(r) != mark(s) {
			return -1 if mark(r) < mark(s) else 1
		}
	}
}

@(private = "file")
compare_runes :: proc "contextless" (x, y: string) -> c.int {
	x, y := x, y
	for len(x) > 0 && len(y) > 0 {
		r, r_size := utf8.decode_rune_in_string(x)
		s, s_size := utf8.decode_rune_in_string(y)
		if r != s {
			return -1 if r < s else 1
		}
		x, y = x[r_size:], y[s_size:]
	}
	return -1 if len(x) < len(y) else 1 if len(x) > len(y) else 0
}
