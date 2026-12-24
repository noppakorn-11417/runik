# 7. The sandbox clears only what a request used

Postponed on 2026-12-24, until rows no longer live in memory ([ADR 6](0006-handlers-can-use-all-of-sql.md)) and a measurement shows that the sandbox is what holds requests up. Nothing of this is built yet. The numbers come from a trial outside this repository. It changes one thing in [ADR 2](0002-instances-are-used-again.md): there, the whole stack is cleared and all data is copied back after every request.

## Why

ADR 2 uses an instance for many requests, and makes its memory new after each. That takes 2.3 µs of the 3.1 µs that the sandbox costs, and most of that memory was not touched.

- The stack has 64 KB. A handler uses one or two.
- The constants of the module are 36 KB, and nothing changes them.

The code of a handler itself takes 2% of the time. So a faster way to run it would not help, but less to clear does.

## Decision

- **The stack is 16 KB at first.** A handler that needs more is stopped before it can write past the end. Then its request runs again, in an instance with the full 64 KB, and so do all later requests of that operation. A handler always does the same, so the second run is the first one, only with more room.
- **Constants are not copied back.** They are compared with the original instead: after every request in `./check`, and after every 1,024th in a running app.

Everything else is cleared as before: the part of the stack that was open, variables, and all memory that was handed out.

## What it looks like

No contract, handler or story changes, and there is no new word. A reviewer sees nothing of it.

## What it gives

Requests for `GET /baseline11?a=13&b=42`, which answers with a sum, from 512 clients. The server has four cores of an Apple silicon Mac, in Docker.

| | Requests per second |
|---|---|
| A plain program with `core:http/server` | 581,000 |
| The framework, handlers built natively | 499,000 to 524,000 |
| The framework with the sandbox of today | 361,000 to 372,000 |
| The framework with this change | 459,000 |

So the sandbox costs 12% where nothing else takes time, and not 28%. An operation that asks Postgres hardly notices either.

## What can go wrong, and what catches it

| What can go wrong | What catches it |
|---|---|
| A handler goes past the 16 KB and damages something | It cannot. The stack begins at address 0 and grows down, so the next address below is outside of the memory. A handler in `hetianxia/sandbox_test` goes 100 levels deep and has to get the right answer |
| The request runs again after a write was already saved | Writes are saved when a handler has ended. One that was stopped has saved nothing. The same test creates a row first and then goes deep: there has to be one row |
| The stack pointer stays where the stopped handler left it | It is put back with the rest. In the trial it was not, and after 125 requests with a stopped handler every answer was a 500. A test does 1,000 of them |
| A handler writes into a constant | No handler that passes the lint can, because it has no pointers. A handler in `sandbox_test` does it with one, and `./check` has to stop there |
| It happens in a running app all the same | At most 1,024 requests of one thread see it. Then the app writes it to the log and throws the instance away |

The last line is the price: today not even the next request would see it. If that is too much, constants can be copied as before. Then it is 395,000 requests per second and not 459,000.

## What will be measured

`GET /notes/1` and `GET /baseline11` with 1, 64 and 512 clients, before and after, on the same machine, and the number of requests that ran twice. In `./check`, a story whose handler needs the big stack.

## What else there was

- **Let the processor protect the constants and the unused stack** (`mprotect`). Nothing to compare and nothing to clear. But wasmtime does the big copies of a module with its own code. When that hits a protected page, the whole app dies and not one request.
- **Leave out the type information**, which is 26 of the 36 KB. Odin can do that (`-no-rtti`), but then a handler has no `fmt` and no `any`.
- **Compare the constants after every request.** That takes as long as copying them.
- **A new instance for every request**, as in ADR 1. Three times slower.

## Rules of the plan

- **A review does not get slower:** there is nothing to see. A reviewer can go on skipping everything about memory.
- **A story gives the same every time, and two versions can be compared:** a request that ran again gives the same answer, and `./check` runs all stories in both kinds of instance.
- **200 means saved:** nothing changes there.
- **It looks like Odin:** this is inside `hetianxia/sandbox.odin`, 60 lines more.

## Before this is picked up again

- After ADR 6 a handler can start again each time it asks the database, so its memory is cleared more often. It is measured with requests that really ask a database, and not with a sum.
- The way that copies the constants back after every request is measured next to it. It keeps requests apart as strictly as today, and gave 395,000 requests per second where this proposal gave 459,000.
