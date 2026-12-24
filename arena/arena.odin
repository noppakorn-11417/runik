package arena

import "../runik"
import "core:slice"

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

arena_delay :: proc(caps: ^Arena_Delay_Caps, input: Arena_Delay_Request) -> Delayed {
	runik.wait(&caps.wait, runik.Time(input.ms) * runik.MILLISECOND)
	return {input.ms}
}
