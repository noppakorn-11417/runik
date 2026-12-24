# 5. A handler is ordinary Odin

Proposed on 2026-12-24. Task 4.9 of the plan. Nothing of this is built yet. The numbers come from a trial outside this repository. [ADR 6](0006-handlers-can-use-all-of-sql.md) uses the same handlers. Every topic of Odin's own demo and every package of `core` that a web server could use are in [a list of their own](0005-what-of-odin-is-used.md), each with what it is used for, or why not.

## Why

The framework itself uses a lot of what Odin is good at. What an operation may do is a `bit_set`, a failure is a `union`, and all memory of a request goes away at once. The handlers show little of it, and they are what people write and review.

- When something is missing, a handler needs four lines to say so, because `read` only answers with a `bool`.
- The id of a note and the id of an order have the same type. Mix them up, and it compiles.
- The lint forbids `defer`, `bit_set`, `map` and others. That comes from the time before the sandbox.
- What `core:http/server` can do beyond JSON, such as sending files, cannot be used at all.

## Decision

There are two rounds. The first changes what a handler looks like, and comes before ADR 6. The second is inside the framework and the HTTP server.

Everything has to earn its place: a reviewer reads less, the compiler finds more, or it is measured to be faster.

### Round 1: what a handler shows

| | Gives |
|---|---|
| `read` takes the failure, and `or_return` does the rest | Four lines become one |
| Every table has its own type of id | The compiler finds an id of the wrong table |
| A `switch` over an enum of the contract has to name every value | A new state in the contract stops at every place that forgot it |
| A new word `exists`, whose result has to be used | A check that somebody forgot to act on does not compile |
| A unit can be a type of its own: `scalar Money extends int64;` | Adding a count to a price does not compile |
| `defer`, `bit_set`, `bit_field`, `#soa`, `#simd`, and `map` for looking things up are allowed | One reason less to write something clumsy |

### Round 2: inside the framework and the HTTP server

| | Gives |
|---|---|
| `core:log` works everywhere, and each line says which request it belongs to | Warnings of the HTTP server, which vanish today, come out |
| `core:math/rand` works in a handler, and a story gets the same numbers every time | Handlers that need chance can be shown in a story |
| An app can add plain handlers of `core:http/server` | Files, cookies and long answers, without a change of the framework |
| The folder `web` is inside the program, and a browser that has a page gets 304 | One file to deploy |
| `./dev` takes over a changed handler while the app runs | The new answer half a second after saving |
| `./check` says when an operation needs more memory than before | The reviewer sees it |

## What it looks like

In `contract.tsp` the id of a note is now `Note.id`, and not `Id`. Nothing else changes in it:

```typespec
@patch
@reads(Note)
@updates(Note)
rename(@path id: Note.id, @minLength(1) @maxLength(80) title: string): Note | NotFound | TitleTaken;
```

These are the handlers of `notes`. `notes_read` had five lines, and `notes_rename` fourteen:

```odin
notes_read :: proc(caps: ^Notes_Read_Caps, input: Notes_Read_Request) -> (Note, Notes_Read_Error) {
	return hetianxia.read(&caps.notes, input.id, Not_Found{"no such note"})
}

notes_create :: proc(caps: ^Notes_Create_Caps, input: Notes_Create_Request) -> Note {
	return hetianxia.create(&caps.notes, Note{title = input.title, body = input.body.? or_else ""})
}

notes_rename :: proc(caps: ^Notes_Rename_Caps, input: Notes_Rename_Request) -> (note: Note, err: Notes_Rename_Error) {
	note = hetianxia.read(&caps.notes, input.id, Not_Found{"no such note"}) or_return
	for other in hetianxia.find(&caps.notes, "title", input.title) {
		if other.id != note.id {
			return {}, Title_Taken{"another note has this title"}
		}
	}
	note.title = input.title
	hetianxia.update(&caps.notes, note)
	return
}

notes_delete :: proc(caps: ^Notes_Delete_Caps, input: Notes_Delete_Request) {
	hetianxia.drop(&caps.notes, input.id)
}
```

`notes_list` stays as it is in this step. ADR 6 makes one query of its loop.

