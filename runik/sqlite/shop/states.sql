select state, count(*) as orders, sum(total) as total
from orders
group by state
order by state
