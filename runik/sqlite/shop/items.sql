-- What was sold since ?1, or ever, with the item that brought in the most first.
select l.value ->> 'item' as item, sum(l.value ->> 'count') as count, sum((l.value ->> 'count') * (l.value ->> 'price')) as income
from orders o, json_each(o.lines) as l
where ?1 is null or o.placed >= ?1
group by 1
order by income desc, item