Where a missing row is no failure, `note, found := hetianxia.read(&caps.notes, id)` works as before. The stories do not change, not one answer in them.

What the compiler says now, where it said nothing before:

```
shop/shop.odin(34:34) Error: Cannot assign value 'input.id' of type 'Order_Id' to 'Stock_Id' in a procedure argument
	_ = hetianxia.read(&caps.stock, input.id, Not_Found{"no such item"}) or_return

shop/shop.odin(34:2) Unhandled switch case: sent

shop/shop.odin(18:2) Error: 'hetianxia.exists' requires that its results must be handled
```

### A handler of `core:http/server`

A file or an answer that never ends does not fit in a contract of JSON. For these an app can have plain handlers of `core`. The contract names them:

```typespec
/** What people have uploaded. */
@outside @get @route("/files/{*path}")
files(@path path: string): bytes;
```

```odin
files :: proc(ctx: ^http.Ctx) {
	http.respond_dir(ctx, "public", http.route_suffix(ctx))
}
```

Such a handler runs outside the sandbox, and no story shows what it does. So its file is in the folder `outside` of the app, the word `@outside` stands in the diff of the contract, and `./accept` shows every change of that folder to a human. The app names each one when it starts. It cannot take a request that belongs to an operation of the contract: then the app does not open.

### Trying a change while the app runs

`./dev` starts the app and watches its files. When a handler or a query is saved, it builds the module of the sandbox, 0.45 seconds, and puts it in the place of the old one between two requests. A request that is being answered ends with the old handler. When the new code does not compile, the old one keeps answering and the terminal shows the error with its line. When the contract changes, `./dev` builds the whole program and hands the open port over to it. In the trial 4 clients asked all the time while handlers changed ten times: 3,050 requests, 3,050 answers. The program that `./release` builds has nothing of this in it.

## What a reviewer sees

Less, and nothing new to learn: `or_return` is the only word that has not been in a handler before. These things a reviewer can skip, because they do not compile any more:

- whether an id belongs to the table it is used for
- whether a failure is one that the contract has
- whether a state was forgotten
- whether the result of a check was used

There are fewer places where a handler of `notes` can be wrong: 26 and not 28, counted as in [ADR 4](0004-stories-are-tried-on-wrong-handlers.md). The plan wants 24. 18 of the 26 are in the loop of `notes_list`, which goes through the notes page by page and looks for a word. Odin cannot help there, but SQL can: with the query of ADR 6 there are 23, and only 8 of them are in Odin.

## What the lint still forbids

The sandbox takes care of most harm. What is left has one of three reasons.

| Forbidden | Why |
|---|---|
| Walking through a `map` | The order is another one each time, and yet another in the sandbox. Looking something up in it is fine |
| `matrix` | On ARM the processor rounds once where the sandbox rounds twice: one gives `-0`, the other `0` |
| `time.now`, `core:os`, `core:time/timezone` and other packages that are not in `vocabulary.txt` | They compile in the sandbox and quietly give something else: 1970, nothing, always UTC |
| Global variables, `when`, build tags, `transmute`, `size_of` | The program and the sandbox would do different things |
| Pointers other than `caps`, `foreign`, attributes, `#no_bounds_check` | Every story also runs natively, and there they can do harm |
| `context` | What an operation may touch has to stand in `caps`, where a reviewer looks |
| `#partial switch`, `using` | New: they would hide what the compiler is there to say. The lint of today lets `using x := ...` through |

## What can go wrong, and what catches it

| What can go wrong | What catches it |
|---|---|
| Somebody turns one kind of id into another: `Note_Id(input.id)` | It is in the diff, in plain sight. Today nothing would be |
| A number that looks random is used as a secret | `core:math/rand` is made from the time and the request, so anybody can work it out. Secrets are task 2.7, and `core:crypto` stays out of `vocabulary.txt` |
| A handler outside the sandbox crashes, or answers something wrong | Nothing of ours. That is why it stands in the contract, and why a human accepts every change |
| A story passes although the native program and the sandbox differ | `./check` runs both, with the same story. In the trial that is how `matrix` was found |
| One of the new checks stops working and nobody notices | `./gate/run` gets three more patches: an id of the wrong table, a forgotten state, and a result that nobody used |

