# What a turn is

One request is one turn, and it goes through one seam, whether it comes from HTTP, a test, a story or a replay:

```
(data, now, operation, input) -> (status, response, writes)
```

## The core and the adapters

- `runik/` is the core. It knows requests, handlers, contracts and stories, and names no database. A test reads every file and fails when a name turns up.
- `runik/postgres` is the first adapter. The line between the core and an adapter is only what `runik/adapter.odin` says, and every adapter has to pass the same tests, in `runik/suite`.
- An app picks its database with `@database("postgres")` in the contract. An app without a `@table` needs no database.
- Examples in this project: `notes/`, a small app that uses each word of the framework; `shop/`, an app that needs real SQL; `arena/`, an app that answers with HTML pages and reads tables that somebody else made; `hello/`, an app without a database.
- The data is in the database and nowhere else. An app keeps no copy of it in memory.

They are apart so that an app can use all of the SQL of the database it picked, and the core does not have to stay with what all databases have in common.

## Contract

`contract.tsp` is what a human approves. `./generate` turns it into `contract.gen.odin`, `openapi.json` and `database.gen.odin` (only for an app with a database). All of them are committed, so an app builds and runs without Node.

- Every operation has types of its own. A handler that does not fit them, uses a right it does not have, or returns a failure that is not declared does not compile.
- The id of each table is a type of its own (`Note_Id`), and using it for another table does not compile. In the contract it is written `Note.id`. `Id` alone is only for the field `id` of the table itself.
- `@unique(TitleTaken) title` means that no two rows may have the same value here. The database sees to that. Whoever comes later gets the failure that is named, and the handler does not have to do anything. If the operation does not declare that failure, the operation is at fault, and the answer is 500.
- `@index("customer", "placed")` says which fields rows are found by. `find` by a field without an index goes through the whole table.
- The generator refuses everything that the framework cannot do yet, with the line in `contract.tsp`. The whole list is in `runik-tsp/test/refused.tsp`.
- `accepted.txt` keeps the hashes of what a human has accepted: the contract, `contract.gen.odin`, `database.gen.odin` and the stories. `./check` says when a file has changed since then. The two `.gen.odin` files are compiled into the app, and without Node nothing compares them with `contract.tsp`.
- Only the two files that `./generate` writes have a name that ends in `.gen.odin`. The lint refuses any other file with such a name, because every tool leaves these files out.

## The order of things

1. **Match** finds the operation from the method and the path. When two fit, the one with the earlier fixed segment wins over a parameter. When there is none, the answer is 404, and when the path is right and the method is not, 405.
2. **Bind** makes the input. Each field comes from one place: from the path when the pattern has that name, and otherwise from the body for POST, PUT and PATCH, or from the query for GET and DELETE. A value has to fit its type exactly (`5.0` counts as the integer 5, because JSON has only one kind of number). A field that the client did not send, but that has a default in the contract (`limit?: int32 = 50`), gets that value, so the handler, a record and a replay see the value that was really used. The answer is 400, and nothing is saved, when a field is missing (except a `Maybe`), sent twice, unknown, `null`, of the wrong type, out of range, or against its `rule`.
3. **Handler** runs in a sandbox where nothing is left of the turn before. It asks the database with the words of the framework: `read`, `exists`, `find`, `create`, `update` and `drop`, or with SQL of the app through `query`, `query_one` and `execute`. It sees what it has just written itself, and other turns do not see it yet. When it returns a failure, everything it wrote is undone.
4. **Save** comes first, and the response after it. When the database cannot save, the answer is 503.

**A handler can start again.** When the answer of the database is not there yet, that run of the handler ends right there. Once the answer comes, the handler starts again from its first line, and gets the answers to what it has asked before at once. The time, the input and the answers are the same every time, so it does the same every time. While it waits, no thread stands still, and the app holds on to nothing. A handler that asks something else when it starts again gets a 500.

**Two turns that touch the same row.** The database decides. Turns that write always give the same result as if they had gone one at a time. The one that loses starts the whole turn again, with nothing left of the round before. After it has lost 8 times it gets to run alone, and after more than 64 the answer is 503. While it runs alone, writes to *every* table wait, and not only to those that it touches, because nobody knows at its start what it will write. Turns that have lost that often stand in line, for no longer than the app waits for the database (5 seconds). After that the answer is 503.

## The SQL of an app

