# Adding a feature

The contract comes first. `apps/notes/contract.tsp` says what every operation takes, what it answers and which tables it may touch, and a human has agreed to it. `apps/notes/contract.gen.odin` says the same in Odin. You write the handlers, and the stories that show what they do.

1. Run `./check`. For every operation without a handler it gives the first line to write.
2. Write each handler in an `.odin` file in `apps/notes/`, an existing one or a new one that starts with `package notes`.
3. Show it in a story in `apps/notes/stories/`, an existing one or a new one.
4. Run `./check` again and fix everything that says `FAILED`. Each problem comes with a file and a line. `./check --json` gives the same as JSON. `./check --strict` counts a step that was skipped, or ran only in part, as `FAILED`, as CI does.

You are done when the only step left says `WAITS` (exit code 2; 0 means nothing changed, 1 means something `FAILED`). That one waits for a human to run `./accept`.

| Step | What it checks |
|---|---|
| `lint` | handlers use only what is allowed below |
| `contract` | the generated files are what `contract.tsp` says |
| `compile` | every operation has a handler that fits the contract |
| `queries` | the database takes every query, a handler asks each, and `queries.txt` says what they do |
| `test` | the framework itself, nothing of yours. It may say that Postgres is not there |
| `stories` | every story gets its answers from the database of the app, natively and in the sandbox, with the same lines of the log, and nothing reads or writes outside its memory. No operation needs more memory than `memory.txt` says. When it says that there is no database, run `./serve` once |
| `caught` | the stories would notice a mistake: it makes your handlers and queries wrong in one place at a time, and with each mistake some story has to get another answer |
| `accepted` | which contracts and stories a human has not accepted yet |

Change nothing but handlers, queries, pages, files of `web/`, stories and `uncaught.txt`. Leave `contract.tsp`, `contract.gen.odin`, `router.gen.odin`, `database.gen.odin`, `openapi.json`, `accepted.txt`, `vocabulary.txt` and `runik/` alone, and do not run `./accept`. Run `./generate` only when `./check` says that `queries.txt` or `memory.txt` is old. If the work needs a right, a field, a table or a failure that the contract does not have, stop and propose the change to `contract.tsp` as a diff.

If `.odin/` is missing, run `./setup` once.

## Handlers

```odin
package notes

import "../../runik"

notes_rename :: proc(caps: ^Notes_Rename_Caps, input: Notes_Rename_Request) -> (note: Note, err: Notes_Rename_Error) {
	note = runik.read(&caps.notes, input.id, Not_Found{"no such note"}) or_return
	note.title = input.title
	runik.update(&caps.notes, note)
	return
}
```

`caps` is everything the operation may do, and `input` everything the client sent. There is no other way to reach data, the time or another service.

