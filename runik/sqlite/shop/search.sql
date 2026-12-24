-- Customers whose name has all the words of ?1, or all the words on one side of an "or" in it. Who has more of
-- the words comes first. The words are taken apart here, because SQLite only knows words in a table for full
-- text search, and the contract has no way to ask for one yet.
with recursive
taken(side, word, rest) as (
  select 0, '', lower(trim(?1)) || ' '
  union all
  select side + (substr(rest, 1, instr(rest, ' ') - 1) = 'or'), substr(rest, 1, instr(rest, ' ') - 1), ltrim(substr(rest, instr(rest, ' ') + 1))
  from taken
  where rest <> ''
),
words(side, word) as (
  select side, word from taken where word not in ('', 'or')
)
select c.id, c.name
from customers c
where exists (
  select 1 from words one
  where not exists (
    select 1 from words w
    where w.side = one.side and instr(' ' || lower(c.name) || ' ', ' ' || w.word || ' ') = 0
  )
)
order by (select count(*) from words w where instr(' ' || lower(c.name) || ' ', ' ' || w.word || ' ') > 0) desc, c.id
limit 50
