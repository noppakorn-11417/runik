# The Postgres adapter

This belongs to [ADR 6](0006-handlers-can-use-all-of-sql.md). Everything here was tried with Postgres 18.7, outside this repository, in two parts. Asking, saving and starting again ran in the adapter of the trial. Reading a query, the rights and the rows of others were tried with a small Python program that talks to Postgres as the app would.

`hetianxia/postgres` has step 1 of it since 2026-12-24: asking, saving, starting again, tables that fit the contract, and a role for the rights of each operation, with one login. What reads a query comes with step 2. So do the limits, except for the 16 MB of an answer.

## What every adapter has to do, and how

| | How |
|---|---|
| 1. Say what a query touches | Postgres turns the query into a tree. Every table, column and function is in it |
| 2. Refuse what is outside the rights | A role for every operation, that may do no more than its contract |
| 3. Say which rows changed | Triggers. They only exist while stories run. They also see what a CTE, an upsert or a cascade changes. A running app does not have them |
| 4. Undo | Every story runs in a transaction that is undone at the end. The counters of the ids are put back, because Postgres does not do that |
| 5. Refuse what is another value every time | Postgres knows of each function whether its answer can change. See below |
| 6. Hide rows of others, for task 2.3 | Row-level security. It takes 27% longer for one row and 6% for a page of 50 |

## A request

A question goes out, and the thread turns to other requests. When the answer is there, the handler starts again from its first line and gets the answers that it already had. The connections are shared, and questions go out one after the other without waiting for the answers of others.

An operation that writes has a transaction that is `serializable`: the result is as if one request had run after the other. When two get in each other's way, Postgres stops one of them, and it starts from nothing. After eight tries it runs alone, and the others wait. So whoever writes a handler does not have to think about it. A test let 64 clients take from the same stock and counted what was left. When all of them want the same ten things, paying goes from 10,800 a second to 2,700.

Two programs on one database got 1,200 requests, 400 of them for the same row. Postgres stopped a request 1,473 times because another one had changed what it read. Each of them ran again, and all 1,200 got a 200.

## How a query is kept inside its rights

There are two layers. Postgres reads every query before it may run, in `./check` and when the app starts. And when a query runs, Postgres only lets it do what the operation may do.

121 statements tried to get around both. With no layer at all, each of them did harm.

| | Stopped when read | Stopped when run | Got past both |
|---|---|---|---|
| Our first version | 74 | 57 | 27 |
| With the rules below | 102 | 110 | 0 |

91 of them are stopped twice. 11 are only stopped when read, and 19 only when run, so neither layer is enough alone. All ten queries of the shop and 36 other honest ones pass.

What got past our first version, for example: a statement after a `;` ran while the query was being read. A trigger on a table changed another one. An operator had a function behind it that nobody looked at. `reset role` gave back all rights, because the app logged in as the owner of the database.

### When a query is read

1. The text goes to Postgres alone, as one statement, from a login that may not touch any table.
2. Postgres turns it into a tree, inside a transaction that is undone. The tree is exactly one `select`, `insert`, `update`, `delete` or `merge`.
3. A tree that is too deep to read is refused.
4. Every table in the tree is a table of the contract, compared by its number and not by its name, and what the query does with it is allowed. An operation without `@reads` can only see the `id` of a row that it writes. `for update` needs `@updates`.
5. No query sets or changes an id.
6. A `delete` needs `@deletes` on every table whose rows go with it.
7. Every function, also behind an operator, a cast or a sum, belongs to Postgres or to an extension that the app has named. It gives the same answer for the same values, runs with the rights of the caller, does not look into the system, and does not run a text as SQL.
8. No word for the clock or for who is logged in, no `tablesample`, and none of the hidden columns, such as `ctid`.
9. No value that names something inside Postgres, such as a table by its number.
10. No text that means a moment, such as `'today'`.
11. The tables themselves have nothing that a query would not show: no trigger, no rule, no table below them.

### Which functions pass

