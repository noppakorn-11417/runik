-- empty Reports.states: nothing but a comment
-- says: it is empty: a query is one select, insert, update or delete
-- nothing

-- explain Reports.states: a program, and no rows
-- says: it is EXPLAIN: a query is one select, insert, update or delete
explain select state from orders

-- creates Reports.states: a new customer
-- says: it creates customers, and Reports.states has no @creates(Customer)
insert into customers (name) values (?1)

-- updates Reports.states: a state
-- says: it updates orders, and Reports.states has no @updates(Order)
update orders set state = 'sent' where id = ?1

-- select_inside Customers.create: a select, which an operation without @reads may not have, also when it reads nothing but the id
-- says: it reads customers, and Customers.create has no @reads(Customer)
insert into customers (name) select 'x' returning id

-- returns_the_name Customers.create: what it has just written, which needs @reads
-- says: it reads customers, and Customers.create has no @reads(Customer)
insert into customers (name) values (?1) returning id, name

-- key Notes.reply: the note that a reply points at, which a foreign key may read and the operation may not
-- says: it reads replies, and Notes.reply has no @reads(Reply)
insert into replies (owner, note, text) values (?1, ?2, ?3) returning id, note

-- tags_go_too Every: a note, and with it its tags, in a table that is no table of the contract
-- says: it uses note_tags, which is no table of the contract
delete from notes where id = ?1

-- now Orders.list: the clock, in a constant
-- says: 'now' is the clock, another value every time. Give the query caps.now
select id from orders where placed < unixepoch('NOW') * 1000000 order by id

-- today Orders.list: the clock, as a date of nothing
-- says: date() without a moment is the clock, another value every time. Give the query caps.now
select id from orders where date(placed / 1000000, 'unixepoch', '+7 hours') = date() order by id

-- keyword Orders.list: the clock, as a keyword
-- says: current_timestamp is another value every time. Give the query caps.now
select id from orders where placed < current_timestamp order by id

-- localtime Reports.states: the time zone of the machine
-- says: 'localtime' is the time zone of the machine, and another machine has another one. Give the query an offset, such as '+7 hours'
select date(placed / 1000000, 'unixepoch', 'localtime') as state, count(*) as orders from orders group by 1

-- chance Orders.list: chance
-- says: random() is another value every time. Make the value in the handler and give it to the query
select id from orders order by random(), id limit 3

-- changes Reports.states: what the connection did before
-- says: changes() tells about the connection, and not about the rows of the app
select changes() as state

-- version Reports.states: the version of SQLite
-- says: sqlite_version() tells about SQLite itself, and not about the rows of the app
select sqlite_version() as state

-- search Customers.search: a function of full text search, which a query may not call
-- says: highlight() is not the same every time, or it changes something that is no row of the app. A query may not call it
select highlight(name, 0, '[', ']') as name from customers
