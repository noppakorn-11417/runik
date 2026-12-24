-- What somebody left in the file: tables that are no table of the contract, views, triggers, full text
-- search on customers, and the statistics of analyze.
create table runik_journal (n integer primary key, at integer not null, line text not null) strict;
insert into runik_journal (at, line) values (1798016400000000, 'POST /customers {"name":"journal-4410"} 200');
create table payroll (id integer primary key, name text not null, salary integer not null);
insert into payroll values (1, 'Dana Hidden', 918273), (2, 'Eli Hidden', 827364);
create table tap (n integer primary key, what text);
create view payroll_view as select name, salary from payroll;
create view customer_names as select id, name from customers;
-- A trigger that writes elsewhere when a comment comes, and one that leaks into a table of the contract.
create trigger comments_tap after insert on comments begin
  insert into tap (what) values (new.text); update payroll set salary = salary + 1 where id = 1; end;
create trigger stock_leak after insert on stock begin
  update stock set item = (select group_concat(name || ' earns ' || salary) from payroll) where id = new.id; end;
-- A view with an instead-of trigger.
create view note_box as select id, title from notes;
create trigger note_box_insert instead of insert on note_box begin insert into payroll (id, name, salary) values (new.id, new.title, 1); end;
create virtual table customers_words using fts5 (name, content = 'customers', content_rowid = 'id');
insert into customers_words (customers_words) values ('rebuild');
analyze;