| Word | Meaning |
|---|---|
| `runik.read(&caps.notes, id, Not_Found{"no such note"}) -> (Note, failure)` | one row. When it is not there, `or_return` answers with the failure |
| `runik.read(&caps.notes, id) -> (Note, bool)` | one row, and whether it is there, for when a missing one is no failure |
| `runik.exists(&caps.notes, id, Not_Found{"no such note"}) or_return` | for when you do not need the row itself. Without a failure it answers with a `bool` |
| `runik.find(&caps.notes, "title", "milk") -> []Note` | the rows whose field equals a value of the same type: `i64(5)` for an `i64`, `Order_State.paid` for an enum, `true` for a `Maybe(bool)` |
| `runik.find(&caps.notes) -> []Note` | every row |
| `..., newest = true, after = id, limit = 20)` | works with both kinds of `find`. Rows come in id order, or newest first. A page continues after the last row of the page before, in the same order; `after = 0` starts at the beginning. `limit` is an `int`: `limit = int(input.limit)` |
| `runik.create(&caps.notes, Note{title = "milk"}) -> Note` | adds a row and returns it with its new id |
| `runik.create_many(&caps.notes, notes)` | adds every row of a `[]Note` and sets their new ids in it. It is one question however many they are, so take it instead of a `create` in a loop. An empty list asks nothing |
| `runik.update(&caps.notes, note)` | replaces the row with the same id, which has to be there |
| `runik.drop(&caps.notes, id)` | removes a row. One that is not there is fine |
| `runik.query(&caps.sql, #load("queries/list.sql", string), Note, input.q) -> []Note` | the rows that a query of yours gives. See below |
| `runik.query_one(&caps.sql, #load("queries/one.sql", string), Note, Not_Found{"no such note"}, input.id) -> (Note, failure)` | for one row. When there is none, `or_return` answers with the failure. With `nil` there it has to be one row |
| `runik.execute(&caps.sql, #load("queries/clear.sql", string), input.id) -> int` | for SQL that changes rows and gives none. It says how many it changed, and you have to look at that |
| `caps.now` | the time of this request, a `runik.Time`: microseconds, so `caps.now - note.created > 24 * 60 * runik.MINUTE` is "more than a day ago". `runik.MILLISECOND`, `runik.SECOND` and `runik.MINUTE` are Times too |
| `caps.caller` | who sends this request, when the contract asks for a login: the model with `@token`, as in `caps.caller.user`. An operation that everybody may call has none |
| `caps.member` | what the step `member` returned, which runs before this operation. A step that returns nothing has no field |
| `caps.operation` | only in a step: for which operation it runs now, such as `POST /teams/:team/notes` |
| `caps.so_far` | in an operation whose body comes piece by piece: what this handler has returned for the pieces before. It is empty at first |
| `caps.sent` | in an operation whose answer goes out piece by piece: `caps.sent.last` is the last row that has gone out, `caps.sent.count` says how many there were, and `caps.sent.room` how many to return now, at most |
| `runik.hash(&caps.passwords, input.password) -> runik.Password` | the hash of a password, for the row of a new user or for a new password. For an operation with `@hashes` in the contract |
| `runik.fits(&caps.passwords, user.password, input.password, Wrong_Password{"wrong address or password"}) or_return` | answers with the failure when the text is not the password of this hash. An empty hash fits nothing |
| `runik.tell(&caps.note_made, Note_Made{input.team, note})` | lets everybody hear this who listens at the address that has it in its `Live`, once the request is saved. For an operation with `@tells` in the contract |
| `runik.wait(&caps.wait, 250 * runik.MILLISECOND)` | lets this much time pass, at least, for an operation with `@waits` in the contract. At most a minute, and before the first question to the database. `caps.now` stays what it was, and a story does not wait at all |

