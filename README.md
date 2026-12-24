<h1 align="center">Runik</h1>

<p align="center">
    <em>A small web framework for Odin. You agree on a contract, and the code is held to it.</em>
</p>

<p align="center">
<a href="LICENSE"><img src="https://img.shields.io/badge/license-MIT-blue" alt="License: MIT"></a>
<a href="https://odin-lang.org"><img src="https://img.shields.io/badge/language-Odin-60AFFE" alt="Language: Odin"></a>
<img src="https://img.shields.io/badge/status-early-orange" alt="Status: early">
</p>

---

**Documentation**: this page, then [how to write handlers](AGENTS.md) and [what is guaranteed](SPEC.md) (in Thai)

**Source code**: [github.com/noppakorn-11417/runik](https://github.com/noppakorn-11417/runik)

---

Runik is a web framework for building APIs with [Odin](https://odin-lang.org), based on a contract in [TypeSpec](https://typespec.io).

It is young. There is no release yet, nobody runs it in production, and things still change from one week to the next. If you like to try something early, this is what it tries to do well:

* **Contract first**: one file says what your API takes, what it answers, and which tables each operation may touch. The Odin types and the OpenAPI document come from it.
* **Mistakes show early**: a handler that touches a table it has no right to, or fails in a way that the contract does not mention, does not compile.
* **Tests that anybody can read**: a story is a list of requests and answers. One command runs them all. It also makes your code wrong on purpose, in one place at a time, and names the mistakes that your stories would miss.
* **Your own SQL**: all of Postgres, each query in a file. The database lets an operation do what its contract says, and no more.
* **A crash stays small**: handlers run in a WebAssembly sandbox. One that crashes or never ends fails its own request, and the others go on.
* **Quick enough** for most things. [Below](#performance) are numbers, also those where others are faster.

## Requirements

Runik is a thin layer on the work of others:

* [Odin](https://odin-lang.org), with the HTTP server of its core library
* [TypeSpec](https://typespec.io), for the contract
* [wasmtime](https://wasmtime.dev), for the sandbox
* [Postgres](https://www.postgresql.org) and its library libpq, for the data

It is tested on macOS with Apple silicon and on Debian 13. You also need Docker, for a Postgres to try things with, and Node 22 or newer, to turn a contract into Odin.

## Installation

There is no package yet, so you work inside a clone:

```console
$ brew install llvm@22 lld@22 libpq
$ git clone https://github.com/noppakorn-11417/runik.git
$ cd runik
$ ./setup
```

On Debian the first line is `apt install git curl make clang llvm-dev lld libclang-rt-dev libpq5 openssl xz-utils`.

`./setup` builds the version of the Odin compiler that Runik needs. That takes some minutes, once.

## Example

### Create it

* Make a folder `todo` with a file `contract.tsp`:

```typespec
import "@typespec/http";
import "runik-tsp";

using Http;
using Runik;

@service(#{ title: "Todo" })
@database("postgres")
namespace Todo;

@table("items")
model Item {
  id: Id;
  text: string;
  done: boolean;
}

model NotFound is Failure<404, "not_found">;

@route("/items")
interface Items {
  /** What is still to do, oldest first. */
  @get @reads(Item)
  list(): Item[];

  @post @creates(Item)
  add(@minLength(1) @maxLength(200) text: string): Item;

  @post @route("/{id}/done") @reads(Item) @updates(Item)
  finish(@path id: Item.id): Item | NotFound;
}
```

* Turn it into Odin with `./generate todo`.

* Write the handlers, in `todo/todo.odin`:

```odin
package todo

import "../runik"

items_list :: proc(caps: ^Items_List_Caps) -> []Item {
	return runik.find(&caps.items, "done", false)
}

items_add :: proc(caps: ^Items_Add_Caps, input: Items_Add_Request) -> Item {
	return runik.create(&caps.items, Item{text = input.text})
}

items_finish :: proc(caps: ^Items_Finish_Caps, input: Items_Finish_Request) -> (item: Item, err: Items_Finish_Error) {
	item = runik.read(&caps.items, input.id, Not_Found{"no such item"}) or_return
	item.done = true
	runik.update(&caps.items, item)
	return
}
```

`caps` is everything that the operation may do, and `input` is what the client sent, already checked. If you forget a handler, `./check todo` tells you the line to start with.

### Run it

```console
$ ./serve todo
http://127.0.0.1:8080
```

The first time this starts Postgres in Docker. The table is made for you.

### Try it

```console
$ curl --json '{"text":"buy tea"}' 127.0.0.1:8080/items
{"id":1,"text":"buy tea","done":false}

$ curl -X POST 127.0.0.1:8080/items/1/done
{"id":1,"text":"buy tea","done":true}

$ curl -X POST 127.0.0.1:8080/items/7/done
{"error":"not_found","message":"no such item"}

$ curl --json '{"txt":"buy tea"}' 127.0.0.1:8080/items
{"error":"invalid","message":"txt: unknown field"}
```

You already have an API that:

* keeps its data in Postgres, and saves it before it answers
* checks every request: missing and unknown fields, types, lengths and limits
* does all of a request or nothing of it, also when many come at once
* has a document for other tools, in `todo/openapi.json`

### Say what it should do

* A story shows it. This is `todo/stories/items.tsv`, with a tab between the columns: time, caller, operation, input, status, answer, and what was written.

```
# What is done is not in the list any more.
2026-12-24T09:00:00Z	-	POST /items	{"text":"buy tea"}	200	{"id":1,"text":"buy tea","done":false}	?
2026-12-24T09:00:01Z	-	POST /items	{"text":"drink it"}	200	{"id":2,"text":"drink it","done":false}	?
2026-12-24T09:00:02Z	-	POST /items/:id/done	{"id":1}	200	{"id":1,"text":"buy tea","done":true}	?
2026-12-24T09:00:03Z	-	GET /items	{}	200	[{"id":2,"text":"drink it","done":false}]	-

# Nobody can finish what is not there.
2026-12-24T09:00:04Z	-	POST /items/:id/done	{"id":9}	404	{"error":"not_found","message":"no such item"}	-
```

* Check everything:

```console
$ ./check todo
lint      ok
contract  ok
compile   ok
queries   ok
test      ok
stories   ok
caught    ok
accepted  WAITS for ./accept
```

The last step waits for you, on purpose. `./accept todo` shows what is new in the contract and the stories, and asks whether you agree. After that, `./check` tells you when one of them changes.

### When the code does more than the contract

Say somebody lets `items_list` delete something:

```console
$ ./check todo
compile   FAILED
    todo/todo.odin:6: the contract does not let this operation delete Item: it has no @deletes(Item)
```

So whoever reviews a change can start with the contract. What is not in there, the code cannot do.

### Ask the database

* When `find` is not enough, write SQL, in `todo/queries/search.sql`:

```sql
-- Items with all the words of $1, the best match first.
select id, text, done
from items, websearch_to_tsquery('simple', $1) words
where to_tsvector('simple', text) @@ words
order by ts_rank(to_tsvector('simple', text), words) desc, id
limit 20
```

* And ask it, for an operation `search(@query q: string): Item[]` in the contract:

```odin
items_search :: proc(caps: ^Items_Search_Caps, input: Items_Search_Request) -> []Item {
	return runik.query(&caps.sql, #load("queries/search.sql", string), Item, input.q)
}
```

What a client sends never becomes a part of the SQL. `./generate` writes down what each query does, in `todo/queries.txt`, so that a reviewer does not have to work it out:

```
search.sql    GET /items/search, in items_search
    $1 is input.q
    reads items (all columns)
    goes through all of items
```

### Answer with a page

* With `@page("pages/items.html")` on an operation, its answer goes into a page, written in [Mustache](https://mustache.github.io/mustache.5.html):

```html
<ul>
{{#items}}
<li><a href="/items/{{id}}">{{text}}</a></li>
{{/items}}
{{^items}}
<li>Nothing to do.</li>
{{/items}}
</ul>
```

Every value is escaped. Where that would not be enough, such as in a script, the app does not start and says why.

### Look around

| | |
|---|---|
| [`notes/`](notes) | A small app that uses each word of the framework |
| [`shop/`](shop) | Ten harder queries: joins, sums, a tree of comments, taking from a stock |
| [`arena/`](arena) | Pages, and tables that somebody else made |
| [`hello/`](hello) | An app without a database |

## Performance

[HttpArena](https://github.com/MDA2AV/HttpArena) is a public benchmark for web frameworks. These are its two tasks with a database, run with its own tools next to five of the frameworks on its board. Requests per second, the middle one of five rounds, more is better:

| | 5 to 50 rows of Postgres, as JSON | A page of HTML with 201 rows |
|---|---|---|
| Runik | 67,500 | 40,700 |
| Actix (Rust) | 67,000 | 32,900 |
| Elysia (TypeScript) | 56,100 | 12,300 |
| ASP.NET (C#) | 51,700 | 20,100 |
| Fastify (JavaScript) | 29,400 | |
| Gin (Go) | 26,700 | |

Fastify and Gin do not take part in the second task. In the first one, Runik and Actix are equal: the difference is smaller than the one between two rounds.

It is not ahead everywhere. This is the app in [`notes/`](notes), next to the same app in two other frameworks:

| | Runik | Axum (Rust) | Gin (Go) |
|---|---|---|---|
| Reading a row, 64 clients | 165,800 | 136,000 | 108,600 |
| Adding a row, 64 clients | 29,700 | 32,500 | 29,600 |
| Reading a row, 1 client | 12,600 | 14,400 | 12,600 |
| Adding a row, 1 client | 6,200 | 6,900 | 6,900 |

All of this ran on a laptop, an Apple M5, with two processors for each server. A real server is another matter, and Runik is not on the board of HttpArena yet. So please measure with your own app before you believe any of it.

## What it cannot do yet

* Logins, and rows that belong to a user
* HTTPS. Put a proxy such as Caddy in front
* Calls to other services, background jobs, uploads and WebSockets
* Changing the type of a column by itself. It tells you what does not fit, and you change it
* Middleware, and reading or setting headers in a handler
* Databases other than Postgres. SQLite is next

There may be mistakes in what is here as well. If you find one, or if something on this page is not clear, an issue would help a lot.

## License

This project is licensed under the terms of the [MIT license](LICENSE).
