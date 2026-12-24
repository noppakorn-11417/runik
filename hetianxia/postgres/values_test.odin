package postgres

// A value whose length does not fit its type is refused, and nothing is read past its end. The server
// never sends such a value; a mistake of ours in a type, or a server that is not Postgres, could.

import "core:testing"

@(test)
values_of_the_wrong_length :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	n: i64
	f: f64
	b: bool
	short := []byte{0, 0, 1}
	testing.expect(t, decode(short, INT8, type_info_of(i64), &n) != "", "a bigint of 3 bytes was read")
	testing.expect(t, decode(short, INT4, type_info_of(i64), &n) != "", "an integer of 3 bytes was read")
	testing.expect(t, decode({0, 0, 0, 0, 0, 0, 0, 0, 1}, INT8, type_info_of(i64), &n) != "", "a bigint of 9 bytes was read")
	testing.expect(t, decode(short, FLOAT8, type_info_of(f64), &f) != "", "a double of 3 bytes was read")
	testing.expect(t, decode(nil, BOOL, type_info_of(bool), &b) != "", "a boolean of no bytes was read")
	testing.expect(t, decode(short, TIMESTAMPTZ, type_info_of(i64), &n) != "", "a time of 3 bytes was read")

	// And what is right is still read.
	testing.expect_value(t, decode({0, 0, 0, 0, 0, 0, 0, 42}, INT8, type_info_of(i64), &n), "")
	testing.expect_value(t, n, 42)
}