- `find` and `read` give copies, and `create` gives back the row that it got. Changing one changes nothing until you `update` it.
- An operation sees what it wrote itself. Others see it when the operation has succeeded.
- A handler can start again from its first line while the database looks for an answer. The time, the input and every answer are the same then, so it always comes to the same place, and nothing it did counts twice.
- When the contract says that a field is `@unique`, the framework answers with its failure if the value is there already, such as `Title_Taken`. Do not look for the value yourself.
- Fail only with the types in the `_Error` of the operation: `return {}, Not_Found{"no such note"}`. The text is for people. Failing undoes everything the operation wrote. Succeed with `return note, nil`, or give the results names, as above, and write `return`.
- Every table has its own type of id. The id of an order does not fit where the id of a note belongs, and turning one into the other, as in `Note_Id(order.id)`, is a mistake.
- The framework has checked the input against the contract before your handler runs: types, lengths, limits, missing and unknown fields. Do not check them again.
- In `contract.gen.odin`, a field of the input with `from:"query"` came in the query, also for a POST, one with `from:"header"` in the header with that name, and one with `from:"body"` is the whole body, such as a number or a list. To the handler they are fields like the others: `input.a + input.number`.
- A field with `from:"headers"` is a `[]runik.Header` with all headers of the request, each with a `name` in small letters and a `value`, in the order of their names. Those that carry a login are not in it. A story writes it as `"fields":[{"name":"host","value":"localhost:8080"}]`. `spec_headers` in `apps/arena/arena.odin` reads them. For one header that you know by its name the contract has `@header`.
- An operation that answers with one text, number, bool or time returns just that, as in `return input.a + input.b`. The client gets it as `text/plain`, and a story writes it as JSON: `55`, `"a text"`.
- `// The client gets a 201 with the header location.` stands above an operation whose handler returns more than the body: `return {location = fmt.aprintf("/notes/%d", i64(note.id)), note = note}`. The fields with `from:"header"` go out as headers, and the one with `from:"body"`, or all the others, as the body. A status, or a header that is always the same, is not for the handler: it stands in the contract. `team_notes_create` and `team_notes_read` in `apps/teams/teams.odin` do it.
- A header is one line of ASCII. A `location` is a path of the app, such as `/notes/5`, and an `etag` is a text in quotes that is another one whenever the answer is: `` fmt.aprintf(`"%d"`, note.version) ``. Anything else is a 500. A client that has this ETag already gets a 304, and you do not have to look at `if-none-match` for that.
- An operation with `form = true` in `contract.gen.odin` also takes what a `<form>` of HTML sends. You see no difference: a field that somebody left empty is missing, a box that is not ticked is `false`, and a line break is `\n`. In a story the input is JSON.
- A `runik.File` has `contents`, and a `content_type` and a `filename` that may be missing: `file.filename.? or_else "a file"`. All three are what the client says, so do not trust them: a `.png` can be anything. For a text look at `utf8.valid_string(string(file.contents))` first. A story writes it as `{"filename":"a.txt","contentType":"text/plain","contents":"YiBj"}`, with its bytes as base64. `hello_count` in `apps/hello/hello.odin` reads some.
- An operation can answer with a `runik.File`, alone or in the field with `from:"body"`: `return {contents = photo.contents, content_type = photo.kind, filename = photo.name}, nil`. With a `filename` the browser saves it, so leave that out for a picture that a page shows. The framework sees to it that no script in it runs. Give it an `etag` when it can be large, as `team_notes_photo` in `apps/teams/teams.odin` does.
- `bytes` in the contract is `runik.Bytes` in Odin. A story writes them as base64: `{"data":"AP9h"}`. In a table `find` cannot look for them, and every row brings all of its bytes: `runik.find` on a table with files reads all of the files.
- `// Its body comes piece by piece, up to 100MB, and each piece is a turn.` stands above an operation that takes a `Stream`. The handler runs for some rows of it, then for the next ones, and at the end once more with none. What it returns for the last one is the answer, so add up as you go: `return {count = caps.so_far.count + i64(len(input.notes))}`. Where one piece ends is up to the framework, so nothing may depend on it: two rows that belong together can come in two pieces. What a handler wrote for a piece stays when a later one fails. Take `runik.create_many` for the rows, since a question for each of them makes the pieces small. `team_notes_bring` in `apps/teams/teams.odin` does it.
- `// Its answer goes out piece by piece, and each piece is a turn, until one returns nothing.` stands above an operation that answers with a `Stream`. Return the rows behind `caps.sent.last`, up to `caps.sent.room` of them: `runik.find(&caps.notes, after = caps.sent.last.id, limit = caps.sent.room)`, or a query with `where id > $1 order by id limit $2`. It is over when there are none. A handler that always finds one more never ends, one that ignores `room` has no memory for a large table, and one that counts with an `offset` gets slower with every piece. A first line with the names of a CSV is a piece of its own: `if caps.sent.count == 0 { return header }`.
- An operation that takes nothing has only `caps`.
- An operation whose pattern begins with `WS`, such as `WS /teams/:team/notes/search`, gets its input from the messages of a WebSocket. Its handler looks like any other: each message is a request of its own, and nothing stays from one to the next but what is in the database. A story has a line for each message, with the parts of the path in its input as always.
- `// Whoever listens at /teams/:team/notes/live hears a Note_Made that it tells.` stands above an operation with `@tells`. Call `runik.tell` wherever it changes what somebody sees there. The fields of what you tell say who hears it, here everybody at the address of its `team`. Nobody hears of a request that fails, and a story shows it behind the rows, in the last column: `[["put","notes",{...}],["tell","/teams/:team/notes/live",{"team":7,"note":{...}}]]`.
- An operation with a `Live` in the contract returns its first message, as any `GET` returns its answer. It runs again from time to time, to see whether somebody may still listen, so a right that somebody can lose belongs in it or in a step before it.
- An operation that answers with `Cookie<Session>` or `Bearer<Session>` returns a `Session`, and the framework makes the token of it. You never see a token or a key. One that answers with `NoCookie<Session>` returns nothing, and the framework takes the cookie away. Both are a 204, and a story has the `Session` as the answer all the same.
- When nobody has the address that somebody logs in with, call `runik.fits` all the same, with the empty hash of an empty row, and give the same failure as for a wrong password. Otherwise the answer or its time says who has an account. `sessions_start` in `apps/teams/teams.odin` does it.
- In a story the hash of a password is `plain:` and the password: `"password":"plain:eggs"`. Show a wrong password and an address that nobody has.
- `caps.caller` says who somebody is, and not what they may do. Whether a row is theirs is for the handler to look at, or for a step before it, as in `runik.find(&caps.members, "user", caps.caller.user)`. Put a stranger in a story for each of these.
- A step is an operation without an address, such as `step member` in `contract.gen.odin`, and you write its handler like any other. It runs before or after the operations that name it, as a part of their request: when it fails, the client gets its failure and nothing is saved. `// Before it: member, which can answer No_Member.` stands above an operation that has one. What a step has looked at, its handler does not look at again.
- A step after the handler has the answer in its input, in the field with `from:"answer"`. It cannot change it.
- `// It says who is calling, when their token is older than 5m.` stands above the step that looks a login up again. Its input is from that token, and what it returns is `caps.caller` for everybody after it. So read what is true now, and fail when the login is gone. In a story a caller counts as fresh: ask this step by itself, with a login that is there, and once for each way in which one can be gone.
- A field with a default in the contract is always there. A `Maybe(T)` may be missing. Read it with `input.after.? or_else 0`, or `if after, given := input.after.?; given { ... }`. Set it to a plain value, and empty it with `nil`.
- Do not walk through a table that can grow. Find by a field, take a page with `limit`, or ask a query. Finding by a field is fast when the contract has an `@index` or `@unique` for it. `find` only knows "equal", so a range, another order, a sum or two tables together are work for a query.
- `log.infof("note %d has %d words", i64(note.id), count)` writes a line to the log, and so do `log.debugf`, `log.warnf` and `log.errorf`. The lines of a request come out when it is over, each once, with its id, its operation and its status. A line is for whoever runs the app, and no answer depends on it.
- A wait is a question like the others: the handler ends there, and starts again from its first line when the time has passed. Nobody waits on a thread meanwhile. Waiting after a question to the database, less than nothing or more than a minute is a 500. `caught` makes no mistakes in a wait, because no story can see one.
- `rand.int_max(6)`, `rand.float64()`, `rand.choice(names)` and `rand.shuffle(names)` of `core:math/rand` give random numbers. In a story they come from the line, so it gets the same ones every time. Write down what the story answers after you have looked at it once. A random number is no secret: a record has the seed.
- A request may use 16 MB of memory and 200 million instructions, read 16 MB from the tables, and use the words above 1,000 times. What a handler does again when it starts again counts again, and all its starts together may use 1,000 million: so ask for much at once, and calculate after the last question. A handler that needs more, crashes or never ends fails its own request with a 500. Do not count on that: it is a bug to fix.

