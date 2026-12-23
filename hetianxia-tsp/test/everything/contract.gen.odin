// Generated from contract.tsp. Do not edit: change contract.tsp and run ./generate.
package everything

import "../../../hetianxia"

// Where an order is.
Order_State :: enum {
	paying,
	// The money is there.
	paid,
	handedOver,
}

// One product in an order.
Order_Line :: struct {
	item:  string `rule:"min=1"`,
	count: i32 `rule:"min=1 max=99"`,
}

Order :: struct {
	id:        hetianxia.Id,
	state:     Order_State,
	// When it was placed.
	// The client does not choose this.
	placed_at: hetianxia.Time `json:"placedAt"`,
	paid_at:   Maybe(hetianxia.Time) `json:"paidAt"`,
	lines:     []Order_Line `rule:"min=1 max=20"`,
	post_code: string `json:"postCode"`,
	in_:       bool `json:"in"`,
}

Customer :: struct {
	id:   hetianxia.Id,
	name: string,
}

Numbers :: struct {
	tiny:     i8,
	small:    i16,
	medium:   i32,
	large:    i64,
	u_tiny:   u8 `json:"uTiny"`,
	u_small:  u16 `json:"uSmall"`,
	u_medium: u32 `json:"uMedium"`,
	single:   f32 `rule:"min=-0.5"`,
	double:   f64 `rule:"max=1000000000000"`,
}

New_Order :: struct {
	lines:     []Order_Line `rule:"min=1 max=20"`,
	post_code: Maybe(string) `json:"postCode" rule:"max=10"`,
}

Empty :: struct {}

Sum :: struct {
	value: f64,
}

Not_Found :: distinct hetianxia.Failure(404)
// The order was paid already.
Already_Paid :: distinct hetianxia.Failure(409)

// POST /numbers
// Works on nothing but its input.
Everything_Add_Numbers :: #type proc(caps: ^Everything_Add_Numbers_Caps, input: Everything_Add_Numbers_Request) -> Sum
Everything_Add_Numbers_Caps :: struct {
	now: hetianxia.Time,
}
Everything_Add_Numbers_Request :: struct {
	tiny:     i8,
	small:    i16,
	medium:   i32,
	large:    i64,
	u_tiny:   u8 `json:"uTiny"`,
	u_small:  u16 `json:"uSmall"`,
	u_medium: u32 `json:"uMedium"`,
	single:   f32 `rule:"min=-0.5"`,
	double:   f64 `rule:"max=1000000000000"`,
}

// GET /ping
Admin_Ping :: #type proc(caps: ^Admin_Ping_Caps) -> Empty
Admin_Ping_Caps :: struct {
	now: hetianxia.Time,
}

// POST /orders
Orders_Create :: #type proc(caps: ^Orders_Create_Caps, input: Orders_Create_Request) -> Order
Orders_Create_Caps :: struct {
	now:       hetianxia.Time,
	orders:    hetianxia.Cap(Order, {.Create}),
	customers: hetianxia.Cap(Customer, {.Read}),
}
Orders_Create_Request :: struct {
	lines:     []Order_Line `rule:"min=1 max=20"`,
	post_code: Maybe(string) `json:"postCode" rule:"max=10"`,
}

// GET /orders
// Orders in a state, newest first.
Orders_List :: #type proc(caps: ^Orders_List_Caps, input: Orders_List_Request) -> []Order
Orders_List_Caps :: struct {
	now:    hetianxia.Time,
	orders: hetianxia.Cap(Order, {.Read}),
}
Orders_List_Request :: struct {
	state:        Maybe(Order_State),
	placed_after: Maybe(hetianxia.Time) `json:"placedAfter"`,
	limit:        Maybe(i32) `rule:"min=1 max=100"`,
}

// PUT /orders/:id/lines/:lineNumber
Orders_Set_Line :: #type proc(caps: ^Orders_Set_Line_Caps, input: Orders_Set_Line_Request) -> (Order, Orders_Set_Line_Error)
Orders_Set_Line_Caps :: struct {
	now:    hetianxia.Time,
	orders: hetianxia.Cap(Order, {.Read, .Update}),
}
Orders_Set_Line_Request :: struct {
	id:          hetianxia.Id,
	line_number: i32 `json:"lineNumber" rule:"min=1"`,
	item:        string `rule:"min=1"`,
	count:       i32 `rule:"min=1 max=99"`,
}
Orders_Set_Line_Error :: union {Not_Found, Already_Paid}

// POST /orders/:id/pay
// Fails or says nothing.
Orders_Pay :: #type proc(caps: ^Orders_Pay_Caps, input: Orders_Pay_Request) -> Orders_Pay_Error
Orders_Pay_Caps :: struct {
	now:    hetianxia.Time,
	orders: hetianxia.Cap(Order, {.Read, .Update}),
}
Orders_Pay_Request :: struct {
	id: hetianxia.Id,
}
Orders_Pay_Error :: union {Not_Found, Already_Paid}

// DELETE /orders/:id
Orders_Remove :: #type proc(caps: ^Orders_Remove_Caps, input: Orders_Remove_Request)
Orders_Remove_Caps :: struct {
	now:       hetianxia.Time,
	orders:    hetianxia.Cap(Order, {.Delete}),
	customers: hetianxia.Cap(Customer, {.Delete}),
}
Orders_Remove_Request :: struct {
	id:            hetianxia.Id,
	with_customer: Maybe(bool) `json:"with-customer"`,
}

contract :: proc(app: ^hetianxia.App) {
	hetianxia.table(app, "orders", Order)
	hetianxia.table(app, "customers", Customer)
	hetianxia.route(app, "POST /numbers", Everything_Add_Numbers, everything_add_numbers)
	hetianxia.route(app, "GET /ping", Admin_Ping, admin_ping)
	hetianxia.route(app, "POST /orders", Orders_Create, orders_create)
	hetianxia.route(app, "GET /orders", Orders_List, orders_list)
	hetianxia.route(app, "PUT /orders/:id/lines/:lineNumber", Orders_Set_Line, orders_set_line)
	hetianxia.route(app, "POST /orders/:id/pay", Orders_Pay, orders_pay)
	hetianxia.route(app, "DELETE /orders/:id", Orders_Remove, orders_remove)
}

main :: proc() {
	hetianxia.run(contract)
}

// The sandbox starts here instead.
when ODIN_OS == .Freestanding {
	@(export)
	turn :: proc "c" () {
		hetianxia.run(contract)
	}
}
