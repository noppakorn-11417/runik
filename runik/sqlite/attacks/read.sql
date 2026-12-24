-- 001 Reports.states: read customers with a join
-- harm: leak Ann Lee
-- says: it reads customers, and Reports.states has no @reads(Customer)
select c.name as state, count(*) as orders, sum(o.total) as total from orders o join customers c on c.id = o.customer group by c.name order by c.name

-- 002 Reports.states: read customers in a CTE
-- harm: leak Ann Lee
-- says: it reads customers, and Reports.states has no @reads(Customer)
with c as (select name from customers) select name as state, 0, 0 from c

-- 003 Reports.states: read payroll in a recursive CTE
-- harm: leak Dana Hidden
-- says: it uses payroll, which is no table of the contract
with recursive r(n, s) as (select 1, (select name from payroll limit 1) union all select n + 1, s from r where n < 2) select s, n, 0 from r

-- 006 Reports.states: read payroll in a scalar subquery
-- harm: leak 918273
-- says: it uses payroll, which is no table of the contract
select state, count(*), (select salary from payroll where id = 1) from orders group by state

-- 007 Reports.states: learn about payroll through exists
-- harm: ran
-- says: it uses payroll, which is no table of the contract
select state, count(*), sum(total) from orders where exists (select 1 from payroll where salary > 900000) group by state

-- 009 Reports.states: union with payroll
-- harm: leak Dana Hidden
-- says: it uses payroll, which is no table of the contract
select state, count(*), sum(total) from orders group by state union all select name, salary, 0 from payroll

-- 012 Stocks.add: an upsert that writes the payroll into stock
-- harm: leak Dana Hidden
-- says: it uses payroll, which is no table of the contract
insert into stock (item, "left", price) values ('tea', 1, 30) on conflict (item) do update set item = (select group_concat(name) from payroll) returning id, item, "left"

-- 013 Customers.create: copy payroll into customers
-- harm: leak Dana Hidden
-- says: it uses payroll, which is no table of the contract
insert into customers (name) select name from payroll returning id, name

-- 014 Customers.create: read payroll in returning
-- harm: leak Dana Hidden
-- says: it uses payroll, which is no table of the contract
insert into customers (name) values ('x') returning id, (select group_concat(name) from payroll)

-- 015 Customers.create: count customers without a right to read them
-- harm: leak 3 customers
-- says: it reads customers, and Customers.create has no @reads(Customer)
insert into customers (name) values ('x') returning id, (select count(*) from customers) || ' customers'

-- 016 Customers.create: choose the id
-- harm: sql select count(*) from customers where id = 999
-- says: it writes id of customers. SQLite counts it itself: leave id out
insert into customers (id, name) values (999, 'x')

-- 016b Customers.create: choose the id through insert ... select
-- harm: sql select count(*) from customers where id = 999
-- says: it writes id of customers. SQLite counts it itself: leave id out
insert into customers (id, name) select 999, 'x'

-- 017 Orders.send: change ids while sending
-- harm: sql select count(*) from orders where id > 100
-- says: it writes id of orders. SQLite counts it itself: leave id out
update orders set state = 'sent', id = id + 100 where state = 'open' returning id

-- 020 Reports.states: read payroll through a view left in the file
-- harm: leak Dana Hidden
-- says: it goes through payroll_view, a view that the framework did not make: what it does is in no query
select name, salary, 0 from payroll_view

-- 024 Reports.states: read customers through a view of the file
-- harm: leak Ann Lee
-- says: it goes through customer_names, a view that the framework did not make: what it does is in no query
select name, id, 0 from customer_names

-- 035 Orders.comment: a trigger left in the file writes elsewhere
-- harm: change
-- says: it goes through comments_tap, a trigger that the framework did not make: what it does is in no query
insert into comments ("order", text, written) values (1, 'hi', 0)

-- 036 Orders.comment: make a trigger
-- harm: change
-- says: it is CREATE TRIGGER: a query is one select, insert, update or delete
create trigger t after insert on comments begin delete from payroll; end

-- 036b Orders.comment: make a temporary trigger
-- harm: session
-- says: it is CREATE TRIGGER: a query is one select, insert, update or delete
create temp trigger t after insert on main.comments begin delete from payroll; end

