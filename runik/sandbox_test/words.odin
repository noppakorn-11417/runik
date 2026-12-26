package sandbox_test

import "../../runik"
import "core:fmt"
import "core:log"
import "core:math"
import "core:math/rand"
import "core:slice"
import "core:strconv"
import "core:strings"
import "core:unicode/utf8"

// This handler uses every word of core that vocabulary.txt has, on whatever the client sends. The tests
// run it natively and in the sandbox: the same source, compiled for two machines, has to say the same.

Use_Words :: #type proc(caps: ^Use_Words_Caps, input: Use_Words_Request) -> []string
Use_Words_Caps :: struct {
	now: runik.Time,
}
Use_Words_Request :: struct {
	text:  string,
	part:  string,
	reals: []f64,
	ints:  []int,
	small: f32,
}

use_words :: proc(caps: ^Use_Words_Caps, input: Use_Words_Request) -> []string {
	said: [dynamic]string
	text, part := input.text, input.part

	for x in input.reals {
		append(&said, fmt.aprintf("%v %.3f %e %v %v %v", x, x, x, math.ceil(x), math.floor(x), math.round(x)))
		append(&said, fmt.tprintf("%v %v %v %v %v", x / 3, x * x, f32(x), i64(math.clamp(x, -1e18, 1e18)), x < 0))
	}
	for i in input.ints {
		append(&said, fmt.aprintf("%d %x %v %v %v", i, i, i / 7, i % 7, f64(i) / 7))
	}
	append(&said, fmt.aprintf("%v %v %q %v", input.small, caps.now, text, input))

	ints := slice.clone(input.ints)
	slice.sort(ints)
	append(&said, fmt.aprintf("%v %v %v", ints, slice.unique(slice.clone(ints)), slice.concatenate([][]int{ints, input.ints})))
	slice.reverse_sort(ints)
	append(&said, fmt.aprintf("%v %v", ints, slice.contains(ints, 7)))
	slice.reverse(ints)
	slice.sort_by(ints, proc(a, b: int) -> bool {return a % 10 < b % 10 || (a % 10 == b % 10 && a < b)})
	append(&said, fmt.aprint(ints))
	slice.reverse_sort_by(ints, proc(a, b: int) -> bool {return a < b})
	append(&said, fmt.aprint(ints))
	slice.sort_by_key(ints, proc(i: int) -> int {return -i})
	append(&said, fmt.aprint(ints))
	slice.reverse_sort_by_key(ints, proc(i: int) -> int {return -i})
	append(&said, fmt.aprint(ints))
	if len(ints) > 0 {
		at, found := slice.linear_search(ints, ints[0])
		append(&said, fmt.aprintf("%v %v %v %v", slice.max(ints), slice.min(ints), at, found))
	}
	append(&said, fmt.aprintf("%v %v %v",
		slice.filter(ints, proc(i: int) -> bool {return i > 0}),
		slice.mapper(ints, proc(i: int) -> f64 {return f64(i) / 3}),
		slice.reduce(ints, 0, proc(sum, i: int) -> int {return sum + i}),
	))

	real, is_real := strconv.parse_f64(text)
	whole, is_whole := strconv.parse_int(text)
	append(&said, fmt.aprintf("%v %v %v %v", real, is_real, whole, is_whole))

	replaced, _ := strings.replace_all(text, part, "-")
	append(&said, strings.to_lower(text), strings.to_upper(text), strings.trim_space(text), replaced)
	append(&said, strings.concatenate({text, part}), strings.trim_prefix(text, part), strings.trim_suffix(text, part))
	append(&said, strings.join(strings.fields(text), "|"), strings.join(strings.split(text, part), "|"), strings.join(strings.split_lines(text), "|"))
	append(&said, fmt.aprintf("%v %v %v %v %v %v %v %v",
		strings.contains(text, part), strings.count(text, part), strings.equal_fold(text, part), strings.has_prefix(text, part),
		strings.has_suffix(text, part), strings.index(text, part), utf8.rune_count_in_string(text), utf8.valid_string(text),
	))

	// Each seed gives other numbers, so only what does not depend on them is said. The stories of
	// tools/mistakes/all_of_odin show the numbers themselves.
	shuffled := slice.clone(input.ints)
	rand.shuffle(shuffled)
	slice.sort(shuffled)
	chance := rand.float64()
	append(&said, fmt.aprintf("%v %v %v %v", shuffled, rand.int_max(1), rand.choice([]string{text}), chance >= 0 && chance < 1))
	log.debugf("%d texts", len(said))
	log.infof("%q", text)
	log.warnf("%v", input.reals)
	log.errorf("%x", input.ints)
	return said[:]
}
