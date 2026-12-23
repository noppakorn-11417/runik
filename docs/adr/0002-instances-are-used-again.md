# 2. An instance is used for more than one request

Accepted on 2026-12-23. Changes one thing in [ADR 1](0001-handlers-in-webassembly.md): there, every request got a new instance.

## Why

To make an instance and throw it away took longer than what most handlers do in it. Part of that is work of the kernel that interrupts every other core, so it got worse with more threads. On four cores, handlers in WebAssembly did a third of the reads per second that the same handlers do natively.

## Decision

Every thread keeps an instance. After every request the app puts the memory of that instance back to what it was before: it clears the stack, copies the data of the module from the original, and clears everything that was handed out. The next request finds the same memory as in a new instance.

An instance is thrown away when anything went wrong in it, or when a request used more than 1 MB.

Two more things make the code of the handlers itself faster. Every instance reserves 4 GB of addresses, which is every address a module can name, so a wrong one is caught without a check before each access. And a copy is one instruction instead of a loop.

## What it gives

Measured over HTTP on Linux, in Docker on an Apple silicon Mac. The server has four cores, and Postgres and the clients have their own.

| | Before | Now | Native |
|---|---|---|---|
| Read one note, 64 clients | 160,000 req/s | 386,000 req/s | 466,000 req/s |
| Read a page of 50 notes, 64 clients | 109,000 req/s | 178,000 req/s | 251,000 req/s |
| Read one note, 1 client | 38 µs | 31 µs | 29 µs |
| Write, 64 clients | 6,300 req/s | 7,000 req/s | 7,200 req/s |

## What it costs

- **It is our own code now that keeps requests apart**, and no longer wasmtime alone. If `put_back` in `hetianxia/sandbox.odin` were wrong, one request could see what another one left. So `./check` looks at every byte of the memory after every request in every story, and does not pass if anything is left.
- **Only modules from `./release` can be trusted with this.** A module says itself how much memory it used. One that somebody made by hand could hide something in the rest.
- **The stack is 64 KB, half of what it was.** A handler can call itself about half as deep before its request fails.
- **The app reserves 4 GB of addresses for every instance**, more than 100 GB on four cores. That is not memory, but on a machine that limits addresses (`ulimit -v`) the app does not start.

## What else there was

- **Only better settings for wasmtime.** No risk, and 1.3 times more reads. They are part of this, but not enough alone.
- **A stack of 32 KB.** A little faster again, but too small for a handler that builds a text by calling itself, such as nested comments.
- **Counting time instead of work, or SIMD.** No difference.

## What this means for plain Odin

ADR 1 wants to come back to native handlers once they are clearly faster than WebAssembly. What is left to win is 1.2 times for one note, 1.4 times for a page, and nothing for writes. So that can wait. Saving several requests in one commit does more, which is [ADR 3](0003-writes-are-saved-together.md).
