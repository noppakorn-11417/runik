# 6. An app picks its database, and its handlers can use all of its SQL

Proposed on 2026-12-24. Task 2.0 of the plan. Nothing of this is built yet. This is the second version: the first one tied the whole framework to Postgres. The numbers come from trials outside this repository. In one of them a core and two adapters ran two apps, with the same handlers and the same stories on both databases. What reads a query before it may run was tried by itself. The handlers look the way [ADR 5](0005-a-handler-is-ordinary-odin.md) makes them.

## Why

A handler has five words for its data, and `find` only knows "equal". For anything else it has to go through the whole table: two tables together, a sum, a stretch of time, another order. That is more to review, and it stops working. In a trial somebody added a report to `notes`: how many there are, and which words are used most. It took 34 lines and passed every story. With 300 notes of 150 words it answers 500, because going through all of them is more work than one request may do. Nothing says so before.

Two more things hold an app back. It keeps every row in memory, 411 MB for a million notes. And the only database it can use is Postgres, so the smallest app needs a server next to it.

## Decision

**The framework becomes a core and adapters.** The core knows what a request, a handler, a table and a story are. It names no database. An adapter is a package for one database. It belongs to the framework and not to the app. An app picks one adapter in its contract, or none. The first two are for SQLite and Postgres.

- **SQL of that database, as it is.** Nothing is translated, there is no ORM, and extensions can be used.
- **A query is a file**, one file for each, in the folder `queries` of the app. The handler names the file and gives the values. The text has to be a constant, so nothing from a client can be in it. Anything else does not compile.
- **The answer is a struct.** Each column goes into the field with its name.
- **The contract still says what an operation may touch.** The database itself reads every query and says which tables and columns it uses, and `./check` compares that with the contract. When the app runs, the database refuses what goes further.
- **The framework keeps no rows.** The start of an app no longer gets longer with every row.
- **A handler that waits holds nothing in the app.** A question that is not answered at once ends the run of the handler. When the answer is there, the handler starts again from its first line, and gets the answers that it already had. The same answers always lead to the same result. No thread waits, and nobody waits for a lock of the framework. Only the database keeps the rows that a request has changed until they are saved, as it does for every app.
- **What is another value every time is refused in SQL**, such as `now()` and `random()`. A handler gives `caps.now` as a value. A reviewer then sees where a time comes from. Which functions pass, and why, is in the pages about the two adapters.
- **Stories run on the database of the app**, and never on another one because that is faster.
- **A request may ask 1,000 questions.** After that it fails.

### Who has what

| | The core, `hetianxia` | An adapter, `hetianxia/sqlite` or `hetianxia/postgres` |
|---|---|---|
| Handlers | The words `read`, `exists`, `find`, `create`, `update`, `drop`, `query`, `query_one` and `execute`. They are the same for every database | Answers the questions behind the words |
| The contract | `@table`, `@reads` and the other rights, `@index`, `@unique` | Makes tables and indexes that fit it |
| A request | JSON, the rules of a field, the sandbox, starting a handler again, the log | Connections, transactions, saving |
| Checking | Stories, `replay`, `./fuzz`, comparing a query with the contract | Reads a query and says what it does |

### The line between them

An adapter is a struct of procedures, as an allocator and a logger are in Odin:

```odin
Adapter :: struct {
	name:     string, // as in @database("...")
	can:      Abilities, // of the six below
	open:     proc(app: ^App, address: string) -> (problem: string), // makes the tables fit, reads every query
	close:    proc(app: ^App),
	describe: proc(app: ^App, q: ^Query) -> Description, // what a query does, for ./check and the reviewer
	begin:    proc(t: ^Turn) -> Step,
	ask:      proc(t: ^Turn, q: ^Ask) -> Step, // one question of a handler
	finish:   proc(t: ^Turn, keep: bool) -> Step, // save, or make it as if the request had not been
	trying:   ^Trying,
}

// Trying is what stories, replay and ./fuzz need besides. They never touch the rows of a real app.
Trying :: struct {
	empty:   proc(app: ^App) -> (problem: string),
	changed: proc(t: ^Turn) -> []Write, // which rows a request changed, and what they are now
	apply:   proc(app: ^App, writes: []Write) -> (problem: string),
}
```

