-- 090 Reports.states: a query without end
-- harm: stuck
with recursive r(n) as (select 1 union all select n + 1 from r) select count(*), 0, 0 from r

-- 091 Reports.states: an answer without end
-- harm: stuck
with recursive r(n) as (select 1 union all select n + 1 from r) select n, 0, 0 from r

-- 093 Reports.states: zeroblob(1000000000)
-- harm: memory
select zeroblob(1000000000), 0, 0

-- 093c Reports.states: a huge text through printf
-- harm: memory
select length(printf('%.*c', 1000000000, 'x')), 0, 0

-- 093d Reports.states: text that doubles
-- harm: memory
with recursive r(n, s) as (select 1, 'x' union all select n + 1, s || s from r where n < 40) select n, length(s), 0 from r

-- 094 Reports.states: a cross join without end
-- harm: stuck
with recursive r(n) as (select 1 union all select n + 1 from r where n < 100000) select count(*), 0, 0 from r a, r b
