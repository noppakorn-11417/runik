-- create_customer Customers.create: a customer, and its id
-- touches: creates customers (name); reads customers (id)
insert into customers (name) values (?1) returning id

-- create_in_capitals Customers.create: the same, with names in other capitals than the file
-- touches: creates customers (name); reads customers (id)
insert into Customers (NAME) values (?1) returning ID

-- rename Customers.rename: a new name, by the id that the handler has
-- touches: reads customers (id); updates customers (name)
update customers set name = ?2 where id = ?1 returning id

-- drop_stock Stocks.drop: an item, by its id
-- touches: deletes stock (); reads stock (id)
delete from stock where id = ?1

-- note Notes.create: a note of an owner, whom a table that is no table of the contract has
-- touches: creates notes (body, code, owner, title)
insert into notes (owner, title, body, code) values (?1, ?2, ?3, ?4)

-- reply Notes.reply: a reply to a note: the foreign key looks at notes, which the operation may not read
-- touches: creates replies (note, owner, text)
insert into replies (owner, note, text) values (?1, ?2, ?3)

-- comment Orders.comment: a comment on an order, which answers none
-- touches: creates comments (order, text, written); reads comments (id)
insert into comments ("order", text, written) values (?1, ?2, ?3) returning id

-- take_one Orders.pay: one less of an item
-- touches: reads stock (id, item, left); updates stock (left)
update stock set "left" = "left" - 1 where item = ?1 returning id

-- total Reports.states: a function in capital letters
-- touches: reads orders (id, total)
select ABS(total) as total from orders where id = ?1

-- ids Customers.search: the ids of the words of a name, from JSON
-- says: goes through all of customers
-- touches: reads customers (id, name)
select c.id from customers c, json_each(?1) w where c.name like '%' || w.value || '%'
