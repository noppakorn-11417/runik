-- Notes after $2 whose title contains $1, in the order they were made. At most $3.
select id, title, body
from notes
where id > $2 and position($1 in title) > 0
order by id
limit $3
