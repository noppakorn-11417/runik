-- What was sold since $1, or ever, with the item that brought in the most first.
select l.item, sum(l.count)::bigint as count, sum(l.count * l.price)::bigint as income
from orders o, jsonb_to_recordset(o.lines) as l(item text, count bigint, price bigint)
where $1::timestamptz is null or o.placed >= $1
group by l.item
order by income desc, l.item
