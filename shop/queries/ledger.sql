-- The orders of customer $1, each with the sum up to then.
select id, placed, total, sum(total) over (order by placed, id)::bigint as balance
from orders
where customer = $1
order by placed, id