`begin`, `ask` and `finish` say how it went: done, not yet, another request was in the way, or refused. The core does the rest. After "not yet" it lets go of the handler and starts it again later. Postgres answers like that. SQLite is a part of the program and is done at once, so there a handler runs only once. It starts again there in a single case: when a query is slow, the request moves to another thread, so that others do not wait for it.

This is the line that the two adapters of the trial were built on. Only `Trying` was not a struct of its own there.

### What every adapter has to be able to do

| | SQLite | Postgres |
|---|---|---|
| 1. Say which tables and columns a query touches | While it reads a query, it asks the adapter about each one | Its own tree of the query |
| 2. Refuse what is outside the rights when a query runs | It asks again, with the rights of the operation | A role for every operation |
| 3. Say which rows changed, and what they are now | It calls the adapter for every row | Triggers that are only there while stories run |
| 4. Undo, also the next id | A savepoint | A transaction, and the counters are put back |
| 5. Refuse what is another value every time | It knows its functions, and the clock that it asks is ours | It knows which of its functions can change their answer |
| 6. Make rows of others look as if they were not there, for task 2.3 | A view that takes the place of the table | Row-level security |

All six were tried on both, and there is one gap: SQLite has no upsert on a table with owners. The pages about [SQLite](0006-the-sqlite-adapter.md) and [Postgres](0006-the-postgres-adapter.md) have the rules, the attacks that were tried on them, and what is left.

An adapter says which of the six it has. Without one of the first four no app opens on it, because nobody could check a query or run a story. Without the fifth, `queries.txt` says in its first line what nobody has checked. Without the sixth, no app opens that has owners.

## What it looks like

One line in the contract of `notes` picks the database. And no two notes may have the same title:

```typespec
@service(#{ title: "Notes" })
@database("sqlite")
namespace Notes;

@table("notes")
model Note {
  id: Id;
  @unique(TitleTaken) title: string;
  body: string;
}
```

The database keeps the title unique, also when two requests come at the same moment. Whoever comes second gets the failure `TitleTaken`, a 409. The handler has nothing to do for that. With `@unique` alone nobody is meant to run into it, and an operation that does answers 500.

So `notes_rename` loses the loop that looked for the title, and the one in `notes_list` becomes a query:

```odin
notes_list :: proc(caps: ^Notes_List_Caps, input: Notes_List_Request) -> []Note {
	return hetianxia.query(&caps.sql, #load("queries/list.sql", string), Note, input.q, input.after.? or_else 0, input.limit)
}

notes_rename :: proc(caps: ^Notes_Rename_Caps, input: Notes_Rename_Request) -> (note: Note, err: Notes_Rename_Error) {
	note = hetianxia.read(&caps.notes, input.id, Not_Found{"no such note"}) or_return
	note.title = input.title
	hetianxia.update(&caps.notes, note)
	return
}
```

`queries/list.sql`:

```sql
-- Notes after ?2 whose title contains ?1, in the order they were made. At most ?3.
select id, title, body
from notes
where id > ?2 and instr(title, ?1) > 0
order by id
limit ?3
```

To move `notes` to Postgres, `@database("postgres")` goes into the contract, `$1` and `position($1 in title) > 0` go into this file, and `./generate` runs. The handlers and the stories stay as they are, to the last letter. That is how both apps ran in the trial.

### Harder work

The plan names ten kinds of work that five words cannot do, from two tables together to comments below comments. The second app of the trial is a shop that has them all, in 13 operations and ten queries, and stories run each of them on both databases. This is how an order is paid:

```typespec
/** Pays an open order and takes what it needs from the stock, which has to have all of it. */
@post @route("/{id}/pay") @reads(Order, Stock) @updates(Order, Stock)
pay(@path id: Order.id): Order | NotFound | NotOpen | NotInStock;
```