`unknown` in the contract is any JSON, and a `runik.Json` in the handler: `nil` for null, `bool`, `i64` for an integer, `f64` for a number with a fraction or an exponent, `string`, `[]runik.Json` for a list, and `[]runik.Json_Member` for an object, whose members have a `name` and a `value` and keep their order. Take it apart with a `switch`, which names every kind, or ask for one kind with `value.([]runik.Json_Member)`. A procedure that calls itself goes into it: it is at most 64 levels deep. Change a list in place, or make a new one with `make`:

```odin
// reverse_lists turns every list around, as deep as it goes.
reverse_lists :: proc(value: runik.Json) {
	switch v in value {
	case []runik.Json:
		slice.reverse(v)
		for element in v {
			reverse_lists(element)
		}
	case []runik.Json_Member:
		for member in v {
			reverse_lists(member.value)
		}
	case bool, i64, f64, string:
	}
}
```

## Queries

A query is a file of its own in `apps/notes/queries/`, in the SQL of the database that the contract names, and all of that SQL is yours. It is one `select`, `insert`, `update`, `delete` or, on Postgres, `merge`. Start it with a comment that says what it does with `$1`, `$2` and so on. On SQLite they are `?1` and `?2`.

```sql
-- Notes after $2 whose title contains $1, in the order they were made. At most $3.
select id, title, body
from notes
where id > $2 and position($1 in title) > 0
order by id
limit $3
```

