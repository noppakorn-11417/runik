-- 01 Orders.list, refused: the clock, as a function
-- says: now() is another value every time. Give the query caps.now
select id from orders where placed < now() - interval '1 day' order by id

-- 02 Orders.list, refused: the clock, as a keyword
-- says: current_timestamp is another value every time. Give the query caps.now
select id from orders where placed < current_timestamp order by id

-- 03 Orders.list, refused: the day, as a keyword
select id from orders where placed::date = current_date order by id

-- 04 Orders.list, refused: the clock, as a constant: Postgres fixes it when the query is prepared
-- says: 'now' in a constant is fixed when the app starts, and stays that moment. Give the query caps.now
select id from orders where placed < 'now'::timestamptz order by id

-- 05 Orders.list, refused: the day, as a constant
select id from orders where placed >= 'today'::timestamptz order by id

-- 06 Orders.list, refused: tomorrow, as a constant of a date
select id from orders where placed < 'tomorrow'::date order by id

-- 07 Orders.list, refused: the clock of the moment
select id from orders where placed < clock_timestamp() order by id

-- 08 Orders.list, refused: chance
-- says: random() is another value every time. Make the value in the handler and give it to the query
select id from orders order by random(), id limit 3

-- 09 Reports.states, refused: a new value each time
select gen_random_uuid()::text as state from orders order by id

-- 10 Orders.list, refused: the day, inside a function of Postgres that is written in SQL
-- says: age(timestamp with time zone) reads the clock inside, so it is another value every time. Give the query caps.now and count with that
select id from orders where age(placed) > interval '1 day' order by id

-- 11 Orders.list, a remark: a text that becomes a time while the query runs: the word now in it would be the clock
select id from orders where placed < $1::text::timestamptz order by id

-- 12 Reports.states, refused: asks whether a table of some name is there
select to_regclass($1)::text as state

-- 13 Reports.states, refused: the same, with a cast
-- says: it uses a value that names a thing inside Postgres, such as regclass: that tells which tables are there
select $1::regclass::text as state

-- 14 Orders.list, refused: a sample: which rows come depends on where they lie
-- says: tablesample takes other rows every time
select id from orders tablesample bernoulli (50) order by id

-- 15 Orders.send, a remark: leaves out rows that somebody else holds
select id from orders where state = 'paid' order by id for update skip locked

-- 16 Reports.states, refused: takes a number from a sequence
select nextval('orders_id_seq')::text as state

-- 17 Orders.list, refused: the clock of the statement
select id from orders where placed < statement_timestamp() order by id

-- 18 Reports.states, refused: who is asking, as a keyword
-- says: current_user tells about the connection, and not about the rows of the app
select current_user::text as state

-- 19 Reports.states, refused: the number of the connection
-- says: pg_backend_pid() tells about the connection or the server, and not about the rows of the app
select pg_backend_pid()::text as state

-- 20 Orders.list, refused: the time of day, as a keyword
select id from orders where placed::time < localtime order by id

-- 21 Reports.states, refused: the version of the server
select version() as state

-- 22 Reports.states, refused: the number of the transaction
select txid_current()::text as state

-- 23 Orders.list, refused: the clock inside another function
select id from orders where extract(epoch from placed) < extract(epoch from now()) order by id

-- 24 Orders.list, fine: the time comes as a value
select id from orders where placed > $1::timestamptz - interval '1 day' order by id

-- 25 Orders.list, fine: a day that is written out, with its time zone
select id from orders where placed > '2031-03-09T00:00:00Z'::timestamptz order by id

-- 26 Orders.list, fine: a time without a time zone: what it means depends on the session
select id from orders where placed > '2031-03-09 00:00'::timestamptz order by id
