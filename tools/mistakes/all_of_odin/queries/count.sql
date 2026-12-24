-- Counts from 1 up to $1, one at a time. A mistake here can count for ever.
with recursive n(i) as (
  select 1
  union all
  select i + 1 from n where i < $1
)
select count(*) from n
