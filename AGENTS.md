# Adding a feature

The contract comes first. `notes/contract.tsp` says what every operation takes, what it answers and which tables it may touch, and a human has agreed to it. `notes/contract.gen.odin` says the same in Odin. You write the handlers, and the stories that show what they do.

1. Run `./check`. For every operation without a handler it gives the first line to write.
2. Write each handler in an `.odin` file in `notes/`, an existing one or a new one that starts with `package notes`.
3. Show it in a story in `notes/stories/`, an existing one or a new one.
4. Run `./check` again and fix everything that says `FAILED`. Each problem comes with a file and a line. `./check --json` gives the same as JSON.

You are done when the only step left says `WAITS` (exit code 2; 0 means nothing changed, 1 means something `FAILED`). That one waits for a human to run `./accept`.

| Step | What it checks |
|---|---|
| `lint` | handlers use only what is allowed below |
| `contract` | the generated files are what `contract.tsp` says |
| `compile` | every operation has a handler that fits the contract |
| `test` | the framework itself, nothing of yours. It may say that Postgres is not there |
| `stories` | every story gets its answers from the database of the app, natively and in the sandbox, and nothing reads or writes outside its memory. When it says that there is no database, run `./serve` once |
| `caught` | the stories would notice a mistake: it makes your handlers wrong in one place at a time, and with each mistake some story has to get another answer |
| `accepted` | which contracts and stories a human has not accepted yet |

Change nothing but handlers, stories and `uncaught.txt`. Leave `contract.tsp`, `contract.gen.odin`, `openapi.json`, `accepted.txt`, `vocabulary.txt` and `hetianxia/` alone, and do not run `./accept` or `./generate`. If the work needs a right, a field, a table or a failure that the contract does not have, stop and propose the change to `contract.tsp` as a diff.

If `.odin/` is missing, run `./setup` once.

## Handlers

```odin
package notes

import "../hetianxia"

notes_rename :: proc(caps: ^Notes_Rename_Caps, input: Notes_Rename_Request) -> (note: Note, err: Notes_Rename_Error) {
	note = hetianxia.read(&caps.notes, input.id, Not_Found{"no such note"}) or_return
	note.title = input.title
	hetianxia.update(&caps.notes, note)
	return
}
```

`caps` is everything the operation may do, and `input` everything the client sent. There is no other way to reach data, the time or another service.

| Word | Meaning |
|---|---|
| `hetianxia.read(&caps.notes, id, Not_Found{"no such note"}) -> (Note, failure)` | one row. When it is not there, `or_return` answers with the failure |
| `hetianxia.read(&caps.notes, id) -> (Note, bool)` | one row, and whether it is there, for when a missing one is no failure |
| `hetianxia.exists(&caps.notes, id, Not_Found{"no such note"}) or_return` | for when you do not need the row itself. Without a failure it answers with a `bool` |
| `hetianxia.find(&caps.notes, "title", "milk") -> []Note` | the rows whose field equals a value of the same type: `i64(5)` for an `i64`, `Order_State.paid` for an enum, `true` for a `Maybe(bool)` |
| `hetianxia.find(&caps.notes) -> []Note` | every row |
| `..., newest = true, after = id, limit = 20)` | works with both kinds of `find`. Rows come in id order, or newest first. A page continues after the last row of the page before, in the same order; `after = 0` starts at the beginning. `limit` is an `int`: `limit = int(input.limit)` |
| `hetianxia.create(&caps.notes, Note{title = "milk"}) -> Note` | adds a row and returns it with its new id |
| `hetianxia.update(&caps.notes, note)` | replaces the row with the same id, which has to be there |
| `hetianxia.drop(&caps.notes, id)` | removes a row. One that is not there is fine |
| `caps.now` | the time of this request, a `hetianxia.Time`: microseconds, so `caps.now - note.created > 24 * 60 * 60 * 1_000_000` is "more than a day ago" |

