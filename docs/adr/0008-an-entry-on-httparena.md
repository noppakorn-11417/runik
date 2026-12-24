# 8. An entry on HttpArena

Postponed on 2026-12-24, until after the beta and a release of Odin that has `core:http/server`. Not a task of the plan yet. This proposes to add it. Nothing of this is built. The numbers come from a trial outside this repository.

## Why

This project wants to show that Odin makes a good HTTP server, and wants to stand next to the frameworks of other languages. [HttpArena](https://github.com/MDA2AV/HttpArena) compares 280 of them, in 36 languages, on the same machine and with the same tasks. Odin is not one of them.

A public board also keeps us honest. Somebody else runs it, the code of every entry can be read, and the tasks are not ours.

## Decision

We enter as a framework, in the class `standard`: released versions of everything, no patches, and handlers as a user would write them. In two steps, because the board has two lists that count, and an entry has to do every task of a list.

1. **Databases** (reading rows from Postgres, and a page with rows). This needs [ADR 5](0005-a-handler-is-ordinary-odin.md), both steps of [ADR 6](0006-handlers-can-use-all-of-sql.md), and a release of Odin with `core:http/server` in it.
2. **HTTP/1.1** (ten tasks: short answers, short connections, waiting, JSON, compressed JSON, a steady load, very many connections, TLS). This needs a TLS server in Odin, which does not exist yet.

The framework gets only what ordinary apps need as well. Nothing is there for the benchmark alone.

## What it looks like

What the framework learns for it, in the words of a contract:

| In `contract.tsp` | Means | An ordinary app needs it for |
|---|---|---|
| `sum(...): int64;` or `string` | The answer is text and not JSON | Health checks, small tools |
| `@post sum(@query a: int64, @body add: int64)` | A POST takes something from the address and a value as its body | Most APIs of others |
| `@page("pages/fortunes.html")` | The answer goes into a page of HTML | Pages without a frontend |
| `@body document: unknown` | JSON of any shape | Webhooks of others |
| `@body body: bytes` | The body as it came | Uploads, signed webhooks |
| `@waits` | A handler may wait | Trying again after a moment |

The page of the second task:

```typespec
model Fortune { id: int32; message: string; }
model FortunePage { fortunes: Fortune[]; }

@get @route("/fortunes") @page("pages/fortunes.html") @reads(Fortune)
fortunes(): FortunePage;
```

```odin
fortunes :: proc(caps: ^Fortunes_Caps) -> Fortune_Page {
	found := hetianxia.query(&caps.sql, #load("queries/fortunes.sql", string), Fortune)
	rows := make([dynamic]Fortune, 0, len(found) + 1)
	append(&rows, ..found)
	append(&rows, Fortune{message = "Additional fortune added at request time."})
	slice.sort_by(rows[:], proc(a, b: Fortune) -> bool {return a.message < b.message})
	return {rows[:]}
}
```

```html
<table>
<tr><th>id</th><th>message</th></tr>
{{#fortunes}}
<tr><td>{{id}}</td><td>{{message}}</td></tr>
{{/fortunes}}
</table>
```

The page is written in [Mustache](https://mustache.github.io/mustache.5.html), which has a specification and is known outside of this project. Every value is escaped. A name in the page that the answer does not have keeps the app from opening, and `./check` says so with the line. A story shows the data that the handler gives, and one story line shows the whole page.

Compressed answers need no word: when a client takes gzip and the answer has more than 512 bytes, it gets gzip.

## What a reviewer sees

A page is a file of its own, and so are its rows. A reviewer can skip whether text of a user can break the page, because everything is escaped, and whether a name is spelled right.

## What it gives

The trial passes every check of HttpArena for both lists, 90 of 90. These are its own tasks and tools, but on a Mac, with four cores for the server. So they say something about the order, and nothing about the place on the board. Thousands of requests per second:

| | This | Actix | Elysia | Axum | ASP.NET | Gin | Fastify | FastAPI | Spring Boot |
|---|---|---|---|---|---|---|---|---|---|
| Rows from Postgres | 32.2 | 31.4 | 29.3 | – | 29.6 | 16.4 | 15.0 | 6.8 | 5.0 |
| A page with rows | 19.1 | 17.9 | 7.5 | – | 7.2 | – | – | – | – |
| Short answers | 484 | 377 | 275 | 259 | 149 | 164 | 155 | 44 | 26 |
| Short connections | 365 | 277 | 202 | 182 | 103 | 143 | 102 | 39 | 30 |
| Waiting for 10 ms, 4,096 clients | 248 | 287 | 245 | 136 | 154 | 137 | 186 | 29 | 18 |
| Compressed JSON | 44.6 | 56.9 | 48.7 | 31.9 | 38.0 | 22.7 | 10.6 | 13.4 | 13.6 |
| JSON over TLS | 75 | 139 | – | 110 | – | 59 | 50 | – | – |

The first row was measured again on the evening of that day, with the trial of step 2 of [ADR 6](0006-handlers-can-use-all-of-sql.md) and [a faster way to read and write JSON](0013-json-goes-sixteen-bytes-at-a-time.md#what-is-built-already), on a quieter machine: 59.6 against 48.3 for Actix, the middle one of five rounds.

TLS is the weak spot. It takes twice the processor time of Actix. Of a steady load of 50,000 requests a second with 10 KB each, the trial answered 92% and Actix 96%.

And the memory of the server during that, in MB:

| | This | Actix | Elysia | Axum | ASP.NET | Gin | Fastify | FastAPI | Spring Boot |
|---|---|---|---|---|---|---|---|---|---|
| Rows from Postgres | 40 | 66 | 86 | – | 227 | 44 | 262 | 403 | 722 |
| Short answers | 44 | 35 | 90 | 21 | 134 | 58 | 253 | 376 | 597 |
| Waiting, 4,096 clients | 92 | 198 | 133 | 140 | 468 | 199 | 482 | 427 | 544 |

100,000 open connections took 901 MB, 9 KB each. Gin takes 11.5 KB for one, and Axum 22.

A run was 3 seconds long, twice. That is hard on ASP.NET and Spring Boot, which need longer to get up to speed.

## What it costs

- **About 800 lines** in the framework: 230 for pages, 560 for JSON of any shape and raw bodies. TLS would be 40 more, after Odin has its part.
- **Somebody has to look after the entry.** The board gets new tasks, and an entry that does not do them loses points.
- **The repository has to be public.** The rules ask for a framework that anybody can use.

## What has to happen in Odin first

| | State on 2026-12-24 |
|---|---|
| New connections do not wait behind long work ([8961](https://github.com/odin-lang/Odin/pull/8961)) | Ours, merged |
| Many timers at once do not hold up answers ([8962](https://github.com/odin-lang/Odin/pull/8962)) | Ours, merged |
| `core:http/server` is part of a release | Not yet. It was merged after `dev-2026-12` |
| TLS for `core:nbio` ([8947](https://github.com/odin-lang/Odin/pull/8947)) and OpenSSL ([8948](https://github.com/odin-lang/Odin/pull/8948)) | Open, by somebody else |
| The side of the server in OpenSSL, and TLS in `core:http/server` | Nobody has written it. The trial has both, about 440 lines, that we could offer |

## What can go wrong, and what catches it

| What can go wrong | What catches it |
|---|---|
| The entry breaks a rule | HttpArena has a program that checks every entry. We run it before we send anything. The trial passes it |
| A handler is written for the benchmark and not the way a user would | The app of the entry is in this repository, with contract, stories and `./check` like every other. Whoever reviews it asks one question: would I write it like this? |
| We are slower on the real machine, with 64 cores, than here | We see it on the board. Nothing here has run on more than four cores. Before we send it, we rent such a machine for an hour |
| A page shows text of a user as HTML | Every value is escaped, and there is no way to switch that off in the first version. A story has `<script>` in a message |
| JSON of any shape eats the memory | The limits of a request hold: 16 MB, and 128 levels |

## What else there was

- **Enter with `core:http/server` alone.** It is the fastest thing here: 589,000 short answers per second, and it could go in today. It would show Odin, but not this project. Nothing stops somebody else from doing it.
- **Enter in the class `tuned`.** It allows the newest Odin that is not released yet, and what we need for the first list is in it already. So we would not have to wait for a release. But the board only shows `standard` until somebody asks for more. Worth doing if the release takes long.
- **Wait until both lists are done.** One entry instead of two steps. But then we wait for work of others that has no date.
- **A language for pages of our own, or Odin inside of HTML.** Both could check more. The plan rules out a small language of our own, and Mustache is enough for lists and conditions.
- **Not to enter.** The numbers above would do for a README. But everybody has such a table.

## What the owner has to decide

- May the repository become public? Without that there is no entry. It would also give `main` real protection for free ([ADR 10](0010-nothing-gets-into-main-that-check-does-not-like.md)).
- May we offer Odin the missing side of TLS, once 8947 and 8948 are in?

## Before this is picked up again

- The numbers above are with [ADR 7](0007-the-sandbox-clears-only-what-was-used.md), which is postponed as well. Without it, short answers would be about a fifth slower. Requests that ask Postgres hardly notice it.
- What ordinary apps use has to be told apart from what is only there for the benchmark. For `@waits` we know no ordinary app yet.
