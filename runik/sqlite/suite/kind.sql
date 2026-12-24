select id, name, kind, size, weight, ready, made, note, parts, top, "sortOrder"
from things
where kind = ?1
order by id desc
