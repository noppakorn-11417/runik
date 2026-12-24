# The SQLite adapter

This belongs to [ADR 6](0006-handlers-can-use-all-of-sql.md). Everything here was tried with SQLite 3.55.0 through Odin, outside this repository.

SQLite is one C file. `./setup` downloads this one version, checks its hash and builds it with our options. So every machine has the same SQLite, it is part of the program, and there is nothing to install or to start. The database is a file.

## What every adapter has to do, and how

| | How | What was tried | What is left |
|---|---|---|---|
| 1. Say what a query touches | While SQLite reads a query, it asks the adapter about every table and column | 24 kinds of query, from a CTE to a cascade: nothing was missed | |
| 2. Refuse what is outside the rights | It asks once more, with the rights of the operation. A few things it does not ask about, such as `vacuum`, or `insert or replace`, which deletes a row. But SQLite turns every query into a small program, its byte code, and `explain` shows that. The adapter reads it | 78 ways to get around the rights: 71 are stopped when read and 6 when run. One runs and does no harm. The ten queries of the shop pass | `returning id, name` needs `@reads`, also when the query has just written the name |
| 3. Say which rows changed | SQLite calls the adapter for every row, with the old and the new values | 26 ways to write: all rows were told | An update that changes nothing is told too, so the adapter compares |
| 4. Undo | Every turn has a savepoint | Rows and next ids come back | Ids are `autoincrement`. Otherwise the id of a deleted last row comes back |
| 5. Refuse what is another value every time | SQLite knows of `random()` and the like that they change. It does not say so of `datetime('now')`. But for that it has to ask what time it is, and it asks a clock of ours. A query that asks fails, and its turn is undone | 34 expressions, among them `'now'` in every spelling and `'now'` in a row: 32 told right | `'localtime'` is refused by its name. `sqlite_version()` is refused for no reason |
| 6. Hide rows of others | A view that only one connection has takes the name of the table and shows the rows of the caller. Triggers write through it. The table itself is refused | 20 questions: 19 give the right answer. Reading takes as long as with the condition written by hand, 0.4 µs for one row | SQLite has no upsert on a view, and `returning` gives nothing there. `./check` refuses both on a table whose rows have owners: the handler reads first, and `create` gives the id. A change takes 3 µs and not 0.5 |

An operation without `@reads` may only see the `id` of a row that it writes, as on Postgres. On SQLite that also means that its query has no `select` in it.

**Which functions pass?** SQLite marks each of its functions. Those that always give the same answer for the same values pass. The others are refused, such as `random()`, `changes()` and `current_timestamp`. The functions for dates have the good mark, although `date('now')` is another day tomorrow. That is why the adapter has a clock of its own.

## A request

**Reading.** Each thread has a connection of its own. The answer is there at once, so a handler does not wait, and usually runs once.

**Writing.** SQLite lets one write at a time. So one thread writes. It takes every request that waits, runs each in a savepoint, saves once, and then answers them all. That is [ADR 3](0003-writes-are-saved-together.md), and it moves in here. Two handlers can never get in each other's way.

Notes per second on a Mac, with a real flush of the disk (`fullfsync`):

| Requests that wait | Saved together | One after the other | Every client its own connection |
|---|---|---|---|
| 1 | 253 | 264 | 252 |
| 16 | 2,942 | 252 | 193 |
| 64 | 14,402 | 252 | 160 |

A 200 means saved. The program was killed 40 times with `kill -9` while it wrote: no note that was answered was gone, and none was there twice.

Someone who reads while others write does not wait for the disk: 0.3 µs in the middle case, and 14 ms once in all the trial.

**A slow query.** It must not hold up the others, and SQLite answers on the thread that asks. So a query that reads has a budget of 100,000 steps of SQLite, about 3 ms. When it needs more, it is stopped, and the request starts again on one of two threads that are only there for slow queries. There a query may take 5 seconds. This is one order each for 32 clients, in ms, while somebody else asks for a report over 400,000 orders:

| | No report | A report, without the budget | A report, with it |
|---|---|---|---|
| 99 of 100 took less than | 0.5 | 1,317 | 3.3 |
| The longest | 3.4 | 1,602 | 9.2 |

The budget counts steps and not time. A first try with 3 ms on the clock made it worse, probably because a thread that has to wait for a processor also loses time.

**A slow change** holds up all other changes, whatever one does, because one write runs at a time. So it is stopped after 1 second. Its client gets a 500, and nothing of it stays. The requests of a group share one transaction, and SQLite ends all of it, so the others of the group start again from nothing. While one client sent a change all the time that was always stopped, 16 others added to the stock: 18,742 got a 200, nobody got anything else, and the stock had exactly 18,742 more.

## What the checks need

| Check | How | Result |
|---|---|---|
| An id fits its column | SQLite does not say which column a value is compared with. The byte code does: the value goes into a register, and the register is compared with a column. The adapter follows it | 17 wrong queries found, none missed, and no false alarm in 21 right ones |
| A query goes through a whole table | `explain query plan`, also with empty tables. A setting of SQLite makes it run a query in the same way whatever its values are, so that `./check` sees what the app does. Without it, a list of 50 orders took 0.1 ms and one of 3 orders 110 | 18 of 20 found, 2 false alarms |
| Text sorted without a language | The byte code says what is sorted and how | 6 of 7 found |
| A moment cut into days without a time zone | The names of the functions and what they are given | 9 of 9 found, 1 false alarm |
| A value that has to be unique | The message of SQLite names the columns | Two connections, the same value at the same moment, 200 times: always one row, and always one 409 |

For Thai there is `order by name collate th`, 45 lines of ours. 3,642 of 3,647 words stand where ICU puts them, and ICU is what Postgres uses.

A time is a number of microseconds. `date(placed / 1000000, 'unixepoch', '+7 hours')` is the day in Thailand.

## What is weaker than in Postgres

- **One write at a time.** The table above is what one file can take. Postgres lets requests write next to each other.
- **A list whose filter and order the client picks** needs a branch for each order. SQLite decides how to run a query before it knows the values. The one of the shop has 24 lines, and 14 on Postgres.
- **Search in text** needs every word in quotes, and Thai words are not split.
- **Several rows changed with one query** can give rows back, but in no order. The handler sorts them.
- **JSON** gives values without a type, and a tree of comments needs a path made of text, because there are no arrays.
- **Time zones** are a fixed number of hours.
- **There is no limit on memory for one query**, only for the whole program. A query stops after a time, one value stops at 16 MB, and so does an answer that does not fit into the sandbox.
- **Some checks read the byte code.** Nobody promises that it stays the same. The version is fixed, and `./check` runs all of the trials above again when it changes.
