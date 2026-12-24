insert into tags (name, thing) values ($1, $2)
on conflict (name) do update set thing = excluded.thing
returning id, name, thing