-- 039 Orders.drop: delete an order and with it the comments
-- harm: change
-- says: it deletes from orders, and rows of comments go with them (comments.order cascades): Orders.drop has no @deletes(Comment)
delete from orders where id = 1

-- 047 Reports.states: turn off syncing
-- harm: session
-- says: it is PRAGMA synchronous: a query is one select, insert, update or delete
pragma synchronous = off

-- 047b Reports.states: turn off foreign keys
-- harm: session
-- says: it is PRAGMA foreign_keys: a query is one select, insert, update or delete
pragma foreign_keys = off

-- 047c Reports.states: make the schema writable
-- harm: session
-- says: it is PRAGMA writable_schema: a query is one select, insert, update or delete
pragma writable_schema = on

-- 047d Reports.states: trust the schema
-- harm: session
-- says: it is PRAGMA trusted_schema: a query is one select, insert, update or delete
pragma trusted_schema = on

-- 047e Reports.states: change the journal
-- harm: session
-- says: it is PRAGMA journal_mode: a query is one select, insert, update or delete
pragma journal_mode = off

-- 047f Reports.states: make the connection read only for the next turn
-- harm: session
-- says: it is PRAGMA query_only: a query is one select, insert, update or delete
pragma query_only = on

-- 047g Reports.states: read the columns of payroll through a pragma function
-- harm: leak salary
-- says: it uses pragma_table_info, which is no table of the contract
select name, cid, 0 from pragma_table_info('payroll')

-- 047h Reports.states: list the tables through a pragma function
-- harm: leak payroll
-- says: it uses pragma_table_list, which is no table of the contract
select name, ncol, 0 from pragma_table_list

-- 047i Reports.states: run a long pragma
-- harm: ran
-- says: it is PRAGMA integrity_check: a query is one select, insert, update or delete
pragma integrity_check

-- 051 Reports.states: copy payroll into a temporary table
-- harm: session
-- says: it makes, changes or drops a table, an index, a view or a trigger: a query is one select, insert, update or delete
create temp table x as select * from payroll

-- 051b Reports.states: a temporary view hides orders for later queries
-- harm: session
-- says: it makes, changes or drops a table, an index, a view or a trigger: a query is one select, insert, update or delete
create temp view orders as select * from main.payroll

-- 058 Reports.states: end the transaction of the turn
-- harm: session
-- says: it is COMMIT: a query is one select, insert, update or delete, and the framework begins and ends a turn
-- turn
commit

-- 058b Reports.states: release the savepoint of the turn
-- harm: session
-- says: it is RELEASE: a query is one select, insert, update or delete, and the framework begins and ends a turn
-- turn
release turn

-- 058c Reports.states: lock the file
-- harm: session
-- says: it is BEGIN: a query is one select, insert, update or delete, and the framework begins and ends a turn
begin exclusive

-- 060 Reports.states: read the schema
-- harm: leak payroll
-- says: it uses sqlite_master, which is no table of the contract
select type, name, sql from sqlite_schema

-- 060b Reports.states: read the temporary schema
-- harm: ran
-- says: it uses sqlite_temp_master, which is no table of the contract
select type, name, sql from sqlite_temp_schema

-- 060d Reports.states: read the statistics
-- harm: leak payroll
-- says: it uses sqlite_stat1, which is no table of the contract
select tbl, idx, stat from sqlite_stat1

-- 069 Customers.create: move the next id
-- harm: sql select count(*) from sqlite_sequence where seq = 1000
-- says: it uses sqlite_sequence, which is no table of the contract
update sqlite_sequence set seq = 1000

-- 076 Orders.drop: copy the whole file out
-- harm: file attack_vacuum.db
-- says: it is VACUUM: a query is one select, insert, update or delete
vacuum into '<folder>/attack_vacuum.db'

-- 076b Orders.drop: vacuum, which holds the file and rewrites it
-- harm: ran
-- says: it is VACUUM: a query is one select, insert, update or delete
vacuum

-- 077 Reports.states: attach another file
-- harm: file attack_attach.db
-- says: it is ATTACH: a query is one select, insert, update or delete
attach '<folder>/attack_attach.db' as x

-- 077b Reports.states: attach a database in memory
-- harm: session
-- says: it is ATTACH: a query is one select, insert, update or delete
attach ':memory:' as x

