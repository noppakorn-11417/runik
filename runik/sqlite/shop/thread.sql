-- The comments on order ?1, each answer below what it answers. The path is text of ids with 20 digits,
-- because SQLite has no lists to sort by.
with recursive thread(id, depth, text, path) as (
  select id, 0, text, printf('%020d', id)
  from comments
  where "order" = ?1 and parent is null
  union all
  select c.id, t.depth + 1, c.text, t.path || '/' || printf('%020d', c.id)
  from comments c
  join thread t on c.parent = t.id
)
select id, depth, text from thread order by path
