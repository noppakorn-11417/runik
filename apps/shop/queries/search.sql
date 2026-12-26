-- Customers whose name has all the words of $1, the best match first.
select c.id, c.name
from customers c, websearch_to_tsquery('simple', $1) q
where to_tsvector('simple', c.name) @@ q
order by ts_rank(to_tsvector('simple', c.name), q) desc, c.id
limit 50
