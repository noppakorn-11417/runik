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

**Documentation**: this page, [architecture](architecture.md), [how to write handlers](AGENTS.md), and [what is guaranteed](SPEC.md)

**Source code**: [github.com/noppakorn-11417/runik](https://github.com/noppakorn-11417/runik)

---

Runik is a contract-first web framework for [Odin](https://odin-lang.org) and [TypeSpec](https://typespec.io). You agree on a contract, and the compiler, database, and sandbox hold the code to it.

It is under active development and APIs still evolve. What it is built around:

- **Contract first**: one file defines what your API accepts, what it returns, and which tables each operation may touch. Odin types and OpenAPI are generated from it.
- **Mistakes fail at compile time**: a handler that touches a table it has no right to, or returns an undeclared error, does not compile.
- **Readable, mutation-tested specs**: a story is a plain table of requests and expected answers. One command runs them all, then injects faults into your code one at a time to surface anything your stories missed.
- **Real SQL, enforced**: write full Postgres or SQLite queries in `.sql` files. The database enforces that each query stays within the operation's contract.
- **Contained failures**: handlers run inside a WebAssembly sandbox. A crash or infinite loop fails only that request while the rest of the server keeps going.

## Requirements

Runik builds on:

- [Odin](https://odin-lang.org), with its core HTTP server (Runik carries a local copy with HTTPS support until Odin's core supports it)
- [TypeSpec](https://typespec.io), for the contract
- [wasmtime](https://wasmtime.dev), for the sandbox
- [Postgres](https://www.postgresql.org) (`libpq`) or [SQLite](https://sqlite.org) for storage (custom SQL queries require Postgres 17 or 18)
- [brotli](https://github.com/google/brotli) and [libdeflate](https://github.com/ebiggers/libdeflate), for response compression
- [OpenSSL 3](https://www.openssl.org), when serving HTTPS directly

Tested on macOS (Apple Silicon) and Debian 13. You also need Node 22+ to generate Odin code from a contract, and Docker if you want `./serve` to spin up Postgres for you (SQLite apps need no Docker).

## Installation

Clone the repository and run `./setup`:

```console
$ brew install llvm@22 lld@22 libpq
$ git clone [https://github.com/noppakorn-11417/runik.git](https://github.com/noppakorn-11417/runik.git)
$ cd runik
$ ./setup
