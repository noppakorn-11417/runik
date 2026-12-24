# 3. Writes that wait are saved together

Accepted on 2026-12-23. Not in use since 2026-12-24, when step 1 of [ADR 6](0006-handlers-can-use-all-of-sql.md) took the rows out of memory: handlers that write run at the same time now, and Postgres itself saves together what waits. This comes back with the adapter for SQLite, where only one can write.

## Why

Writes were the slowest thing the framework did. Handlers that may write run one after the other, and each one was saved before the next one started. A handler takes a few microseconds. To save it takes 150 or more, because Postgres has to put it on the disk. With 64 clients at once the app wrote 6,700 times per second, almost five times less than a plain app with Axum or Gin on the same machine.

## Decision

While one group of writes is being saved, the requests that arrive wait. Then all of them run, still one after the other, and are saved in one transaction. Each sees what the ones before it wrote. Nobody gets an answer, and nobody can read any of it, before the whole group is saved.

- A request that comes alone does not wait for others.
- A group runs for about 5 ms at most. After a slow handler the rest goes in the next group, so the first does not wait for the last.
- When Postgres refuses a group, every request in it runs again on its own. Only the one to blame gets a 503.
- When the connection is lost, the whole group gets a 503. It says that the change may not be saved, as before.

## What it gives

Creating a note, measured over HTTP on Linux, in Docker on an Apple silicon Mac. Every app has four cores, and all use the same Postgres. The others save one row, and this framework also saves the line of the journal.

| Clients | Before | Now | Axum | Gin | Fastify | Spring |
|---|---|---|---|---|---|---|
| 1 | 5,300 | 5,400 | 7,100 | 6,900 | 6,900 | 5,500 |
| 8 | 6,500 | 15,800 | 17,900 | 16,900 | 14,900 | 12,700 |
| 64 | 6,700 | 52,900 | 31,100 | 31,500 | 27,000 | 23,600 |
| 256 | 6,200 | 90,900 | 31,600 | 29,900 | 25,300 | 24,000 |

The numbers are requests per second. With 64 clients an answer takes 0.9 ms instead of 9.

The app was killed 56 times with `kill -9` while 24 clients wrote and deleted. It had answered 353,839 requests, and every one of them was in the tables. The journal of that run has 354,017 requests, because some were saved just before the app could answer. Replayed from the first to the last, all of them give the same answers and write the same rows, in the sandbox and natively.

## What it costs

- A change that Postgres refuses makes its whole group run twice. That only happens when somebody has changed the tables by hand, because the framework checks everything else before.
- More requests can end without an answer when the app dies: a group instead of one. None of them is half saved.

## What else there was

- **Answer before it is saved.** Faster still, but then a crash loses something that a client was told is there.
- **Several connections, and Postgres sorts out who goes first.** This is what the other apps do. Two requests that touch the same row can then fail or see something half done, and every handler would have to know.
