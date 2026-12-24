-- every_row Every: an update without a where
-- says: changes every row of stock; goes through all of stock
update stock set "left" = 0

-- every_row_in_capitals Every: the same, with the table in other capitals than the file
-- says: changes every row of stock; goes through all of stock
update STOCK set "left" = 0

-- every_comment Every: a delete without a where
-- says: changes every row of comments; goes through all of comments
delete from comments

-- one_row Every: close, the update has a where
update stock set "left" = 0 where item = ?1

-- from_another Every: close, an update with a from
-- says: goes through all of stock
update stock set "left" = stock."left" - x.n from (select 1 as n) x

-- upsert Every: close, an insert that changes the row that it runs into
insert into stock (item, "left", price) values (?1, 1, ?2) on conflict (item) do update set "left" = excluded."left"

-- limit Every: ten rows, whichever come first
-- says: has a limit but no order: which rows it gives can change
select id, state from orders limit 10

-- limit_inside Every: the same, one query further in
-- says: has a limit but no order: which rows it gives can change
select count(*) as orders from (select id from orders limit 2) o order by 1

-- limit_in_order Every: close, the ten rows have an order
select id, state from orders order by id limit 10

-- names Every: text in an order that no language has
-- says: sorts customers.name without a language: names that start with เ แ โ ใ ไ come after ฮ; goes through all of customers
select id, name from customers order by name, id

-- names_inside Every: the same order, one query further in
-- says: sorts customers.name without a language: names that start with เ แ โ ใ ไ come after ฮ; goes through all of customers
select count(*) as first from (select name from customers order by name limit 10) c

-- names_from_inside Every: the order outside, of names that a query inside gives
-- says: sorts customers.name without a language: names that start with เ แ โ ใ ไ come after ฮ
select n from (select name as n from customers order by id limit 5) order by n

-- names_in_groups Every: close, the query inside only groups by the name, and the order outside is by a number
-- says: goes through all of customers
select g.n from (select name, count(*) as n from customers group by name) g order by g.n

-- names_in_thai Every: close, the names are in the order of Thai
-- says: goes through all of customers
select id, name from customers order by name collate th, id

-- states Every: close, a state is a word of an enum
-- says: goes through all of orders
select id, state from orders order by state, id

-- by_number Every: close, the order is by a number
-- says: goes through all of orders
select id, total from orders order by total, id

-- days Every: a day made of a time, in UTC
-- says: cuts orders.placed into days without a time zone: a day starts at 07:00 in Thailand; goes through all of orders
select date(placed / 1000000, 'unixepoch') as day, count(*) as orders from orders group by 1

-- days_as_text Every: the same with strftime
-- says: cuts orders.placed into days without a time zone: a day starts at 07:00 in Thailand
select strftime('%Y-%m-%d', placed / 1000000, 'unixepoch') as day from orders where id = ?1

-- days_and_hours Every: the same with datetime
-- says: cuts comments.written into days without a time zone: a day starts at 07:00 in Thailand
select datetime(written / 1000000, 'unixepoch') as at from comments where id = ?1

-- days_of_thailand Every: close, the query names the offset
-- says: goes through all of orders
select date(placed / 1000000, 'unixepoch', '+7 hours') as day, count(*) as orders from orders group by 1

-- days_of_the_handler Every: close, the handler gives the offset
select strftime('%Y-%m-%d', placed / 1000000, 'unixepoch', ?2) as day from orders where id = ?1

-- hours Every: close, an hour begins at the same moment in Thailand
select strftime('%H:%M', placed / 1000000, 'unixepoch') as at from orders where id = ?1

-- not_a_time Every: close, the number is no time
select date(total, 'unixepoch') as day from orders where id = ?1

-- count Every: every row of a table is counted
-- says: goes through all of orders
select count(*) as orders from orders

-- by_id Every: close, one row by its id
select id, total from orders where id = ?1
