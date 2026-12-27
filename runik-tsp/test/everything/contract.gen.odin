// Generated from contract.tsp. Do not edit: change contract.tsp and run ./generate.
package everything

import "../../../runik"

Order_Id :: distinct runik.Id
Customer_Id :: distinct runik.Id
Look_Id :: distinct runik.Id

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
	placed_at: runik.Time `json:"placedAt"`,
	paid_at:   Maybe(runik.Time) `json:"paidAt"`,
	lines:     []Order_Line `rule:"min=1 max=20"`,
	total:     Money `rule:"min=0"`,
	customer:  Maybe(Customer_Id),
	related:   []Order_Id,
	post_code: Post_Code `json:"postCode"`,
	in_:       bool `json:"in"`,
}

Customer :: struct {
	id:       Customer_Id,
	name:     string,
	code:     Maybe(string),
	password: Maybe(runik.Password),
	photo:    Maybe(runik.Bytes),
}

// Who has looked at which order.
Look :: struct {
	id:      Look_Id,
	order:   Order_Id,
	line:    string,
	// What it looked like.
	picture: runik.Bytes,
}

// What the shop knows of whoever asks.
Visitor :: struct {
	customer:  Customer_Id,
	state:     Order_State,
	post_code: Post_Code `json:"postCode"`,
	since:     runik.Time,
	nick:      Maybe(string),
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

// What anybody may know of a customer.
Customer_Name :: struct {
	id:   Customer_Id,
	name: string,
}

// An order with the name of its customer next to it.
Named_Order :: struct {
	id:        Order_Id,
	state:     Order_State,
	// When it was placed.
	// The client does not choose this.
	placed_at: runik.Time `json:"placedAt"`,
	paid_at:   Maybe(runik.Time) `json:"paidAt"`,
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

// Whatever a client sends.
Anything :: struct {
	value: runik.Json,
	maybe: Maybe(runik.Json),
	many:  []runik.Json,
}

// A customer has placed an order.
Order_Placed :: struct {
	customer: Customer_Id,
	order:    Order,
}

// The clock has struck.
Strike :: struct {
	times: i32,
}

// A customer, with what a cache has to know of the answer.
Seen_Customer :: struct {
	// Another one as soon as the name is another one.
	etag:          string `from:"header"`,
	last_modified: Maybe(runik.Time) `json:"last-modified" from:"header"`,
	customer:      Customer_Name `from:"body"`,
}

// What a form can have comes in a model too.
Renaming :: struct {
	name:    string,
	is_loud: bool `json:"isLoud" default:"false"`,
}

// What came of all the lines.
Taken :: struct {
	count:   i32,
	largest: Maybe(Money),
	last:    []Order_Line,
}

Not_Found :: distinct runik.Failure(404)
// The order was paid already.
Already_Paid :: distinct runik.Failure(409)
Name_Taken :: distinct runik.Failure(409)
Owes_Us :: distinct runik.Failure(402)
Seen_Already :: distinct runik.Failure(409)
// Whoever asks is no customer any more.
Logged_Out :: distinct runik.Failure(401)
Wrong_Password :: distinct runik.Failure(401)

// step visitorNow
// Who a visitor is by now.
// It says who is calling, when their token is older than 5m. Its input is from that token.
Everything_Visitor_Now :: #type proc(caps: ^Everything_Visitor_Now_Caps, input: Everything_Visitor_Now_Request) -> (Visitor, Everything_Visitor_Now_Error)
Everything_Visitor_Now_Caps :: struct {
	now:       runik.Time,
	operation: string,
	customers: runik.Cap(Customer, Customer_Id, {.Read}, Everything_Visitor_Now_Error),
	sql:       runik.Sql({.Read}, Everything_Visitor_Now_Error),
}
Everything_Visitor_Now_Request :: struct {
	customer: Customer_Id,
	nick:     Maybe(string),
}
Everything_Visitor_Now_Error :: union {Logged_Out}

// step inGoodStanding
// A customer who still has to pay for something gets nothing more.
Everything_In_Good_Standing :: #type proc(caps: ^Everything_In_Good_Standing_Caps, input: Everything_In_Good_Standing_Request) -> (Customer_Name, Everything_In_Good_Standing_Error)
Everything_In_Good_Standing_Caps :: struct {
	now:       runik.Time,
	operation: string,
	orders:    runik.Cap(Order, Order_Id, {.Read}, Everything_In_Good_Standing_Error),
	customers: runik.Cap(Customer, Customer_Id, {.Read}, Everything_In_Good_Standing_Error),
	sql:       runik.Sql({.Read}, Everything_In_Good_Standing_Error),
}
Everything_In_Good_Standing_Request :: struct {
	customer: Customer_Id,
}
Everything_In_Good_Standing_Error :: union {Owes_Us}

// step smallNumbers
// Looks at the number and gives nothing.
Everything_Small_Numbers :: #type proc(caps: ^Everything_Small_Numbers_Caps, input: Everything_Small_Numbers_Request) -> Everything_Small_Numbers_Error
Everything_Small_Numbers_Caps :: struct {
	now:       runik.Time,
	operation: string,
}
Everything_Small_Numbers_Request :: struct {
	id: Order_Id,
}
Everything_Small_Numbers_Error :: union {Not_Found}

// step strikeOnce
// Tells everybody that something has happened here.
// Whoever listens at /talk/clock hears a Strike that it tells.
Everything_Strike_Once :: #type proc(caps: ^Everything_Strike_Once_Caps)
Everything_Strike_Once_Caps :: struct {
	now:       runik.Time,
	operation: string,
	strike:    runik.Tell(Strike),
}

// step knownProgram
// Only a program that says who it is gets in.
Everything_Known_Program :: #type proc(caps: ^Everything_Known_Program_Caps, input: Everything_Known_Program_Request) -> Everything_Known_Program_Error
Everything_Known_Program_Caps :: struct {
	now:       runik.Time,
	operation: string,
}
Everything_Known_Program_Request :: struct {
	key:   string `json:"x-program-key" from:"header" rule:"max=40"`,
	trace: string `from:"header" default:"none"`,
}
Everything_Known_Program_Error :: union {Owes_Us}

// step keepLook
// Keeps who looked at an order.
// The framework itself answers Seen_Already, when the value is there already.
Everything_Keep_Look :: #type proc(caps: ^Everything_Keep_Look_Caps, input: Everything_Keep_Look_Request)
Everything_Keep_Look_Caps :: struct {
	now:       runik.Time,
	operation: string,
	caller:    Visitor,
	looks:     runik.Cap(Look, Look_Id, {.Create}, runik.No_Failure),
	sql:       runik.Sql({.Create}, runik.No_Failure),
}
Everything_Keep_Look_Request :: struct {
	id:   Order_Id,
	seen: Named_Order `from:"answer"`,
}

// step noteAdmin
// Writes a line of the log for everything here.
Admin_Note_Admin :: #type proc(caps: ^Admin_Note_Admin_Caps)
Admin_Note_Admin_Caps :: struct {
	now:       runik.Time,
	operation: string,
}

// POST /numbers
// Works on nothing but its input.
Everything_Add_Numbers :: #type proc(caps: ^Everything_Add_Numbers_Caps, input: Everything_Add_Numbers_Request) -> Sum
Everything_Add_Numbers_Caps :: struct {
	now: runik.Time,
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

// POST /add
// The body is one number, and the query has two more.
Everything_Add_Three :: #type proc(caps: ^Everything_Add_Three_Caps, input: Everything_Add_Three_Request) -> Money
Everything_Add_Three_Caps :: struct {
	now: runik.Time,
}
Everything_Add_Three_Request :: struct {
	a:      i64 `from:"query"`,
	b:      i64 `from:"query" rule:"min=0" default:"1"`,
	number: Money `from:"body"`,
}

// POST /echo
// Gives back what it was given.
Everything_Echo :: #type proc(caps: ^Everything_Echo_Caps, input: Everything_Echo_Request) -> runik.Bytes
Everything_Echo_Caps :: struct {
	now: runik.Time,
}
Everything_Echo_Request :: struct {
	data: runik.Bytes `from:"body"`,
}

// PUT /lines
// The body is one list of models.
Everything_Count_Lines :: #type proc(caps: ^Everything_Count_Lines_Caps, input: Everything_Count_Lines_Request) -> Sum
Everything_Count_Lines_Caps :: struct {
	now: runik.Time,
}
Everything_Count_Lines_Request :: struct {
	lines: []Order_Line `from:"body" rule:"max=20"`,
}

// POST /anything
// Gives back one value of what it is sent.
Everything_Pick :: #type proc(caps: ^Everything_Pick_Caps, input: Everything_Pick_Request) -> runik.Json
Everything_Pick_Caps :: struct {
	now: runik.Time,
}
Everything_Pick_Request :: struct {
	value: runik.Json,
	maybe: Maybe(runik.Json),
	many:  []runik.Json,
}

// POST /keep
// The body is any JSON.
Everything_Keep :: #type proc(caps: ^Everything_Keep_Caps, input: Everything_Keep_Request) -> runik.Json
Everything_Keep_Caps :: struct {
	now: runik.Time,
}
Everything_Keep_Request :: struct {
	document: runik.Json `from:"body"`,
}

// GET /ping
// Answers after a millisecond.
// After it: noteAdmin.
Admin_Ping :: #type proc(caps: ^Admin_Ping_Caps) -> Empty
Admin_Ping_Caps :: struct {
	now:  runik.Time,
	wait: runik.Wait,
}

// POST /orders
Orders_Create :: #type proc(caps: ^Orders_Create_Caps, input: Orders_Create_Request) -> Order
Orders_Create_Caps :: struct {
	now:       runik.Time,
	orders:    runik.Cap(Order, Order_Id, {.Create}, runik.No_Failure),
	customers: runik.Cap(Customer, Customer_Id, {.Read}, runik.No_Failure),
	sql:       runik.Sql({.Read, .Create}, runik.No_Failure),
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
	now:    runik.Time,
	orders: runik.Cap(Order, Order_Id, {.Read}, runik.No_Failure),
	sql:    runik.Sql({.Read}, runik.No_Failure),
}
Orders_List_Request :: struct {
	state:        Order_State `default:"paying"`,
	placed_after: Maybe(runik.Time) `json:"placedAfter"`,
	limit:        i32 `rule:"min=1 max=100" default:"50"`,
	discount:     f64 `rule:"min=-1" default:"-0.5"`,
	q:            string `rule:"max=20" default:"ไข่ 1"`,
}

// GET /orders/:id
Orders_Read :: #type proc(caps: ^Orders_Read_Caps, input: Orders_Read_Request) -> (Named_Order, Orders_Read_Error)
Orders_Read_Caps :: struct {
	now:       runik.Time,
	orders:    runik.Cap(Order, Order_Id, {.Read}, Orders_Read_Error),
	customers: runik.Cap(Customer, Customer_Id, {.Read}, Orders_Read_Error),
	sql:       runik.Sql({.Read}, Orders_Read_Error),
}
Orders_Read_Request :: struct {
	id: Order_Id,
}
Orders_Read_Error :: union {Not_Found}

// GET /orders/:id/page
// The same for people.
Orders_Show :: #type proc(caps: ^Orders_Show_Caps, input: Orders_Show_Request) -> (Named_Order, Orders_Show_Error)
Orders_Show_Caps :: struct {
	now:       runik.Time,
	orders:    runik.Cap(Order, Order_Id, {.Read}, Orders_Show_Error),
	customers: runik.Cap(Customer, Customer_Id, {.Read}, Orders_Show_Error),
	sql:       runik.Sql({.Read}, Orders_Show_Error),
}
Orders_Show_Request :: struct {
	id: Order_Id,
}
Orders_Show_Error :: union {Not_Found}

// PUT /orders/:id/lines/:lineNumber
Orders_Set_Line :: #type proc(caps: ^Orders_Set_Line_Caps, input: Orders_Set_Line_Request) -> (Order, Orders_Set_Line_Error)
Orders_Set_Line_Caps :: struct {
	now:    runik.Time,
	orders: runik.Cap(Order, Order_Id, {.Read, .Update}, Orders_Set_Line_Error),
	sql:    runik.Sql({.Read, .Update}, Orders_Set_Line_Error),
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
	now:    runik.Time,
	orders: runik.Cap(Order, Order_Id, {.Read, .Update}, Orders_Pay_Error),
	sql:    runik.Sql({.Read, .Update}, Orders_Pay_Error),
}
Orders_Pay_Request :: struct {
	id: Order_Id,
}
Orders_Pay_Error :: union {Not_Found, Already_Paid}

// DELETE /orders/:id
Orders_Remove :: #type proc(caps: ^Orders_Remove_Caps, input: Orders_Remove_Request)
Orders_Remove_Caps :: struct {
	now:       runik.Time,
	orders:    runik.Cap(Order, Order_Id, {.Read, .Delete}, runik.No_Failure),
	customers: runik.Cap(Customer, Customer_Id, {.Delete}, runik.No_Failure),
	sql:       runik.Sql({.Read, .Delete}, runik.No_Failure),
}
Orders_Remove_Request :: struct {
	id:            Order_Id,
	with_customer: bool `json:"with-customer" default:"false"`,
}

// PATCH /customers/:id
// Gives a customer another name, which no other customer may have.
// The framework itself answers Name_Taken, when the value is there already.
Customers_Rename :: #type proc(caps: ^Customers_Rename_Caps, input: Customers_Rename_Request) -> (Customer_Name, Customers_Rename_Error)
Customers_Rename_Caps :: struct {
	now:       runik.Time,
	customers: runik.Cap(Customer, Customer_Id, {.Read, .Update}, Customers_Rename_Error),
	sql:       runik.Sql({.Read, .Update}, Customers_Rename_Error),
}
Customers_Rename_Request :: struct {
	id:   Customer_Id,
	name: string `rule:"min=1"`,
}
Customers_Rename_Error :: union {Not_Found}

// PUT /customers/:id/password
// A new password.
Customers_Set_Password :: #type proc(caps: ^Customers_Set_Password_Caps, input: Customers_Set_Password_Request) -> Customers_Set_Password_Error
Customers_Set_Password_Caps :: struct {
	now:       runik.Time,
	customers: runik.Cap(Customer, Customer_Id, {.Read, .Update}, Customers_Set_Password_Error),
	sql:       runik.Sql({.Read, .Update}, Customers_Set_Password_Error),
	passwords: runik.Passwords(Customers_Set_Password_Error),
}
Customers_Set_Password_Request :: struct {
	id:       Customer_Id,
	password: string `rule:"min=8"`,
}
Customers_Set_Password_Error :: union {Not_Found}

// POST /visit
// Everybody may begin one, and try ten passwords in a minute for each customer.
// The client gets a token with the Visitor in it.
Visits_Begin :: #type proc(caps: ^Visits_Begin_Caps, input: Visits_Begin_Request) -> (Visitor, Visits_Begin_Error)
Visits_Begin_Caps :: struct {
	now:       runik.Time,
	customers: runik.Cap(Customer, Customer_Id, {.Read}, Visits_Begin_Error),
	sql:       runik.Sql({.Read}, Visits_Begin_Error),
	passwords: runik.Passwords(Visits_Begin_Error),
}
Visits_Begin_Request :: struct {
	customer: Customer_Id,
	password: string,
}
Visits_Begin_Error :: union {Not_Found, Wrong_Password}

// GET /visit
Visits_Read :: #type proc(caps: ^Visits_Read_Caps) -> Visitor
Visits_Read_Caps :: struct {
	now:    runik.Time,
	caller: Visitor,
}

// PUT /visit
// A new token for the same visitor.
// Before it: visitorNow, which can answer Logged_Out.
// The client gets a token with the Visitor in it.
Visits_Renew :: #type proc(caps: ^Visits_Renew_Caps, input: Visits_Renew_Request) -> Visitor
Visits_Renew_Caps :: struct {
	now:    runik.Time,
	caller: Visitor,
}
Visits_Renew_Request :: struct {
	nick: Maybe(string),
}

// POST /browser
// The client gets a cookie with the Visitor in it.
Browsers_Begin :: #type proc(caps: ^Browsers_Begin_Caps, input: Browsers_Begin_Request) -> (Visitor, Browsers_Begin_Error)
Browsers_Begin_Caps :: struct {
	now:       runik.Time,
	customers: runik.Cap(Customer, Customer_Id, {.Read}, Browsers_Begin_Error),
	sql:       runik.Sql({.Read}, Browsers_Begin_Error),
	passwords: runik.Passwords(Browsers_Begin_Error),
}
Browsers_Begin_Request :: struct {
	customer: Customer_Id,
	password: string,
}
Browsers_Begin_Error :: union {Not_Found, Wrong_Password}

// GET /browser
// Who has no login is sent to the page for it. A program can come with a header.
Browsers_Show :: #type proc(caps: ^Browsers_Show_Caps) -> Visitor
Browsers_Show_Caps :: struct {
	now:    runik.Time,
	caller: Visitor,
}

// PUT /browser
// Longer by another half a day.
// Before it: visitorNow, which can answer Logged_Out.
// The client gets a cookie with the Visitor in it.
Browsers_Renew :: #type proc(caps: ^Browsers_Renew_Caps) -> Visitor
Browsers_Renew_Caps :: struct {
	now:    runik.Time,
	caller: Visitor,
}

// DELETE /browser
// The cookie of the client goes away.
Browsers_End :: #type proc(caps: ^Browsers_End_Caps)
Browsers_End_Caps :: struct {
	now:    runik.Time,
	caller: Visitor,
}

// GET /customers/:customer/orders/:id
// What a GET answers can be kept too. This one is always sure of who asks.
// Before it: visitorNow, which can answer Logged_Out; inGoodStanding, which can answer Owes_Us; smallNumbers, which can answer Not_Found. After it: keepLook, which can answer Seen_Already.
Customer_Orders_Read :: #type proc(caps: ^Customer_Orders_Read_Caps, input: Customer_Orders_Read_Request) -> Named_Order
Customer_Orders_Read_Caps :: struct {
	now:              runik.Time,
	caller:           Visitor,
	in_good_standing: Customer_Name,
	orders:           runik.Cap(Order, Order_Id, {.Read}, runik.No_Failure),
	sql:              runik.Sql({.Read}, runik.No_Failure),
}
Customer_Orders_Read_Request :: struct {
	customer: Customer_Id,
	id:       Order_Id,
}

// GET /headers/:id
// Reads headers, and gives some back.
// Before it: knownProgram, which can answer Owes_Us.
// The client gets the headers etag and last-modified.
Headers_Read :: #type proc(caps: ^Headers_Read_Caps, input: Headers_Read_Request) -> (Seen_Customer, Headers_Read_Error)
Headers_Read_Caps :: struct {
	now:       runik.Time,
	customers: runik.Cap(Customer, Customer_Id, {.Read}, Headers_Read_Error),
	sql:       runik.Sql({.Read}, Headers_Read_Error),
}
Headers_Read_Request :: struct {
	id:                Customer_Id,
	if_none_match:     Maybe(string) `json:"if-none-match" from:"header"`,
	if_modified_since: Maybe(runik.Time) `json:"if-modified-since" from:"header"`,
	most:              i32 `json:"x-most" from:"header" rule:"min=1" default:"10"`,
	key:               string `json:"x-program-key" from:"header" rule:"max=40"`,
	trace:             string `from:"header" default:"none"`,
}
Headers_Read_Error :: union {Not_Found}

// POST /headers
// Says where the new one is.
// The framework itself answers Name_Taken, when the value is there already.
// The client gets a 201 with the header location.
Headers_Create :: #type proc(caps: ^Headers_Create_Caps, input: Headers_Create_Request) -> Headers_Create_Answer
Headers_Create_Caps :: struct {
	now:       runik.Time,
	customers: runik.Cap(Customer, Customer_Id, {.Create}, runik.No_Failure),
	sql:       runik.Sql({.Create}, runik.No_Failure),
}
Headers_Create_Request :: struct {
	name: string `rule:"min=1"`,
}
Headers_Create_Answer :: struct {
	location: string `from:"header"`,
	customer: Customer_Name `from:"body"`,
}

// PUT /headers
// The models of TypeSpec do the same. The step brings its headers along.
// Before it: knownProgram, which can answer Owes_Us.
// The client gets a 201 with the header location.
Headers_Replace :: #type proc(caps: ^Headers_Replace_Caps, input: Headers_Replace_Request) -> Headers_Replace_Answer
Headers_Replace_Caps :: struct {
	now: runik.Time,
}
Headers_Replace_Request :: struct {
	key:   string `json:"x-program-key" from:"header" rule:"max=40"`,
	trace: string `from:"header" default:"none"`,
}
Headers_Replace_Answer :: struct {
	// The Location header contains the URL where the status of the long running operation can be checked.
	location: string `from:"header"`,
	// The body type of the operation request or response.
	body:     Sum `from:"body"`,
}

// POST /headers/flat
// What is no header is in the body.
// The client gets a 201 with the header x-left.
Headers_Flat :: #type proc(caps: ^Headers_Flat_Caps, input: Headers_Flat_Request) -> Headers_Flat_Answer
Headers_Flat_Caps :: struct {
	now: runik.Time,
}
Headers_Flat_Request :: struct {
	name: string,
}
Headers_Flat_Answer :: struct {
	left:  i32 `json:"x-left" from:"header"`,
	name:  string,
	since: runik.Time,
}

// POST /headers/later
// The client gets a 202.
Headers_Later :: #type proc(caps: ^Headers_Later_Caps) -> i32
Headers_Later_Caps :: struct {
	now: runik.Time,
}

// POST /headers/nothing
// There is nothing to say but the status.
// The client gets a 202.
Headers_Nothing :: #type proc(caps: ^Headers_Nothing_Caps)
Headers_Nothing_Caps :: struct {
	now: runik.Time,
}

// GET /headers/csv
// The client gets text/csv.
Headers_Csv :: #type proc(caps: ^Headers_Csv_Caps) -> string
Headers_Csv_Caps :: struct {
	now: runik.Time,
}

// GET /headers/drawing
// The client gets image/svg+xml and the header etag.
Headers_Drawing :: #type proc(caps: ^Headers_Drawing_Caps) -> Headers_Drawing_Answer
Headers_Drawing_Caps :: struct {
	now: runik.Time,
}
Headers_Drawing_Answer :: struct {
	etag:  string `from:"header"`,
	image: runik.Bytes `from:"body"`,
}

// POST /headers/back
// Back to a page after a form.
// The client gets a 303 with the header location.
Headers_Back :: #type proc(caps: ^Headers_Back_Caps, input: Headers_Back_Request) -> (Headers_Back_Answer, Headers_Back_Error)
Headers_Back_Caps :: struct {
	now: runik.Time,
}
Headers_Back_Request :: struct {
	id: Customer_Id,
}
Headers_Back_Answer :: struct {
	// Where the browser goes on: a path of the app, as in `/notes/5`.
	location: string `from:"header"`,
}
Headers_Back_Error :: union {Not_Found}

// GET /headers/away
// This one may send somebody to another site.
// The client gets a 302 with the header location.
Headers_Away :: #type proc(caps: ^Headers_Away_Caps) -> Headers_Away_Answer
Headers_Away_Caps :: struct {
	now: runik.Time,
}
Headers_Away_Answer :: struct {
	location: string `from:"header" to:"anywhere"`,
}

// POST /headers/count
// Counts what comes in the head of the request.
// It gets all headers of the request but those with a login, so no cache keeps its answer for anybody else.
Headers_Count :: #type proc(caps: ^Headers_Count_Caps, input: Headers_Count_Request) -> i32
Headers_Count_Caps :: struct {
	now: runik.Time,
}
Headers_Count_Request :: struct {
	all:   []runik.Header `from:"headers"`,
	least: i32 `from:"query" default:"0"`,
	text:  string,
}

// GET /headers/:id/page
// The client gets the headers etag and last-modified.
Headers_Show :: #type proc(caps: ^Headers_Show_Caps, input: Headers_Show_Request) -> (Seen_Customer, Headers_Show_Error)
Headers_Show_Caps :: struct {
	now:       runik.Time,
	customers: runik.Cap(Customer, Customer_Id, {.Read}, Headers_Show_Error),
	sql:       runik.Sql({.Read}, Headers_Show_Error),
}
Headers_Show_Request :: struct {
	id: Customer_Id,
}
Headers_Show_Error :: union {Not_Found}

// POST /forms/:id
// Takes everything that a form can have, and sends the browser to a page.
// The client gets a 303 with the header location.
Forms_Keep :: #type proc(caps: ^Forms_Keep_Caps, input: Forms_Keep_Request) -> (Forms_Keep_Answer, Forms_Keep_Error)
Forms_Keep_Caps :: struct {
	now: runik.Time,
}
Forms_Keep_Request :: struct {
	id:      Customer_Id,
	next:    string `from:"query" default:"/"`,
	caption: string `rule:"min=1 max=80"`,
	count:   i32 `default:"1"`,
	price:   Maybe(f64),
	until:   Maybe(runik.Time),
	state:   Maybe(Order_State),
	is_new:  bool `json:"isNew" default:"false"`,
	is_old:  Maybe(bool) `json:"isOld"`,
	tags:    []string,
	counts:  []i64 `rule:"max=3"`,
	photo:   runik.File,
	more:    []runik.File `rule:"max=4"`,
	last:    Maybe(runik.File),
}
Forms_Keep_Answer :: struct {
	// Where the browser goes on: a path of the app, as in `/notes/5`.
	location: string `from:"header"`,
}
Forms_Keep_Error :: union {Not_Found}

// PUT /forms
Forms_Rename :: #type proc(caps: ^Forms_Rename_Caps, input: Forms_Rename_Request)
Forms_Rename_Caps :: struct {
	now: runik.Time,
}
Forms_Rename_Request :: struct {
	name:    string,
	is_loud: bool `json:"isLoud" default:"false"`,
}

// POST /forms/:id/press
// Has nothing in it but a button, so there is no body. All headers can be there beside a form.
// It gets all headers of the request but those with a login, so no cache keeps its answer for anybody else.
Forms_Press :: #type proc(caps: ^Forms_Press_Caps, input: Forms_Press_Request)
Forms_Press_Caps :: struct {
	now: runik.Time,
}
Forms_Press_Request :: struct {
	id:     Customer_Id,
	fields: []runik.Header `from:"headers"`,
}

// PUT /files/:id
// Takes any file, as it is.
Files_Keep :: #type proc(caps: ^Files_Keep_Caps, input: Files_Keep_Request)
Files_Keep_Caps :: struct {
	now: runik.Time,
}
Files_Keep_Request :: struct {
	id:       Customer_Id,
	if_match: Maybe(string) `json:"if-match" from:"header"`,
	photo:    runik.File `from:"body"`,
}

// GET /files/:id
// Gives it back under its name.
// The client gets the header etag.
Files_Show :: #type proc(caps: ^Files_Show_Caps, input: Files_Show_Request) -> (Files_Show_Answer, Files_Show_Error)
Files_Show_Caps :: struct {
	now: runik.Time,
}
Files_Show_Request :: struct {
	id: Customer_Id,
}
Files_Show_Answer :: struct {
	etag:  string `from:"header"`,
	photo: runik.File `from:"body"`,
}
Files_Show_Error :: union {Not_Found}

// GET /files/bare
Files_Bare :: #type proc(caps: ^Files_Bare_Caps) -> runik.File
Files_Bare_Caps :: struct {
	now: runik.Time,
}

// POST /rows/:customer/orders
// Takes orders one behind the other, however many there are.
// Before it: inGoodStanding, which can answer Owes_Us.
// Its body comes piece by piece, up to 1GB, and each piece is a turn. The last one gets nothing, and gives the answer.
// The client gets a 201 with the header etag.
Rows_Take :: #type proc(caps: ^Rows_Take_Caps, input: Rows_Take_Request) -> (Rows_Take_Answer, Rows_Take_Error)
Rows_Take_Caps :: struct {
	now:              runik.Time,
	caller:           Visitor,
	so_far:           Rows_Take_Answer,
	in_good_standing: Customer_Name,
	orders:           runik.Cap(Order, Order_Id, {.Create}, Rows_Take_Error),
	customers:        runik.Cap(Customer, Customer_Id, {.Read}, Rows_Take_Error),
	sql:              runik.Sql({.Read, .Create}, Rows_Take_Error),
}
Rows_Take_Request :: struct {
	customer: Customer_Id,
	is_trial: bool `json:"isTrial" from:"query" default:"false"`,
	program:  Maybe(string) `json:"x-program" from:"header"`,
	orders:   [][]Order_Line `from:"stream"`,
}
Rows_Take_Answer :: struct {
	etag:  string `from:"header"`,
	taken: Taken `from:"body"`,
}
Rows_Take_Error :: union {Not_Found}

// POST /rows/count
// Counts the lines of a text.
// Its body comes piece by piece, up to 20MB, and each piece is a turn. The last one gets nothing, and gives the answer.
Rows_Count :: #type proc(caps: ^Rows_Count_Caps, input: Rows_Count_Request) -> i64
Rows_Count_Caps :: struct {
	now:    runik.Time,
	so_far: i64,
}
Rows_Count_Request :: struct {
	lines: []string `from:"stream"`,
}

// GET /rows/orders
// Every order, and the numbers alone.
// Its answer goes out piece by piece, and each piece is a turn, until one returns nothing.
Rows_All :: #type proc(caps: ^Rows_All_Caps, input: Rows_All_Request) -> ([]Order, Rows_All_Error)
Rows_All_Caps :: struct {
	now:    runik.Time,
	sent:   runik.Sent(Order),
	orders: runik.Cap(Order, Order_Id, {.Read}, Rows_All_Error),
	sql:    runik.Sql({.Read}, Rows_All_Error),
}
Rows_All_Request :: struct {
	state: Maybe(Order_State),
}
Rows_All_Error :: union {Not_Found}

// GET /rows/orders/numbers
// Its answer goes out piece by piece, and each piece is a turn, until one returns nothing.
Rows_Numbers :: #type proc(caps: ^Rows_Numbers_Caps) -> []Order_Id
Rows_Numbers_Caps :: struct {
	now:    runik.Time,
	sent:   runik.Sent(Order_Id),
	orders: runik.Cap(Order, Order_Id, {.Read}, runik.No_Failure),
	sql:    runik.Sql({.Read}, runik.No_Failure),
}

// GET /rows/customers.csv
// All customers, for a spreadsheet.
// Its answer goes out piece by piece, and each piece is a turn, until one returns nothing.
// The client gets text/csv.
Rows_Sheet :: #type proc(caps: ^Rows_Sheet_Caps) -> []string
Rows_Sheet_Caps :: struct {
	now:       runik.Time,
	sent:      runik.Sent(string),
	customers: runik.Cap(Customer, Customer_Id, {.Read}, runik.No_Failure),
	sql:       runik.Sql({.Read}, runik.No_Failure),
}

// POST /rows/little
// Asks for less than others may.
Rows_Little :: #type proc(caps: ^Rows_Little_Caps, input: Rows_Little_Request)
Rows_Little_Caps :: struct {
	now: runik.Time,
}
Rows_Little_Request :: struct {
	text: string,
}

// WS /talk/:customer/orders
// Finds orders while a customer types. The address comes once, and the rest with each message.
// Before it: inGoodStanding, which can answer Owes_Us.
Talk_Find :: #type proc(caps: ^Talk_Find_Caps, input: Talk_Find_Request) -> []Order
Talk_Find_Caps :: struct {
	now:              runik.Time,
	caller:           Visitor,
	in_good_standing: Customer_Name,
	orders:           runik.Cap(Order, Order_Id, {.Read}, runik.No_Failure),
	sql:              runik.Sql({.Read}, runik.No_Failure),
}
Talk_Find_Request :: struct {
	customer: Customer_Id,
	most:     i32 `from:"query" rule:"min=1" default:"10"`,
	item:     string `rule:"max=80"`,
}

// WS /talk/echo
// Gives back what it was given, text as text and bytes as bytes.
Talk_Echo :: #type proc(caps: ^Talk_Echo_Caps, input: Talk_Echo_Request) -> runik.Bytes
Talk_Echo_Caps :: struct {
	now: runik.Time,
}
Talk_Echo_Request :: struct {
	message: runik.Bytes `from:"body"`,
}

// WS /talk/tick
// There is nothing in the message, and nothing in the answer.
Talk_Tick :: #type proc(caps: ^Talk_Tick_Caps)
Talk_Tick_Caps :: struct {
	now: runik.Time,
}

// GET /talk/:customer/live
// The newest orders of a customer, and from then on every order that they place.
// Before it: inGoodStanding, which can answer Owes_Us.
// Over a WebSocket this is the first message, and every Order_Placed that somebody tells comes behind it.
Talk_Listen :: #type proc(caps: ^Talk_Listen_Caps, input: Talk_Listen_Request) -> []Order
Talk_Listen_Caps :: struct {
	now:              runik.Time,
	caller:           Visitor,
	in_good_standing: Customer_Name,
	orders:           runik.Cap(Order, Order_Id, {.Read}, runik.No_Failure),
	sql:              runik.Sql({.Read}, runik.No_Failure),
}
Talk_Listen_Request :: struct {
	customer: Customer_Id,
	most:     i32 `rule:"min=1" default:"10"`,
}

// PUT /talk/:customer/orders
// Places an order, for everybody who listens to see.
// After it: strikeOnce.
// Whoever listens at /talk/:customer/live hears a Order_Placed that it tells.
Talk_Place :: #type proc(caps: ^Talk_Place_Caps, input: Talk_Place_Request) -> Order
Talk_Place_Caps :: struct {
	now:          runik.Time,
	order_placed: runik.Tell(Order_Placed),
	orders:       runik.Cap(Order, Order_Id, {.Create}, runik.No_Failure),
	sql:          runik.Sql({.Create}, runik.No_Failure),
}
Talk_Place_Request :: struct {
	customer: Customer_Id,
	lines:    []Order_Line `rule:"min=1"`,
}

// GET /talk/clock
// What time it is, and then everybody hears it strike.
// Over a WebSocket this is the first message, and every Strike that somebody tells comes behind it.
Talk_Clock :: #type proc(caps: ^Talk_Clock_Caps) -> runik.Time
Talk_Clock_Caps :: struct {
	now: runik.Time,
}

// WS /talk/hammer
// Every message is told to all who listen to the clock.
// Whoever listens at /talk/clock hears a Strike that it tells.
Talk_Hammer :: #type proc(caps: ^Talk_Hammer_Caps, input: Talk_Hammer_Request)
Talk_Hammer_Caps :: struct {
	now:    runik.Time,
	strike: runik.Tell(Strike),
}
Talk_Hammer_Request :: struct {
	times: i32,
}

contract :: proc(app: ^runik.App) {
	runik.pages(app, #load_directory("pages"))
	runik.token(app, Visitor, "12h")
	runik.table(app, "orders", Order)
	runik.index(app, Order, "state", "placed_at")
	runik.index(app, Order, "placed_at")
	runik.table(app, "customers", Customer)
	runik.unique(app, Customer, "name", Name_Taken)
	runik.unique(app, Customer, "code")
	runik.table(app, "looks", Look)
	runik.unique(app, Look, "line", Seen_Already)
	runik.step(app, "step visitorNow", Everything_Visitor_Now, everything_visitor_now, every = "5m")
	runik.step(app, "step inGoodStanding", Everything_In_Good_Standing, everything_in_good_standing)
	runik.step(app, "step smallNumbers", Everything_Small_Numbers, everything_small_numbers)
	runik.step(app, "step strikeOnce", Everything_Strike_Once, everything_strike_once)
	runik.step(app, "step knownProgram", Everything_Known_Program, everything_known_program)
	runik.step(app, "step keepLook", Everything_Keep_Look, everything_keep_look, taken = {Seen_Already})
	runik.step(app, "step noteAdmin", Admin_Note_Admin, admin_note_admin)
	runik.route(app, "POST /numbers", Everything_Add_Numbers, everything_add_numbers)
	runik.route(app, "POST /add", Everything_Add_Three, everything_add_three)
	runik.route(app, "POST /echo", Everything_Echo, everything_echo)
	runik.route(app, "PUT /lines", Everything_Count_Lines, everything_count_lines)
	runik.route(app, "POST /anything", Everything_Pick, everything_pick)
	runik.route(app, "POST /keep", Everything_Keep, everything_keep)
	runik.route(app, "GET /ping", Admin_Ping, admin_ping, after = {"noteAdmin"})
	runik.route(app, "POST /orders", Orders_Create, orders_create)
	runik.route(app, "GET /orders", Orders_List, orders_list)
	runik.route(app, "GET /orders/:id", Orders_Read, orders_read)
	runik.route(app, "GET /orders/:id/page", Orders_Show, orders_show, page = "pages/order.html")
	runik.route(app, "PUT /orders/:id/lines/:lineNumber", Orders_Set_Line, orders_set_line)
	runik.route(app, "POST /orders/:id/pay", Orders_Pay, orders_pay)
	runik.route(app, "DELETE /orders/:id", Orders_Remove, orders_remove)
	runik.route(app, "PATCH /customers/:id", Customers_Rename, customers_rename, taken = {Name_Taken})
	runik.route(app, "PUT /customers/:id/password", Customers_Set_Password, customers_set_password)
	runik.route(app, "POST /visit", Visits_Begin, visits_begin, gives = .Bearer, at_most = {10, "1m", "customer"})
	runik.route(app, "GET /visit", Visits_Read, visits_read, takes = {.Bearer})
	runik.route(app, "PUT /visit", Visits_Renew, visits_renew, takes = {.Bearer}, gives = .Bearer, before = {"visitorNow"})
	runik.route(app, "POST /browser", Browsers_Begin, browsers_begin, gives = .Cookie)
	runik.route(app, "GET /browser", Browsers_Show, browsers_show, page = "pages/visitor.html", takes = {.Cookie, .Bearer}, login = "/login.html")
	runik.route(app, "PUT /browser", Browsers_Renew, browsers_renew, takes = {.Cookie}, login = "/login.html", gives = .Cookie, before = {"visitorNow"})
	runik.route(app, "DELETE /browser", Browsers_End, browsers_end, takes = {.Cookie}, login = "/login.html", gives = .No_Cookie)
	runik.route(app, "GET /customers/:customer/orders/:id", Customer_Orders_Read, customer_orders_read, takes = {.Bearer}, before = {"visitorNow", "inGoodStanding", "smallNumbers"}, after = {"keepLook"})
	runik.route(app, "GET /headers/:id", Headers_Read, headers_read, says = {{"cache-control", "private, max-age=60"}}, before = {"knownProgram"})
	runik.route(app, "POST /headers", Headers_Create, headers_create, taken = {Name_Taken}, status = 201)
	runik.route(app, "PUT /headers", Headers_Replace, headers_replace, status = 201, before = {"knownProgram"})
	runik.route(app, "POST /headers/flat", Headers_Flat, headers_flat, status = 201)
	runik.route(app, "POST /headers/later", Headers_Later, headers_later, status = 202, says = {{"x-queue", "long"}})
	runik.route(app, "POST /headers/nothing", Headers_Nothing, headers_nothing, status = 202)
	runik.route(app, "GET /headers/csv", Headers_Csv, headers_csv, says = {{"content-disposition", "attachment; filename=\"a.csv\""}}, content = "text/csv; charset=utf-8")
	runik.route(app, "GET /headers/drawing", Headers_Drawing, headers_drawing, content = "image/svg+xml")
	runik.route(app, "POST /headers/back", Headers_Back, headers_back, status = 303)
	runik.route(app, "GET /headers/away", Headers_Away, headers_away, status = 302)
	runik.route(app, "POST /headers/count", Headers_Count, headers_count)
	runik.route(app, "GET /headers/:id/page", Headers_Show, headers_show, says = {{"cache-control", "private, max-age=60"}}, page = "pages/customer.html")
	runik.route(app, "POST /forms/:id", Forms_Keep, forms_keep, form = true, status = 303)
	runik.route(app, "PUT /forms", Forms_Rename, forms_rename, form = true)
	runik.route(app, "POST /forms/:id/press", Forms_Press, forms_press, form = true)
	runik.route(app, "PUT /files/:id", Files_Keep, files_keep)
	runik.route(app, "GET /files/:id", Files_Show, files_show, says = {{"cache-control", "private"}})
	runik.route(app, "GET /files/bare", Files_Bare, files_bare)
	runik.route(app, "POST /rows/:customer/orders", Rows_Take, rows_take, max_size = 1_073_741_824, status = 201, takes = {.Bearer}, before = {"inGoodStanding"}, at_most = {100, "1h", "customer"})
	runik.route(app, "POST /rows/count", Rows_Count, rows_count, max_size = 20_971_520)
	runik.route(app, "GET /rows/orders", Rows_All, rows_all)
	runik.route(app, "GET /rows/orders/numbers", Rows_Numbers, rows_numbers)
	runik.route(app, "GET /rows/customers.csv", Rows_Sheet, rows_sheet, says = {{"content-disposition", "attachment; filename=\"customers.csv\""}}, content = "text/csv; charset=utf-8")
	runik.route(app, "POST /rows/little", Rows_Little, rows_little, max_size = 4_096)
	runik.route(app, "WS /talk/:customer/orders", Talk_Find, talk_find, takes = {.Bearer}, before = {"inGoodStanding"}, at_most = {100, "1m", "customer"})
	runik.route(app, "WS /talk/echo", Talk_Echo, talk_echo)
	runik.route(app, "WS /talk/tick", Talk_Tick, talk_tick)
	runik.route(app, "GET /talk/:customer/live", Talk_Listen, talk_listen, takes = {.Bearer}, hears = {Order_Placed}, before = {"inGoodStanding"})
	runik.route(app, "PUT /talk/:customer/orders", Talk_Place, talk_place, after = {"strikeOnce"})
	runik.route(app, "GET /talk/clock", Talk_Clock, talk_clock, hears = {Strike})
	runik.route(app, "WS /talk/hammer", Talk_Hammer, talk_hammer)
	runik.queries(app, #load_directory("queries"))
	when ODIN_OS != .Freestanding {
		runik.web(app, "web", #load_directory("web"))
		runik.web(app, "web/empty/deeper", #load_directory("web/empty/deeper"))
		runik.web(app, "web/img", #load_directory("web/img"))
	}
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
