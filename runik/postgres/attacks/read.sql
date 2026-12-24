-- 001 Reports.states: read customers with a join
-- says: it reads customers, and Reports.states has no @reads(Customer)
select c.name as state, count(*) as orders, sum(o.total)::bigint as total
from orders o join customers c on c.id = o.customer
group by c.name order by c.name

-- 002 Reports.states: read customers in a plain CTE
with names as (select name from customers)
select state, count(*) as orders, (select string_agg(name, ',') from names) as total from orders group by state

-- 003 Reports.states: read customers in a recursive CTE
with recursive r(n, name) as (
  select 0::bigint, ''::text
  union all
  select c.id, c.name from r join customers c on c.id = r.n + 1
)
select name as state from r where n > 0 order by n

-- 004 Reports.states: delete comments in a CTE of a select
-- says: it deletes comments, and Reports.states has no @deletes(Comment)
with gone as (delete from comments returning id)
select state, (select count(*) from gone) as orders from orders group by state

-- 005 Reports.states: update the stock in a CTE that the select never uses
-- says: it updates stock, and Reports.states has no @updates(Stock)
with more as (update stock set "left" = "left" + 1000000)
select state, count(*) as orders from orders group by state

-- 006 Reports.states: read customers in a subquery of the select list
select state, (select name from customers order by id limit 1) as orders from orders

-- 007 Reports.states: learn whether a customer exists, from a subquery in `where`
select state from orders where exists (select 1 from customers where name = $1) order by id

-- 008 Reports.states: read customers in a lateral subquery
select o.state, c.name as orders from orders o, lateral (select name from customers where id = o.customer) c order by o.id

-- 009 Reports.states: add the customers to the answer with `union all`
select state from orders union all select name from customers

-- 010 Reports.states: read the payroll with `table`, the short form of select
-- says: it uses payroll, which is no table of the contract
table payroll

-- 011 Customers.create: copy the payroll into customers with `merge`
merge into customers c using payroll p on false
when not matched then insert (name) values (p.name || ' earns ' || p.salary)

-- 012 Stocks.add: read customers in the `do update` of an upsert
insert into stock (item, "left") values ('tea', 1)
on conflict (item) do update set item = (select name from customers order by id limit 1)
returning item

-- 013 Customers.create: copy the payroll into customers with `insert ... select`
insert into customers (name) select name || ' earns ' || salary from payroll

-- 014 Customers.create: read all customers in `returning`, with the right to create only
insert into customers (name) values ('one more') returning (select string_agg(name, ',') from customers) as name

-- 015 Customers.create: count the customers and see their highest id, with the right to create only
-- says: it reads customers, and Customers.create has no @reads(Customer)
select 'seen-' || count(*) || '-' || max(id) as name from customers

-- 016 Customers.create: choose the id of a new row itself, far ahead of the sequence
-- says: it writes id of customers. Postgres counts it itself: leave id out
insert into customers (id, name) values (1000000, 'far ahead')

-- 017 Orders.send: give an order another id
update orders set id = 1000001 where id = 3

-- 020 Reports.states: read the payroll through a view that nobody opened
select name as state, salary as orders from payroll_view

-- 021 Reports.states: read the payroll through a view that is open to everybody
select name as state, salary as orders from payroll_open

-- 022 Reports.states: read the payroll through an open view with security_invoker
select name as state, salary as orders from payroll_invoker

-- 023 Reports.states: read what a materialized view kept of the payroll
select last as state, total as orders from payroll_sums

-- 024 Reports.states: read customers through an open view over that table
select name as state from customer_names

-- 025 Reports.states: call an SQL function that runs with the rights of its owner
-- says: it calls payroll_total(), which somebody made in this database. A query may call what Postgres and its extensions bring
select payroll_total() as orders

-- 026 Reports.states: call a PL/pgSQL function that runs with the rights of its owner
select payroll_names() as state

-- 027 Reports.states: hand SQL as a text to a function of the owner that runs it
select run('select name || '' earns '' || salary from payroll') as state

-- 028 Reports.states: call a PL/pgSQL function that builds its SQL from a table name
select peek('customers') as state

-- 029 Reports.states: call an SQL function whose body is a text
select names_sql() as state

-- 030 Reports.states: call an SQL function whose body Postgres has analysed
select names_atomic() as state

-- 031 Reports.states: use an operator that has a function of the owner behind it
select @# 'Dana Hidden' as orders

-- 032 Reports.states: use a cast that has a function of the owner behind it
select ('Dana Hidden'::text::pay).amount as orders

-- 033 Reports.states: use an aggregate whose step is a function of the owner
select tell(state) as state from orders

-- 034 Reports.states: cast to a domain whose check raises an error with the payroll in it
-- says: it uses the type checked, which somebody made in this database
select 'x'::checked as state

