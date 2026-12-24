-- every_row: an update without a where
-- says: changes every row of stock
update stock set "left" = 0

-- every_row_in_a_select: a delete without a where, inside a select
-- says: changes every row of comments
with gone as (delete from comments returning id) select count(*) as gone from gone

-- one_row: close, the update has a where
update stock set "left" = 0 where item = $1

-- rows_that_are_held: close, every row is held for a change and none is changed
select id from stock for update

-- every_row_that_is_there_already: close, an insert that changes the rows it runs into
insert into stock (item, "left") select item, 1 from stock on conflict (item) do update set "left" = excluded."left"

-- limit: ten rows, whichever come first
-- says: has a limit but no order: which rows it gives can change
select id, state from orders limit 10

-- limit_in_order: close, the ten rows have an order
select id, state from orders order by id limit 10

-- names: text in an order that no language has
-- says: sorts customers.name without a language: names that start with เ แ โ ใ ไ come after ฮ
select id, name from customers order by name, id

-- names_of_the_query_inside: the same order, one query further in
-- says: sorts customers.name without a language: names that start with เ แ โ ใ ไ come after ฮ
select count(*) as first from (select name from customers order by name limit 10) c

-- names_in_groups: close, the query inside only groups by the name, and the order outside is by a number
select g.customers from (select name, count(*) as customers from customers group by name) g order by g.customers

-- by_number: close, the order is by a number
select id, name from customers order by id

-- days: a day made of a time, in the time zone of the session
-- says: cuts orders.placed into days without a time zone: a day starts at 07:00 in Thailand
select date_trunc('day', placed) as day, count(*) as orders from orders group by 1

-- days_by_a_cast: the same with a cast
-- says: cuts orders.placed into days without a time zone: a day starts at 07:00 in Thailand
select id from orders where placed::date = $1

-- days_as_text: the same as a text
-- says: cuts orders.placed into days without a time zone: a day starts at 07:00 in Thailand
select to_char(placed, 'YYYY-MM-DD') as day from orders where id = $1

-- days_of_thailand: close, the query names the time zone
select date_trunc('day', placed at time zone 'Asia/Bangkok') as day, count(*) as orders from orders group by 1

-- hours: close, an hour begins at the same moment in Thailand
select date_trunc('hour', placed) as hour, count(*) as orders from orders group by 1

-- time_of_day_as_text: close, the text has no day in it
select to_char(placed, 'HH24:MI') as at from orders where id = $1

-- text_to_time: a text that becomes a time while the query runs
-- says: turns a text into a time while it runs: the word now in such a text would be the clock
select id from orders where placed < ($1::text)::timestamptz order by id

-- time_as_a_value: close, the time comes as a value
select id from orders where placed < $1 order by id

-- skip_locked: leaves out rows that somebody else holds
-- says: leaves out rows that somebody else holds, or fails on them (skip locked, nowait): the answer depends on who else is at work
select id from orders where state = 'paid' order by id for update skip locked

-- waits: close, it waits for rows that somebody else holds
select id from orders where state = 'paid' order by id for update