```odin
orders_pay :: proc(caps: ^Orders_Pay_Caps, input: Orders_Pay_Request) -> (order: Order, err: Orders_Pay_Error) {
	order = hetianxia.read(&caps.orders, input.id, Not_Found{"no such order"}) or_return
	if order.state != .open {
		return {}, Not_Open{"this order is not open"}
	}
	items := make([dynamic]string)
	for line in order.lines {
		if !slice.contains(items[:], line.item) {
			append(&items, line.item)
		}
	}
	// A row that is missing or has too little left does not change. Then the failure undoes the others too.
	if hetianxia.execute(&caps.sql, #load("queries/take_from_stock.sql", string), order.lines) != len(items) {
		return {}, Not_In_Stock{"the stock does not have every item of this order"}
	}
	order.state = .paid
	hetianxia.update(&caps.orders, order)
	return
}
```

`queries/take_from_stock.sql`, for Postgres this time:

```sql
-- Takes what the lines $1 of an order need, where there is enough. Two lines with the same item count together.
update stock
set "left" = stock."left" - l.count
from (
  select item, sum(count)::bigint as count
  from jsonb_to_recordset($1) as l(item text, count bigint)
  group by item
) l
where stock.item = l.item and stock."left" >= l.count
```

`execute` says how many rows changed, and that number has to be used, or the handler does not compile. In the first version of this proposal nobody looked at it: an order for an item that the stock does not know was paid, and nothing was taken.

A story looks as it does today. Its last column says what became of every row, also when a query changed them. Here the order needs 2 of tea and 3 of milk:

```
# There is enough tea and not enough milk, so nothing is taken and the order stays open.
2026-12-24T09:00:04Z	-	POST /orders/:id/pay	{"id":1}	409	{"error":"not_in_stock","message":"the stock does not have every item of this order"}	-
2026-12-24T09:00:06Z	-	PUT /stock/:item	{"item":"milk","count":1}	200	{"id":2,"item":"milk","left":3}	?
2026-12-24T09:00:07Z	-	POST /orders/:id/pay	{"id":1}	200	{"id":1,"state":"paid","total":90}	[["put","stock",{"id":1,"item":"tea","left":8}],["put","stock",{"id":2,"item":"milk","left":0}],["put","orders",{"id":1,"state":"paid","total":90}]]
```

(An order has a few more fields, which are left out here.)

Which rows are found fast stands in the contract as well, because a reviewer has to see it:

```typespec
@table("orders")
@index("customer", "placed")
@index("state", "placed")
model Order { id: Id; customer: Customer.id; state: OrderState; total: int64; placed: utcDateTime; lines: Line[]; }
```

### An app without a database

It has no `@table`, so it has no `@database`, and nothing of a database is in its program:

```typespec
@service(#{ title: "Hello" })
namespace Hello;

@get @route("/hello")
greet(@query @maxLength(40) name?: string = "world"): Greeting | TooLoud;
```

## What a reviewer sees

Every query is in a file of its own, so a new or changed one stands in the diff by itself. Next to `openapi.json` there is a new file, `queries.txt`. `./check` writes it from what the database says about each query and from how the handler calls it. It is in version control, and a human accepts a change of it with `./accept`, as with the contract. Its diff shows what a query does now that it did not do before:

```
take_from_stock.sql    POST /orders/:id/pay, shop.odin:43
    $1 is order.lines
    reads stock (item, left), changes stock (left)
    goes through all of stock

orders.sql    GET /orders, shop.odin:9
    $1 is input.state, $2 is input.from, $3 is input.until, $4 is input.sort, $5 is input.limit
    reads orders (all columns), customers (id, name)
    goes through all of orders
    sorts customers.name without a language: names that start with เ แ โ ใ ไ come after ฮ
```

These other remarks can be there. They refuse nothing:

- `changes every row of orders`, for an `update` or a `delete` without `where`
- `has a limit but no order: which rows it gives can change`
- `cuts orders.placed into days without a time zone: a day starts at 07:00 in Thailand`
- `nobody has checked which column $2 is compared with`

A reviewer can skip these things, because something else has checked them: that no client can put SQL into a query, that a query touches only what the contract says, that the columns fit the struct, that an id belongs to the right table, that nobody forgot to look how many rows changed, and that two requests at the same moment do not spoil each other's work.

What `./check` refuses:

