// Generated from contract.tsp. Do not edit: change contract.tsp and run ./generate.
package everything

import "../../../hetianxia"

Order_Id :: distinct hetianxia.Id
Customer_Id :: distinct hetianxia.Id

// An amount in satang, so that it is never a fraction.
Money :: distinct i64

Post_Code :: distinct string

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
	id:        Order_Id,
	state:     Order_State,
	// When it was placed.
	// The client does not choose this.
	placed_at: hetianxia.Time `json:"placedAt"`,
	paid_at:   Maybe(hetianxia.Time) `json:"paidAt"`,
	lines:     []Order_Line `rule:"min=1 max=20"`,
	total:     Money `rule:"min=0"`,
	customer:  Maybe(Customer_Id),
	related:   []Order_Id,
	post_code: Post_Code `json:"postCode"`,
	in_:       bool `json:"in"`,
}

Customer :: struct {
	id:   Customer_Id,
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
	post_code: Post_Code `json:"postCode" rule:"max=10" default:"10110"`,
	customer:  Maybe(Customer_Id),
}

// An order with the name of its customer next to it.
Named_Order :: struct {
	id:        Order_Id,
	state:     Order_State,
	// When it was placed.
	// The client does not choose this.
	placed_at: hetianxia.Time `json:"placedAt"`,
	paid_at:   Maybe(hetianxia.Time) `json:"paidAt"`,
	lines:     []Order_Line `rule:"min=1 max=20"`,
	total:     Money `rule:"min=0"`,
	customer:  Maybe(Customer_Id),
	related:   []Order_Id,
	post_code: Post_Code `json:"postCode"`,
	in_:       bool `json:"in"`,
	name:      string,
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
	orders:    hetianxia.Cap(Order, Order_Id, {.Create}, hetianxia.No_Failure),
	customers: hetianxia.Cap(Customer, Customer_Id, {.Read}, hetianxia.No_Failure),
}
Orders_Create_Request :: struct {
	lines:     []Order_Line `rule:"min=1 max=20"`,
	post_code: Post_Code `json:"postCode" rule:"max=10" default:"10110"`,
	customer:  Maybe(Customer_Id),
}

// GET /orders
// Orders in a state, newest first.
Orders_List :: #type proc(caps: ^Orders_List_Caps, input: Orders_List_Request) -> []Order
Orders_List_Caps :: struct {
	now:    hetianxia.Time,
	orders: hetianxia.Cap(Order, Order_Id, {.Read}, hetianxia.No_Failure),
}
Orders_List_Request :: struct {
	state:        Order_State `default:"paying"`,
	placed_after: Maybe(hetianxia.Time) `json:"placedAfter"`,
	limit:        i32 `rule:"min=1 max=100" default:"50"`,
	discount:     f64 `rule:"min=-1" default:"-0.5"`,
	q:            string `rule:"max=20" default:"ไข่ 1"`,
}

// GET /orders/:id
Orders_Read :: #type proc(caps: ^Orders_Read_Caps, input: Orders_Read_Request) -> (Named_Order, Orders_Read_Error)
Orders_Read_Caps :: struct {
	now:       hetianxia.Time,
	orders:    hetianxia.Cap(Order, Order_Id, {.Read}, Orders_Read_Error),
	customers: hetianxia.Cap(Customer, Customer_Id, {.Read}, Orders_Read_Error),
}
Orders_Read_Request :: struct {
	id: Order_Id,
}
Orders_Read_Error :: union {Not_Found}

// PUT /orders/:id/lines/:lineNumber
Orders_Set_Line :: #type proc(caps: ^Orders_Set_Line_Caps, input: Orders_Set_Line_Request) -> (Order, Orders_Set_Line_Error)
Orders_Set_Line_Caps :: struct {
	now:    hetianxia.Time,
	orders: hetianxia.Cap(Order, Order_Id, {.Read, .Update}, Orders_Set_Line_Error),
}
Orders_Set_Line_Request :: struct {
	id:          Order_Id,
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
	orders: hetianxia.Cap(Order, Order_Id, {.Read, .Update}, Orders_Pay_Error),
}
Orders_Pay_Request :: struct {
	id: Order_Id,
}
Orders_Pay_Error :: union {Not_Found, Already_Paid}

// DELETE /orders/:id
Orders_Remove :: #type proc(caps: ^Orders_Remove_Caps, input: Orders_Remove_Request)
Orders_Remove_Caps :: struct {
	now:       hetianxia.Time,
	orders:    hetianxia.Cap(Order, Order_Id, {.Read, .Delete}, hetianxia.No_Failure),
	customers: hetianxia.Cap(Customer, Customer_Id, {.Delete}, hetianxia.No_Failure),
}
Orders_Remove_Request :: struct {
	id:            Order_Id,
	with_customer: bool `json:"with-customer" default:"false"`,
}

contract :: proc(app: ^hetianxia.App) {
	hetianxia.table(app, "orders", Order)
	hetianxia.table(app, "customers", Customer)
	hetianxia.route(app, "POST /numbers", Everything_Add_Numbers, everything_add_numbers)
	hetianxia.route(app, "GET /ping", Admin_Ping, admin_ping)
	hetianxia.route(app, "POST /orders", Orders_Create, orders_create)
	hetianxia.route(app, "GET /orders", Orders_List, orders_list)
	hetianxia.route(app, "GET /orders/:id", Orders_Read, orders_read)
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