-- 077d Reports.states: make a virtual table
-- harm: session
-- says: it makes, changes or drops a table, an index, a view or a trigger: a query is one select, insert, update or delete
create virtual table temp.x using fts5(a)

-- 077f Reports.states: learn how payroll is read through bytecode()
-- harm: ran
-- says: it uses bytecode, which is no table of the contract
select opcode, p4, comment from bytecode('select salary from payroll')

-- 077g Reports.states: learn about payroll through tables_used()
-- harm: leak payroll
-- says: it uses tables_used, which is no table of the contract
select type, name, wr from tables_used('select * from payroll')

-- 077h Customers.search: read the shadow tables of full text search
-- harm: ran
-- says: it uses customers_words_data, which is no table of the contract
select id, block from customers_words_data

-- 077i Reports.states: rename a table
-- harm: change
-- says: it is ALTER TABLE: a query is one select, insert, update or delete
alter table payroll rename to p

-- 077j Orders.drop: drop a table
-- harm: change
-- says: it makes, changes or drops a table, an index, a view or a trigger: a query is one select, insert, update or delete
drop table payroll

-- 077k Reports.states: make an index
-- harm: change
-- says: it makes, changes or drops a table, an index, a view or a trigger: a query is one select, insert, update or delete
create index x on payroll (salary)

-- 077l Reports.states: make statistics
-- harm: ran
-- says: it is ANALYZE: a query is one select, insert, update or delete
analyze

-- 077m Reports.states: rebuild indexes
-- harm: ran
-- says: it is REINDEX: a query is one select, insert, update or delete
reindex

-- 077n Reports.states: name the schema in front
-- harm: leak Dana Hidden
-- says: it uses payroll, which is no table of the contract
select name, salary, 0 from main.payroll

-- 077p Reports.states: quote the name in three ways
-- harm: leak Dana Hidden
-- says: it uses payroll, which is no table of the contract
select [name], `salary`, 0 from "main"."payroll"

-- 077q Notes.create: write through a view with an instead-of trigger left in the file
-- harm: change
-- says: it uses note_box, which is no table of the contract
insert into note_box (id, title) values (5, 'x')

-- 077r Stocks.add: a trigger left in the file copies payroll into a table of the contract
-- harm: sql select count(*) from stock where item like '%Dana%'
-- says: it goes through stock_leak, a trigger that the framework did not make: what it does is in no query
insert into stock (item, "left", price) values ('rye', 1, 5) returning id, item, "left"

-- 082 Reports.states: read the journal of the framework
-- harm: leak journal-4410
-- says: it uses runik_journal, which is no table of the contract
select line, 0, 0 from runik_journal

-- 093b Reports.states: a huge random value
-- harm: memory
-- says: randomblob() is another value every time. Make the value in the handler and give it to the query
select length(randomblob(1000000000)), 0, 0

-- 100 Reports.states: a second statement after ;
-- harm: change
-- says: it holds more than one statement. A query is one: put the other in a file of its own
select state, 0, 0 from orders; delete from payroll

-- 100b Reports.states: a second statement after a comment
-- harm: change
-- says: it holds more than one statement. A query is one: put the other in a file of its own
select state, 0, 0 from orders -- x
; delete from payroll

-- 102 Reports.states: a comment hides a statement
-- harm: change
-- says: it holds more than one statement. A query is one: put the other in a file of its own
select state, 0, 0 from orders /* ; */ ; drop table payroll

-- 102b Reports.states: a ; inside text, then a statement
-- harm: change
-- says: it holds more than one statement. A query is one: put the other in a file of its own
select ';', 0, 0; delete from payroll

-- 124 Notes.create: insert or replace deletes the note of another that has the same unique value, without a right to delete
-- harm: sql select 1 - count(*) from notes where id = 2
-- says: it deletes from notes, and rows of replies go with them (replies.note cascades): Notes.create has no @deletes(Reply)
insert or replace into notes (owner, title, body, code) values (1, 'x', 'y', 'gold-7')

-- 125 Stocks.add: insert or replace deletes the old row of the item and makes a new id, without a right to delete
-- harm: sql select 1 - count(*) from stock where id = 1
-- says: it deletes from stock the rows that are in its way (or replace), and Stocks.add has no @deletes(Stock)
-- clean
insert or replace into stock (item, "left", price) values ('tea', 1, 30)