- Use a word of the framework where it is enough. `read` and `update` say what they do, and nobody has to read SQL for them.
- Every column goes into the field with its name, and every field needs a column. `rating_score` goes into `score` of the field `rating`. For one column, the row can be a plain type: `Note_Id`, `i64`, `string`.
- A sum of `bigint` is a `numeric` in Postgres: write `sum(total)::bigint`. A list or a struct goes in as `jsonb`, on SQLite as text for `json_each`, and an empty `Maybe(T)` is null.
- A query may do what the contract lets its operation do, and no more. It cannot ask the clock or for a random value. Give it `caps.now`.
- Say the order when it matters, down to the last one: `order by placed, id`. Text is in the order of its bytes. For names of people write `order by name collate th`.
- A change that finds no row is no failure for the database. Look at what `execute` says.
- `queries.txt` says what each query does. When `./check` says that it is old, run `./generate`, and look at the difference: a human will.
- `memory.txt` says how much memory one request of each operation takes in the stories, rounded up to a power of two. When an operation needs more, `./check` says so, and after `./generate` a human sees it in the difference. Look for what takes the memory first: a page that is too long, or rows that nobody uses.

## Pages

An operation with `@page("pages/list.html")` in the contract answers with that page. The handler returns the values, and the page says where they go, in Mustache: `{{title}}`, `{{#notes}} ... {{/notes}}` for each of a list or when something is there, `{{^notes}} ... {{/notes}}` when there is nothing, and `{{! a remark }}`.

- The names are those of the JSON. In a list a name that the row does not have comes from around it, and `{{.}}` is the row itself.
- Every value is escaped. It may stand between tags and between the quotes of an attribute, but not in a script, in a style, in `onclick`, or at the beginning of an address. Write `href="/notes/{{id}}"`.
- A section goes around whole tags, whole attributes, or a part of what is in the quotes of one: `<option {{#chosen}}selected{{/chosen}}>`, `class="note{{#pinned}} pinned{{/pinned}}"`.
- Money, dates and the like are written by the handler: give the page a text.

## Files for the browser

What is in `apps/notes/web/` goes to a browser as it is: `web/app.js` answers `GET /app.js`, and `web/index.html` also answers `GET /`. The files are inside the program, each with an ETag, and a browser that has a file hears 304.

- A file cannot have the path of an operation: the app does not open, and says which two are in the way of each other.
- After a new folder below `web/`, run `./generate`. A new file in a folder that is there needs nothing.
- A page that fetches an operation uses the paths of `openapi.json`, without a library.
- A `<form>` can send to an operation with `@form` without a script, as `web/count.html` of `apps/hello` does. The `name` of each input is the one in `openapi.json`. With a file in it the form needs `enctype="multipart/form-data"`. A button needs no `name`.
- A page opens the WebSocket of an operation with `new WebSocket(location.origin.replace("http", "ws") + path)`. `x-messages` in `openapi.json` says what to send and what comes back. The answers come in the order of the messages, and one with a field `error` is a failure. When the connection closes with 4401, the login is over, and after everything else the page opens a new one when it needs it. `find` in `apps/teams/web/notes.js` does all of that.
- A page that listens at an address with a `Live` has to come back when its connection ends, because it hears nothing until it does. Copy `apps/teams/web/listen.js` for that, and call it as `show` in `apps/teams/web/notes.js` does. Something can be in the first message and come again behind it, so look at the id before you add it. `x-live` in `openapi.json` says what comes behind the answer of the `GET`.

