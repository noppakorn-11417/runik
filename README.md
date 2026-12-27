<h1 align="center">Runik</h1>

<p align="center">
    <em>A web framework for the Renaissance Developer.</em>
</p>

<p align="center">
<a href="LICENSE"><img src="https://img.shields.io/badge/license-MIT-blue" alt="License: MIT"></a>
<a href="https://odin-lang.org"><img src="https://img.shields.io/badge/language-Odin-60AFFE" alt="Language: Odin"></a>
<img src="https://img.shields.io/badge/status-early-orange" alt="Status: early">
</p>

---

**Runik** is a contract-first web framework for [Odin](https://odin-lang.org) and [TypeSpec](https://typespec.io). You agree on a contract, and the compiler, database, and WebAssembly sandbox hold your code to it.

## Highlights

- **Contract-first**: define endpoints, types, errors, and table permissions in `contract.tsp`. Odin types and OpenAPI are generated automatically.
- **Compile-time enforcement**: handlers only receive capabilities declared in the contract. Unauthorized table access or undeclared errors fail to compile.
- **Logins in the contract**: `@useAuth` says who may call, with a cookie for browsers or a header for programs. Tokens are sealed (PASETO v4), and a handler only sees who is calling, never a token, a cookie or a key. Requests from pages of other sites are refused. `@every("5m")` looks a login up again when its token is older than that, so a logout counts.
- **Passwords in the contract**: `Password` for a field, `@hashes` for the right to check one (Argon2id), and `@atMost(10, "1m", "email")` for how often somebody may try.
- **Middleware in the contract**: `@before(member)` and `@after(audit)` run a step around an operation, in the same transaction and with rights of its own.
- **WebSockets in the contract**: with `@messages` every message is a request like the others, with a type, a login, a transaction and a line in a story. With `Live` and `@tells` a client hears committed changes; PostgreSQL carries them across app processes using the same schema, and SQLite keeps delivery process-local. A page of another site gets none.
- **Requests and answers in the contract**: headers, a status, HTML forms and files are fields with a type. With `Stream` a body or an answer goes piece by piece, each piece in a transaction of its own, so a million rows go in or out with the memory of a few hundred.
- **Sandboxed execution**: handlers run inside a WebAssembly sandbox (`wasmtime`) with strict memory and instruction limits. A crash fails only its own request.
- **Real SQL, verified**: write Postgres or SQLite queries in `.sql` files—enforced against the contract by the database itself.
- **Explicit SQL migrations**: apply ordered, checksummed SQL files with `migrate`; these complement rather than replace contract-managed tables.
- **Mutation-tested stories**: test APIs with plain-text request/response tables (`stories`). `./check` verifies them and injects faults to catch missing coverage.
- **Single-binary deployment**: handlers, templates, SQL queries, and `web/` assets compile into one binary with zero-GC tail latency.

## Quick Start

Requires macOS (Apple Silicon), Debian 13, or Debian 13 in WSL2, Node 22.18+ (or 24.11+), and Docker (for Postgres; SQLite apps need no Docker). Native Windows is not supported.

### Compatibility

These are supported versions, not a promise that every combination is tested. CI checks the listed representative versions.

| Component | Supported | CI coverage |
|---|---|---|
| Host | macOS (Apple Silicon), Debian 13, Debian 13 under WSL2 | macOS 15, Ubuntu 24.04, Debian 13 under WSL2 |
| Node.js (for `./generate`) | 22.18+ or 24.11+ | 22.18.0 and 24.11.0 |
| LLVM | 17 through 22 | 18, 22, and Debian 13's packaged version |
| Odin | The commit pinned by `./setup` | Built from that commit on each CI host |
| PostgreSQL with SQL queries | Major versions 17 and 18 | 17 and 18.7 |
| SQLite | The version and build options pinned by `./setup` | Built and exercised by `./check` |

`./setup` rejects LLVM majors outside its supported range. Generated files are committed, so building and running an app does not require Node; the Node requirement applies to regenerating them.

```console
# macOS (on Debian, install llvm/lld/libpq5 via apt)
$ brew install llvm@22 lld@22 libpq

$ git clone https://github.com/noppakorn-11417/runik.git
$ cd runik
$ ./setup

# Run an example app
$ ./serve notes
```

To inspect or repair the local toolchain, use:

```console
$ ./setup --check    # report missing or mismatched pinned tools
$ ./setup --clean    # remove the local .odin toolchain; the next setup rebuilds it
```

### Windows with WSL2

Use Debian 13 under WSL2; keep the checkout in Debian's Linux filesystem, not under `/mnt/c`, so Linux permissions, paths, and file watching behave consistently.

In PowerShell, install WSL2 and Debian if they are not already installed:

```powershell
wsl --set-default-version 2
wsl --install --distribution Debian
wsl --list --verbose
```

Open the Debian shell and install Debian 13's LLVM toolchain and the build tools. `./setup` supports LLVM 17 through 22:

```sh
sudo apt-get update
sudo apt-get install -y build-essential clang llvm-dev lld libclang-rt-dev libpq5 curl git openssl tar
export LLVM_CONFIG="$(command -v llvm-config)"
```

Install a pinned Node version and clone the project inside Debian:

```sh
curl -o- https://raw.githubusercontent.com/nvm-sh/nvm/v0.40.3/install.sh | bash
source ~/.bashrc
nvm install 22.18.0

mkdir -p ~/src
cd ~/src
git clone https://github.com/noppakorn-11417/Hetianxia.git
cd Hetianxia
./setup
npm ci --no-fund --no-audit
```

To run the database-backed checks like CI, enable Docker Desktop's WSL integration for Debian, then start the same Postgres image and check all apps:

```sh
docker run --detach --rm --name runik-test-db \
  -e POSTGRES_USER=ci -e POSTGRES_PASSWORD=ci -e POSTGRES_DB=runik_test \
  -p 127.0.0.1:5432:5432 postgres:18.7
trap 'docker stop runik-test-db >/dev/null' EXIT
until docker exec runik-test-db pg_isready -U ci -d runik_test; do sleep 1; done
docker exec runik-test-db pg_isready -U ci -d runik_test || exit 1
export RUNIK_TEST_DATABASE=postgres://ci:ci@127.0.0.1:5432/runik_test
for app in notes shop arena hello teams; do
  ./check --strict "$app" || { result=$?; [ "$result" -eq 2 ] || exit "$result"; }
done
```

Exit code 2 means the checks passed but a human still needs to run `./accept`. If a check is interrupted, stop the database with `docker stop runik-test-db`.

## In Production

`./release notes` builds one program with everything in it. We recommend to start it like this:

```console
$ export DATABASE_URL=postgres://...
$ build/notes_release serve 8080 --address 0.0.0.0 --quiet --compress
```

- **A proxy or a load balancer in front** speaks HTTPS, limits how many connections one client gets, and keeps the list of all requests. Without one, `--https`, `--certificate` and `--key` let the app speak HTTPS itself.
- **`--quiet`** leaves out the line that the app writes for each request. At 10,000 requests a second these lines are 2 GB an hour, and a busy app answers a fifth fewer requests with them, or a third fewer when Docker keeps the log. What went wrong still has its line, with the id that the client got in `X-Request-Id`, and so has what your handlers log. Leave the option away while you try an app, or when you need a list of all requests and nothing in front of the app keeps one.
- **`--compress`** sends JSON, text and pages as brotli or gzip to a client that takes that. Leave it away when an answer shows a secret next to something that a client sent ([why](SPEC.md#compression)).
- **`--token-keys`** names the file with the keys, for an app that has [logins](SPEC.md#logins).
- **PostgreSQL-backed `Live`** reaches listeners across app processes. With SQLite, delivery remains within one process. A change made outside Runik does not publish a Live message.

[All options](SPEC.md#commands)

## Examples

| App | Description |
|---|---|
| [`apps/notes/`](apps/notes) | Minimal app exercising every core feature |
| [`apps/shop/`](apps/shop) | Complex SQL queries: joins, aggregates, trees, and inventory |
| [`apps/arena/`](apps/arena) | [HttpArena](https://http-arena.com) benchmarks (pages, JSON, timers, DB) |
| [`apps/teams/`](apps/teams) | Logins, steps and WebSockets: notes that only the members of a team can read, who made them, every new one as soon as somebody makes it, a search while somebody types, a photo for each note, and all notes of a team in a file and back |
| [`apps/hello/`](apps/hello) | Database-free app using `@data`, embedded `web/` assets, and a form with files that works without a script |

## Documentation

- [Architecture](architecture.md) — internals, sandbox ABI, memory arenas, and database adapters
- [Specification](SPEC.md) — guarantees and execution model
- [Handler Guide](AGENTS.md) — how to write contracts, handlers, queries, and stories

## License

Licensed under the [MIT license](LICENSE).
