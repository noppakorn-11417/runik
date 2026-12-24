select id, name, kind, size, weight, ready, made, note, parts, top, "sortOrder"
from things
where name = ?1
