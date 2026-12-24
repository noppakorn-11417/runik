package hello

import "../runik"
import "core:fmt"
import "core:strings"

hello_greet :: proc(caps: ^Hello_Greet_Caps, input: Hello_Greet_Request) -> (Greeting, Hello_Greet_Error) {
	if len(input.name) > 1 && strings.to_upper(input.name) == input.name {
		return {}, Too_Loud{"not so loud"}
	}
	return {text = fmt.aprintf("hello, %s", input.name), at = caps.now}, nil
}

hello_sum :: proc(caps: ^Hello_Sum_Caps, input: Hello_Sum_Request) -> (total: Total) {
	for number in input.numbers {
		total.sum += number
	}
	total.count = i32(len(input.numbers))
	return
}

items_items :: proc(caps: ^Items_Items_Caps, input: Items_Items_Request) -> Listing {
	found := runik.find(&caps.dataset, limit = int(input.count))
	offers := make([]Offer, len(found))
	for item, i in found {
		offers[i] = {
			id       = item.id,
			name     = item.name,
			category = item.category,
			price    = item.price,
			quantity = item.quantity,
			active   = item.active,
			tags     = item.tags,
			rating   = item.rating,
			total    = i64(item.price) * i64(item.quantity) * input.m,
		}
	}
	return {items = offers, count = i32(len(offers))}
}
