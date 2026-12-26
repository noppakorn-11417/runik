package arena

import "../../runik"
import "core:slice"
import "core:strings"

arena_items :: proc(caps: ^Arena_Items_Caps, input: Arena_Items_Request) -> Items {
	items := runik.query(&caps.sql, #load("queries/items.sql", string), Item_View, input.min, input.max, clamp(input.limit, 1, 50))
	return {items, i32(len(items))}
}

arena_fortunes :: proc(caps: ^Arena_Fortunes_Caps) -> Fortune_Page {
	fortunes := make([dynamic]Fortune)
	append(&fortunes, Fortune{message = "Additional fortune added at request time."})
	append(&fortunes, ..runik.query(&caps.sql, #load("queries/fortunes.sql", string), Fortune))
	slice.sort_by(fortunes[:], proc(a, b: Fortune) -> bool {return a.message < b.message})
	return {fortunes[:]}
}

arena_sum :: proc(caps: ^Arena_Sum_Caps, input: Arena_Sum_Request) -> i64 {
	return input.a + input.b
}

arena_add :: proc(caps: ^Arena_Add_Caps, input: Arena_Add_Request) -> i64 {
	return input.a + input.b + input.number
}

arena_delay :: proc(caps: ^Arena_Delay_Caps, input: Arena_Delay_Request) -> i32 {
	runik.wait(&caps.wait, runik.Time(input.ms) * runik.MILLISECOND)
	return input.ms
}

arena_prices :: proc(caps: ^Arena_Prices_Caps, input: Arena_Prices_Request) -> Prices {
	offers := runik.find(&caps.dataset, limit = int(input.count))
	items := make([]Priced, len(offers))
	for o, i in offers {
		total := i64(o.price) * i64(o.quantity) * input.m
		items[i] = {o.id, o.name, o.category, o.price, o.quantity, o.active, o.tags, o.rating, total}
	}
	return {items, i32(len(items))}
}

arena_echo :: proc(caps: ^Arena_Echo_Caps, input: Arena_Echo_Request) -> runik.Bytes {
	return input.data
}

arena_ws :: proc(caps: ^Arena_Ws_Caps, input: Arena_Ws_Request) -> runik.Bytes {
	return input.message
}

spec_hello :: proc(caps: ^Spec_Hello_Caps) -> string {
	return "spec ok"
}

spec_echo :: proc(caps: ^Spec_Echo_Caps, input: Spec_Echo_Request) -> runik.Bytes {
	return input.data
}

spec_headers :: proc(caps: ^Spec_Headers_Caps, input: Spec_Headers_Request) -> string {
	return one_on_each_line(input.fields)
}

spec_headers_and_body :: proc(caps: ^Spec_Headers_And_Body_Caps, input: Spec_Headers_And_Body_Request) -> string {
	return one_on_each_line(input.fields)
}

one_on_each_line :: proc(fields: []runik.Header) -> string {
	lines := make([]string, len(fields))
	for field, i in fields {
		lines[i] = strings.concatenate({field.name, ": ", field.value})
	}
	return strings.join(lines, "\n")
}
