# runik

[Runik](https://github.com/noppakorn-11417/runik) is a web framework for [Odin](https://odin-lang.org). It runs the ten scored profiles of HTTP/1.1 and `uneven-con`, the two of the Database board and the three of WebSocket, and the suites that look at the protocol of both.

| File | What it is |
|---|---|
| `contract.tsp` | What the API promises, in TypeSpec: the operations, their inputs with limits and defaults, and which table each may read |
| `contract.gen.odin`, `router.gen.odin`, `database.gen.odin` | Written from it by `./generate` of the framework. Nobody edits them |
| `arena.odin`, `json.odin` | The handlers |
| `queries/` | The SQL. The app reads it when it is built, and Postgres checks it when the app starts |
| `pages/fortunes.html` | The page, in Mustache |
| `data/dataset.json` | Three examples of our own, which the program is built with. When it starts it reads `/data/dataset.json` instead |
| `serve.sh` | The options that the image starts the server with |

These files are the app `arena` of the framework's repository, where stories say what each request has to answer.

## How it answers

- One thread with an event loop for each CPU that the container gets. [skadi](https://github.com/noppakorn-11417/skadi-http), the HTTP/1.1 server of the framework, reads the requests and writes the answers there, with io_uring where the container may use it and with epoll elsewhere. Each thread has a socket of its own on the port, and gives a connection to another thread when that one has clearly fewer.
- A handler runs in a WebAssembly sandbox. When it asks the database or waits, it stops, and it starts again when the answer or the time is there. Its thread serves other requests meanwhile.
- The framework reads the request, checks it against the contract and hands the handler its input as Odin structs. It writes what the handler returns as JSON, plain text, bytes or a page.
- **`/json`:** the document is copied into the memory of the sandbox, so it holds its own copy of every key and every string. The handler turns the lists around there, and the framework writes the answer from a copy that came out of the sandbox.
- **`/json/{count}`:** the items are in memory as values. Each request makes its own items, with their totals, and writes them as JSON, and compresses them when the client takes that.
- **`/delay/{ms}`:** the wait is a timer of the event loop. No thread sleeps.
- **`/ws`:** every message is an operation of the contract, like a request. It runs the handler in the sandbox, and what that returns goes back as one frame, text as text and bytes as bytes. The framework answers each upgrade itself and works out `Sec-WebSocket-Accept` from the key of the request. When messages come from many clients at once, it receives from up to 64 of them, then runs the handler for each message, and then sends. The answers to several messages of one client leave in one write. All of that happens behind the handler, and the entry cannot change it.
- **`/spec`:** four operations of the contract like the others. The framework answers `HEAD` and `OPTIONS` by itself, for every address. `/spec/headers` gets the headers as a list, with their names in small letters.
- **HTTPS:** OpenSSL 3 of the distribution, with TLS 1.2 and 1.3, on the same threads as the plain port. That port, WebSockets and long bodies belong to the second server of the framework, a copy of Odin's `core:http/server` that stands behind the first one in the same program.
- Postgres is reached through the asynchronous calls of libpq. A query is prepared once for each connection, and each request runs its own. `DATABASE_CONNECTIONS` is the framework's setting for all connections of the app together, and the image takes it from `DATABASE_MAX_CONN`.
- Every value in the page is escaped by the framework. There is no way to switch that off.
- **With many clients** a request is read, checked and answered as with one. What changes is who gets in: all requests together may hold half of the memory of the container, and who needs more gets 503. On the port of HTTPS a thread with 512 connections or more closes the connection of a client right after it refused it.

## Where it is not the documented way

- **Mode `standard`:** the image is built from release v0.1.1 of the framework, by its commit, and with release dev-2026-12a of Odin. Neither has a patch. Two of the options below, `--quiet` and `--compress`, are not the defaults. The README of the framework [recommends both for production](https://github.com/noppakorn-11417/runik#in-production).
- **Its options**, all in `serve.sh`:
  - `--quiet`: no line for each request. The default writes one. What went wrong still has its line.
  - `--compress`: brotli or gzip for a client that takes it. This is the framework's own compression, at its own levels. The default is off, because of BREACH: an answer that shows a secret next to something that a client sent should not be compressed. No answer here has a secret.
  - `--data /data`: read the rows of a `@data` model from this folder, and not from inside the program.
  - `--no-database`: only when there is no `DATABASE_URL`. The framework does not open an app with tables without its database otherwise.
  - `--address`, `--https`, `--certificate` and `--key`: where it can be reached.
- **It sends a Ping of its own** on a WebSocket to a client that has said nothing for at least 15 seconds, so that it finds out who is gone. That is the framework's heartbeat, and there is no option to switch it off. A client of the load is never silent for so long.
- **When the database cannot be reached** it answers 503 and not the empty list. The framework does this for every operation, because a client could take the empty list for the truth.
- **It makes roles in the database.** Each operation runs with a role that may do what the contract says and no more. The two tables are only read, and not changed in any way.

## Completeness

All four, and all of it stands in the contract:

- **Routing:** method and path, with parameters that have a type.
- **Middleware:** steps run before and after a handler (`@before`, `@after`), in an order, for the whole app, for a group of operations or for one, and each can end the request with an answer.
- **Request:** the path, the query and headers come with their types, and the body as JSON, as a form with files, or piece by piece as a stream.
- **Response:** the handler returns the body and its headers as one value, and the status is in the contract. The framework writes the JSON. A file or a stream can be the body.
