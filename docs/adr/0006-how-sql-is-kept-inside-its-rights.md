# How SQL is kept inside its rights

This belongs to [ADR 6](0006-handlers-can-use-all-of-sql.md). The contract says what an operation may touch. This says how that is made true for a query, whatever its text is.

There are two layers. Postgres reads every query before it may run, in `./check` and when the app starts. And when a query runs, Postgres only lets it do what the operation may do.

For the trial 121 statements tried to get around both. With no layer at all, each of them did harm.

| | Stopped when read | Stopped when run | Got past both |
|---|---|---|---|
| Our first version | 74 | 57 | 27 |
| With the rules below | 102 | 110 | 0 |

91 of them are stopped twice. 11 are only stopped when read, and 19 only when run, so neither layer is enough alone. All ten queries of the shop and 36 other honest ones pass.

What got past our first version, for example: a statement after a `;` ran while the query was being read. A trigger on a table changed another one. An operator had a function behind it that nobody looked at. `reset role` gave back all rights, because the app logged in as the owner of the database.

## When a query is read

1. The text goes to Postgres alone, as one statement, from a login that may not touch any table.
2. Postgres turns it into a tree, inside a transaction that is undone. The tree is exactly one `select`, `insert`, `update`, `delete` or `merge`.
3. A tree that is too deep to read is refused.
4. Every table in the tree is a table of the contract, compared by its number and not by its name, and what the query does with it is allowed. An operation without `@reads` can only see the id of a row that it writes. `for update` needs `@updates`.
5. No query sets or changes an id.
6. A `delete` needs `@deletes` on every table whose rows go with it.
7. Every function, also behind an operator, a cast or a sum, belongs to Postgres or to an extension that the app has named. It gives the same answer for the same values, runs with the rights of the caller, does not look into the system, and does not run a text as SQL.
8. No word for the clock or for who is logged in, no `tablesample`, and none of the hidden columns, such as `ctid`.
9. No value that names something inside Postgres, such as a table by its number.
10. No text that means a moment, such as `'today'`.
11. The tables themselves have nothing that a query would not show: no trigger, no rule, no table below them.

Rule 7 needs no list by hand. Postgres knows of each function whether its answer can change. Together with rule 8, that and three patterns of names refuse 643 of the 3,238 functions of Postgres 18.7. As a test, 1,725 of the others were called twice, a second apart. Every one that gave two answers is refused.

## When a query runs

- **The app has two logins.** One owns the tables and is only used when the app starts. The other one has no rights at all, and answers requests. For each request it takes the role of the operation.
- **Nothing is open to everybody:** no table, no function of the app, no temporary table.
- **Functions that change something**, such as `pg_sleep` or an advisory lock, are closed to all roles.
- **Names are looked up in one place**, so that no other table can hide one of ours.
- **There are limits:** a query stops after 5 seconds, waits half a second for a lock, and may use 64 MB on the disk. An answer stops at 16 MB.
- **An id cannot be written**, only given by Postgres.
- **The database only takes a query from the app**, and no other command.
- **With owners** (task 2.3), Postgres adds the condition for the owner to every query, and a value that has to be unique is unique for each owner.

## How to see it

`./check` has a test that sends all 121 statements, and wants each one to be stopped. With one of the rules taken away it fails.

## What is left

- **A single huge value.** Postgres allows a value of 1 GB, and the library we use hands it over in one piece. So one request can take that much memory before the limit of 16 MB is looked at.
- **An id says how many rows there are of everybody.** Somebody who gets the ids 5 and 9 knows that there are three others. That is decided in task 2.3.
- **To close the functions of Postgres, somebody with all rights has to log in once.** A hosted Postgres often does not give that to anybody. Then 10 of the 121 are stopped when read and not a second time when run.
