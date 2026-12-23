# 1. Handlers run in WebAssembly, for now

Accepted on 2026-12-23. To be looked at again: see [Later](#later-plain-odin). [ADR 2](0002-instances-are-used-again.md) changes one thing, an instance is used for more than one request now, and has newer numbers.

## Why something had to change

Handlers change often, so sooner or later one of them is wrong. Odin cannot recover from a failed bounds check, so one bad index took the whole app down. A loop that never ends was worse: it kept its thread for good, and every write waited behind it. No data was lost, but somebody had to start the app again.

## Decision

Safety comes before speed. Handlers run inside a WebAssembly module, with wasmtime 48, a release that gets security fixes for two years. Every request gets a new instance with limits on work and memory. Whatever goes wrong in there fails that request with a 500, and what it wrote is undone.

A handler does not know where it runs. The same files are also built natively, and `./check` runs every story both ways.

## What it costs

A request takes 20 to 25 µs longer. Measured over HTTP on an Apple silicon Mac, with Postgres:

| | Native | WebAssembly |
|---|---|---|
| Read, 1 client | 101 µs | 126 µs |
| Write, 1 client | 867 µs | 878 µs |
| Read, 64 clients | 20,300 req/s | 17,800 req/s |
| Write, 64 clients | 1,430 req/s | 1,370 req/s |

The difference is largest where nothing else takes time. On Linux, with the journal file instead of Postgres, 64 clients get 1.8 times fewer reads and 2.6 times fewer writes per second.

There is more to pay than speed:

- An operation that goes through a whole table fails once the table is too big for the limits. Listing every note did at about 60,000 notes, so `GET /notes` gives a page now. A search that finds nothing still looks at all of them.
- The program is 28 MB, and somebody has to update wasmtime when it gets a security fix.

## What else there was

- **Handle the crash ourselves, in plain Odin.** Faster, and nothing extra to ship. A failed bounds check can be caught. A loop that never ends, a stack that runs out and memory that keeps growing are much harder to stop from inside the same process, and a mistake there harms every request instead of one.
- **Separate worker processes.** Safe, and handlers run at full speed. But rows have to travel between processes, and there is more to run and watch. Not tried.
- **Let it crash and start again quickly.** This is what we had. Every other request at that moment fails too, and the same bad request can do it again.

## Later: plain Odin

The plan is to come back to the first of these: native handlers with the same protection, without the cost. Two things already help. A request keeps its writes to itself until it is done, and all its memory is freed at once, so a handler can be dropped halfway.

It replaces WebAssembly when all of this is true:

1. It passes the tests in `hetianxia/sandbox_test`, which has a handler for every way of going wrong that we know of.
2. No handler, contract or story has to change.
3. It is clearly faster than the table above, measured the same way.
