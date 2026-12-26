package arena

import "../../runik"
import "core:slice"

arena_reorder :: proc(caps: ^Arena_Reorder_Caps, input: Arena_Reorder_Request) -> runik.Json {
	reorder(input.document, int(input.k))
	return input.document
}

// reorder works on every list, however deep it is. Turning a list around and then moving its last k elements
// to the front is the same as turning its first k around, and the rest.
reorder :: proc(value: runik.Json, k: int) {
	switch v in value {
	case []runik.Json:
		turn := k % max(len(v), 1)
		slice.reverse(v[:turn])
		slice.reverse(v[turn:])
		for element in v {
			reorder(element, k)
		}
	case []runik.Json_Member:
		for member in v {
			reorder(member.value, k)
		}
	case bool, i64, f64, string:
	}
}