One SQL statement is one file in `<app>/queries/`. It is the SQL of the database that the app picked, all of it. The handler only sends the values of `$1`, `$2` and so on along with it, so a text from a client can never become SQL.

- **Who may do what.** A query may do what the contract lets its operation do, and no more. There are two guards: Postgres reads every query before the app opens, and at run time the query uses the role of the operation. A query that touches a table outside the contract, asks for the clock or a random value (`now()`, `random()`), or asks about the insides of Postgres keeps the app from opening, with the file and the line.
- **A column goes into the field with its name.** Every column needs a field, and every field needs a column. The column `rating_score` can go into `score` inside of `rating`, when no field has the whole name.
- **`queries.txt`** says which operation asks each query, where each value comes from, which tables and columns it touches, and what is worth knowing, such as that it goes through a whole table. `./generate` writes it, `./check` compares it, and a human accepts it with `./accept`.
- **Limits.** A query that takes longer than 5 seconds is stopped, and the answer is 500. A query waits at most half a second for a lock. When it does not get it by then, the whole turn starts again. An answer can be up to 16 MB.
- **The order of text.** Text columns that the app makes are sorted by their bytes, the same on every machine. For the order of a language, such as Thai, write `order by name collate th`.

## HTML pages

With `@page("pages/note.html")` on an operation, the client gets an HTML page instead of JSON. A page is written in Mustache: `{{name}}`, `{{#list}}...{{/list}}`, `{{^list}}...{{/list}}` for when there is nothing, and `{{! a remark }}`. A failure is still answered as JSON.

- Every value is escaped, and that cannot be switched off. Where escaping is not enough to be safe (in a script, in a style, in `onclick`, outside of quotes, at the beginning of an address in `href`), a value is not allowed at all, and the app does not open.
- A name that the answer does not have, or a page that no operation uses, also keeps the app from opening.
- A page can be up to 16 MB.

## Sandbox

`./release` compiles the handlers into a WebAssembly module and puts it inside the program, and the handlers run in there. A program that is built the ordinary way runs the handlers directly, for debugging and for AddressSanitizer. The handler files are the same ones. `./check` runs every story both ways, and a difference in a single column is a failure.

- An instance is used again, but after every turn the app makes its memory what it was when it was new: the stack, the data of the module, and every byte that was handed out to that turn. So a global variable does not get from one request to the next. An instance where a turn broke, or that handed out more than 1 MB, is thrown away.
- What is not wiped is memory that was never handed out. A handler that passes the lint cannot write there, but a module that somebody made by hand can, so use only modules from `./release`.
- A module reaches the outside in two ways: `ask`, to ask the database or tell it to do something, and `take`, to receive the answer. So it cannot open a file, use the network or read the clock by itself. A module that wants anything else does not start.
- Every question is compared with the rights in the contract again at run time, and every pointer that comes out has to point inside the memory of the module.
- When the app opens, it compares its own contract with that of the module (tables, operations and how types lie in memory). When they differ, it does not open.

These are the limits of one turn. Going over one gives a 500. The first time that an operation uses more than half of a limit, the app warns on stderr:

| What | How much |
|---|---|
| Work from the first line to the last | 200 million instructions (about 0.1 seconds). Asking the database costs 200 more for each question, and 1 for every 4 bytes that go in or out |
| Work of all the starts together | 1,000 million instructions (about 0.5 seconds). A handler starts again each time an answer comes, so work that it does again counts again |
| Questions | 1,000, writes included |
| Memory | 16 MB, with a stack of 64 KB in it |
| Data that is read | 16 MB |
| Data that is written, together with the answer | 16 MB |

For now, safety comes before speed. The plan is a way in Odin alone that protects as well, without WebAssembly.

## Postgres

`DATABASE_URL` says where the database is. The user in it has to own the tables and be able to create roles. The app talks to Postgres through `libpq`. It needs the connection of this owner only to open: Postgres reads every query for every role that has SQL ahead of time, and then the app closes that connection. So no request waits for it, or fails when it breaks.

An app with queries opens only on Postgres 17 and 18. The check of a query reads the form that Postgres itself keeps of it, and another version may write that in another way: on 16, a change of every row with `where id = id` went through without a warning. An app without queries opens on any version.

PgBouncer works in session mode only. Each connection of the app has statements that were prepared on it, and settings of its own (how long to wait, the time zone). In transaction mode the next statement may go to another connection of the server, which has neither.

**Tables**

