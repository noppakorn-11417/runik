// Generated from contract.tsp. Do not edit: change contract.tsp and run ./generate.
package shop

import "../../runik"

Customer_Id :: distinct runik.Id
Order_Id :: distinct runik.Id
Comment_Id :: distinct runik.Id
Stock_Id :: distinct runik.Id

Order_State :: enum {
	open,
	paid,
	sent,
}

Order_Sort :: enum {
	newest,
	biggest,
	customer,
}

// What a client wants. What it costs is up to the shop.
Wanted :: struct {
	item:  string,
	count: i64 `rule:"min=1 max=1000000"`,
}

// The price is what one of the item cost when the order was placed.
Line :: struct {
	item:  string,
	count: i64,
	price: i64,
}

Customer :: struct {
	id:   Customer_Id,
	name: string,
}

Order :: struct {
	id:       Order_Id,
	customer: Customer_Id,
	state:    Order_State,
	total:    i64,
	placed:   runik.Time,
	paid:     Maybe(runik.Time),
	lines:    []Line,
}

Comment :: struct {
	id:      Comment_Id,
	order:   Order_Id,
	parent:  Maybe(Comment_Id),
	text:    string,
	written: runik.Time,
}

Stock :: struct {
	id:    Stock_Id,
	item:  string,
	left:  i64,
	price: i64,
}

// An order with the name of its customer.
Order_View :: struct {
	id:       Order_Id,
	customer: string,
	state:    Order_State,
	total:    i64,
	placed:   runik.Time,
}

State_Count :: struct {
	state:  Order_State,
	orders: i64,
	total:  i64,
}

Entry :: struct {
	id:      Order_Id,
	placed:  runik.Time,
	total:   i64,
	balance: i64,
}

Sold :: struct {
	item:   string,
	count:  i64,
	income: i64,
}

Remark :: struct {
	id:    Comment_Id,
	depth: i64,
	text:  string,
}

Not_Found :: distinct runik.Failure(404)
Not_Open :: distinct runik.Failure(409)
Not_In_Stock :: distinct runik.Failure(409)

// GET /orders
// Orders in one state or in all of them, placed in a stretch of time, in the order that the client picks.
Orders_List :: #type proc(caps: ^Orders_List_Caps, input: Orders_List_Request) -> []Order_View
Orders_List_Caps :: struct {
	now:       runik.Time,
	customers: runik.Cap(Customer, Customer_Id, {.Read}, runik.No_Failure),
	orders:    runik.Cap(Order, Order_Id, {.Read}, runik.No_Failure),
	sql:       runik.Sql({.Read}, runik.No_Failure),
}
Orders_List_Request :: struct {
	state: Maybe(Order_State),
	from:  Maybe(runik.Time),
	until: Maybe(runik.Time),
	sort:  Order_Sort `default:"newest"`,
	limit: i32 `rule:"min=1 max=100" default:"50"`,
}

// GET /orders/:id
Orders_Read :: #type proc(caps: ^Orders_Read_Caps, input: Orders_Read_Request) -> (Order_View, Orders_Read_Error)
Orders_Read_Caps :: struct {
	now:       runik.Time,
	customers: runik.Cap(Customer, Customer_Id, {.Read}, Orders_Read_Error),
	orders:    runik.Cap(Order, Order_Id, {.Read}, Orders_Read_Error),
	sql:       runik.Sql({.Read}, Orders_Read_Error),
}
Orders_Read_Request :: struct {
	id: Order_Id,
}
Orders_Read_Error :: union {Not_Found}

// POST /orders
// Places an order, at the prices of this moment.
Orders_Create :: #type proc(caps: ^Orders_Create_Caps, input: Orders_Create_Request) -> (Order, Orders_Create_Error)
Orders_Create_Caps :: struct {
	now:       runik.Time,
	customers: runik.Cap(Customer, Customer_Id, {.Read}, Orders_Create_Error),
	orders:    runik.Cap(Order, Order_Id, {.Create}, Orders_Create_Error),
	stock:     runik.Cap(Stock, Stock_Id, {.Read}, Orders_Create_Error),
	sql:       runik.Sql({.Read, .Create}, Orders_Create_Error),
}
Orders_Create_Request :: struct {
	customer: Customer_Id,
	lines:    []Wanted `rule:"min=1 max=50"`,
}
Orders_Create_Error :: union {Not_Found}

// POST /orders/:id/pay
// Pays an open order and takes what it needs from the stock, which has to have all of it.
Orders_Pay :: #type proc(caps: ^Orders_Pay_Caps, input: Orders_Pay_Request) -> (Order, Orders_Pay_Error)
Orders_Pay_Caps :: struct {
	now:    runik.Time,
	orders: runik.Cap(Order, Order_Id, {.Read, .Update}, Orders_Pay_Error),
	stock:  runik.Cap(Stock, Stock_Id, {.Read, .Update}, Orders_Pay_Error),
	sql:    runik.Sql({.Read, .Update}, Orders_Pay_Error),
}
Orders_Pay_Request :: struct {
	id: Order_Id,
}
Orders_Pay_Error :: union {Not_Found, Not_Open, Not_In_Stock}

// POST /orders/send
// Marks every order as sent that was paid more than a day ago.
Orders_Send :: #type proc(caps: ^Orders_Send_Caps) -> []Order_Id
Orders_Send_Caps :: struct {
	now:    runik.Time,
	orders: runik.Cap(Order, Order_Id, {.Read, .Update}, runik.No_Failure),
	sql:    runik.Sql({.Read, .Update}, runik.No_Failure),
}