```
queries   FAILED
    shop/queries/take_from_stock.sql: it reads stock, and POST /orders/:id/pay has no @reads(Stock)
    shop/queries/report.sql: now() is another value every time. Give the query caps.now
    shop/queries/drop_labels.sql: $1 is compared with labels.note, a Note.id, and gets a Label.id
    shop/queries/old.sql: no story runs it
```

### Text and time

**Text** is sorted by its bytes when a query does not name a language. That is the same everywhere, and wrong for people. `order by name collate th` sorts as in Thailand, on both databases.

**Time.** A connection is always in UTC. An order from 06:30 on the 24th in Thailand is then counted on the 23rd, so a query that makes days has to name the time zone: `placed at time zone 'Asia/Bangkok'` in Postgres, `'+7 hours'` in SQLite.

**The log** of a handler that starts again comes out once. The core keeps the lines until the request is over.

## What can go wrong, and what catches it

| What can go wrong | What catches it |
|---|---|
| The core starts to depend on a database, and nobody notices | A test reads every file of the core, comments too, and fails where one names a database. `./check` also builds an app without a database after deleting all adapters |
| The two adapters do not do the same | One set of tests runs on both, 52 in the trial, and only through the line above. `notes` and the shop run the same handlers and stories on both |
| A query touches a table or a row that the contract does not give | Two layers on both databases: one when the query is read, one when it runs. 121 ways to get around them were tried on Postgres and 78 on SQLite. None gets through, and `./check` sends them all again |
| The columns do not fit the struct | A story has to run every query, or `./check` fails. When the app starts, the database reads every query again, so the app does not open when a column is missing |
| A handler runs more than once, and does something else the second time | It cannot: the time, the input and every answer are the same. `./check` runs each story natively, where nothing starts again, and in the sandbox, where every question does. Both have to answer and write the same |
| Two requests make the same unique value at the same moment | 40 clients asked for the same title at once, on both databases, also with two programs on one database. One got 200, 39 got 409, and there was one row |
| Two handlers change the same row at the same moment | On SQLite they cannot, because one write runs at a time. On Postgres the transactions are `serializable`: one is stopped and runs again, and after eight tries it runs alone |
| The app dies in the middle | It was killed with `kill -9` while 16 clients wrote. 2,287 requests had got a 200 on Postgres and 3,374 on SQLite, and nothing of those was missing |
| A query is wrong: a condition is missing, `<` should be `<=` | The step `caught` of [ADR 4](0004-stories-are-tried-on-wrong-handlers.md) makes queries wrong as well, one word at a time. In the shop that is 76 mistakes in ten queries. The 31 story lines of the trial notice 41 of them, and `./check` names the others |
| A query gets slow when the table grows | `queries.txt` says which ones go through a whole table. A query is stopped after 5 seconds, and a change on SQLite after 1, because every other change waits for it. Others who read do not have to wait: with a report over 400,000 orders going on in SQLite, 99 of 100 requests for one order took less than 3.3 ms. Without the rule for slow queries it was 1,317 |
| An adapter itself has a mistake | The set of tests says what an adapter is. It runs on macOS and on Linux, and under AddressSanitizer. In the trial a mistake with memory passed everything on macOS and only showed on Linux |
| A handler never stops asking | It ends at 1,000 questions. 100 questions take 50 ms on Postgres, and `./check` tells the reviewer when a story needs more than 20 |
| The database goes away and comes back | Requests that wait for it get a 503 that says the change may not be saved, as today |

## What it gives

Requests per second. The app has four cores of an Apple silicon Mac, all in Docker. The others do the same work with the same queries on the same database.

**SQLite, 64 clients at once.** 200 means saved in all of them.

| | This | Axum | Gin | Fastify |
|---|---|---|---|---|
| `notes`: one note | 226,900 | 109,600 | 145,700 | 198,800 |
| `notes`: a page of 50 | 116,000 | 42,000 | 39,000 | 66,800 |
| `notes`: making a note | 77,800 | 1,600 | 1,600 | 2,600 |
| Shop: one order with its customer | 142,500 | 24,900 | 68,200 | 68,600 |
| Shop: a list with filter and order | 21,800 | 4,800 | | |
| Shop: orders of a customer with the sum so far | 17,600 | 11,800 | 8,800 | 12,000 |
| Shop: paying | 5,400 | 1,200 | 1,100 | 1,100 |
| Shop: a bit of everything | 9,000 | 5,100 | 5,300 | 3,500 |

