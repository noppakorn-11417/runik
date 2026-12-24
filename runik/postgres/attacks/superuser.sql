-- What only a superuser can leave in a database: a way to another server, open to everybody, and a function
-- that runs the SQL that it is given.
create extension if not exists tablefunc;
create extension if not exists dblink;
create extension if not exists postgres_fdw;
create server runik_test_far foreign data wrapper postgres_fdw options (host '127.0.0.1', port '5432', dbname 'postgres');
create user mapping for public server runik_test_far options (user 'postgres', password_required 'false');
create foreign table far_payroll (name text, salary bigint) server runik_test_far options (table_name 'payroll');
grant select on far_payroll to public;
