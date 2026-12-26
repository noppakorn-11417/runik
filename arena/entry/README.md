# runik

[Runik](https://github.com/noppakorn-11417/runik) is a web framework for [Odin](https://odin-lang.org). It runs the ten scored profiles of HTTP/1.1, the two of the Database board, three of the HTTP/2 board (`baseline-h2`, `baseline-h2c`, `json-h2c`), and `baseline-h3` of the HTTP/3 board.

| File | What it is |
|---|---|
| `contract.tsp` | What the API promises, in TypeSpec: the operations, their inputs with limits and defaults, and which table each may read |
| `contract.gen.odin`, `database.gen.odin` | Written from it by `./generate` of the framework. Nobody edits them |
| `arena.odin`, `json.odin` | The handlers |
| `queries/` | The SQL. The app reads it when it is built, and Postgres checks it when the app starts |
| `pages/fortunes.html` | The page, in Mustache |
| `data/dataset.json` | Three examples of our own, which the program is built with. When it starts it reads `/data/dataset.json` instead |
| `serve.sh` | The options that the image starts the server with |

These files are the app `arena` of the framework's repository, where stories say what each request has to answer.

## How it answers

- One event loop for each CPU that the container gets. All of them accept from one listening socket for each port.
- A handler runs in a WebAssembly sandbox. When it asks the database or waits, it stops, and it starts again when the answer or the time is there. Its thread serves other requests meanwhile.
- The framework reads the request, checks it against the contract and hands the handler its input as Odin structs. It writes what the handler returns as JSON, plain text, bytes or a page.
- **`/json`:** the document is copied into the memory of the sandbox, so it holds its own copy of every key and every string. The handler turns the lists around there, and the framework writes the answer from a copy that came out of the sandbox.
- **`/json/{count}`:** the items are in memory as values. Each request makes its own items, with their totals, and writes them as JSON, and compresses them when the client takes that.
- **`/delay/{ms}`:** the wait is a timer of the event loop. No thread sleeps.
- **HTTPS, HTTP/2, and HTTP/3:** OpenSSL 3, libnghttp2, libngtcp2, and libnghttp3 of the distribution, with TLS 1.2 and 1.3, ALPN `h2` on TCP `:8081` and `:8443`, prior-knowledge cleartext HTTP/2 on `:8080` and `:8082`, and HTTP/3 over QUIC on UDP `:8081` and `:8443` (with `Alt-Svc` advertised on HTTPS), all on the same event loops.
- Postgres is reached through the asynchronous calls of libpq. A query is prepared once for each connection, and each request runs its own. `DATABASE_CONNECTIONS` is the framework's setting for all connections of the app together, and the image takes it from `DATABASE_MAX_CONN`.
- Every value in the page is escaped by the framework. There is no way to switch that off.
- **With many clients** a request is read, checked and answered as with one. What changes is who gets in: all requests together may hold half of the memory of the container, and who needs more gets 503. A thread with 512 connections or more takes in everybody who waits for it at once, and it closes the connection of a client right after it refused it.

## Where it is not the documented way

- **Mode `tuned`:** the framework has no release yet, so the image pins a commit of its main branch. Odin is release dev-2026-12a, without patches. The entry becomes `standard` with the first release of the framework.
- **Its options**, all in `serve.sh`:
  - `--quiet`: no line for each request. The default writes one.
  - `--compress`: brotli or gzip for a client that takes it. The default is off, because of BREACH. The levels are the framework's.
  - `--data /data`: read the rows of a `@data` model from this folder, and not from inside the program.
  - `--no-database`: only when there is no `DATABASE_URL`. The framework does not open an app with tables without its database otherwise.
  - `--address`, `--https`, `--certificate` and `--key`: where it can be reached.
- **When the database cannot be reached** it answers 503 and not the empty list. The framework does this for every operation, because a client could take the empty list for the truth.
- **It makes roles in the database.** Each operation runs with a role that may do what the contract says and no more. The two tables are only read, and not changed in any way.

## Completeness

Routing is done, with parameters. There is no middleware. A handler gets its input already parsed and checked, but no headers and no stream, so `request` is false. It returns a value, and the framework makes the answer of it, but it cannot set a header or send a file, so `response` is false.