// GET /orders/:id/comments
Orders_Comments :: #type proc(caps: ^Orders_Comments_Caps, input: Orders_Comments_Request) -> []Remark
Orders_Comments_Caps :: struct {
	now:      runik.Time,
	comments: runik.Cap(Comment, Comment_Id, {.Read}, runik.No_Failure),
	sql:      runik.Sql({.Read}, runik.No_Failure),
}
Orders_Comments_Request :: struct {
	id: Order_Id,
}

// POST /orders/:id/comments
// A comment on an order. With a parent it answers another comment on the same order.
Orders_Comment :: #type proc(caps: ^Orders_Comment_Caps, input: Orders_Comment_Request) -> (Comment, Orders_Comment_Error)
Orders_Comment_Caps :: struct {
	now:      runik.Time,
	orders:   runik.Cap(Order, Order_Id, {.Read}, Orders_Comment_Error),
	comments: runik.Cap(Comment, Comment_Id, {.Read, .Create}, Orders_Comment_Error),
	sql:      runik.Sql({.Read, .Create}, Orders_Comment_Error),
}
Orders_Comment_Request :: struct {
	id:     Order_Id,
	parent: Maybe(Comment_Id),
	text:   string `rule:"min=1"`,
}
Orders_Comment_Error :: union {Not_Found}

// GET /reports/states
Reports_States :: #type proc(caps: ^Reports_States_Caps) -> []State_Count
Reports_States_Caps :: struct {
	now:    runik.Time,
	orders: runik.Cap(Order, Order_Id, {.Read}, runik.No_Failure),
	sql:    runik.Sql({.Read}, runik.No_Failure),
}

// GET /reports/items
Reports_Items :: #type proc(caps: ^Reports_Items_Caps, input: Reports_Items_Request) -> []Sold
Reports_Items_Caps :: struct {
	now:    runik.Time,
	orders: runik.Cap(Order, Order_Id, {.Read}, runik.No_Failure),
	sql:    runik.Sql({.Read}, runik.No_Failure),
}
Reports_Items_Request :: struct {
	from: Maybe(runik.Time),
}

// POST /customers
Customers_Create :: #type proc(caps: ^Customers_Create_Caps, input: Customers_Create_Request) -> Customer
Customers_Create_Caps :: struct {
	now:       runik.Time,
	customers: runik.Cap(Customer, Customer_Id, {.Create}, runik.No_Failure),
	sql:       runik.Sql({.Create}, runik.No_Failure),
}
Customers_Create_Request :: struct {
	name: string `rule:"min=1"`,
}

// GET /customers/:id/ledger
// Every order of a customer with the sum up to then.
Customers_Ledger :: #type proc(caps: ^Customers_Ledger_Caps, input: Customers_Ledger_Request) -> []Entry
Customers_Ledger_Caps :: struct {
	now:    runik.Time,
	orders: runik.Cap(Order, Order_Id, {.Read}, runik.No_Failure),
	sql:    runik.Sql({.Read}, runik.No_Failure),
}
Customers_Ledger_Request :: struct {
	id: Customer_Id,
}

// GET /customers/search
// Customers whose name has all of these words.
Customers_Search :: #type proc(caps: ^Customers_Search_Caps, input: Customers_Search_Request) -> []Customer
Customers_Search_Caps :: struct {
	now:       runik.Time,
	customers: runik.Cap(Customer, Customer_Id, {.Read}, runik.No_Failure),
	sql:       runik.Sql({.Read}, runik.No_Failure),
}
Customers_Search_Request :: struct {
	q: string `rule:"min=1"`,
}

// POST /stock/:item
// Adds to the stock of an item and says what one of it costs from now on. The item may be new.
Stocks_Add :: #type proc(caps: ^Stocks_Add_Caps, input: Stocks_Add_Request) -> Stock
Stocks_Add_Caps :: struct {
	now:   runik.Time,
	stock: runik.Cap(Stock, Stock_Id, {.Read, .Create, .Update}, runik.No_Failure),
	sql:   runik.Sql({.Read, .Create, .Update}, runik.No_Failure),
}
Stocks_Add_Request :: struct {
	item:  string,
	count: i64 `rule:"min=0 max=1000000"`,
	price: i64 `rule:"min=0 max=1000000000"`,
}

contract :: proc(app: ^runik.App) {
	runik.table(app, "customers", Customer)
	runik.table(app, "orders", Order)
	runik.index(app, Order, "state", "placed")
	runik.index(app, Order, "customer", "placed")
	runik.index(app, Order, "placed")
	runik.table(app, "comments", Comment)
	runik.index(app, Comment, "order")
	runik.table(app, "stock", Stock)
	runik.unique(app, Stock, "item")
	runik.route(app, "GET /orders", Orders_List, orders_list)
	runik.route(app, "GET /orders/:id", Orders_Read, orders_read)
	runik.route(app, "POST /orders", Orders_Create, orders_create)
	runik.route(app, "POST /orders/:id/pay", Orders_Pay, orders_pay)
	runik.route(app, "POST /orders/send", Orders_Send, orders_send)
	runik.route(app, "GET /orders/:id/comments", Orders_Comments, orders_comments)
	runik.route(app, "POST /orders/:id/comments", Orders_Comment, orders_comment)
	runik.route(app, "GET /reports/states", Reports_States, reports_states)
	runik.route(app, "GET /reports/items", Reports_Items, reports_items)
	runik.route(app, "POST /customers", Customers_Create, customers_create)
	runik.route(app, "GET /customers/:id/ledger", Customers_Ledger, customers_ledger)
	runik.route(app, "GET /customers/search", Customers_Search, customers_search)
	runik.route(app, "POST /stock/:item", Stocks_Add, stocks_add)
	runik.queries(app, #load_directory("queries"))
}

main :: proc() {
	runik.run(contract)
}

// The sandbox starts here instead.
when ODIN_OS == .Freestanding {
	@(export)
	turn :: proc "c" () {
		runik.run(contract)
	}
}
