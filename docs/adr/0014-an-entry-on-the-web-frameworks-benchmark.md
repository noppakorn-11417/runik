# 14. An entry on the web-frameworks benchmark

Proposed on 2026-12-24. Not a task of the plan yet. Nothing of this is built or tried. The tasks and the numbers are those of [the-benchmarker/web-frameworks](https://github.com/the-benchmarker/web-frameworks) as they were on that day.

## Why

This board compares 453 frameworks in 33 languages, and Odin is not one of them. Like [HttpArena](0008-an-entry-on-httparena.md) it is run by somebody else, on one machine, with the code of every entry open to read.

It is about HTTP alone, without a database. Today it measures only the two simplest requests, `GET /` and `POST /user`, both with an empty answer. Four more have to be answered right, and will be measured when every framework has them. So an entry says little about an app, and much about how much a framework itself costs.

## What it asks, and what is missing

| Request | What it asks | Is it there? |
|---|---|---|
| `GET /` and `POST /user` | A 200 with nothing in it | No. An operation that gives nothing back answers 204 |
| `GET /user/{id}` | Eight digits, given back as text. `?id=...` has to be ignored | The first yes. A query that the contract does not name is a 400 |
| `GET /serialization?seed=...` | 100 objects. A second `seed` or any other parameter is a 400 | Yes |
| `POST /deserialization` | JSON with 100 items. Fields that nobody knows are ignored. A body that is no JSON by its `Content-Type` is a 415 before anybody reads it | Neither of the last two |
| `POST /upload` | A file in a form, its SHA-256, its first and last byte | No |

## Decision

We enter with an app like any other: a contract, stories and `./check`. The framework gets four things. Each is there because ordinary apps need it, and none is only for the benchmark.

| In `contract.tsp` | Means | An ordinary app needs it for |
|---|---|---|
| `op health(): OkResponse;` | A 200 without a body. `void` stays a 204 | Load balancers that only take a 200 for healthy |
| `@ignoresUnknown` on an operation | What the contract does not name is ignored, in the query and in the body. Without it such a request stays a 400 | Webhooks of others, who add fields when they like |
| Nothing to write | A body with another `Content-Type` than JSON is a 415 | A page of somebody else can send a form to the app in the name of a visitor. A form cannot say that it is JSON |
| `@multipartBody body: { file: HttpPart<File> }` | A file. The handler gets its name, its type and its bytes | Pictures and attachments |

The last request also needs a SHA-256. `core:crypto/sha2` has one, keeps nothing and always gives the same, so a handler may use this one package. [ADR 5](0005-a-handler-is-ordinary-odin.md) keeps the rest of `core:crypto` out.

## What a reviewer sees

`@ignoresUnknown` stands in the contract, so whoever reads it knows that a typing mistake of a client goes unnoticed there. The rest is in the types.

## What it gives

Requests per second with 256 connections, on a Ryzen 7 5700U that also runs the clients:

| Place | Framework | |
|---|---|---|
| 1 | apex, C | 278,000 |
| 42 | Actix, Rust | 212,000 |
| 58 | Drogon, C++ | 192,000 |
| 67 | Axum, Rust | 189,000 |
| 80 | Fiber, Go | 181,000 |
| 186 | Gin, Go | 112,000 |
| 259 | Fastify, JavaScript | 72,000 |

We have not run this. The nearest thing that we have measured is the task of HttpArena with short answers. There our trial answers 1.2 times as many requests as Actix and 1.7 times as many as Axum, on a Mac and with four cores. That was with [ADR 7](0007-the-sandbox-clears-only-what-was-used.md), which is not built.

## What it costs

- **`curl -d '{...}'` stops working.** It says that the body is a form, so it gets the 415. `curl --json '{...}'` works, and the README has to say so.
- **A file goes through the memory of a request**, which has 16 MB. Larger ones need another way, and this is not it.
- **The entry needs somebody who looks after it.** They change the tasks, and a new language needs a Dockerfile of its own that builds Odin.
- **The repository has to be public**, as for HttpArena.

## What else there was

- **Only the two requests that are measured.** New entries have to answer all six, and that is checked before each run.
- **Handlers that read the raw request.** The entry would need no change of the framework. But nobody writes an app like that, and every check of the contract would be gone.
- **Not to enter.** HttpArena asks for more of what an app does. But this board has more frameworks, and four of the six requests here are things that the framework should be able to do anyway.

## What the owner has to decide

1. May a body without a JSON `Content-Type` be refused with a 415, although `curl -d` then needs another word?
2. When? Suggested: after the beta, together with HttpArena, because both need a public repository. Before that somebody tries it and runs their checks, and this page gets the numbers.
