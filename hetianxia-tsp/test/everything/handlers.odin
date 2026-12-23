// Handlers for the generated file next to this one, to show that it compiles and that the framework
// takes it. They do as little as they can.
package everything

import hetianxia "../../../hetianxia"

orders_create :: proc(caps: ^Orders_Create_Caps, input: Orders_Create_Request) -> Order {
	return hetianxia.create(&caps.orders, Order{placed_at = caps.now, lines = input.lines, post_code = input.post_code.? or_else ""})
}

orders_list :: proc(caps: ^Orders_List_Caps, input: Orders_List_Request) -> []Order {
	if state, given := input.state.?; given {
		return hetianxia.find(&caps.orders, "state", state, newest = true)
	}
	return hetianxia.find(&caps.orders, newest = true)
}

orders_set_line :: proc(caps: ^Orders_Set_Line_Caps, input: Orders_Set_Line_Request) -> (Order, Orders_Set_Line_Error) {
	order, found := hetianxia.read(&caps.orders, input.id)
	if !found || int(input.line_number) > len(order.lines) {
		return {}, Not_Found{"no such line"}
	}
	order.lines[input.line_number - 1] = {input.item, input.count}
	hetianxia.update(&caps.orders, order)
	return order, nil
}

orders_pay :: proc(caps: ^Orders_Pay_Caps, input: Orders_Pay_Request) -> Orders_Pay_Error {
	order, found := hetianxia.read(&caps.orders, input.id)
	if !found {
		return Not_Found{"no such order"}
	}
	if order.state != .paying {
		return Already_Paid{"it is paid"}
	}
	order.state = .paid
	order.paid_at = caps.now
	hetianxia.update(&caps.orders, order)
	return nil
}

orders_remove :: proc(caps: ^Orders_Remove_Caps, input: Orders_Remove_Request) {
	hetianxia.drop(&caps.orders, input.id)
	if input.with_customer.? or_else false {
		hetianxia.drop(&caps.customers, input.id)
	}
}

everything_add_numbers :: proc(caps: ^Everything_Add_Numbers_Caps, input: Everything_Add_Numbers_Request) -> Sum {
	return {f64(input.tiny) + f64(input.u_medium) + input.double / 2}
}

admin_ping :: proc(caps: ^Admin_Ping_Caps) -> Empty {
	return {}
}
