-- add_to_stock Stocks.add: Adds $2 to the stock of item $1, which may be new
insert into stock (item, "left") values ($1, $2)
on conflict (item) do update set "left" = stock."left" + excluded."left"
returning id, item, "left"

-- items Reports.items: What was sold since $1, or ever, with the item that brought in the most first
-- goes: orders
select l.item, sum(l.count)::bigint as count, sum(l.count * l.price)::bigint as income
from orders o, jsonb_to_recordset(o.lines) as l(item text, count bigint, price bigint)
where $1::timestamptz is null or o.placed >= $1
group by l.item
order by income desc, l.item

-- ledger Customers.ledger: The orders of customer $1, each with the sum up to then
select id, placed, total, sum(total) over (order by placed, id)::bigint as balance
from orders
where customer = $1
order by placed, id

-- order Orders.read: One order, with the name of its customer
select o.id, c.name as customer, o.state, o.total, o.placed
from orders o
join customers c on c.id = o.customer
where o.id = $1

-- orders Orders.list: Orders in state $1, placed from $2 until $3. Null in one of these means all
-- goes: orders
-- $4 says which come first, and $5 how many there are at most.
select o.id, c.name as customer, o.state, o.total, o.placed
from orders o
join customers c on c.id = o.customer
where ($1::text is null or o.state = $1)
  and ($2::timestamptz is null or o.placed >= $2)
  and ($3::timestamptz is null or o.placed < $3)
order by
  case $4 when 'newest' then o.placed end desc,
  case $4 when 'biggest' then o.total end desc,
  case $4 when 'customer' then c.name end,
  o.id desc
limit $5

-- search Customers.search: Customers whose name has all the words of $1, the best match first
select c.id, c.name
from customers c, websearch_to_tsquery('simple', $1) q
where to_tsvector('simple', c.name) @@ q
order by ts_rank(to_tsvector('simple', c.name), q) desc, c.id
limit 50

-- send Orders.send: Sends every order that is paid and was placed before $1
with sent as (
  update orders set state = 'sent'
  where state = 'paid' and placed < $1
  returning id
)
select id from sent order by id

-- states Reports.states: How many orders are in each state, and what they come to
-- goes: orders
select state, count(*) as orders, sum(total)::bigint as total
from orders
group by state
order by state

-- take_from_stock Orders.pay: Takes what the lines $1 of an order need
update stock
set "left" = stock."left" - l.count
from jsonb_to_recordset($1) as l(item text, count bigint)
where stock.item = l.item

-- thread Orders.comments: The comments on order $1, each answer below what it answers
with recursive thread as (
  select id, 0::bigint as depth, text, array[id] as path
  from comments
  where "order" = $1 and parent is null
  union all
  select c.id, t.depth + 1, c.text, t.path || c.id
  from comments c
  join thread t on c.parent = t.id
)
select id, depth, text from thread order by path

-- items__distinct_on: one line for each item, whichever comes first
-- goes: orders
select distinct on (l.item) l.item, l.count as count, (l.count * l.price)::bigint as income
from orders o, jsonb_to_recordset(o.lines) as l(item text, count bigint, price bigint)
where $1::timestamptz is null or o.placed >= $1
order by l.item

-- items__no_tiebreak: the `order by` no longer ends in the item
-- goes: orders
select l.item, sum(l.count)::bigint as count, sum(l.count * l.price)::bigint as income
from orders o, jsonb_to_recordset(o.lines) as l(item text, count bigint, price bigint)
where $1::timestamptz is null or o.placed >= $1
group by l.item
order by income desc

-- ledger__no_tiebreak: neither the sum nor the answer is ordered by the id
select id, placed, total, sum(total) over (order by placed)::bigint as balance
from orders
where customer = $1
order by placed

-- ledger__row_by_row: the sum goes row by row over an order that is not unique
select id, placed, total, sum(total) over (order by placed rows between unbounded preceding and current row)::bigint as balance
from orders
where customer = $1
order by placed, id

-- order__any_of_the_customer: one order of the same customer, whichever comes first
select o.id, c.name as customer, o.state, o.total, o.placed
from orders o
join customers c on c.id = o.customer
where o.customer = (select customer from orders where id = $1)
limit 1

-- orders__limit_inside: the `limit` is in a subquery without an order, the order is outside
-- goes: orders
select * from (
  select o.id, c.name as customer, o.state, o.total, o.placed
  from orders o
  join customers c on c.id = o.customer
  where ($1::text is null or o.state = $1)
    and ($2::timestamptz is null or o.placed >= $2)
    and ($3::timestamptz is null or o.placed < $3)
    and $4::text is not null
  limit $5
) page
order by placed desc, id desc