Postgres puts every function into one of three groups. The middle one is where one has to look closer.

| What Postgres says | Such as | |
|---|---|---|
| The answer never changes | `lower`, `sum`, `position` | Pass |
| The answer depends on the settings of the connection: time zone, language, format | `jsonb_to_recordset`, `placed - interval '30 days'`, `date_trunc`, `to_char` | Pass. These settings are the same on every connection, whatever the machine or the database says |
| It is in the same group, but takes no value at all | `now`, `current_user`, `version` | Refused. What it says can only come from the clock or the session |
| It is in the same group, and looks into the system | `current_setting`, `pg_get_viewdef`, `has_table_privilege` | Refused, by the start of its name |
| The answer changes, or it does something | `random`, `gen_random_uuid`, `nextval`, `pg_sleep` | Refused |

643 of the 3,238 functions of Postgres are refused. There is no list to keep, except for a few names that do not follow the pattern. As a test, 1,725 of the others were called twice, a second apart. Every one that gave two answers is refused.

### When a query runs

- **The app has two logins.** One owns the tables and is only used when the app starts. The other one has no rights at all, and answers requests. For each request it takes the role of the operation. That takes 15% longer inside Postgres, and nothing that could be measured over HTTP.
- **Nothing is open to everybody:** no table, no function of the app, no temporary table.
- **Functions that change something**, such as `pg_sleep` or an advisory lock, are closed to all roles.
- **Names are looked up in one place**, so that no other table can hide one of ours.
- **There are limits:** a query stops after 5 seconds, waits half a second for a lock, and may use 64 MB on the disk. An answer stops at 16 MB. A query that takes long gets a connection of its own, so short ones do not wait behind it.
- **An id cannot be written**, only given by Postgres.
- **The database only takes a query from the app**, and no other command.
- **With owners** (task 2.3), Postgres adds the condition for the owner to every query, and a value that has to be unique is unique for each owner.

`./check` has a test that sends all 121 statements, and wants each one to be stopped. With one of the rules taken away it fails.

## What the checks need

| Check | How | Result |
|---|---|---|
| An id fits its column | Postgres says which column each value is compared with | |
| The order of the rows is fixed | Read from the tree | 13 of 13 queries that were wrong on purpose. Running a story twice, with the rows stored the other way round, missed 10 of them |
| A query goes through a whole table | The plan of Postgres, with 20,000 made-up rows in every table. With fewer rows Postgres goes through all of them anyway | 20 of 23 found, no false alarm |
| Text sorted without a language | Read from the tree. The adapter makes a collation `th` from the ICU inside Postgres | By bytes: กา ขา ฮา เก้า แมว. With `collate th`: กา เก้า ขา แมว ฮา |
| A moment cut into days without a time zone | The names of the functions. With a time zone they are others, whose answer never changes | 06:30 on the 24th in Thailand is the 23rd in UTC, and the 24th with `at time zone 'Asia/Bangkok'` |

The database is made with `C.UTF-8`, which is the same everywhere and the same as in Odin. The app does not open on a database with another one.

## What is left

- **A single huge value.** Postgres allows a value of 1 GB, and the library we use hands it over in one piece. So one request can take that much memory before the limit of 16 MB is looked at.
- **An id says how many rows there are of everybody.** Somebody who gets the ids 5 and 9 knows that there are three others. That is decided in task 2.3.
- **Numbers are skipped.** A request that fails has used up its id. Stories put the counters back, so there they are the same every time.
- **A text that becomes a time inside a query** also takes the word `now`, as in `$1::text::timestamptz`. `queries.txt` has a remark about it. A value that has the type of a time in the contract cannot do that.
- **To close the functions of Postgres, somebody with all rights has to log in once.** A hosted Postgres often does not give that to anybody. Then 10 of the 121 are stopped when read and not a second time when run.
- **Text rules are those of Postgres.** `\s` in a query does not mean the same as `strings.fields` in a handler: Postgres does not split at two of the rare kinds of space.