## What will be measured

| | Before | After |
|---|---|---|
| Places where a handler of `notes` can be wrong | 28 | 26, and 23 after the first step of ADR 6 |
| Warnings of the HTTP server when it runs out of files, in 1.5 seconds | 0 | 167 |
| Time from saving a handler to the new answer | stop, build and start again | 0.5 s, at worst 0.6. After a change of the contract 2 to 4 s |
| Writing one line to the log | – | 1.1 µs |
| The first random number of a request | – | 0.3 µs |

Odin has no garbage collector, and a handler gives its memory back in one step. That shows in the slowest requests. This is the slowest of 1,000, in milliseconds, from the trial of [ADR 8](0008-an-entry-on-httparena.md) on four cores:

| | This | Gin | Fastify | Spring Boot |
|---|---|---|---|---|
| Short connections, 512 clients | 9 | 21 | 121 | 527 |
| Compressed JSON, 512 clients | 43 | 90 | 813 | 1,230 |
| Rows from Postgres, 512 clients | 53 | 62 | 317 | 1,079 |
| Waiting for 10 ms, 4,096 clients | 91 | 105 | 266 | 5,000 or more |

Actix is written in Rust, has no garbage collector either, and needs 10, 45, 67 and 31.

## What else there was

- **`read` without a failure to give**, where the framework finds the 404 of the contract by itself. One word less. But an operation can have two of them, and the reader no longer sees which one it is and what it says.
- **An id as a struct, `Id(Note)`.** The compiler would find the same mistakes. But then `after = 0` and comparing two ids need words of their own, and JSON as well.
- **Handlers that set `context.logger` or `context.allocator` themselves.** That is ordinary Odin too. But then what an operation can do is no longer all in `caps`.
- **Nothing outside the sandbox.** Safest. But sooner or later every app sends a file, and then it would have to go around the framework.

## A rule of the plan that should change

The plan wants 24 places or less when this task is done. That should be counted after the first step of ADR 6. To get there before, we would have to write the loop of `notes_list` in another way now, and throw it away one step later.

## Questions of the plan

- **What do the handlers of `notes` look like?** See above.
- **Which rules of the lint are still needed?** See the table above. Each one was tried in both worlds.
- **How does a reviewer see a handler of `core` that has no contract and no story?** It has a line in the contract, a folder of its own, and a human accepts every change of it.
- **Which of our code does what `core` does?** Reading JSON (308 lines) has to stay. `core` reads `"3"` as a number and `null` as 0, and it ignores fields that nobody knows. Writing JSON (103) stays, because `core` writes Thai vowels as `\u0e49`. Reading times (65) stays until `core` reads more than two digits of a second. The router (30) stays, because stories need one without a server. Four small parts can go: 41 lines of splitting a query, comparing files, and a hash.
- **If only three things may show that Odin suits an HTTP server?** These three.

What an operation may do is part of its type. `update` with `{.Read}` does not compile:

```odin
Right :: enum {Read, Update}
Cap :: struct($Row: typeid, $Allowed: bit_set[Right]) {rows: ^[dynamic]Row}
read :: proc(c: Cap($R, $A), i: int) -> R where (.Read in A) {return c.rows[i]}
update :: proc(c: Cap($R, $A), i: int, r: R) where (.Update in A) {c.rows[i] = r}
```

Every way to fail is a type with its status, and `or_return` passes it on:

```odin
Failure :: struct($Status: int) {message: string}
Not_Found :: distinct Failure(404)
Not_Open :: distinct Failure(409)
Pay_Error :: union {Not_Found, Not_Open}
pay :: proc(id: int) -> (err: Pay_Error) {
	state := state_of(id) or_return
	if state != "open" {return Not_Open{"this order is not open"}}
	return nil
}
```

All memory of a request goes at once. There is no garbage collector, and a handler frees nothing:

```odin
arena: runtime.Arena
context.allocator = runtime.arena_allocator(&arena)
for request in requests {
	answer(handle(request))
	runtime.arena_free_all(&arena)
}
```