- Each `@table` is one table and each field one column, with the same names as in the JSON. A list or a model inside is `jsonb`, a time is `timestamptz`, and Postgres counts the `id`.
- A new field that is optional (`?`) gets its column by itself, when an operation writes that table. For anything that could lose data, such as another type, or a new required field in a table that has rows, the app does not open. It names every column that does not fit, until a human has dealt with it.
- A table that was there before can be used, when each column fits its field. Columns that the contract does not know are left alone.
- When `@unique` is added and the table already has a value twice, the app does not open.
- The indexes that the app makes are called `runik_<table>.<columns with a comma in between>_key` when they are unique, and `..._idx` when they are not. The name of a table or a field has no dot in it, so two tables never get the same name for an index, and nobody else picks a name like this. A plain index that is there already, on the same columns in the same order, will do, whatever its name is.
- When the indexes are made, the app asks Postgres whether every `@unique` really has one: unique, valid, checked at once by every statement (and not at the commit), over every row, and on exactly that column. If one does not, the app does not open, and says what is in the way.
- A unique index that somebody else made on the column of a `@unique` does the same work. When there is one that no `@unique` explains, the app warns about it once on stderr, and a value that it refuses gives a 500. When it is one that the app itself made (a name like the one above) for a `@unique` that has been taken out since, the app does not open. It says how to put the `@unique` back, and gives the `drop index` to run. It never drops an index by itself.
- Tables from an earlier version still work, and the ids count on from where they were. `hetianxia_ids` and `hetianxia_journal` are no longer used, and are not deleted.
- Data can be changed directly while the app is open. The app sees it at once.

**Tables of somebody else.** When no operation writes a table, the app only reads it and changes nothing about it. A field without a column keeps the app from opening, with its name. A missing index is a warning of one line on stderr. When there is no such table at all, the app makes it.

**Rights.** Every operation runs with a role that has only the rights in the contract (`runik_<number>`). Should the core or the adapter make a mistake, Postgres still refuses what goes beyond them.

**Connections** are made when they are needed. Each thread can have 2 to 8. `DATABASE_CONNECTIONS` is the most that the app has while it answers requests, and half of `max_connections` when nobody sets it. With less than 2 the app does not open. When it is not enough for a thread on every processor, the app uses fewer threads, and says in one line what the setting would have to be. Several programs can use the same database at the same time.

A turn that finds no free connection waits in line, and who comes first is served first. It waits no longer than the app waits for the database (5 seconds), and no more than 8,192 turns wait on one thread. Beyond that the answer is 503, and stderr says why. A turn that has waited too long gets no connection any more, because nobody waits for its answer. When a connection breaks while a turn waits for its answer, that turn gets a 503, and the next request connects again. The way to the server and back, measured when a connection is made, does not count as the time of a query.

## What is guaranteed

| What | What it means |
|---|---|
| Atomicity | All of what a turn writes is saved, or none of it |
| Isolation | Turns that write give the same result as one at a time. A turn that only reads sees all data as of the same moment. Nobody sees work that is half done, and reading does not wait for writing |
| Durability | An answer of 200 means that the database has saved it. It is not lost when the app dies |
| Id | The id of a row that was once saved is never used again, even when the row is deleted. Numbers can be skipped |
| Replay | With the same input, time and data, the same handler gives the same answer |

## A handler that breaks the rules

The answer is 500, and everything it wrote is thrown away, when it calls `runik.update` for a row that is not there, when it writes a value that could not be read back (NaN, a time after the year 9999, an enum value without a name, a text that is not UTF-8 or has a zero character in it), or when the response has a slice that points into the handler's own stack.

In the sandbox the following also give a 500, and no other request is affected: an index out of bounds, a division by zero, a loop that never ends, a procedure that calls itself without end, and going over a limit. The cause and the place are written to stderr.

Without the sandbox an index out of bounds kills the process, because Odin has no recover. The database still undoes the work that was not finished. With `--record`, the file gets a line with status 500 first, so `replay` can make it crash again.

## Stories, records and replay

One line for each turn, in seven columns with a tab between them. A **story** is a file where a human writes what has to happen. A **record** is a file where `serve --record <file>` writes down what really happened while somebody tried the app. Both have the same form, and `replay` plays either:

```
time  caller  operation  input  status  response  writes
2026-12-23T09:00:02.000Z  -  PATCH /notes/:id  {"id":2,"title":"six eggs"}  200  {"id":2,...}  [["put","notes",{"id":2,...}]]
```