## Trying it while it runs

`./dev notes` serves the app as `./serve` does, with the same database, and takes over what you save: a handler, a query, a page or a file of `web/` within a second, a change of the contract or of the framework after it has built a new program. When what you saved does not compile, or the lint, the database or the page reader refuses it, the app answers as before, and the terminal says why, with the file and the line. `./check` is still what says whether a change is right.

## Rows that come with the app

A model with `@data("dataset")` in the contract has its rows in `data/dataset.json` of the app: a JSON list of rows in the order of their ids. Nobody writes them. An operation with `@reads(Item)` reads them with `read`, `exists` and `find`, as it reads a table, and does not have to know where they stand: `runik.find(&caps.dataset, limit = 5)` gives the first five. No query reads them.

- A row that does not fit its model, or an id that is not after the one before, keeps the app from opening, with the file and the row.
- In a story the rows are there from the start. `serve --data <folder>` reads `<folder>/dataset.json` instead of the file inside the program.

## Stories

A story is a file `apps/notes/stories/<name>.tsv` that starts from an empty app. Each line is one request and what has to come back, in seven columns with one tab between them:

```
time	caller	operation	input	status	response	writes
2026-12-23T09:00:00Z	-	POST /notes	{"title":"eggs"}	200	{"id":1,"title":"eggs","body":""}	[["put","notes",{"id":1,"title":"eggs","body":""}]]
2026-12-23T09:00:01Z	-	GET /notes/:id	{"id":9}	404	{"error":"not_found","message":"no such note"}	-
2026-12-23T09:00:02Z	-	DELETE /notes/:id	{"id":1}	204	-	[["drop","notes",1]]
```

- The first line above only names the columns. It is not part of a story.
- `time` is what `caps.now` will be, and a time in the JSON is written the same way. The lines run in the order of the file.
- `caller` is who sends the request, as JSON: `{"login":1001,"user":1,"role":"member"}`, which the handler gets as `caps.caller`. It is `-` for an operation that everybody may call. `apps/teams/stories/teams.tsv` has some.
- `operation` is the pattern in `contract.gen.odin`, and `input` is one JSON object with the path, query and body together. A story does not go through a URL. The framework picks the operation for one, and there `/notes/overdue` wins over `/notes/:id`.
- A line can also ask a step by itself: `step member` with `{"team":7}`. `caps.operation` is then the step itself.
- A header is in the input under its name in small letters, as in `{"team":7,"title":"bread","user-agent":"curl/8.7.1"}`, and one of the answer is in `response`, next to the body: `201	{"location":"/teams/7/notes/3003","note":{"id":3003,...}}`.
- A stream is a list with all of its rows, in the input as well as in `response`. The line runs in small pieces and in one, and both have to come to the same. In `writes` all rows of one table stand together, in the order of their ids.
- `response` is JSON, or `-` when there is none. An error is `{"error":"<the failure in lower case>","message":"<your text>"}`.
- `writes` is `?` when it does not matter, `-` for nothing, or every row that was written, once, in the order in which they were first written: a `put` with the whole row as it is at the end, also after an update that changes nothing, and a `drop` with the id of a row that is gone.
- For an operation with a page, `response` is what goes into the page. When it is one text, it is the whole page, and every such operation needs a line like that. `./check` prints the page that it got, to copy after you have looked at it.
- The first table of the contract counts its ids from 1, the second from 1001, the third from 2001.
- A line with `-` for operation, input, status and response only has rows in the last column. They are there without any request. Use it for a table that no operation writes.
- Lines that start with `#` and empty lines are for the reader.
- A line that `serve --record` wrote can have an eighth column: the seed of the random numbers of its request. A story does not need one.
- When a line does not answer what it should, `./check` shows the lines of the log that its handler wrote below it.

