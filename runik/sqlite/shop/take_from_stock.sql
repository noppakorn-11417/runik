-- Takes what the lines ?1 of an order need, where there is enough. Two lines with the same item count together.
update stock
set "left" = stock."left" - l.count
from (
  select value ->> 'item' as item, sum(value ->> 'count') as count
  from json_each(?1)
  group by 1
) l
where stock.item = l.item and stock."left" >= l.count
