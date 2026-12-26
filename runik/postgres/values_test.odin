package postgres

// A value whose length does not fit its type is refused, and nothing is read past its end. The server
// never sends such a value; a mistake of ours in a type, or a server that is not Postgres, could.

import runik ".."
import "core:testing"
import "core:time"

// The end of the time of a statement that Postgres gives to the next one is not the fault of the next one: its
// turn starts again. Its own end comes after the patience.
@(test)
a_timeout_that_is_not_mine :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	app := runik.App {
		patience = time.Second,
	}
	turn := runik.Turn {
		app = &app,
	}
	h := Held {
		turn  = &turn,
		sent  = time.tick_now(),
		fault = {state = QUERY_CANCELED, message = "canceling statement due to statement timeout"},
	}
	q: runik.Ask
	testing.expect_value(t, refused(&h, &q), runik.Step.Again)
	h.sent = time.tick_add(time.tick_now(), -2 * time.Second)
	testing.expect_value(t, refused(&h, &q), runik.Step.Refused)
	testing.expect_value(t, q.problem, "it took longer than 1s, and the database stopped it")
}

@(test)
values_of_the_wrong_length :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	n: i64
	f: f64
	b: bool
	list: []string
	numbers: []i64
	short := []byte{0, 0, 1}
	testing.expect(t, decode(short, INT8, type_info_of(i64), &n) != "", "a bigint of 3 bytes was read")
	testing.expect(t, decode(short, INT4, type_info_of(i64), &n) != "", "an integer of 3 bytes was read")
	testing.expect(t, decode({0, 0, 0, 0, 0, 0, 0, 0, 1}, INT8, type_info_of(i64), &n) != "", "a bigint of 9 bytes was read")
	testing.expect(t, decode(short, FLOAT8, type_info_of(f64), &f) != "", "a double of 3 bytes was read")
	testing.expect(t, decode(nil, BOOL, type_info_of(bool), &b) != "", "a boolean of no bytes was read")
	testing.expect(t, decode(short, TIMESTAMPTZ, type_info_of(i64), &n) != "", "a time of 3 bytes was read")

	testing.expect(t, decode({0, 0, 0, 1}, TEXTS, type_info_of([]string), &list) != "", "a list without its header was read")
	// One dimension, no nulls, text, 1000 elements: and nothing after it.
	testing.expect(t, decode({0, 0, 0, 1, 0, 0, 0, 0, 0, 0, 0, 25, 0, 0, 3, 232, 0, 0, 0, 1}, TEXTS, type_info_of([]string), &list) != "", "a list of 1000 texts without them was read")
	// One element of 9 bytes, of which two are there.
	testing.expect(t, decode({0, 0, 0, 1, 0, 0, 0, 0, 0, 0, 0, 25, 0, 0, 0, 1, 0, 0, 0, 1, 0, 0, 0, 9, 'a', 'b'}, TEXTS, type_info_of([]string), &list) != "", "a text longer than its list was read")
	// One element of -5 bytes.
	testing.expect(t, decode({0, 0, 0, 1, 0, 0, 0, 0, 0, 0, 0, 25, 0, 0, 0, 1, 0, 0, 0, 1, 0xFF, 0xFF, 0xFF, 0xFB}, TEXTS, type_info_of([]string), &list) != "", "a text of -5 bytes was read")
	// A bigint of 4 bytes in a list.
	testing.expect(t, decode({0, 0, 0, 1, 0, 0, 0, 0, 0, 0, 0, 20, 0, 0, 0, 1, 0, 0, 0, 1, 0, 0, 0, 4, 0, 0, 0, 7}, INT8S, type_info_of([]i64), &numbers) != "", "a bigint of 4 bytes in a list was read")

	// And what is right is still read.
	testing.expect_value(t, decode({0, 0, 0, 0, 0, 0, 0, 42}, INT8, type_info_of(i64), &n), "")
	testing.expect_value(t, n, 42)
	testing.expect_value(t, decode({0, 0, 0, 1, 0, 0, 0, 0, 0, 0, 0, 25, 0, 0, 0, 2, 0, 0, 0, 1, 0, 0, 0, 1, 'a', 0, 0, 0, 2, 'b', 'c'}, TEXTS, type_info_of([]string), &list), "")
	testing.expect(t, len(list) == 2 && list[0] == "a" && list[1] == "bc", "a list of two texts was not read")
	// A list goes out the way it comes in.
	out, _, problem := encode(&numbers, type_info_of([]i64), INT8S)
	testing.expect_value(t, problem, "")
	testing.expect_value(t, decode(out, INT8S, type_info_of([]i64), &numbers), "")
	numbers = {7, -1}
	out, _, problem = encode(&numbers, type_info_of([]i64), INT8S)
	numbers = nil
	testing.expect_value(t, decode(out, INT8S, type_info_of([]i64), &numbers), "")
	testing.expect(t, len(numbers) == 2 && numbers[0] == 7 && numbers[1] == -1, "a list of two bigints did not come back")

	// One field of many rows is a list too, with a null where nothing is there. A field has no room for that one.
	Row :: struct {
		id:   i64,
		note: Maybe(string),
	}
	rows := []Row{{1, "a"}, {2, nil}, {3, ""}}
	column := Column{type_info_of(Maybe(string)), &rows[0].note, size_of(Row), len(rows)}
	out, _, problem = encode(&column, type_info_of(Column), TEXTS)
	testing.expect_value(t, problem, "")
	testing.expect_value(t, string(out), "\x00\x00\x00\x01\x00\x00\x00\x01\x00\x00\x00\x19\x00\x00\x00\x03\x00\x00\x00\x01\x00\x00\x00\x01a\xff\xff\xff\xff\x00\x00\x00\x00")
	testing.expect(t, decode(out, TEXTS, type_info_of([]string), &list) != "", "a null in a list was read")
}
