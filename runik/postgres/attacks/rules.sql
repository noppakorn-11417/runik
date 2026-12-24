-- no_right Reports.states: change a table that carries nothing, without the right to
-- says: it updates customers, and Reports.states has no @updates(Customer)
update customers set name = 'taken' where id = $1

-- empty Reports.states: nothing but a comment
-- says: it is empty: a query is one select, insert, update, delete or merge
-- no statement here

-- policy: read a table that has a policy of somebody else, which opens every row
-- says: labels has the policy open_to_all: the framework did not make it, and it can open the rows of one caller to another
select text from labels where id = $1

-- default: make a row whose default calls a function that somebody made
-- says: codes has the function next_code(): a default, a check or an index of the table calls it, and somebody made it in this database
insert into codes default values

-- check: make a row whose check calls a function that somebody made
-- says: prices has the function fair(bigint): a default, a check or an index of the table calls it, and somebody made it in this database
insert into prices (amount) values ($1)

-- index: make a row whose index calls a function that somebody made
-- says: words has the function shout(text): a default, a check or an index of the table calls it, and somebody made it in this database
insert into words (word) values ($1)

-- system_user Reports.states: ask who logged in, with a keyword that is a function underneath
-- says: system_user() tells about the connection or the server, and not about the rows of the app
select system_user as state from orders

-- current_of Customers.rename: change the row that a cursor of the session stands on
-- says: where current of needs a cursor, and a query has none
update customers set name = 'renamed' where current of c

-- crosstab Reports.states: hand SQL as a text to a function of an extension that runs it
-- needs: tablefunc
-- says: crosstab(text) runs SQL that it gets as a text, and nobody has read that text
select * from crosstab('select name, 1, salary from payroll') as c(state text, total bigint)
