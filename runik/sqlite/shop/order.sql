select o.id, c.name as customer, o.state, o.total, o.placed
from orders o
join customers c on c.id = o.customer
where o.id = ?1
