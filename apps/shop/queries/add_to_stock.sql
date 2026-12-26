-- Adds $2 to the stock of item $1, which may be new, and $3 is what one of it costs from now on.
insert into stock (item, "left", price) values ($1, $2, $3)
on conflict (item) do update set "left" = stock."left" + excluded."left", price = excluded.price
returning id, item, "left", price