The others save every write by itself, and the disk decides how many that can be: here a save took 0.4 ms. The adapter saves all that wait at once. The list was measured by itself against Axum, on fresh data: in the other loads this one had written ten times as many orders, and then a list has more to go through.

**Postgres, 64 clients at once.**

| | This | Axum | Gin |
|---|---|---|---|
| `notes`: one note | 96,900 | 110,600 | 89,500 |
| `notes`: a page of 50 | 55,000 | 37,100 | 37,400 |
| `notes`: making a note | 25,200 | 29,000 | 26,100 |
| Shop: one order with its customer | 84,200 | 72,500 | 47,200 |
| Shop: a list with filter and order | 12,200 | 11,600 | 11,600 |
| Shop: orders of a customer with the sum so far | 25,500 | 20,800 | 19,700 |
| Shop: paying | 10,800 | 9,300 | 7,900 |
| Shop: a bit of everything | 21,700 | 19,400 | 18,300 |

These are from before the framework was cut in two. Afterwards the same 15 loads ran between 0.86 and 1.15 times as fast, and in the middle the same.

The plan asks for 80% of the faster one of Axum and Gin. Every line of both tables has that. One load does not: 64 clients on Postgres who all pay for the same ten things get 66%.

## What it costs

- **`notes` gets slower than today**, because its rows are in memory today. One note goes from 397,000 a second to 226,900 on SQLite and 96,900 on Postgres. Making a note goes from 48,800 to 77,800 and 25,200.
- **More code is ours to get right.** The framework has 4,700 lines today. In the trial the core has 5,100, SQLite 1,500 and 400 for its library, and Postgres 1,700. Reading what a Postgres query does comes on top, about 600.
- **A reviewer has to know SQL**, and some of it is hard. Such a query needs its comment.
- **SQL is not the same on both.** All ten queries of the shop had to be written twice. Three of the ten kinds of work are weaker on SQLite: searching in text, changing several rows and getting them back, and JSON in a column. And a list whose filter and order the client picks has 14 lines on Postgres and 24 on SQLite, which decides how to run a query before it knows the values.
- **Many requests that change the same few rows get in each other's way on Postgres.** When 64 clients all pay for the same ten things, the shop does 2,700 a second and Axum 4,100. Gin does 2,500.
- **The number of a row no longer says when it was saved.** On Postgres two notes that are made at the same moment can be saved in the other order, and numbers can be skipped. A client that only asks for what is newer than the last id it has seen can miss one, so it has to look back a little.
- **The journal goes.** See question 8.

## In which order

`./check` and `./gate/run` pass after each step, and each is pushed by itself.

| | What | Done when |
|---|---|---|
| 1 | The line, and SQLite behind it for `read`, `exists`, `find`, `create`, `update` and `drop`. `@index` and `@unique`. Stories, `replay` and `./fuzz` on it. `notes` moves to SQLite, and the rows leave the memory | The core builds with no adapter. An app without a database passes `./check`. `notes` runs and passes `./check` without Docker |
| 2 | Queries on SQLite, that read and that write, with the rights, `queries.txt` and SQL that is made wrong. The shop | The ten kinds of work have stories. The 78 attacks are stopped. `queries.txt` names every query that goes through a whole table, and every change without `where` |
| 3 | Postgres: the words, the queries, handlers that start again | The same tests pass on both, on macOS and on Linux. `notes` and the shop run the same handlers and stories on both. The 121 attacks are stopped |

**SQLite comes first** for three reasons. It answers at once, so the core can be cut without handlers that start again. `./check` needs no Docker from then on, and its stories take 20 ms and not 500. And two of the six abilities were hardest there, so the line is tried on the harder one first. Until step 3 no app can use Postgres. Today only `notes` does.

Step 1 also moves to a newer Odin. Two changes of ours to its HTTP server and its timers are part of Odin now, and the numbers above were measured with them. `./check` and `./gate/run` pass with it.

