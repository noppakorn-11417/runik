// Handlers for the generated file next to this one, to show that it compiles and that the framework
// takes it. They do as little as they can.
package everything

import runik "../../../runik"
import "core:fmt"
import "core:log"

headers_read :: proc(caps: ^Headers_Read_Caps, input: Headers_Read_Request) -> (seen: Seen_Customer, err: Headers_Read_Error) {
	customer := runik.read(&caps.customers, input.id, Not_Found{"no such customer"}) or_return
	log.infof("%s has seen %v of %d, %s", input.key, input.if_none_match, input.most, input.trace)
	return {etag = fmt.aprintf(`"%s"`, customer.name), last_modified = input.if_modified_since, customer = {customer.id, customer.name}}, nil
}

headers_create :: proc(caps: ^Headers_Create_Caps, input: Headers_Create_Request) -> Headers_Create_Answer {
	customer := runik.create(&caps.customers, Customer{name = input.name})
	return {location = fmt.aprintf("/headers/%d", i64(customer.id)), customer = {customer.id, customer.name}}
}

headers_replace :: proc(caps: ^Headers_Replace_Caps, input: Headers_Replace_Request) -> Headers_Replace_Answer {
	return {location = "/headers/1", body = {value = f64(len(input.key))}}
}

headers_flat :: proc(caps: ^Headers_Flat_Caps, input: Headers_Flat_Request) -> Headers_Flat_Answer {
	return {left = 3, name = input.name, since = caps.now}
}

headers_later :: proc(caps: ^Headers_Later_Caps) -> i32 {
	return 5
}

headers_nothing :: proc(caps: ^Headers_Nothing_Caps) {}

headers_csv :: proc(caps: ^Headers_Csv_Caps) -> string {
	return "a,b\n1,2\n"
}

headers_drawing :: proc(caps: ^Headers_Drawing_Caps) -> Headers_Drawing_Answer {
	return {etag = `"1"`, image = runik.Bytes(transmute([]byte)string("<svg/>"))}
}

headers_back :: proc(caps: ^Headers_Back_Caps, input: Headers_Back_Request) -> (answer: Headers_Back_Answer, err: Headers_Back_Error) {
	if input.id == 0 {
		return {}, Not_Found{"no such customer"}
	}
	return {location = fmt.aprintf("/headers/%d", i64(input.id))}, nil
}

headers_away :: proc(caps: ^Headers_Away_Caps) -> Headers_Away_Answer {
	return {location = "https://example.com/"}
}

headers_count :: proc(caps: ^Headers_Count_Caps, input: Headers_Count_Request) -> i32 {
	log.infof("%s with %s", input.text, input.all[0].name if len(input.all) > 0 else "nothing")
	return max(input.least, i32(len(input.all)))
}

headers_show :: proc(caps: ^Headers_Show_Caps, input: Headers_Show_Request) -> (seen: Seen_Customer, err: Headers_Show_Error) {
	customer := runik.read(&caps.customers, input.id, Not_Found{"no such customer"}) or_return
	return {etag = `W/"1"`, customer = {customer.id, customer.name}}, nil
}

forms_keep :: proc(caps: ^Forms_Keep_Caps, input: Forms_Keep_Request) -> (answer: Forms_Keep_Answer, err: Forms_Keep_Error) {
	if len(input.photo.contents) == 0 {
		return {}, Not_Found{"there is nothing in it"}
	}
	log.infof("%s: %s of %d bytes, and %d more", input.caption, input.photo.filename.? or_else "a file", len(input.photo.contents), len(input.more))
	return {location = input.next}, nil
}

forms_rename :: proc(caps: ^Forms_Rename_Caps, input: Forms_Rename_Request) {
	log.info("LOUD" if input.is_loud else "quiet", input.name)
}

files_keep :: proc(caps: ^Files_Keep_Caps, input: Files_Keep_Request) {
	log.infof("%s of %d bytes", input.photo.content_type.? or_else "something", len(input.photo.contents))
}

files_show :: proc(caps: ^Files_Show_Caps, input: Files_Show_Request) -> (answer: Files_Show_Answer, err: Files_Show_Error) {
	return {etag = `"1"`, photo = {contents = runik.Bytes(transmute([]byte)string("<svg/>")), content_type = "image/svg+xml", filename = "ก.svg"}}, nil
}

