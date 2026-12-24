# runik

[Runik](https://github.com/noppakorn-11417/runik) is a web framework for [Odin](https://odin-lang.org). It runs the two profiles of the Database board: `async-db` and `fortunes`.

| File | What it is |
|---|---|
| `contract.tsp` | What the API promises, in TypeSpec: the two operations, their inputs with defaults, and which table each may read |
| `contract.gen.odin`, `database.gen.odin` | Written from it by `./generate` of the framework. Nobody edits them |
| `arena.odin` | The two handlers |
| `queries/` | The SQL. The app reads it when it is built, and Postgres checks it when the app starts |
| `pages/fortunes.html` | The page, in Mustache |

These files are the app `arena` of the framework's repository, where stories say what each request has to answer.

## How it answers

- One event loop for each CPU that the container gets, all of them with `SO_REUSEPORT`.
- A handler runs in a WebAssembly sandbox. When it asks the database it stops, and it starts again when the answer is there. Its thread serves other requests meanwhile.
- Postgres is reached through the asynchronous calls of libpq. A query is prepared once for each connection, and each request runs its own.
- `DATABASE_CONNECTIONS` is the framework's setting for all connections of the app together. The image takes it from `DATABASE_MAX_CONN`. A request that finds every connection busy waits for one.
- Every value in the page is escaped by the framework. There is no way to switch that off.

## Where it is not the documented way

- **Mode `tuned`:** the compiler is a commit of the main branch of Odin. `core:http/server` was merged on 5 December 2026 and is in no release yet. Nothing is patched, and every setting is the default. It becomes `standard` with the first release that has it.
- **When the database cannot be reached** it answers 503 and not the empty list. The framework does this for every operation, because a client could take the empty list for the truth.
- **It makes roles in the database.** Each operation runs with a role that may do what the contract says and no more. The two tables are only read, and not changed in any way.

## Completeness

Routing is done, with parameters. There is no middleware. A handler gets its input already parsed and checked, but no headers and no stream, so `request` is false. It returns a value, and the framework makes JSON or a page of it, but it cannot set a header or send a file, so `response` is false.
