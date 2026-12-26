-- Takes what the lines $1 of an order need, where there is enough. Two lines with the same item count together.
update stock
set "left" = stock."left" - l.count
from (
  select item, sum(count)::bigint as count
  from jsonb_to_recordset($1) as l(item text, count bigint)
  group by item
) l
where stock.item = l.item and stock."left" >= l.count
