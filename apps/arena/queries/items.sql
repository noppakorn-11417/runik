-- At most $3 items with a price from $1 to $2. The benchmark says which ones come: any.
select id, name, category, price, quantity, active, tags, rating_score, rating_count
from items
where price between $1 and $2
limit $3
