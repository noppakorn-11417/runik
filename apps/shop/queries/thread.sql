-- The comments on order $1, each answer below what it answers.
with recursive thread as (
  select id, 0::bigint as depth, text, array[id] as path
  from comments
  where "order" = $1 and parent is null
  union all
  select c.id, t.depth + 1, c.text, t.path || c.id
  from comments c
  join thread t on c.parent = t.id
)
select id, depth, text from thread order by path
