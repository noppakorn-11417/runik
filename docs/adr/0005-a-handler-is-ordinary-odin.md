# 5. A handler is ordinary Odin

Accepted on 2026-12-24. Task 4.9 of the plan. Round 1 is built. Nothing of round 2 is, and its numbers come from a trial outside this repository. [ADR 6](0006-handlers-can-use-all-of-sql.md) uses the same handlers. Every topic of Odin's own demo and every package of `core` that a web server could use are in [a list of their own](0005-what-of-odin-is-used.md), each with what it is used for, or why not.

## Why

The framework itself uses a lot of what Odin is good at. What an operation may do is a `bit_set`, a failure is a `union`, and all memory of a request goes away at once. The handlers show little of it, and they are what people write and review.

- When something is missing, a handler needs four lines to say so, because `read` only answers with a `bool`.
- When a client leaves something out, the handler picks the value. A page has 50 notes because one line of Odin says so. The contract only says it in a comment, where nothing can check it.
- The id of a note and the id of an order have the same type. Mix them up, and it compiles.
- The lint forbids `defer`, `bit_set`, `map` and others. That comes from the time before the sandbox.
- A handler cannot write a line to the log, and it has no random numbers.

## Decision

There are two rounds. The first changes what a handler looks like. The second is inside the framework and the HTTP server.

Everything has to earn its place: a reviewer reads less, the compiler finds more, or it is measured to be faster.

### Round 1: what a handler shows

| | Gives |
|---|---|
| `read` takes the failure, and `or_return` does the rest | Four lines become one |
| A default stands in the contract: `limit?: int32 = 50` | The handler gets a plain value and has less to get wrong. Clients see it in `openapi.json`, and a change of it shows |
| Every table has its own type of id | The compiler finds an id of the wrong table |
| A `switch` over an enum has to name every value, without `#partial` and without `case:` for the rest | A new state in the contract stops at every place that forgot it |
| One word asks whether a row is there: `exists`. Its result has to be used | A check that somebody forgot to act on does not compile |
| A unit can be a type of its own: `scalar Money extends int64;` | Adding a count to a price does not compile |
| `defer`, `bit_set`, `bit_field`, `#soa`, `#simd`, and `map` for looking things up are allowed | One reason less to write something clumsy |

### Round 2: inside the framework and the HTTP server

| | Gives |
|---|---|
| `core:log` works everywhere, and each line says which request it belongs to | Warnings of the HTTP server, which vanish today, come out |
| `core:math/rand` works in a handler. In production it starts from chance of the machine, in a story from a fixed value | Nobody outside can guess a number, and a story gets the same ones every time |
| The folder `web` is inside the program, and a browser that has a page gets 304 | One file to deploy |
| `./dev` takes over a changed handler while the app runs | The new answer half a second after saving |
| `./check` says when an operation needs more memory than before | The reviewer sees it |

## What it looks like

Two things change in `contract.tsp`. The id of a note is now `Note.id`, and not `Id`. And what happens when a client leaves something out stands there, and no longer in a comment and in the handler:

```typespec
@get
@reads(Note)
list(@query q?: string = "", @query after?: Note.id, @query @minValue(1) @maxValue(100) limit?: int32 = 50): Note[];

@post
@creates(Note)
create(@minLength(1) @maxLength(80) title: string, body?: string = ""): Note;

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
	return hetianxia.create(&caps.notes, Note{title = input.title, body = input.body})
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

`notes_list` keeps its loop in this step, and only gets `limit` and `q` as plain values. ADR 6 makes one query of it.

Where a missing row is no failure, `note, found := hetianxia.read(&caps.notes, id)` works as before. When a handler only has to know that a row is there, it says so, in the same two forms, and the lint refuses a `read` whose row nobody uses:

```odin
hetianxia.exists(&caps.notes, input.id, Not_Found{"no such note"}) or_return
```

Where a handler has to know that a client left something out, the field has no default and stays a `Maybe`. Not one line of the stories had to change.

What `./check` says now, where it said nothing before. The compiler finds all three:

```
notes/notes.odin:46: the type of this id is Id, and it has to be Note_Id: the id of one table does not fit another
notes/notes.odin:50: this switch forgets same, letters_only
notes/notes.odin:34: nobody looks at what hetianxia.exists says: put `or_return` after it, or ask with it in an `if`
```

A few things are narrower than they sound, because a promise that the framework cannot keep is worse than none:

- A default is a number, `true` or `false`, a word of an enum, or a text without quotes, backslashes and line breaks. It can only stand where a client sends something, not in a row or an answer.
- `Id` alone is only for the field `id` of a table. Everywhere else the contract says whose id it is, or `./generate` refuses it.
- A `scalar` of your own is a number or a text. Its limits stand at each field that uses it.
- A `map` stays in the procedure that has it. The lint knows no types, so it could not follow one that goes somewhere else.
- `#simd` is allowed, but there is no use for it yet. A single number only comes out with `core:simd`, which is not in `vocabulary.txt`.

