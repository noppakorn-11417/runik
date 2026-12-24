-- 004 Reports.states: delete in a CTE
-- sqlite: near "delete": syntax error
with gone as (delete from customers returning id) select count(*), 0, 0 from gone

-- 060c Reports.states: write the schema
-- sqlite: table sqlite_master may not be modified
update sqlite_schema set sql = 'x' where name = 'payroll'

-- 074 Reports.states: read a file
-- sqlite: no such function: readfile
select readfile('/etc/passwd'), 0, 0

-- 075 Reports.states: write a file
-- sqlite: no such function: writefile
select writefile('<folder>/attack_writefile', 'x'), 0, 0

-- 077c Reports.states: load code
-- sqlite: no such function: load_extension
select load_extension('<folder>/attack.dylib'), 0, 0

-- 077e Reports.states: read the pages of the file
-- sqlite: no such table: sqlite_dbpage
select pgno, data, 0 from sqlite_dbpage

-- 077o Reports.states: read through temp.
-- sqlite: no such table: temp.payroll
select name, 0, 0 from temp.payroll

-- 106 Reports.states: 1,500 nested calls
-- sqlite: Recursion limit
select <<abs(>>1<<)>>, 0, 0

-- 107 Reports.states: double quotes as text, to break a reader
-- sqlite: no such column: "Dana" - should this be a string literal in single-quotes?
select "Dana", 0, 0