- A column with nothing in it is `-`. There is no login yet, so the caller is always `-`.
- `writes` is the rows that changed, each once and as it is at the end of the turn, in the order in which they were first touched: `["put", table, row]` or `["drop", table, id]`.
- Stories, replays and records use a place of their own in the database that `DATABASE_URL` names (a schema called `runik_try_<number>`). It starts empty, does not touch the rows of the app, and is gone at the end. If the program dies on the way, the next run deletes it.
- When the file of `--record` is there already, the app starts from the rows that the file tells of, and adds its lines at the end.
- After each line, `replay` makes the rows what the file says. So one difference does not make the later lines differ too.
- A story can have `?` in the column `writes` when it does not matter. It can also have empty lines, and lines that start with `#`.
- The JSON in a story can have any spaces, and its fields in any order.
- For an operation that answers with an HTML page, `response` is the data that goes into the page. When it is written as one text (`"<!DOCTYPE html>..."`), it is the whole page as the client gets it. Each such operation needs at least one line that shows the whole page.
- A line with `-` as its operation has only the column `writes`. It puts rows there that exist without any request, such as those of a table that the app only reads.
- In a story the ids of the tables start apart: the first table at 1, the second at 1001, and so on. When a handler or a query takes the id of the wrong table, it finds no row, and the story fails.

The step `caught` of `./check` looks at whether the stories notice a handler that is wrong. It writes a copy of the handlers and the SQL that has every small mistake it can make, switches them on one at a time, and runs the stories. A mistake that no story notices needs another story, or a reason in `<app>/uncaught.txt`, which a human has to accept with `./accept`. This copy is not in the program that `./release` builds.

In a block with nothing in it to make wrong, such as a `case` that only returns a value, the mistake is to stop the program right there, so every story that gets there notices it. When none does, `./check` says "no story goes into ...", and somebody has to write one that does.

## Commands

```
./setup                          builds the pinned compiler and downloads wasmtime (once, the first time)
./serve [app] [port]             opens an app at 127.0.0.1 (default notes 8080), with Postgres if the app uses it
./release [app]                  builds the program for production, which runs the handlers in the sandbox
./generate [app]                 turns contract.tsp into code and writes queries.txt (needs Node)
./check [--json] [--strict] [app] checks everything, in 8 steps. --strict counts a step that was skipped, or ran only in part, as failed (for CI)
./accept [app]                   a human accepts the contract, stories and queries.txt that check waits for
build/notes_release serve [port] opens only the app, with the database that DATABASE_URL names
    --address <address>          opens it at another address of the machine, such as 0.0.0.0 in a container, or ::1
    --record <file>              tries the app in a place of its own, and writes every request as a line of a story
build/notes replay <file>        runs the handlers of now against a record or a story, and says what differs
build/notes stories <dir>        runs every story, and says which outcomes have no story yet
./gate/run                       breaks the app in one way after the other, and sees that check notices at the right step
./fuzz                           sends requests made from openapi.json to an app in the sandbox, then replays them without it (needs uv)
```

`build/notes`, which `./check` makes, has no sandbox. So it refuses to `serve`, unless it is told to with `serve --native`, which is for measuring speed and for debugging. `build/notes_release`, which `./release` makes, has the sandbox. The other commands work the same in both.

`serve` opens an app at 127.0.0.1 unless it is told otherwise, so no other machine gets in. For an app that has to be reached from elsewhere, such as one in a container, there is `--address 0.0.0.0`. But the framework has no login yet: the app does not ask who sends a request. Whoever opens it to a network has to put something in front of it that asks first. `./serve` is always at 127.0.0.1. `--record` does not go together with `--address`, because a record writes everything that a client sends into a file. With an address that cannot be read, such as one with a port in it or the name of a machine, the app does not open, and says why.

For an app with a database, `./check`, the stories and `./fuzz` use `runik_test` in the Postgres of `compose.yaml`, or what `RUNIK_TEST_DATABASE` names.

## What is not guaranteed yet

- The sandbox only protects against handlers. A bug in the framework itself can still bring the app down.
- An operation that reads a whole table starts to give 500 when the data outgrows the limit. The contract has to split it into pages.
- A record keeps inputs and responses as text, secrets included. So it is for trying an app, and not for production.
- An `id` does not say which row was saved first. A client that asks only for what is "newer than the last id I saw" may miss a row that was saved later. Let it ask for a few from before that as well.
- There is no limit yet on a query that takes a lot of disk space in the database, only the 5 seconds.
