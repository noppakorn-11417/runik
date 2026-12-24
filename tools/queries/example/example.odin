// Every way a handler can ask a query that tools/queries has to follow. queries.txt is what it writes when the
// program says described.json, and said.txt what it says is wrong.
package example

import "../../../runik"

DAY :: 24 * 60 * 60 * 1_000_000

orders_pay :: proc(caps: ^Orders_Pay_Caps, input: Orders_Pay_Request) -> (order: Order, err: Orders_Pay_Error) {
	order = runik.read(&caps.orders, input.id, Not_Found{"no such order"}) or_return
	if take(caps, order) == 0 {
		return
	}
	// The same pair in a second place is a second entry.
	_ = runik.execute(&caps.sql, #load("queries/take.sql", string), order.lines)
	return
}

// A helper asks for the operation whose caps it takes.
take :: proc(caps: ^Orders_Pay_Caps, order: Order) -> int {
	items := make([dynamic]string)
	for line in order.lines {
		append(&items, line.item)
	}
	return runik.execute(&caps.sql, #load("queries/take.sql", string), items[:])
}

orders_send :: proc(caps: ^Orders_Send_Caps) -> []Order_Id {
	since := caps.now - DAY
	first := since
	return runik.query(&caps.sql, #load("queries/send.sql", string), Order_Id, first, 50)
}

Some_Caps :: struct {
	sql: runik.Sql({.Read}, runik.No_Failure),
}

// Caps that belong to no operation do not say who asks.
lost :: proc(caps: ^Some_Caps) -> []Order_Id {
	return runik.query(&caps.sql, #load("queries/send.sql", string), Order_Id, i64(0), 50)
}