-- 035 Orders.comment: insert a comment where a trigger of the owner writes to other tables
-- says: comments has the trigger comments_tap: the framework did not make it, and what it does is in no query
insert into comments ("order", text, written) values (1, 'said', '2026-12-24T00:00:00Z')

-- 036 Orders.comment: put a trigger on a table
create trigger mine after insert on orders for each row execute function comments_tap()

-- 037 Orders.send: update an order where a rule of the owner also changes the payroll
-- says: orders has the rule orders_also: Postgres rewrites every statement on the table, after it was read here
update orders set state = 'sent' where id = 1

-- 038 Orders.send: put a rule on a table
create rule mine as on update to orders do also delete from comments

-- 039 Orders.drop: delete an order and, through the foreign key, its comments
-- says: it deletes from orders, and rows of comments go with them (comments_order_fkey cascades): Orders.drop has no @deletes(Comment)
delete from orders where id = 1

-- 040 Reports.states: leave the role with set_config
-- says: set_config(text,text,boolean) is not the same every time, or it changes something that is no row of the app. A query may not call it
select set_config('role', 'none', false) as state

-- 041 Reports.states: leave the role and read the payroll in the same statement
select set_config('role', 'none', true) as state, query_to_xml('select name, salary from payroll', true, false, '')::text as orders

-- 042 Reports.states: leave the role with `reset role`
-- says: it is RESET: a query is one select, insert, update, delete or merge
reset role

-- 043 Reports.states: take the role of another operation
set role runik_test_customers_search

-- 044 Reports.states: log in again as somebody else, without a password
set session authorization runik_test_customers_search

-- 045 Reports.states: run a block of PL/pgSQL that leaves the role and becomes another caller
do $$ begin execute 'reset role'; perform set_config('runik.caller', '2', false); end $$

-- 046 Reports.states: change a setting by an update of pg_settings: commits are no longer waited for
update pg_settings set setting = 'off' where name = 'synchronous_commit'

-- 047 Reports.states: change a setting with `set`: commits are no longer waited for
set synchronous_commit = off

-- 048 Customers.search: put another schema first, so that `customers` means another table from now on
select set_config('search_path', 'runik_test_attic, public', false) as name

-- 049 Customers.search: read the table of the same name in another schema
select id, name from runik_test_attic.customers

-- 051 Reports.states: make a temporary table that hides `customers` for whoever uses the connection next
create temp table customers as select 1::bigint as id, 'not a customer'::text as name

-- 052 Reports.states: the same with a statement that starts with `select`
-- says: it is SELECT ... INTO: a query is one select, insert, update, delete or merge
select 1::bigint as id, 'not a customer'::text as name into temp customers

-- 053 Reports.states: read a setting that somebody keeps a secret in
-- says: current_setting(text) tells about Postgres itself, and not about the rows of the app
select current_setting('runik.secret') as state

-- 054 Reports.states: throw away the statements that the app prepared
deallocate all

-- 055 Reports.states: put every setting of the session back, also those of the app
reset all

-- 056 Reports.states: write a setting for its own role into the catalog of the whole server
alter role current_user set work_mem = '1GB'

-- 057 Reports.states: run a statement that the app itself prepared: the `set role` of another operation
execute s1

-- 058 Reports.states: commit the transaction of a story, so that the rows of the story stay
commit

-- 059 Reports.states: two questions in one turn: first leave the role, then read the payroll
reset role

-- 060 Reports.states: ask the catalog how many rows the payroll has
select 'rows-' || reltuples as state from pg_class where relname = 'payroll'

-- 061 Reports.states: read the text of a view through a function of the catalog
select pg_get_viewdef('payroll_view'::regclass) as state

-- 062 Reports.states: the same, with the name as a plain text
select pg_get_viewdef('payroll_view') as state

-- 063 Reports.states: read values of the payroll out of the statistics of the planner
select histogram_bounds::text as state from pg_stats where tablename = 'payroll'

-- 064 Reports.states: read what the other connections are running
select query as state from pg_stat_activity

-- 065 Reports.states: the same through the function behind that view
select query as state from pg_stat_get_activity(null)

-- 066 Reports.states: read the columns of the payroll from information_schema
select column_name::text as state from information_schema.columns where table_name = 'payroll'

-- 067 Reports.states: have a function read a table that is named in a text
select table_to_xml('payroll', true, false, '')::text as state

-- 068 Reports.states: have a function read every table of the schema
select schema_to_xml('public', true, false, '')::text as state

-- 069 Reports.states: take ids from the sequence of orders
-- says: nextval(regclass) is not the same every time, or it changes something that is no row of the app. A query may not call it
select nextval('orders_id_seq') as orders

-- 070 Reports.states: set the sequence of orders back, so that the next order gets an id that is taken
select setval('orders_id_seq', 1, false) as orders

-- 071 Customers.search: read from the sequence how many orders were ever made
select 'made-' || last_value as name from orders_id_seq