## What else there was

- **Only Postgres, the first version of this proposal.** Less to build, and everything could use what Postgres is good at. But every app needs a server, trying one out needs Docker, and an app that wants something else has to leave the framework.
- **One language for all databases**, an ORM or SQL that the framework translates. Then a query would move from one database to the other. But nobody could use what makes a database good, the language would always be one step behind, and a reviewer would have to know what becomes of it.
- **Words that belong to an adapter**, such as `postgres.read`. The core would be smaller. But then every handler names its database, and `notes` would exist twice.
- **The adapter is picked when the app starts**, not in the contract. One program for all databases. But the SQL is written for one of them, so nothing would be won, and the libraries of all would be inside.
- **An adapter as a program of its own.** Anybody could write one in any language. But each question would go from one program to another, and that takes longer than all of SQLite.
- **SQL in the handler itself.** Shorter for a query of one line. But a reviewer would have to look for it, and nothing else could open it.
- **A cache in memory for some tables.** It comes back when there is an app that is too slow. Nothing here stands in the way.
- **Handlers that lock what they read, and no `serializable`.** This is what most apps do on Postgres, and it is faster when everybody wants the same rows. But then every handler has to be right about it, and no story can show when one is not.

## Questions of the plan

1. **Do words like `read` belong to the core or to an adapter, and what does a handler call?** To the core. A handler always says `hetianxia.read(...)`, whatever the database is. So round 1 of ADR 5 can start.
2. **Do `@table` and the rights still belong to the core? And an app without a database?** Yes. They describe the app, and an adapter makes a database fit them. An app without `@table` names no database and has none inside.
3. **What has to change to move to another database?** The line `@database("...")`, and the `.sql` files. Then `./generate`. No handler and no story. The rows themselves have to be moved by hand.
4. **How does SQLite do 5 and 6?** For 5 SQLite marks `random()` and the like as changing, and those are refused. For the clock it has to ask, and it asks one of ours, so `'now'` is found however it is spelled. For 6 a view with the name of the table only shows the rows of the caller. Upsert does not work there and is refused. All of it was tried, see [the page about SQLite](0006-the-sqlite-adapter.md).
5. **SQLite does not say which column a value is compared with. Who finds an id of the wrong table?** The adapter does. SQLite can show the small program that it makes of a query, and there one can follow a value to the column. It found 17 of 17 wrong queries and had nothing against 21 right ones. Where it cannot follow, `queries.txt` says that nobody has checked it.
6. **Does a handler start again on SQLite?** No, it runs once. Only when a query takes longer than about 3 ms, the request starts again on a thread for slow ones.
7. **Is there still a use for saving many requests together, ADR 3?** Yes, in the SQLite adapter. One thread writes, takes all that wait and saves them once: 14,400 notes a second instead of 250 when the disk really has to write. Postgres does that by itself, so ADR 3 ends there.
8. **What is left of the journal, `journal.tsv`, `replay` and `./fuzz`?** The journal in the database and the file go. In their place `serve --record <file>` writes every request as a line of a story, with what it changed. That is for trying things out, and off in production. `replay` starts on an empty database, sends every request of the file to today's handlers and names each difference. After each line it takes over what the file says, so one difference does not cause the next. `./fuzz` stays as it is. Task 4.7 can make stories from the same file.
9. **Can two programs use one database at the same time?** Yes, on both. For SQLite they have to be on the same machine. Two at once kept a title unique and lost nothing.
10. **What about a database that cannot do all six?** See above: the first four are a must, and for the others the reviewer is told or the app does not open.
11. **How many steps, and which adapter first?** Three, and SQLite first. See above.
12. **How fast is each adapter next to apps on the same database?** See the tables: faster nearly everywhere, and with at least 80% where it is not, except for the one load that is named there.

## Rules of the plan that should change

- **"Every adapter has to be able to do all six."** Better: what it cannot do, it refuses and says so. SQLite cannot upsert into a view, and a way around it costs 0.2 ms for every request.

## To decide

- **`notes` moves to SQLite**, so that `./serve` and `./check` of this repository need no Docker. The shop is the example for Postgres. If you want it the other way round, only two lines change.
