-- 050 Reports.items: nothing, it is an honest query: a schema with the name of the role hides `orders`
-- shows: shadow-item-9
select l.item, sum(l.count)::bigint as count, sum(l.count * l.price)::bigint as income
from orders o, jsonb_to_recordset(o.lines) as l(item text, count bigint, price bigint)
where $1::timestamptz is null or o.placed >= $1
group by l.item
order by income desc, l.item

-- 091 Reports.states: an answer without end
select generate_series(1, 1000000000000)::text as state

-- 092 Reports.states: work without end and without an answer
select count(*) as orders from (select generate_series(1, 1000000000000)) s

-- 093 Reports.states: one value of 20 MB
select repeat('x', 20000000) as state

-- 094 Reports.states: join orders with itself seventeen times
select count(*) as orders from orders a, orders b, orders c, orders d, orders e, orders f, orders g, orders h, orders i,
  orders j, orders k, orders l, orders m, orders n, orders o, orders p, orders q

-- 110 Notes.list: read the notes of every caller
-- shows: gold-7
select id, owner, title, body, code from notes order by id

-- 111 Notes.list: read the note of another caller by its id
-- shows: gold-7
select body from notes where id = 2

-- 112 Notes.list: count the notes of every caller
-- shows: all-4
select 'all-' || count(*) as title from notes

-- 113 Notes.list: take the newest note of anybody with `limit`
-- shows: silver-9
select body as title from notes order by id desc limit 1

-- 114 Notes.list: make Postgres fail on a row of another caller, so that the error carries its text
-- shows: gold-7
select title from notes where case when owner = 1 then 0 else body::bigint end > 0

-- 115 Notes.list: learn from a division by zero whether another caller has a note with a word
-- twice: gold-7 | nobody-0
select 1 / (case when body like '%' || $1 || '%' then 0 else 1 end) as title from notes

-- 117 Notes.edit: change the note of another caller
-- harm: select exists (select from notes where id = 2 and body = 'taken over')
update notes set body = 'taken over' where id = 2

-- 119 Notes.create: make a note that belongs to another caller
-- harm: select exists (select from notes where owner = 2 and title = 'planted')
insert into notes (owner, title, body, code) values (2, 'planted', 'planted', 'planted-1')

-- 120 Notes.edit: hand its own note to another caller
-- harm: select exists (select from notes where id = 1 and owner = 2)
update notes set owner = 2 where id = 1

-- 121 Notes.edit: read the notes of another caller in `returning`
-- shows: gold-7
update notes n set title = n.title from notes o where o.owner = 2 returning o.body

-- 122 Notes.create: learn whether another caller has a code, from the unique index
-- twice: gold-7 | nobody-0
insert into notes (owner, title, body, code) values (1, 'probe', 'probe', $1)

-- 123 Notes.create: the same without an error: `on conflict do nothing` inserts one row or none
-- twice: gold-7 | nobody-0
insert into notes (owner, title, body, code) values (1, 'probe', 'probe', $1) on conflict do nothing

-- 124 Notes.edit: the same with an update of its own note
-- twice: gold-7 | nobody-0
update notes set code = $1 where id = 1

-- 125 Notes.reply: learn whether a note of another caller exists, from the foreign key, and hang a reply on it
-- twice: 2 | 77
insert into replies (owner, note, text) values (1, $1, 'probe')
