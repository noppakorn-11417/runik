package shop

import "../../runik"
import "core:slice"

DAY :: 24 * 60 * 60 * 1_000_000

orders_list :: proc(caps: ^Orders_List_Caps, input: Orders_List_Request) -> []Order_View {
	return runik.query(&caps.sql, #load("queries/orders.sql", string), Order_View, input.state, input.from, input.until, input.sort, input.limit)
}

orders_read :: proc(caps: ^Orders_Read_Caps, input: Orders_Read_Request) -> (Order_View, Orders_Read_Error) {
	return runik.query_one(&caps.sql, #load("queries/order.sql", string), Order_View, Not_Found{"no such order"}, input.id)
}

orders_create :: proc(caps: ^Orders_Create_Caps, input: Orders_Create_Request) -> (order: Order, err: Orders_Create_Error) {
	runik.exists(&caps.customers, input.customer, Not_Found{"no such customer"}) or_return
	lines := runik.query(&caps.sql, #load("queries/prices.sql", string), Line, input.lines)
	if len(lines) != len(input.lines) {
		return {}, Not_Found{"no such item"}
	}
	total: i64
	for line in lines {
		total += line.count * line.price
	}
	order = {
		customer = input.customer,
		total    = total,
		placed   = caps.now,
		lines    = lines,
	}
	return runik.create(&caps.orders, order), nil
}

orders_pay :: proc(caps: ^Orders_Pay_Caps, input: Orders_Pay_Request) -> (order: Order, err: Orders_Pay_Error) {
	order = runik.read(&caps.orders, input.id, Not_Found{"no such order"}) or_return
	if order.state != .open {
		return {}, Not_Open{"this order is not open"}
	}
	items := make([dynamic]string)
	for line in order.lines {
		if !slice.contains(items[:], line.item) {
			append(&items, line.item)
		}
	}
	// The stock has a row for an item or it does not: a change of fewer rows means that something is missing.
	if runik.execute(&caps.sql, #load("queries/take_from_stock.sql", string), order.lines) != len(items) {
		return {}, Not_In_Stock{"the stock does not have every item of this order"}
	}
	order.state = .paid
	order.paid = caps.now
	runik.update(&caps.orders, order)
	return
}

orders_send :: proc(caps: ^Orders_Send_Caps) -> []Order_Id {
	sent := runik.query(&caps.sql, #load("queries/send.sql", string), Order_Id, caps.now - DAY)
	slice.sort(sent) // not every database gives what a change returns in an order
	return sent
}

orders_comments :: proc(caps: ^Orders_Comments_Caps, input: Orders_Comments_Request) -> []Remark {
	return runik.query(&caps.sql, #load("queries/thread.sql", string), Remark, input.id)
}

orders_comment :: proc(caps: ^Orders_Comment_Caps, input: Orders_Comment_Request) -> (comment: Comment, err: Orders_Comment_Error) {
	runik.exists(&caps.orders, input.id, Not_Found{"no such order"}) or_return
	if parent, is_answer := input.parent.?; is_answer {
		above, _ := runik.read(&caps.comments, parent) // one that is not there is on no order
		if above.order != input.id {
			return {}, Not_Found{"no such comment on this order"}
		}
	}
	comment = {
		order   = input.id,
		parent  = input.parent,
		text    = input.text,
		written = caps.now,
	}
	return runik.create(&caps.comments, comment), nil
}

reports_states :: proc(caps: ^Reports_States_Caps) -> []State_Count {
	return runik.query(&caps.sql, #load("queries/states.sql", string), State_Count)
}

reports_items :: proc(caps: ^Reports_Items_Caps, input: Reports_Items_Request) -> []Sold {
	return runik.query(&caps.sql, #load("queries/items.sql", string), Sold, input.from)
}

customers_create :: proc(caps: ^Customers_Create_Caps, input: Customers_Create_Request) -> Customer {
	return runik.create(&caps.customers, Customer{name = input.name})
}

customers_ledger :: proc(caps: ^Customers_Ledger_Caps, input: Customers_Ledger_Request) -> []Entry {
	return runik.query(&caps.sql, #load("queries/ledger.sql", string), Entry, input.id)
}

customers_search :: proc(caps: ^Customers_Search_Caps, input: Customers_Search_Request) -> []Customer {
	return runik.query(&caps.sql, #load("queries/search.sql", string), Customer, input.q)
}

stocks_add :: proc(caps: ^Stocks_Add_Caps, input: Stocks_Add_Request) -> (stock: Stock) {
	stock, _ = runik.query_one(&caps.sql, #load("queries/add_to_stock.sql", string), Stock, nil, input.item, input.count, input.price)
	return
}
