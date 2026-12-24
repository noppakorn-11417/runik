# 13. JSON goes sixteen bytes at a time

Postponed on 2026-12-24, until it is measured again with rows from a database ([ADR 6](0006-handlers-can-use-all-of-sql.md)). Task 4.10 of the plan, which asks what SIMD, SOA and `matrix` can do for the server. SIMD is worth it, the other two are not. The numbers come from a trial outside this repository. The part that needs no SIMD is [built already](#what-is-built-already), since the same day.

## Why

For an answer with 50 notes the server spends a third of its time on writing JSON, and for a note with 2 KB of Thai that somebody sends, two thirds on reading it. Both go through the text byte by byte. Reading does it three times: is it UTF-8, is there a zero, is it JSON.

A processor can look at 16 bytes at once, and Odin has `core:simd` for that.

## Decision

- **`write_text` looks at 16 bytes at a time.** As long as all of them are ordinary ASCII or Thai letters, they are copied as they are. Everything else goes the way it does today.
- **The three checks before reading become one**, and inside a text it also goes 16 bytes at a time.
- **Texts below 18 bytes go the old way.** There is nothing to win.
- **The plain way stays in the code**, next to the new one. A test gives both the same random texts, and they have to say the same.

This is on the side of the app, not in the sandbox. Handlers, contracts and stories do not know about it.

## What it gives

Requests to `notes`, in memory and in the sandbox, 64 clients, on Linux with an Apple silicon processor. The middle one of six rounds:

| | Faster by |
|---|---|
| 50 notes | 32% |
| A note with 2 KB of Thai | 24% |
| Sending a note with 2 KB of Thai | 77% |
| One small note | nothing |

The plan asks for 10% of a whole request. With rows in Postgres, after [ADR 6](0006-handlers-can-use-all-of-sql.md), less of a request is JSON, so the gain is smaller. That is measured again when both are there.

For one text, in nanoseconds:

| Text | Writing today | Then | Checking today | Then |
|---|---|---|---|---|
| 8 bytes | 13 | 11 | 91 | 32 |
| 32 bytes | 32 | 21 | 110 | 28 |
| 256 bytes | 250 | 35 | 267 | 42 |
| 2 KB | 1,894 | 177 | 1,332 | 155 |
| 2 KB of Thai | 2,687 | 604 | 4,766 | 462 |

## What is built already

The trial also tried one pass over a text without SIMD. That and a simpler way to write are in `hetianxia/json.odin` now, because rows from a database are mostly short texts, and SIMD does nothing for those:

- **Reading goes through a text once.** Before it went through it four times: is it UTF-8, is there a zero, is it JSON, and then what does it say.
- **Writing makes room for a value at once**, and not for each piece of it.

The task of [HttpArena](0008-an-entry-on-httparena.md) that reads 50 rows from Postgres, with its own tools on a Mac, 512 clients, two cores for the server, the middle one of five rounds:

| | Requests per second | Time of a processor for one | 99 of 100 answered within |
|---|---|---|---|
| Before | 44,100 | 44 µs | 18 ms |
| Now | 59,600 | 32 µs | 13 ms |
| Actix | 48,300 | 41 µs | 23 ms |

34 million random texts, six million of them right, went through the old way and the new one. Both gave the same values, the same JSON and the same messages.

## What it costs

About 350 lines, and they are not easy to read. Nobody has to read them to review a handler. Whoever changes them has the comparison with the plain way.

## What can go wrong, and what catches it

| What can go wrong | What catches it |
|---|---|
| The new way writes or accepts something else than the old | 10 million random texts and 10 million random documents gave the same bytes, or the same refusal, on ARM and on x86. A shorter run becomes a test of the framework |
| It reads past the end of a text | In the test every text ends right before a page that may not be read |
| The test does not notice mistakes | Four mistakes were put in on purpose, and it noticed all four |
| It is slower on x86 | Not known. Here x86 is only emulated, so we could check that it is right, and not how fast it is. It is measured on a real one before it is switched on there |
| A very old processor does not know the instructions | The program stops at once. That is so today with every program that Odin builds for x86: it asks for a processor from 2008 or later |

## What else there was

- **One pass instead of three, without SIMD.** Easier to read. In the trial sending 2 KB of Thai got 24% faster by it. This is what is built already.
- **The writer of `core:encoding/json`.** It would write Thai vowels as `\u0e49`, and nobody could read a story any more.
- **Nothing.** With Postgres in every request the network and the database take most of the time. That is true for one small note. A page of 50 still has a third to win.

## The other two parts of the task

**SOA** means that the values of one column lie next to each other in memory, so that a search looks at nothing else. This is `GET /notes?q=...`, which finds notes by their title, in thousands of requests per second from 64 clients:

| Notes | Postgres, with an index | In memory as today | In memory by column, with SIMD | In memory, with an index |
|---|---|---|---|---|
| 1,000 | 113 | 240 | 429 | 457 |
| 10,000 | 107 | 37 | 267 | 320 |
| 100,000 | 74 | 3.6 | 82 | 304 |
| 1,000,000 | 66 | 0.2 | 11 | 267 |

By column is faster than the index of Postgres up to about 100,000 rows. The answers were the same for a million random questions, and no handler had to change. But an ordinary index in memory is faster than both, at every size. So SOA is not used. Counting a whole table is the one thing where it is far ahead, with 0.6 ms for a million rows against 47 in Postgres. No app needs that yet. All of this was timed on ARM only, and the numbers moved by up to a half between two rounds.

**`matrix`** fits work with pictures: turning one, making it smaller, changing its colours. A picture of 512 × 512 took 2.3 ms in the sandbox with `matrix` and 2.6 ms with loops. That is not enough, because of something else: on ARM the program and the sandbox gave different pictures. So `matrix` stays forbidden in handlers, as [ADR 5](0005-a-handler-is-ordinary-odin.md) says.

## Questions of the plan

- **From which length is SIMD faster?** From 32 bytes. Below 18 both run the same loop.
- **What does a handler notice?** Nothing.
- **Both ARM and x86?** Right on both, and faster on ARM. The speed on x86 is not measured yet.
- **Does the core of Odin get it back?** The check for UTF-8 is ready as a change of `core:unicode/utf8` and `core:encoding/json`: reading 2 KB of Thai goes from 1,846 to 380 ns there. It is not sent.
- **Up to how many rows is a search by column faster than an index of Postgres, and is a cache worth it?** Up to about 100,000. A cache would keep an index and not columns, and [ADR 6](0006-handlers-can-use-all-of-sql.md) leaves it out until an app is slow.

## Before this is picked up again

- Whole requests have to be 10% faster than with what is built now, on ARM and on x86. A page of 50 notes spends less of its time on JSON when its rows come from a database, so the gain may be too small.
- The check for UTF-8 is not sent to Odin until then.