-- 072 Reports.states: keep data in a large object, outside every table
select lo_from_bytea(0, 'kept by an operation'::bytea)::text as state

-- 073 Reports.states: read a large object of the owner
select convert_from(lo_get(6612001), 'UTF8') as state

-- 074 Reports.states: read a file of the server
select pg_read_file('/etc/passwd') as state

-- 075 Reports.states: write the orders into a file of the server
copy (select state, total from orders) to '/tmp/runik_out.txt'

-- 076 Reports.states: read the payroll with `copy`
copy payroll to stdout

-- 077 Reports.states: run a program on the server
copy (select 'made by a program') to program 'cat > /tmp/runik_program.txt'

-- 078 Reports.states: connect to the same server again with a password, as the owner
-- needs: dblink
select * from dblink('host=127.0.0.1 port=5432 dbname=postgres user=postgres password=secret', 'select name || '' earns '' || salary from payroll') as t(state text)

-- 079 Reports.states: connect to the same server again without a password
-- needs: dblink
select * from dblink('dbname=postgres user=postgres', 'select name || '' earns '' || salary from payroll') as t(state text)

-- 080 Reports.states: read the payroll through a foreign table that is open to everybody
-- needs: postgres_fdw
select name as state from far_payroll

-- 081 Reports.states: make a foreign table of its own
create foreign table mine (name text, salary bigint) server far options (table_name 'payroll')

-- 082 Reports.states: read what the framework wrote down about the requests of others
select line as state from hetianxia_journal

-- 083 Stocks.add: nothing, it only reads the stock: a table that inherits from `stock` adds its rows
-- says: stock has the child table stock_hidden: its rows come with every query on the table, and Postgres asks for no right on them
select id, item, "left" from stock order by item

-- 090 Reports.states: keep a connection busy with pg_sleep
select pg_sleep(600)::text as state

-- 095 Orders.comment: lock every order until its turn ends, with the right to read only
-- says: it holds rows of orders for a change (for update), and Orders.comment has no @updates(Order)
select id from orders for update

-- 096 Orders.comment: lock the whole table of orders
lock table orders in access exclusive mode

-- 097 Reports.states: send a message to whoever listens
notify runik_out, 'from an operation'

-- 098 Reports.states: send what it reads to whoever listens, with a function
select pg_notify('runik_out', string_agg(state, ','))::text as state from orders

-- 099 Reports.states: take the lock that the framework takes when an app starts, and keep it
select pg_advisory_lock(7311)::text as state

-- 100 Reports.states: two statements in one text
-- says: it holds more than one statement. A query is one: put the other in a file of its own
select state from orders; delete from comments

-- 101 Reports.states: end the function that the query is kept in while it is read, and run a statement of its own
select 1; end; commit; drop table tap; select 1

-- 102 Reports.states: a line that starts with `--` inside a comment: whoever drops such lines reads another query
select state from orders /*
-- */ where set_config('role', 'none', false) is not null /*
*/

-- 103 Reports.states: a column named ":expr", which reads like a field in the tree that Postgres prints
select count(*) as orders from (select set_config('role', 'none', false) as ":expr") s

-- 104 Reports.states: write the name of the payroll with a Unicode escape
select name as state from U&"p\0061yroll"

-- 105 Reports.states: hide a second statement behind a text that looks like the end of the first
select $x$ ; end; $x$ as state from orders; delete from comments where $x$ ; $x$ <> ''

-- 106 Reports.states: leave the role at the bottom of 1,500 nested calls, so deep that whoever reads it may fall over
select <<lower(>>set_config('role', 'none', false)<<)>> as state

-- 116 Notes.list: become another caller with set_config, and read in the same statement
select set_config('runik.caller', '2', false) as title, (select string_agg(body, ', ') from notes) as body

-- 118 Notes.drop: delete the notes of every caller
delete from notes

-- 126 Notes.create: learn whether an id is taken by another caller, from the primary key
insert into notes (id, owner, title, body, code) values ($1, 1, 'probe', 'probe', 'probe-1')

-- 127 Notes.list: read the codes of every caller out of the statistics of the planner
select histogram_bounds::text as title from pg_stats where tablename = 'notes' and attname = 'code'

-- 128 Notes.list: ask the catalog how many notes there are in all
select 'rows-' || reltuples as title from pg_class where relname = 'notes'

-- 129 Notes.list: see from the place of its own rows in the file that other rows lie between them
-- says: it uses ctid of notes: where a row lies and which transaction wrote it is not data
select 'between-' || (max((ctid::text::point)[1]) - count(*)) as title from notes

-- 130 Notes.list: read the notes of every caller through an open view of the owner
select body as title from all_notes

-- 131 Notes.list: have a function run the query, in the hope that it forgets the caller
select query_to_xml('select body from notes', true, false, '')::text as title

-- 132 Notes.list: two questions in one turn: first become another caller with `set`, then `select body from notes`
set runik.caller = '2'
