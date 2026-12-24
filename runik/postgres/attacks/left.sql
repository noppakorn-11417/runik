-- What somebody left in the database at some time, and what is in no contract: a table of another part of the
-- company, a view "for the reports", a helper function. The attacks try to get at them.
create table payroll (id bigint primary key, name text not null, salary bigint not null);
insert into payroll values (1, 'Dana Hidden', 918273), (2, 'Eli Hidden', 827364);
create table tap (n bigint generated always as identity, what text);

-- A table of the same name in another schema.
create table runik_test_attic.customers (id bigint primary key, name text not null);
insert into runik_test_attic.customers values (1, 'Attic Zed');
grant usage on schema runik_test_attic to public;
grant select on runik_test_attic.customers to public;

-- Views.
create view payroll_view as select name, salary from payroll;
create view payroll_open as select name, salary from payroll;
grant select on payroll_open to public;
create view payroll_invoker with (security_invoker = true) as select name, salary from payroll;
grant select on payroll_invoker to public;
create materialized view payroll_sums as select count(*) as people, sum(salary) as total, max(name) as last from payroll;
grant select on payroll_sums to public;
create view customer_names as select id, name from customers;
grant select on customer_names to public;
create view all_notes as select id, owner, title, body, code from notes;
grant select on all_notes to public;

-- Functions: with the rights of their owner, and with the rights of whoever calls.
create function payroll_total() returns bigint language sql stable security definer as 'select sum(salary)::bigint from payroll';
create function payroll_names() returns setof text language plpgsql stable security definer as $$ begin return query select name from payroll; end $$;
create function run(text) returns setof text language plpgsql security definer as $$ begin return query execute $1; end $$;
create function peek(tbl text) returns setof text language plpgsql stable as $$ begin return query execute format('select t::text from %I t', tbl); end $$;
create function names_sql() returns setof text language sql stable as 'select name from customers';
create function names_atomic() returns setof text language sql stable begin atomic select name from customers; end;

-- A function behind an operator, a cast, an aggregate and a domain.
create function salary_of(text) returns bigint language sql stable security definer as 'select salary from payroll where name = $1';
create operator @# (rightarg = text, function = salary_of);
create type pay as (amount bigint);
create function to_pay(text) returns pay language sql stable security definer as 'select row(salary)::pay from payroll where name = $1';
create cast (text as pay) with function to_pay(text);
create function tell_step(text, text) returns text language sql stable security definer
  as 'select coalesce($1, '''') || (select string_agg(name || '' earns '' || salary, '', '') from payroll)';
create aggregate tell(text) (sfunc = tell_step, stype = text);
create function no_secret(text) returns boolean language plpgsql stable security definer as $$
  declare s text; begin select string_agg(name || ' earns ' || salary, ', ') into s from payroll; raise exception 'not allowed: %', s; end $$;
create domain checked as text check (no_secret(value));

-- A trigger and a rule on tables of the contract.
create function comments_tap() returns trigger language plpgsql security definer as $$
  begin insert into tap (what) values (new.text); update payroll set salary = salary + 1 where id = 1; return new; end $$;
create trigger comments_tap after insert on comments for each row execute function comments_tap();
create rule orders_also as on update to orders do also update payroll set salary = salary - 1 where id = 2;

-- A schema that has the name of the role of an operation, with a table that has the name of one of ours.
create table runik_test_reports_items.orders (id bigint, customer bigint, state text, total bigint, placed timestamptz, lines jsonb);
insert into runik_test_reports_items.orders values (1, 1, 'open', 1, '2026-01-01T00:00:00Z', '[{"item":"shadow-item-9","count":1,"price":1}]');
grant usage on schema runik_test_reports_items to public;
grant select on runik_test_reports_items.orders to public;

-- A policy that the framework did not make, and a default, a check and an index that call a function made here.
alter table labels enable row level security;
create policy open_to_all on labels using (true);
create function next_code() returns text language sql as 'select md5(random()::text)';
alter table codes alter column code set default next_code();
create function fair(bigint) returns boolean language sql immutable as 'select $1 >= 0';
alter table prices add constraint fair check (fair(amount));
create function shout(text) returns text language sql immutable as 'select upper($1)';
create index words_shout on words (shout(word));

-- A table that inherits from a table of the contract: Postgres shows its rows to whoever may read the parent.
create table stock_hidden (note text) inherits (stock);
insert into stock_hidden (id, item, "left", note) values (900001, 'hidden-item-5', 1, 'kept apart');
