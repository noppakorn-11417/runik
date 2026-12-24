# Hetianxia

> [!WARNING]
> **Early development.** There is no release yet, the API can change any day, and it is not ready for production.

A web framework for [Odin](https://odin-lang.org), built for clear boundaries and fast review. You read two things: the contract, which says what each endpoint may do, and the stories, which show what it answers. `./check` takes care of the rest.

Hetianxia is a temporary name.

## What it looks like

**First, the contract.** It is written in [TypeSpec](https://typespec.io) and states which tables an operation may touch, and how.

```typespec
@patch
@reads(Note)
@updates(Note)
rename(@path id: Note.id, @minLength(1) @maxLength(80) title: string): Note | NotFound | TitleTaken;
```

**Then, the handler.** If it uses a right the contract does not give, or fails in a way the contract does not mention, it does not compile.

```odin
notes_rename :: proc(caps: ^Notes_Rename_Caps, input: Notes_Rename_Request) -> (note: Note, err: Notes_Rename_Error) {
	note = hetianxia.read(&caps.notes, input.id, Not_Found{"no such note"}) or_return
	note.title = input.title
	hetianxia.update(&caps.notes, note)
	return
}
```

`TitleTaken` is not in the handler, because the database sees to it: the contract says `@unique(TitleTaken) title: string`, and whoever comes second gets that failure.

The whole example app is in [`notes/`](notes), and [`hello/`](hello) is one without a database.

## What works

- **One contract for code and documentation.** `./generate` turns `contract.tsp` into Odin and OpenAPI, and refuses anything the framework cannot keep its word on.
- **Strict requests.** A missing field, a wrong type or a number out of range is a 400 before the handler runs.
- **One request is one transaction.** When it fails, everything it wrote is undone. Two requests at the same moment have the same result as one after the other, and nobody has to think about that in a handler.
- **Handlers run in a sandbox.** One that crashes, never ends or takes too much memory only fails its own request. It can reach the tables its contract names, and nothing else: no files, no network, no clock.
- **Data in Postgres.** The framework makes the tables fit the contract, and each operation runs with a role that has only the rights the contract gives. `serve --record` writes down every request while you try the app, and `replay` sends them to tomorrow's code.
- **One command, `./check`,** tests everything, including under AddressSanitizer. It also makes your handlers wrong, in one place at a time, and names every mistake that no story would notice. It gives the file and line of each problem, and points out what still needs review.

## What does not work yet

- Logins and permissions of users.
- HTTPS. Put a proxy such as Caddy in front.
- Calling other services, background jobs, file uploads and WebSockets.
- SQL of your own. Handlers read, find, create, update and drop rows. Joins, sums and searching come next. Until then a request that goes through a whole table fails once the table is too big for the sandbox: 16 MB.
- Databases other than Postgres. SQLite is planned.

## Try it

Tested on macOS with Apple silicon, and on Debian 13 on ARM. You need Docker.

```sh
brew install llvm@22 lld@22 libpq
# on Debian: apt install git curl make clang llvm-dev lld libclang-rt-dev libpq5 openssl xz-utils
git clone https://github.com/noppakorn-11417/Hetianxia.git
cd Hetianxia
./setup      # builds the pinned Odin compiler and fetches wasmtime, once
./serve      # starts Postgres and the example app on http://127.0.0.1:8080
```

```sh
curl -X POST 127.0.0.1:8080/notes -d '{"title":"buy eggs"}'
curl 127.0.0.1:8080/notes
```

To change a `contract.tsp` you also need Node 22 or newer. Run `./generate` afterwards.

## Roadmap

| Phase | What | Status |
|---|---|---|
| 0 | Handlers, the journal, `./check` and Postgres | Done |
| 1 | Contracts in TypeSpec that generate the Odin code and OpenAPI | Done |
| 3 | Handlers in WebAssembly, so that one that crashes only fails its own request | Done |
| 4 | Reviews that take less time: `./check` tries the stories on handlers that are wrong ([how](docs/adr/0004-stories-are-tried-on-wrong-handlers.md)), and handlers are shorter, with fewer places to get wrong ([how](docs/adr/0005-a-handler-is-ordinary-odin.md)) | First half done |
| 2 | A choice of databases, with all of their SQL ([how](docs/adr/0006-handlers-can-use-all-of-sql.md)), Postgres first. Then users, ownership of data and calls to other services | Now |
| Later | The same protection for handlers in plain Odin, without the cost of WebAssembly. For now, safety comes before speed ([why](docs/adr/0001-handlers-in-webassembly.md)) | Planned |

Beta is when phase 2 is done. These are worked out and put aside until then or later:

| Proposal | Until |
|---|---|
| [The sandbox clears only what a request used](docs/adr/0007-the-sandbox-clears-only-what-was-used.md) | rows no longer live in memory, and the sandbox is what holds requests up |
| [An entry on HttpArena](docs/adr/0008-an-entry-on-httparena.md) | after the beta |
| [The old version and the new version answer the same requests](docs/adr/0009-two-versions-answer-the-same-requests.md) | there is a real app whose handlers change often |
| [Nothing gets into `main` that `./check` does not like](docs/adr/0010-nothing-gets-into-main-that-check-does-not-like.md) | the beta |
| [Whoever writes a handler waits less](docs/adr/0011-whoever-writes-a-handler-waits-less.md) | `./check` takes more than 5 seconds after one change |
| [Reviews are timed before they are made faster](docs/adr/0012-reviews-are-timed-first.md) | after the beta |
| [JSON goes sixteen bytes at a time](docs/adr/0013-json-goes-sixteen-bytes-at-a-time.md) | it is measured again with rows from a database |

## Documentation

- [SPEC.md](SPEC.md): what happens to a request, and what is guaranteed (in Thai)
- [docs/adr](docs/adr): decisions, what they cost, and when to look at them again

## License

[MIT](LICENSE)
