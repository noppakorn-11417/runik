-- Orders in state $1, placed from $2 until $3. Null in one of these means all.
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