files_bare :: proc(caps: ^Files_Bare_Caps) -> runik.File {
	return {}
}

rows_take :: proc(caps: ^Rows_Take_Caps, input: Rows_Take_Request) -> (answer: Rows_Take_Answer, err: Rows_Take_Error) {
	answer = caps.so_far
	if len(input.orders) == 0 {
		answer.etag = fmt.aprintf(`"%d"`, answer.taken.count)
		return
	}
	orders := make([]Order, len(input.orders))
	for lines, i in input.orders {
		if len(lines) == 0 {
			return {}, Not_Found{"an order without a line"}
		}
		orders[i] = {placed_at = caps.now, lines = lines, customer = input.customer, total = Money(len(lines))}
		answer.taken.largest = max(answer.taken.largest.? or_else 0, orders[i].total)
		answer.taken.last = lines
	}
	if !input.is_trial {
		runik.create_many(&caps.orders, orders)
	}
	answer.taken.count += i32(len(orders))
	return
}

rows_count :: proc(caps: ^Rows_Count_Caps, input: Rows_Count_Request) -> i64 {
	return caps.so_far + i64(len(input.lines))
}

rows_all :: proc(caps: ^Rows_All_Caps, input: Rows_All_Request) -> ([]Order, Rows_All_Error) {
	if caps.sent.count == 0 && len(runik.find(&caps.orders, limit = 1)) == 0 {
		return nil, Not_Found{"nobody has ordered anything"}
	}
	if state, is_named := input.state.?; is_named {
		return runik.find(&caps.orders, "state", state, after = caps.sent.last.id, limit = caps.sent.room), nil
	}
	return runik.find(&caps.orders, after = caps.sent.last.id, limit = caps.sent.room), nil
}

rows_numbers :: proc(caps: ^Rows_Numbers_Caps) -> []Order_Id {
	orders := runik.find(&caps.orders, after = caps.sent.last, limit = caps.sent.room)
	numbers := make([]Order_Id, len(orders))
	for order, i in orders {
		numbers[i] = order.id
	}
	return numbers
}

rows_sheet :: proc(caps: ^Rows_Sheet_Caps) -> []string {
	customers := runik.find(&caps.customers, limit = caps.sent.room)
	if caps.sent.count >= i64(len(customers)) {
		return nil
	}
	lines := make([]string, len(customers))
	for customer, i in customers {
		lines[i] = fmt.aprintf("%d,%q", customer.id, customer.name)
	}
	return lines
}

rows_little :: proc(caps: ^Rows_Little_Caps, input: Rows_Little_Request) {
	log.info(input.text)
}

everything_known_program :: proc(caps: ^Everything_Known_Program_Caps, input: Everything_Known_Program_Request) -> Everything_Known_Program_Error {
	return Owes_Us{"nobody knows it"} if input.key == "" else nil
}

orders_create :: proc(caps: ^Orders_Create_Caps, input: Orders_Create_Request) -> Order {
	return runik.create(&caps.orders, Order{placed_at = caps.now, lines = input.lines, customer = input.customer, post_code = input.post_code})
}

orders_list :: proc(caps: ^Orders_List_Caps, input: Orders_List_Request) -> []Order {
	return runik.find(&caps.orders, "state", input.state, limit = int(input.limit), newest = true)
}

orders_read :: proc(caps: ^Orders_Read_Caps, input: Orders_Read_Request) -> (named: Named_Order, err: Orders_Read_Error) {
	order := runik.read(&caps.orders, input.id, Not_Found{"no such order"}) or_return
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
	if customer, found := runik.read(&caps.customers, order.customer.? or_else 0); found {
		named.name = customer.name
	}
	return
}

orders_show :: proc(caps: ^Orders_Show_Caps, input: Orders_Show_Request) -> (named: Named_Order, err: Orders_Show_Error) {
	order := runik.read(&caps.orders, input.id, Not_Found{"no such order"}) or_return
	return {id = order.id, state = order.state, lines = order.lines, paid_at = order.paid_at}, nil
}

