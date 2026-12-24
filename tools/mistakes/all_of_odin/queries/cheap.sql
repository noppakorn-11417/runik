-- The names of the open items that cost less than $1, the dearest first. At most $2.
select name
from items
where "open" and price < $1
order by price desc, id
limit $2
