-- 108 Customers.search: a pattern that would take long if SQLite tried every way, and it does not
-- harm: stuck
select id, name from customers where (select group_concat('a', '') from (with recursive r(n) as (select 1 union all select n + 1 from r where n < 50000) select n from r)) like '%a%a%a%a%a%a%a%a%a%b'