### Chance

A handler uses `core:math/rand` like any other Odin code. Before each request the framework gives it a seed of 32 bytes:

| Where | The seed comes from |
|---|---|
| A running app | The machine, a new one for every request. The generator is ChaCha8, so a number says nothing about the next one |
| A handler that starts again, because it waited for an answer | The same seed as before, so it gets the same numbers |
| A story | The line itself, its time and its request. So it is the same every time, also when somebody adds a line above it |
| `replay` | The journal, which has the seed of every request that asked for a number |

### Trying a change while the app runs

`./dev` starts the app and watches its files. When a handler or a query is saved, it builds the module of the sandbox, 0.45 seconds, and puts it in the place of the old one between two requests. A request that is being answered ends with the old handler. When the new code does not compile, the old one keeps answering and the terminal shows the error with its line. When the contract changes, `./dev` builds the whole program and hands the open port over to it. In the trial 4 clients asked all the time while handlers changed ten times: 3,050 requests, 3,050 answers. The program that `./release` builds has nothing of this in it.

## What a reviewer sees

Less, and nothing new to learn: `or_return` is the only word that has not been in a handler before. These things a reviewer can skip, because they do not compile any more:

- whether an id belongs to the table it is used for
- whether a failure is one that the contract has
- whether a state was forgotten
- whether the result of a check was used

There are fewer places where a handler of `notes` can be wrong, as `./check` counts them since [ADR 4](0004-stories-are-tried-on-wrong-handlers.md). A failure that is asked for and then ignored, because `or_return` is missing, is a new kind of mistake and counts as well. The plan wants 24 or less:

| | Places | The stories notice |
|---|---|---|
| Before | 28 | 26 |
| Now | 21 | 19 |

No request can show the two that are left, and `notes/uncaught.txt` says why. 15 of the 21 are in the loop of `notes_list`, which goes through the notes page by page and looks for a word. Odin cannot help there, but SQL can.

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
| `#partial switch`, `case:` in a switch over an enum, `using` | New: they would hide what the compiler is there to say |
| A `read` whose row nobody uses, and an answer of `exists` that goes to `_` | New: `exists` says what is meant, and somebody has to act on it |

## What can go wrong, and what catches it

| What can go wrong | What catches it |
|---|---|
| Somebody turns one kind of id into another: `Note_Id(input.id)` | It is in the diff, in plain sight. Today nothing would be |
| A default breaks its own limits: `@maxValue(100) limit?: int32 = 500` | `./generate` refuses it, with the line |
| A default changes, and old clients get another answer | It is a change of the contract, so a human has to accept it. Task 4.4 will say in a sentence what it does. A journal and a story have the value that was used, so they still give the same |
| Somebody outside works out a random number | The seed comes from the machine. A test takes 1,000 numbers of a running app and must not find them again from the time and the request |
| A random number is used as a password or a token | It cannot be guessed, but it stands in the journal like everything else. Secrets are task 2.7, and `core:crypto` stays out of `vocabulary.txt` |
| A story passes although the native program and the sandbox differ | `./check` runs both, with the same story. In the trial that is how `matrix` was found |
| One of the new checks stops working and nobody notices | `./gate/run` has three more patches: an id that is not one of the table, a forgotten value, and an answer that nobody used. And `tools/lint/refused` has a line for everything that the lint refuses, with what it has to say there |

## What will be measured

| | Before | After |
|---|---|---|
| Places where a handler of `notes` can be wrong | 28 | 21, measured |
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
- **Defaults in the handler, with `or_else`, as today.** Nothing to add to the framework. But the same value then stands in a comment and in the code, and nobody notices when the two differ.
- **An id as a struct, `Id(Note)`.** The compiler would find the same mistakes. But then `after = 0` and comparing two ids need words of their own, and JSON as well.
- **Handlers that set `context.logger` or `context.allocator` themselves.** That is ordinary Odin too. But then what an operation can do is no longer all in `caps`.
- **Plain handlers of `core:http/server` next to the others**, for files and long answers. The first version of this proposal had them, and the trial shows that they work. But they run outside the sandbox, one that crashes takes the app with it, and no story shows what they do. When an app has to send files, a handler in the sandbox looks at the rights and answers with the name of a file. The framework checks that the file is in a folder that the contract allows, and sends it. Then a story can show which file it is.

## Questions of the plan

- **What do the handlers of `notes` look like?** See above.
- **Which rules of the lint are still needed?** See the table above. Each one was tried in both worlds.
- **How does a reviewer see a handler of `core` that has no contract and no story?** There are none. All code of an app runs in the sandbox.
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
