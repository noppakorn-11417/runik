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

**Documentation**: this page, [how to write handlers](AGENTS.md), and [what is guaranteed](SPEC.md)

**Source code**: [github.com/noppakorn-11417/runik](https://github.com/noppakorn-11417/runik)

---

Runik is a web framework for building APIs with [Odin](https://odin-lang.org), based on a contract in [TypeSpec](https://typespec.io).

It is young. There is no release yet, nobody runs it in production, and things still change from one week to the next. If you like to try something early, this is what it tries to do well:

* **Contract first**: one file says what your API takes, what it answers, and which tables each operation may touch. The Odin types and the OpenAPI document come from it.
* **Mistakes show early**: a handler that touches a table it has no right to, or fails in a way that the contract does not mention, does not compile.
* **Tests that anybody can read**: a story is a list of requests and answers. One command runs them all. It also makes your code wrong on purpose, in one place at a time, and names the mistakes that your stories would miss.
* **Your own SQL**: all that Postgres or SQLite can do, each query in a file. The database lets an operation do what its contract says, and no more.
* **A crash stays small**: handlers run in a WebAssembly sandbox. One that crashes or never ends fails its own request, and the others go on.

## Requirements

Runik is a thin layer on the work of others:

* [Odin](https://odin-lang.org), with the HTTP server of its core library. Runik has a copy of that server, which speaks HTTPS too, until Odin's does
* [TypeSpec](https://typespec.io), for the contract
* [wasmtime](https://wasmtime.dev), for the sandbox
* [Postgres](https://www.postgresql.org) and its library libpq, or [SQLite](https://sqlite.org), for the data. An app with SQL of its own needs version 17 or 18 of Postgres
* [brotli](https://github.com/google/brotli) and [libdeflate](https://github.com/ebiggers/libdeflate), for answers that go out compressed
* [OpenSSL 3](https://www.openssl.org), only for an app that answers HTTPS itself

It is tested on macOS with Apple silicon and on Debian 13. You also need Node 22 or newer, to turn a contract into Odin, and Docker, for a Postgres to try things with. An app on SQLite does without Docker.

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

The first time this starts Postgres in Docker. The table is made for you. With `@database("sqlite")` in the contract there is nothing to start, and the rows are in `data/todo.db`.

Unless it is told otherwise, an app answers only on 127.0.0.1, so nothing else can reach it. `build/todo_release serve --address 0.0.0.0` opens it to other machines, as a container needs. The framework has no login yet: it does not ask who sends a request. Whoever opens an app to a network puts something in front of it that asks who is there. `serve --https 8443 --certificate cert.pem --key key.pem` answers HTTPS there as well, next to plain HTTP, and takes over a renewed certificate without a restart. It needs OpenSSL 3 on the machine (`brew install openssl@3`, or `apt install libssl3`).

`build/todo_release serve --compress` sends answers and the files of `web/` as brotli or gzip to a browser that takes them: a list of a few KB of JSON goes out at a fifth of its size. It is off unless you ask for it. When an answer holds a secret, such as a token, next to something that the client sent, somebody who can make the browser send requests and sees how long the answers are can find the secret a letter at a time, over HTTPS too ([BREACH](https://www.breachattack.com)). Leave it off for such an app.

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

### Files for the browser

* What is in `todo/web/` goes to a browser as it is. `todo/web/index.html` answers `GET /`, `todo/web/app.js` answers `GET /app.js`.
* The files are inside the program, so there is still one file to deploy. A browser that has a file already gets 304 Not Modified.
* A file with the path of an operation keeps the app from starting, and it says which two are in each other's way. [`hello/web/index.html`](hello/web/index.html) is a page that calls its operation by hand.

### Write to the log, and take a chance

A handler uses `core:log` and `core:math/rand` as any Odin code does:

```odin
log.infof("item %d is done", i64(item.id))
winner := rand.choice(names)
```

The terminal gets a line for each request, and the lines that its handler wrote come first, with the same id:

```
2026-12-24T09:00:02.000Z 4k2-a3 POST /items/:id/done 200 info todo/todo.odin:12: item 1 is done
2026-12-24T09:00:02.000Z 4k2-a3 POST /items/:id/done 200 1.4ms
```

`serve --quiet` leaves out the line for each request, and keeps the rest. An answer of 500 has the id in the header `X-Request-Id`, so that whoever sees it can tell you which request it was.

The random numbers of a request come from the machine, and nobody outside can work them out. In a story they come from the line, so that it gets the same ones every time. They are no secret, though: a record has what they come from.

`./generate` also writes `todo/memory.txt`, which says how much memory a request of each operation takes in your stories. When a change makes one take more, `./check` tells you, and the reviewer sees it.

### More than rows

* **Any JSON**: `unknown` in the contract is a `runik.Json` in the handler, as deep as it comes.
* **Bytes**: an operation can take and answer them, as in `op mirror(@body picture: bytes): bytes;`.
* **One value**: an operation that answers with a number, a text, a bool or a time sends just that, as plain text.
* **Waiting**: with `@waits` in the contract a handler may say `runik.wait(&caps.wait, 250 * runik.MILLISECOND)`. No thread waits with it, so thousands of requests can wait at the same time.
* **Rows that come with the app**: a model with `@data("languages")` has its rows in `data/languages.json`. Operations read them like a table, and an app with nothing else needs no database.

### Change it while it runs

```console
$ ./dev todo
runik: takes over what is saved in todo
http://127.0.0.1:8080
```

* A handler, a query, a page or a file of `web/` that you save is there at once. A change of the contract builds a new program, which takes over the port.
* Requests that are being answered end with the old handlers, and none is lost. The rows stay: `./dev` uses the database of `./serve`.
* When what you saved does not compile, or the database does not take a query, the app answers as before, and the terminal says what is wrong and where.
* `./release` builds nothing of this into the program.

### Look around

| | |
|---|---|
| [`notes/`](notes) | A small app that uses each word of the framework |
| [`shop/`](shop) | Eleven harder queries: joins, sums, a tree of comments, prices and a stock |
| [`arena/`](arena) | The tasks of [HttpArena](https://http-arena.com): pages, any JSON, bytes, waiting, and tables that somebody else made |
| [`hello/`](hello) | An app without a database, with rows that come with it, and a page in `web/` that calls it |

## What it cannot do yet

* Logins, and rows that belong to a user
* HTTP/2 and HTTP/3. A proxy such as Caddy in front of the app speaks both
* Calls to other services, background jobs, forms with files in them and WebSockets
* Changing the type of a column by itself. It tells you what does not fit, and you change it
* Middleware, and reading or setting headers in a handler

There may be mistakes in what is here as well. If you find one, or if something on this page is not clear, an issue would help a lot.

## License

This project is licensed under the terms of the [MIT license](LICENSE).