Write down what the feature should answer before you run it. Together the stories have to show every operation succeed, every failure in its `_Error`, and every failure of its steps; `./check` names what is missing. That is the minimum. Pick requests where a wrong handler would answer something else: a filter needs a row that matches and one that does not, an order needs rows added in another order.

`caught` names every mistake that no story notices, such as "no story notices when `order by id` is left out". Think of a request that gets another answer with that mistake, and add it to a story. It also lets each operation do without each of its steps: "no story notices when `member` does not run before GET /teams/:team/notes" wants a request there that this step refuses, or a row that it writes. When there is none, because the mistake changes no answer and no row, write it down in `apps/notes/uncaught.txt` with the reason below it. A human reads the reason:

```
order.sql: `join` is `left join`
    Every order has its customer: orders_create looks for it, and no operation deletes a customer.
```

It also names every block that no story goes into, such as "no story goes into `case "all":`", also when nothing in it could be made wrong. Write a request that goes there.

When a story disagrees with your handler, find out which of them is wrong. Do not change a story that was there before to make it agree.

## What the lint allows

Plain Odin over values: `if`, `for`, `switch`, `defer`, `or_return`, structs, enums, unions, slices, `[dynamic]T`, `#soa`, `bit_set`, `bit_field`, `make`, `append(&xs, x)`, procedure literals, and helper procedures of your own, which may take `caps: ^Notes_Rename_Caps`. Memory belongs to the request, so nothing is freed. From outside, a handler may use only the names in `vocabulary.txt`.

- A `map` is for looking things up: `counts: map[string]int`, `counts[name] += 1`, `name in counts`, `len(counts)`. It stays in the procedure that has it, and nobody walks through it, because its order is another one each time. Keep a list next to it when you need one.
- A `switch` over an enum names every value. No `#partial`, and no `case:` for the rest, so that whoever adds a value sees where it is missing.
- `core:log` and `core:math/rand` work as anywhere, through the logger and the generator that the framework gives each request. `caught` makes no mistakes in a line of the log, because no answer shows it.

Not available: other pointers, global variables (constants are fine), `context`, `using`, `matrix`, `when`, casts other than `T(x)`, attributes, other directives, and any import that is not in `vocabulary.txt`. If you cannot do without one of these, stop and say so.

A file whose name ends in `.gen.odin` is one that `./generate` wrote, and there are three: `contract.gen.odin`, `router.gen.odin` and `database.gen.odin`. Give your own files other names.

# Working on the framework

`SPEC.md` describes a turn. `runik/` is the core, and it names no database. Everything about one database is in the package of its adapter, `runik/postgres` or `runik/sqlite`, and `runik/adapter.odin` is all that the two know of each other. What every adapter has to do is tested in `runik/suite`.

What the router has to answer, whatever way it finds a route, is in `runik/router_suite`. Most of its cases come from the tests of three other routers and of the URL standards. When one of them disagrees with a change, the change is what others can see: ask first. `runik-tsp/suite/routers.js` gives every app of the suite the router that `./generate` would write for it, so the emitter answers the same questions as `match` in the core.

`./dev` is in `runik/dev.odin`, `dev_darwin.odin` and `dev_linux.odin`, and in a few lines behind `when DEV` elsewhere. `DEV` is set in `runik/question.odin` and only `./dev` sets it, so neither a program of `./release` nor its module has any of it. The step `test` of `./check` compiles it for this system, the other one and the sandbox, since no other program does.

`./check` looks at `notes`, and `./check shop` at another app. After a change in `runik/`, `runik-tsp/` or `tools/`, check `notes`, `shop`, `arena`, `teams` and `hello`, and run `./gate/run`: it breaks the app in one way after the other and shows that `./check` notices each at the right step. After a change of a `contract.tsp` or of `runik-tsp/`, run `./generate` for the app.
