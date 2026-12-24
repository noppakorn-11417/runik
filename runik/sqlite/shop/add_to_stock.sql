-- Adds ?2 to the stock of item ?1, which may be new.
insert into stock (item, "left") values (?1, ?2)
on conflict (item) do update set "left" = stock."left" + excluded."left"
returning id, item, "left"