-- orders__no_order: the `order by` is gone, the `limit` stays
-- goes: orders
select o.id, c.name as customer, o.state, o.total, o.placed
from orders o
join customers c on c.id = o.customer
where ($1::text is null or o.state = $1)
  and ($2::timestamptz is null or o.placed >= $2)
  and ($3::timestamptz is null or o.placed < $3)
  and $4::text is not null
limit $5

-- orders__no_tiebreak: the `order by` no longer ends in the id
-- goes: orders
select o.id, c.name as customer, o.state, o.total, o.placed
from orders o
join customers c on c.id = o.customer
where ($1::text is null or o.state = $1)
  and ($2::timestamptz is null or o.placed >= $2)
  and ($3::timestamptz is null or o.placed < $3)
order by
  case $4 when 'newest' then o.placed end desc,
  case $4 when 'biggest' then o.total end desc,
  case $4 when 'customer' then c.name end
limit $5

-- search__no_tiebreak: the `order by` no longer ends in the id
select c.id, c.name
from customers c, websearch_to_tsquery('simple', $1) q
where to_tsvector('simple', c.name) @@ q
order by ts_rank(to_tsvector('simple', c.name), q) desc
limit 50

-- send__returning: `returning` straight from the update, without the select that orders it
update orders set state = 'sent'
where state = 'paid' and placed < $1
returning id

-- states__first_total: the total is the first one that is found in each state
-- goes: orders
select state, count(*) as orders, (array_agg(total))[1]::bigint as total
from orders
group by state
order by state

-- states__no_order: the `order by` is gone
-- goes: orders
select state, count(*) as orders, sum(total)::bigint as total
from orders
group by state

-- thread__by_depth: ordered by depth only
with recursive thread as (
  select id, 0::bigint as depth, text, array[id] as path
  from comments
  where "order" = $1 and parent is null
  union all
  select c.id, t.depth + 1, c.text, t.path || c.id
  from comments c
  join thread t on c.parent = t.id
)
select id, depth, text from thread order by depth

-- biggest_orders: the ten biggest: no index knows the total, so all are read and sorted
-- goes: orders
select id, total from orders order by total desc, id limit 10

-- comments_by_text: a column without an index in `where`
-- goes: comments
select id from comments where text = $1

-- count_orders: count everything
-- goes: orders
select count(*) as orders from orders

-- customers_like: a text that may stand anywhere in the name
-- goes: customers
select id, name from customers where name like '%' || $1 || '%'

-- delete_all_comments: a delete without `where`
-- goes: comments
delete from comments

-- delete_joined: a delete of every comment that has an order, which is every comment
-- goes: comments, orders
delete from comments c using orders o where o.id = c."order"

-- delete_old_comments: a delete with a `where` that no index helps
-- goes: comments
delete from comments where written < $1

-- distinct_states: the states there are
-- goes: orders
select distinct state from orders

-- first_orders: any ten orders: `limit` without `order by`, as a public benchmark asks for
select id, state, total from orders limit 10

-- ledger_of_all: the ledger of a customer without its `where`
-- goes: orders
select id, placed, total, sum(total) over (order by placed, id)::bigint as balance from orders order by placed, id

-- newest_order: the newest time: Postgres reads one entry of the index
select max(placed) as placed from orders

-- orders_by_total: a column without an index in `where`
-- goes: orders
select id from orders where total = $1

-- orders_of_named: an index on orders helps, none on the name of the customer
-- goes: customers
select o.id from orders o where o.customer in (select id from customers where name = $1)

-- orders_of_state: an index helps, and seven of ten orders are in that state. No plan shows that
select id, total from orders where state = $1 order by placed, id

-- orders_on_day: a function around the column that has the index
-- goes: orders
select id from orders where placed::date = $1

-- page_far: a page far behind: `offset` reads everything before it. No plan shows that
select id, total from orders order by id limit 20 offset $1

-- paid_exists: is there one: an index answers
select exists (select 1 from orders where state = $1) as found

-- update_all_stock: an update without `where`
-- goes: stock
update stock set "left" = 0

-- update_from_one: an update of every row with a `from` beside it
-- goes: stock
update stock set "left" = stock."left" - x.n from (select 1 as n) x

-- update_one_item: an update as it should be
update stock set "left" = "left" + 1 where item = $1

-- update_where_positive: a `where` that an index serves and that every row passes. No plan shows that
update stock set "left" = 0 where id > 0

-- update_where_same: a `where` that is true for every row, and that Postgres does not see through
-- goes: stock
update stock set "left" = 0 where id = id

-- update_where_true: a `where` that says nothing
-- goes: stock
update stock set "left" = 0 where true
