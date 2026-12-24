// What tools/queries reads of a contract: the tables with their rows, and which caps belong to which operation.
// Nobody compiles this folder.
package example

import "../../../runik"

Order_Id :: distinct runik.Id

Line :: struct {
	item:  string,
	count: i64,
}

Order :: struct {
	id:    Order_Id,
	state: string,
	lines: []Line,
}

Stock :: struct {
	id:   runik.Id,
	item: string,
	left: i64,
}

Not_Found :: distinct runik.Failure(404)

Orders_Pay :: #type proc(caps: ^Orders_Pay_Caps, input: Orders_Pay_Request) -> (Order, Orders_Pay_Error)
Orders_Pay_Caps :: struct {
	now:    runik.Time,
	orders: runik.Cap(Order, Order_Id, {.Read, .Update}, Orders_Pay_Error),
	sql:    runik.Sql({.Read, .Update}, Orders_Pay_Error),
}
Orders_Pay_Request :: struct {
	id: Order_Id,
}
Orders_Pay_Error :: union {Not_Found}

Orders_Send :: #type proc(caps: ^Orders_Send_Caps) -> []Order_Id
Orders_Send_Caps :: struct {
	now: runik.Time,
	sql: runik.Sql({.Read, .Update}, runik.No_Failure),
}

contract :: proc(app: ^runik.App) {
	runik.table(app, "orders", Order)
	runik.table(app, "stock", Stock)
	runik.route(app, "POST /orders/:id/pay", Orders_Pay, orders_pay)
	runik.route(app, "POST /orders/send", Orders_Send, orders_send)
}
