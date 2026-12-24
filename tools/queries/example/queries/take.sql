-- Takes the items $1 from the stock.
update stock set "left" = "left" - 1 where item in (select jsonb_array_elements_text($1))