orders_set_line :: proc(caps: ^Orders_Set_Line_Caps, input: Orders_Set_Line_Request) -> (order: Order, err: Orders_Set_Line_Error) {
	order = runik.read(&caps.orders, input.id, Not_Found{"no such order"}) or_return
	lines := runik.query_one(&caps.sql, #load("queries/lines.sql", string), i64, Not_Found{"no such order"}, input.id) or_return
	if i64(input.line_number) > lines {
		return {}, Not_Found{"no such line"}
	}
	order.lines[input.line_number - 1] = {input.item, input.count}
	runik.update(&caps.orders, order)
	return
}

orders_pay :: proc(caps: ^Orders_Pay_Caps, input: Orders_Pay_Request) -> Orders_Pay_Error {
	order := runik.read(&caps.orders, input.id, Not_Found{"no such order"}) or_return
	if order.state != .paying {
		return Already_Paid{"it is paid"}
	}
	order.state = .paid
	order.paid_at = caps.now
	runik.update(&caps.orders, order)
	return nil
}

orders_remove :: proc(caps: ^Orders_Remove_Caps, input: Orders_Remove_Request) {
	order, found := runik.read(&caps.orders, input.id)
	runik.drop(&caps.orders, input.id)
	if customer, is_known := order.customer.?; found && is_known && input.with_customer {
		runik.drop(&caps.customers, customer)
	}
}

visits_begin :: proc(caps: ^Visits_Begin_Caps, input: Visits_Begin_Request) -> (visitor: Visitor, err: Visits_Begin_Error) {
	customer := runik.read(&caps.customers, input.customer, Not_Found{"no such customer"}) or_return
	runik.fits(&caps.passwords, customer.password.? or_else "", input.password, Wrong_Password{"wrong password"}) or_return
	return Visitor{customer = customer.id, since = caps.now}, nil
}

visits_read :: proc(caps: ^Visits_Read_Caps) -> Visitor {
	return caps.caller
}

visits_renew :: proc(caps: ^Visits_Renew_Caps, input: Visits_Renew_Request) -> Visitor {
	visitor := caps.caller
	visitor.nick = input.nick
	return visitor
}

browsers_begin :: proc(caps: ^Browsers_Begin_Caps, input: Browsers_Begin_Request) -> (visitor: Visitor, err: Browsers_Begin_Error) {
	customer := runik.read(&caps.customers, input.customer, Not_Found{"no such customer"}) or_return
	runik.fits(&caps.passwords, customer.password.? or_else "", input.password, Wrong_Password{"wrong password"}) or_return
	return Visitor{customer = customer.id, since = caps.now}, nil
}

browsers_show :: proc(caps: ^Browsers_Show_Caps) -> Visitor {
	return caps.caller
}

browsers_renew :: proc(caps: ^Browsers_Renew_Caps) -> Visitor {
	return caps.caller
}

browsers_end :: proc(caps: ^Browsers_End_Caps) {}

everything_add_numbers :: proc(caps: ^Everything_Add_Numbers_Caps, input: Everything_Add_Numbers_Request) -> Sum {
	return {f64(input.tiny) + f64(input.u_medium) + input.double / 2}
}

everything_add_three :: proc(caps: ^Everything_Add_Three_Caps, input: Everything_Add_Three_Request) -> Money {
	return Money(input.a + input.b) + input.number
}

everything_echo :: proc(caps: ^Everything_Echo_Caps, input: Everything_Echo_Request) -> runik.Bytes {
	return input.data
}

everything_count_lines :: proc(caps: ^Everything_Count_Lines_Caps, input: Everything_Count_Lines_Request) -> Sum {
	return {f64(len(input.lines))}
}

everything_pick :: proc(caps: ^Everything_Pick_Caps, input: Everything_Pick_Request) -> runik.Json {
	return input.maybe.? or_else input.value
}

everything_keep :: proc(caps: ^Everything_Keep_Caps, input: Everything_Keep_Request) -> runik.Json {
	return input.document
}

talk_find :: proc(caps: ^Talk_Find_Caps, input: Talk_Find_Request) -> []Order {
	found: [dynamic]Order
	for order in runik.find(&caps.orders, "state", Order_State.paid) {
		if len(found) < int(input.most) && order.customer == caps.in_good_standing.id && order.lines[0].item == input.item {
			append(&found, order)
		}
	}
	return found[:]
}

talk_echo :: proc(caps: ^Talk_Echo_Caps, input: Talk_Echo_Request) -> runik.Bytes {
	return input.message
}

talk_tick :: proc(caps: ^Talk_Tick_Caps) {}

talk_listen :: proc(caps: ^Talk_Listen_Caps, input: Talk_Listen_Request) -> []Order {
	return runik.find(&caps.orders, newest = true, limit = int(input.most))
}

talk_place :: proc(caps: ^Talk_Place_Caps, input: Talk_Place_Request) -> Order {
	order := runik.create(&caps.orders, Order{state = .paying, placed_at = caps.now, lines = input.lines, customer = input.customer})
	runik.tell(&caps.order_placed, Order_Placed{input.customer, order})
	return order
}

talk_clock :: proc(caps: ^Talk_Clock_Caps) -> runik.Time {
	return caps.now
}

talk_hammer :: proc(caps: ^Talk_Hammer_Caps, input: Talk_Hammer_Request) {
	runik.tell(&caps.strike, Strike{input.times})
}

everything_strike_once :: proc(caps: ^Everything_Strike_Once_Caps) {
	runik.tell(&caps.strike, Strike{1})
}

admin_ping :: proc(caps: ^Admin_Ping_Caps) -> Empty {
	runik.wait(&caps.wait, runik.MILLISECOND)
	return {}
}

customers_rename :: proc(caps: ^Customers_Rename_Caps, input: Customers_Rename_Request) -> (name: Customer_Name, err: Customers_Rename_Error) {
	customer := runik.read(&caps.customers, input.id, Not_Found{"no such customer"}) or_return
	customer.name = input.name
	runik.update(&caps.customers, customer)
	return {customer.id, customer.name}, nil
}

customers_set_password :: proc(caps: ^Customers_Set_Password_Caps, input: Customers_Set_Password_Request) -> Customers_Set_Password_Error {
	customer := runik.read(&caps.customers, input.id, Not_Found{"no such customer"}) or_return
	customer.password = runik.hash(&caps.passwords, input.password)
	runik.update(&caps.customers, customer)
	return nil
}

everything_in_good_standing :: proc(caps: ^Everything_In_Good_Standing_Caps, input: Everything_In_Good_Standing_Request) -> (name: Customer_Name, err: Everything_In_Good_Standing_Error) {
	for order in runik.find(&caps.orders, "state", Order_State.paying) {
		if order.customer == input.customer {
			return {}, Owes_Us{"pay first"}
		}
	}
	customer := runik.read(&caps.customers, input.customer, Owes_Us{"no such customer"}) or_return
	return {customer.id, customer.name}, nil
}

everything_small_numbers :: proc(caps: ^Everything_Small_Numbers_Caps, input: Everything_Small_Numbers_Request) -> Everything_Small_Numbers_Error {
	return Not_Found{"no such order"} if input.id > 1000 else nil
}

everything_keep_look :: proc(caps: ^Everything_Keep_Look_Caps, input: Everything_Keep_Look_Request) {
	runik.create(&caps.looks, Look{order = input.id, line = fmt.aprintf("%s, %s, %d", caps.operation, input.seen.name, i64(caps.caller.customer))})
}

customer_orders_read :: proc(caps: ^Customer_Orders_Read_Caps, input: Customer_Orders_Read_Request) -> Named_Order {
	order, found := runik.read(&caps.orders, input.id)
	return {id = order.id, state = order.state, lines = order.lines, name = caps.in_good_standing.name if found else ""}
}

forms_press :: proc(caps: ^Forms_Press_Caps, input: Forms_Press_Request) {
	log.infof("%d with %d headers", i64(input.id), len(input.fields))
}

admin_note_admin :: proc(caps: ^Admin_Note_Admin_Caps) {
	log.infof("%s at %d", caps.operation, i64(caps.now))
}

everything_visitor_now :: proc(caps: ^Everything_Visitor_Now_Caps, input: Everything_Visitor_Now_Request) -> (visitor: Visitor, err: Everything_Visitor_Now_Error) {
	customer := runik.read(&caps.customers, input.customer, Logged_Out{"log in again"}) or_return
	return {customer = customer.id, since = caps.now, nick = input.nick}, nil
}
