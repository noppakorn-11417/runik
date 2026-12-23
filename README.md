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
rename(@path id: Id, @minLength(1) @maxLength(80) title: string): Note | NotFound | TitleTaken;
```

**Then, the handler.** If it uses a right the contract does not give, or fails in a way the contract does not mention, it does not compile.

```odin
notes_rename :: proc(caps: ^Notes_Rename_Caps, input: Notes_Rename_Request) -> (Note, Notes_Rename_Error) {
	note, found := hetianxia.read(&caps.notes, input.id)
	if !found {
		return {}, Not_Found{"no such note"}
	}
	for other in hetianxia.find(&caps.notes, "title", input.title) {
		if other.id != note.id {
			return {}, Title_Taken{"another note has this title"}
		}
	}
	note.title = input.title
	hetianxia.update(&caps.notes, note)
	return note, nil
}
```

The whole example app is in [`notes/`](notes).

## What works

- **One contract for code and documentation.** `./generate` turns `contract.tsp` into Odin and OpenAPI, and refuses anything the framework cannot keep its word on.
- **Strict requests.** A missing field, a wrong type or a number out of range is a 400 before the handler runs.
- **One request is one transaction.** When it fails, everything it wrote is undone. Requests that arrive while others are being saved are saved together, so many clients can write at once. Reading does not wait for any of that.
- **Handlers run in a sandbox.** One that crashes, never ends or takes too much memory only fails its own request. It can reach the tables its contract names, and nothing else: no files, no network, no clock.
- **Data in Postgres**, with a journal of every request that could change something. Old requests can be replayed against today's code.
- **One command, `./check`,** tests everything, including under AddressSanitizer. It names the file and line of each problem, and points out what still needs review.

## What does not work yet

- Logins and permissions of users.
- HTTPS. Put a proxy such as Caddy in front.
- Calling other services, background jobs, file uploads and WebSockets.
- One app per database, and all data has to fit in memory. A request that goes through a whole table fails once the table is too big for the sandbox: 16 MB.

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
| 2 | Users, ownership of data and calls to other services | Next |
| Later | The same protection for handlers in plain Odin, without the cost of WebAssembly. For now, safety comes before speed ([why](docs/adr/0001-handlers-in-webassembly.md)) | Planned |

## Documentation

- [SPEC.md](SPEC.md): what happens to a request, and what is guaranteed (in Thai)
- [docs/adr](docs/adr): decisions, what they cost, and when to look at them again

## License

[MIT](LICENSE)
