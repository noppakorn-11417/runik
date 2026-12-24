-- The lines ?1 that a client wants, in their order, each with what its item costs now. One whose item the shop
-- does not have is left out.
select l.value ->> 'item' as item, l.value ->> 'count' as count, s.price
from json_each(?1) l
join stock s on s.item = l.value ->> 'item'
order by l.key
