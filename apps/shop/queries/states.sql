select state, count(*) as orders, sum(total)::bigint as total
from orders
group by state
order by state