- `find`, `read` and `create` give copies. Changing one changes nothing until you `update` it.
- An operation sees what it wrote itself. Others see it when the operation has succeeded.
- A handler can start again from its first line while the database looks for an answer. The time, the input and every answer are the same then, so it always comes to the same place, and nothing it did counts twice.
- When the contract says that a field is `@unique`, the framework answers with its failure if the value is there already, such as `Title_Taken`. Do not look for the value yourself.
- Fail only with the types in the `_Error` of the operation: `return {}, Not_Found{"no such note"}`. The text is for people. Failing undoes everything the operation wrote. Succeed with `return note, nil`, or give the results names, as above, and write `return`.
- Every table has its own type of id. The id of an order does not fit where the id of a note belongs, and turning one into the other, as in `Note_Id(order.id)`, is a mistake.
- The framework has checked the input against the contract before your handler runs: types, lengths, limits, missing and unknown fields. Do not check them again.
- An operation that takes nothing has only `caps`.
- A field with a default in the contract is always there. A `Maybe(T)` may be missing. Read it with `input.after.? or_else 0`, or `if after, given := input.after.?; given { ... }`. Set it to a plain value, and empty it with `nil`.
- Do not walk through a table that can grow if you can find by a field or take a page with `limit`. Finding by a field is fast when the contract has an `@index` or `@unique` for it. `find` only knows "equal", so a range or another order does need a walk through `find(&caps.notes)`.
- To delete rows that belong to another row, find them and drop them one by one, in the same handler.
- A request may use 16 MB of memory and 200 million instructions, read 16 MB from the tables, and use the words above 1,000 times. A handler that needs more, crashes or never ends fails its own request with a 500. Do not count on that: it is a bug to fix.

## Stories

A story is a file `notes/stories/<name>.tsv` that starts from an empty app. Each line is one request and what has to come back, in seven columns with one tab between them:

```
time	caller	operation	input	status	response	writes
2026-12-23T09:00:00Z	-	POST /notes	{"title":"eggs"}	200	{"id":1,"title":"eggs","body":""}	[["put","notes",{"id":1,"title":"eggs","body":""}]]
2026-12-23T09:00:01Z	-	GET /notes/:id	{"id":9}	404	{"error":"not_found","message":"no such note"}	-
2026-12-23T09:00:02Z	-	DELETE /notes/:id	{"id":1}	204	-	[["drop","notes",1]]
```

- The first line above only names the columns. It is not part of a story.
- `time` is what `caps.now` will be, and a time in the JSON is written the same way. The lines run in the order of the file. `caller` is always `-` for now.
- `operation` is the pattern in `contract.gen.odin`, and `input` is one JSON object with the path, query and body together. A story does not go through a URL. The framework picks the operation for one, and there `/notes/overdue` wins over `/notes/:id`.
- `response` is JSON, or `-` when there is none. An error is `{"error":"<the failure in lower case>","message":"<your text>"}`.
- `writes` is `?` when it does not matter, `-` for nothing, or every row that was written, once, in the order in which they were first written: a `put` with the whole row as it is at the end, also after an update that changes nothing, and a `drop` with the id of a row that is gone.
- Lines that start with `#` and empty lines are for the reader.

Write down what the feature should answer before you run it. Together the stories have to show every operation succeed and every failure in its `_Error`; `./check` names what is missing. That is the minimum. Pick requests where a wrong handler would answer something else: a filter needs a row that matches and one that does not, an order needs rows added in another order.

`caught` names every mistake that no story notices, such as "no story notices when `len(found) < limit` is `len(found) <= limit`". Think of a request that gets another answer with that mistake, and add it to a story. When there is none, because the mistake changes no answer and no row, write it down in `notes/uncaught.txt` with the reason below it. A human reads the reason:

```
notes_list: `limit = limit` is left out
    More notes are read than the page needs, and none of them is used. The answer is the same.
```

When a story disagrees with your handler, find out which of them is wrong. Do not change a story that was there before to make it agree.

## What the lint allows

Plain Odin over values: `if`, `for`, `switch`, `defer`, `or_return`, structs, enums, unions, slices, `[dynamic]T`, `#soa`, `bit_set`, `bit_field`, `make`, `append(&xs, x)`, procedure literals, and helper procedures of your own, which may take `caps: ^Notes_Rename_Caps`. Memory belongs to the request, so nothing is freed. From outside, a handler may use only the names in `vocabulary.txt`.

- A `map` is for looking things up: `counts: map[string]int`, `counts[name] += 1`, `name in counts`, `len(counts)`. It stays in the procedure that has it, and nobody walks through it, because its order is another one each time. Keep a list next to it when you need one.
- A `switch` over an enum names every value. No `#partial`, and no `case:` for the rest, so that whoever adds a value sees where it is missing.

Not available: other pointers, global variables (constants are fine), `context`, `using`, `matrix`, `when`, casts other than `T(x)`, attributes, other directives, and any import that is not in `vocabulary.txt`. If you cannot do without one of these, stop and say so.

# Working on the framework

`SPEC.md` describes a turn. `hetianxia/` is the core, and it names no database. Everything about one database is in the package of its adapter, `hetianxia/postgres`, and `hetianxia/adapter.odin` is all that the two know of each other. What every adapter has to do is tested in `hetianxia/suite`.

After a change in `hetianxia/`, `hetianxia-tsp/` or `tools/`, run `./gate/run` as well: it breaks the app in twenty ways and shows that `./check` notices each at the right step. After a change of `contract.tsp` or `hetianxia-tsp/`, run `./generate`.
