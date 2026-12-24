// Handlers for the generated file next to this one, to show that it compiles and that the framework
// takes it. They do as little as they can.
package everything

import hetianxia "../../../hetianxia"

orders_create :: proc(caps: ^Orders_Create_Caps, input: Orders_Create_Request) -> Order {
	return hetianxia.create(&caps.orders, Order{placed_at = caps.now, lines = input.lines, customer = input.customer, post_code = input.post_code})
}

orders_list :: proc(caps: ^Orders_List_Caps, input: Orders_List_Request) -> []Order {
	return hetianxia.find(&caps.orders, "state", input.state, limit = int(input.limit), newest = true)
}

orders_read :: proc(caps: ^Orders_Read_Caps, input: Orders_Read_Request) -> (named: Named_Order, err: Orders_Read_Error) {
	order := hetianxia.read(&caps.orders, input.id, Not_Found{"no such order"}) or_return
	named = {
		id         = order.id,
		state      = order.state,
		placed_at  = order.placed_at,
		paid_at    = order.paid_at,
		lines      = order.lines,
		total      = order.total + Money(len(order.lines)),
		customer   = order.customer,
		post_code  = order.post_code,
	}
	if customer, found := hetianxia.read(&caps.customers, order.customer.? or_else 0); found {
		named.name = customer.name
	}
	return
}

orders_set_line :: proc(caps: ^Orders_Set_Line_Caps, input: Orders_Set_Line_Request) -> (order: Order, err: Orders_Set_Line_Error) {
	order = hetianxia.read(&caps.orders, input.id, Not_Found{"no such order"}) or_return
	if int(input.line_number) > len(order.lines) {
		return {}, Not_Found{"no such line"}
	}
	order.lines[input.line_number - 1] = {input.item, input.count}
	hetianxia.update(&caps.orders, order)
	return
}

orders_pay :: proc(caps: ^Orders_Pay_Caps, input: Orders_Pay_Request) -> Orders_Pay_Error {
	order := hetianxia.read(&caps.orders, input.id, Not_Found{"no such order"}) or_return
	if order.state != .paying {
		return Already_Paid{"it is paid"}
	}
	order.state = .paid
	order.paid_at = caps.now
	hetianxia.update(&caps.orders, order)
	return nil
}

orders_remove :: proc(caps: ^Orders_Remove_Caps, input: Orders_Remove_Request) {
	order, found := hetianxia.read(&caps.orders, input.id)
	hetianxia.drop(&caps.orders, input.id)
	if customer, is_known := order.customer.?; found && is_known && input.with_customer {
		hetianxia.drop(&caps.customers, customer)
	}
}

everything_add_numbers :: proc(caps: ^Everything_Add_Numbers_Caps, input: Everything_Add_Numbers_Request) -> Sum {
	return {f64(input.tiny) + f64(input.u_medium) + input.double / 2}
}

admin_ping :: proc(caps: ^Admin_Ping_Caps) -> Empty {
	return {}
}

customers_rename :: proc(caps: ^Customers_Rename_Caps, input: Customers_Rename_Request) -> (customer: Customer, err: Customers_Rename_Error) {
	customer = hetianxia.read(&caps.customers, input.id, Not_Found{"no such customer"}) or_return
	customer.name = input.name
	hetianxia.update(&caps.customers, customer)
	return
}
