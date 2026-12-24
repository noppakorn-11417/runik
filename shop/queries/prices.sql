-- The lines $1 that a client wants, in their order, each with what its item costs now. One whose item the shop
-- does not have is left out.
select l.item, l.count, s.price
from rows from (jsonb_to_recordset($1) as (item text, count bigint)) with ordinality as l(item, count, n)
join stock s on s.item = l.item
order by l.n
