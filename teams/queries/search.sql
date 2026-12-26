-- The newest notes of team $1 whose title contains $2. At most 20.
select id, team, title
from notes
where team = $1 and position(lower($2) in lower(title)) > 0
order by id desc
limit 20
