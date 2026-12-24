# 6. Handlers can use all of SQL

Proposed on 2026-12-24, and sent back on the same day: the framework should not depend on one database. A new version is being written. What follows is the first one. Task 2.0 of the plan. Nothing of this is built yet. The numbers come from a trial outside this repository. The handlers look the way [ADR 5](0005-a-handler-is-ordinary-odin.md) makes them. Once it is built, [ADR 3](0003-writes-are-saved-together.md) no longer holds.

## Why

A handler has five words for its data, and `find` only knows "equal". For anything else it has to go through the whole table: two tables together, a sum, a stretch of time, another order.

That is more to review, and it stops working. For a trial somebody who had never seen the project added a report to `notes`: how many there are, and which words are used most. It took 34 lines and passed every story. With 200 notes of 150 words it works. With 300 it answers 500, because going through all of them is more work than one request may do. Nothing says so before.

The app also keeps every row in memory. A million notes take 411 MB, and 2.3 seconds at every start.

## Decision

- **A query is a file.** Plain SQL for Postgres, one query in each file, in the folder `queries` of the app. The handler names the file and gives the values. Nothing is generated, and there is no language of our own.
- **The answer is a struct.** Each column goes into the field with its name.
- **The contract still says what an operation may touch.** Postgres itself reads each query and says which tables and columns it uses, and `./check` compares that with the contract. When the app runs, every operation has a role in Postgres that allows no more than its contract.
- **An id keeps its table.** Postgres also says which column a value is compared with. Give a query the id of a label where it wants the id of a note, and `./check` fails.
- **Rows live in Postgres**, and the app keeps none. The five words stay, as the short way to work with one row.
- **A handler that waits holds nothing.** A question to Postgres ends the run of the handler. When the answer is there, the handler starts again from its first line, and gets the answers it already had at once. A handler always does the same with the same answers, so the result is the same as if it had waited. No thread waits, and the app holds no lock.
- **Handlers that write run at the same time**, each in a transaction of its own. The transaction is `serializable`: the result is as if they had run one after the other. When two get in each other's way, Postgres stops one of them, and the framework runs it again. Whoever writes a handler does not have to think about it.

This is built in two steps. First come queries that read, for operations that only read; everything they ask is answered by Postgres, and nothing else changes. Then come queries that write, and the rows leave the memory.

## What it looks like

The example is a shop with 13 operations. The plan names ten kinds of work that five words cannot do, from two tables together to comments below comments. The shop has them all, in ten queries, and a story runs each. Its contract says what paying for an order may do:

```typespec
/** Pays an open order and takes what it needs from the stock. */
@post @route("/{id}/pay") @reads(Order, Stock) @updates(Order, Stock)
pay(@path id: Order.id): Order | NotFound | NotOpen;
```

The handler:

```odin
orders_pay :: proc(caps: ^Orders_Pay_Caps, input: Orders_Pay_Request) -> (order: Order, err: Orders_Pay_Error) {
	order = hetianxia.read(&caps.orders, input.id, Not_Found{"no such order"}) or_return
	if order.state != .open {
		return {}, Not_Open{"this order is not open"}
	}
	hetianxia.execute(&caps.sql, #load("queries/take_from_stock.sql", string), order.lines)
	order.state = .paid
	hetianxia.update(&caps.orders, order)
	return
}
```

`queries/take_from_stock.sql`:

```sql
-- Takes what the lines $1 of an order need.
update stock
set "left" = stock."left" - l.count
from (
  select item, sum(count)::bigint as count
  from jsonb_to_recordset($1) as l(item text, count bigint)
  group by item
) l
where stock.item = l.item
```

A list whose filter and order the client picks is one query as well. The contract says what they are when the client leaves them out, `sort?: OrderSort = OrderSort.newest` and `limit?: int32 = 50`:

```odin
orders_list :: proc(caps: ^Orders_List_Caps, input: Orders_List_Request) -> []Order_View {
	return hetianxia.query(&caps.sql, #load("queries/orders.sql", string), Order_View, input.state, input.from, input.until, input.sort, input.limit)
}
```

```sql
-- Orders in state $1, placed from $2 until $3. Null in one of these means all.
-- $4 says which come first, and $5 how many there are at most.
select o.id, c.name as customer, o.state, o.total, o.placed
from orders o
join customers c on c.id = o.customer
where ($1::text is null or o.state = $1)
  and ($2::timestamptz is null or o.placed >= $2)
  and ($3::timestamptz is null or o.placed < $3)
order by
  case $4 when 'newest' then o.placed end desc,
  case $4 when 'biggest' then o.total end desc,
  case $4 when 'customer' then c.name end,
  o.id desc
limit $5
```

The loop of `notes_list`, 18 lines today, becomes this. Together with the handlers of ADR 5, `notes` has 18 places where it can be wrong and not 28, and the stories of today notice every one:

```sql
-- Notes after $2 whose title contains $1, in the order they were made. At most $3.
select *
from notes
where id > $2 and position($1 in title) > 0
order by id
limit $3
```

There are three new words:

| Word | Gives |
|---|---|
| `query(&caps.sql, #load("queries/orders.sql", string), Order_View, values...)` | `[]Order_View` |
| `query_one(&caps.sql, SQL, Order_View, Not_Found{"no such order"}, values...)` | the row, or that failure, in the same form as `read` |
| `execute(&caps.sql, SQL, values...)` | how many rows changed |

A story does not change. Its last column says what became of every row, also when a query changed them:

```
2026-12-23T09:00:09Z	-	POST /orders/:id/pay	{"id":1}	200	{"id":1,"state":"paid","total":80}	[["put","stock",{"id":1,"item":"tea","left":13}],["put","orders",{"id":1,"state":"paid","total":80}]]
```

## What a reviewer sees

Every query is in a file of its own, so a new or changed one stands in the diff by itself. Next to `openapi.json` there is a new file, `queries.txt`. `./check` writes it from what Postgres says about each query, and it is in version control. Its diff shows what a query does now that it did not do before:

```
take_from_stock.sql    POST /orders/:id/pay
    reads stock (item, left), changes stock (left)

orders.sql    GET /orders
    reads orders (all columns), customers (id, name)
    goes through all of orders

send.sql    POST /orders/send
    reads orders (id, state, placed), changes orders (state)
    goes through all of orders
```

Two other lines can be there: `has a limit but no order: which rows it gives can change`, and `changes every row of orders`.

These are remarks and refuse nothing. Whether a query has a fixed order is read from its tree: that missed none of 13 queries that were wrong on purpose. Running a story twice, with the rows stored the other way round, missed 10 of them. For the whole tables `./check` asks Postgres for its plan with 20,000 made-up rows in every table. With fewer rows Postgres goes through all of them anyway.

There is less to read. The five features of [ADR 11](0011-whoever-writes-a-handler-waits-less.md) were written again with queries, and all their stories pass:

| Feature | Lines today | Lines of Odin and of SQL |
|---|---|---|
| Pinned notes, three at most | 74 | 27 + 5 |
| A trash that is emptied after 30 days | 68 | 34 + 8 |
| Labels | 47 | 30 + 8 |
| A change of a word in all titles | 41 | 20 + 20 |
| A report of the words used most | 34 | 14 + 8 |
| All | 264 | 125 + 49 |

But a reviewer has to know SQL, and some of it is hard. The change of all titles needs a query that finds two titles that would become the same, and the fast way to write that is a trick. Such a query needs its comment.

These things a reviewer can skip, because something else has checked them: that nobody can put SQL into a request, that a query touches only what the contract says, that the columns fit the struct, that an id belongs to the right table, and that two requests at the same moment do not spoil each other's work.

What `./check` refuses:

```
queries   FAILED
    shop/queries/take_from_stock.sql: it reads stock, and POST /orders/:id/pay has no @reads(Stock)
    shop/queries/report.sql: now() is something else each time. Give the query caps.now
    shop/queries/drop_labels.sql: $1 is compared with labels.note, a Note.id, and gets a Label.id
    shop/queries/old.sql: no story runs it
```

## What can go wrong, and what catches it

| What can go wrong | What catches it |
|---|---|
| A query touches a table or a row that the contract does not give | Two layers. Postgres reads every query before it may run, and nothing in the text is guessed. And the role refuses when it runs. 121 ways to get around them were tried. Our first version let 27 through. Now none gets through, and 91 are stopped twice. The rules are in [a page of their own](0006-how-sql-is-kept-inside-its-rights.md), and `./check` sends all 121 again |
| A request puts SQL into a query | The text has to be a constant. Everything else does not compile |
| The columns do not fit the struct | A story has to run every query, or `./check` fails. When the app starts, Postgres prepares every query, so the app does not open when a column is missing |
| A handler runs more than once, and does something else the second time | It cannot: the time, the input and every answer are the same. `./check` runs each story natively, where nothing starts over, and in the sandbox, where every question does. Both have to answer and write the same |
| Two handlers change the same row at the same moment | `serializable` stops one, and it runs again. A test lets 64 clients take from the same stock and counts what is left |
| One handler always loses against others | After eight tries it runs alone: the others wait until it is done |
| A handler never stops asking | At 1,000 questions the request fails with a 500. 100 questions, one after the other, take 50 ms on a Mac, and `./check` tells the reviewer when a story needs more than 20 |
| The app dies in the middle | Postgres has all of a transaction or nothing. In the trial the app was killed 40 times with `kill -9` while 24 clients paid orders: 2,429 were told that it worked, and all of those were paid |
| A query is wrong: a condition is missing, `<` should be `<=` | The step of [ADR 4](0004-stories-are-tried-on-wrong-handlers.md) makes queries wrong as well, one word at a time. In the shop that is 76 mistakes in ten queries. The 31 story lines of the trial notice 41 of them, and `./check` names the others |
| Text is sorted or compared in another way on another machine | The database is made with `C.UTF-8`, which is the same everywhere and the same as in Odin. The app does not open on a database with another one. The order of a language has to be asked for in the query, where a reviewer sees it |
| A query gets slow when the table grows | `queries.txt` says which ones go through a whole table. Postgres stops a query after 5 seconds, and a wait for a lock after half a second. One that takes long gets a connection of its own, so short ones do not wait behind it |
| Postgres goes away and comes back | Requests that wait for it get a 503 that says the change may not be saved, as today. A test stops Postgres in the middle of a load |

The trial found a mistake in its own example. An order with the same item in two lines took only one of them from the stock, because `update ... from` changes a row once, however many lines fit. The query above has a sum for that reason. A story with such an order finds it.

## What it gives

Requests per second from 64 clients. The server has four cores of an Apple silicon Mac, Postgres three, both in Docker. Axum and Gin do the same with the same queries.

| The shop | This | Axum | Gin |
|---|---|---|---|
| One order with its customer | 84,200 | 72,500 | 47,200 |
| A list with filter and order | 12,200 | 11,600 | 11,600 |
| Orders of a customer with the sum so far | 25,500 | 20,800 | 19,700 |
| Paying | 10,800 | 9,300 | 7,900 |
| Adding to the stock | 20,100 | 22,800 | 21,200 |
| A bit of everything | 21,700 | 19,400 | 18,300 |

| `notes` | This | Axum | Gin | Fastify | Spring Boot |
|---|---|---|---|---|---|
| One note | 96,900 | 110,600 | 89,500 | 71,400 | 50,100 |
| A page of 50 notes | 55,000 | 37,100 | 37,400 | 35,600 | 30,100 |
| Making a note | 25,200 | 29,000 | 26,100 | 24,400 | 24,500 |

With one client a request takes between 5% less and 13% more time than with Axum.

## What it costs

- **What lives in memory today gets slower**, because Postgres has to be asked. Today `notes` gives 397,000 single notes a second and 179,000 pages, and makes 48,800 notes. The table above has what is left of that: a quarter, a third and a half. In return the data may be larger than the memory, and the start does not get longer with every row.
- **Many requests that change the same few rows get in each other's way.** When 64 clients all pay for the same ten things, the shop does 2,700 a second and Axum 4,100. Gin does 2,500.
- **A small table was faster in memory.** With 10,000 notes the change of all titles takes 7 to 9 ms and not 1. With 100,000 the old way fails.
- **The number of a row no longer says when it was saved.** Two notes that are made at the same moment can be saved in the other order. A client that only asks for what is newer than the last id it has seen can miss one, so it has to look back a little. Numbers can also be skipped.
- **Every app needs a Postgres, and stories too.** Today `./check` can do without for everything but the tests of the framework. A story line takes about 1 ms on a Mac.
- **More of it is ours to get right.** About 2,000 lines come: 900 for asking Postgres, 450 for handlers that start again, 600 for reading a query. The rows in memory and the saving in groups go, about 700 lines.
- **Text rules are those of Postgres.** `\s` in a query does not mean the same as `strings.fields` in a handler: Postgres does not split at two of the rare kinds of space. No story of the trial would have noticed.

## Rules of the plan that should change

- **"A story gives the same, also when the SQL has `now()`, `random()` or a sequence."** Better: such a query is refused. `caps.now` is a value like any other, and then a reviewer sees where the time comes from. Postgres itself knows which of its functions can change their answer, so there is no list to keep. Together with a few names that ask about the system, 643 of 3,238 are refused.
- **`@index` moves from task 2.6 into the first step, and `@unique` from 2.3 into the second.** Three of the five features above need an index, and a reviewer has to see it. `on conflict` needs a unique one to work at all.

## What else there was

- **The same files, and a tool that makes a procedure with types for each.** Then the compiler finds a column that does not fit, and not `./check` a second later. But there is one more generator and one more file to keep in step, and the tool needs a running Postgres.
- **SQL in the handler itself.** Shorter for a query of one line. It would even compile: the text is a constant there too. But a reviewer would have to look for it, and nothing else could open it.
- **A bigger `find`, with ranges, an order and joins.** No SQL to know, and rows could stay in memory. But that is a small language of our own, always one step behind: no sums so far, no comments below comments, no search in text.
- **A thread that waits for Postgres.** That is what the trial did first. One request took 0.05 to 0.08 ms longer, and 64 clients got 10 to 20% less.
- **Let wasmtime hold a handler that waits.** Then it need not start again. But every request that waits keeps its instance and its stack, and there can be thousands.
- **A cache in memory for some tables.** The plan allows it, and also allows to leave it out while no app is slow. We leave it out. With an index in memory, one row is found four times as often as in Postgres, 267,000 against 66,000 times a second among a million. But the app would have to hear of every change that somebody else makes to the table. Nothing here stands in the way: it would be a word in the contract, and no handler would change. The numbers are in [ADR 13](0013-json-goes-sixteen-bytes-at-a-time.md).
- **No `serializable`, and handlers lock what they read.** This is what most apps do, and it is faster when everybody wants the same rows. Then every handler has to be right about it, and no story can show when one is not.

## Questions of the plan

- **When does somebody find out that a query does not fit its struct?** In `./check`: every query has to be run by a story, and the names and types are compared before the first row. Not when it compiles. When the app starts, it finds out that a table or a column is missing.
- **How does one write a query whose form depends on the user?** With values, as in `orders.sql`: a filter that is null does not count, and `case $4` picks the order. Postgres plans with the values, so it still uses the right index: 0.04 to 0.1 ms with 200,000 orders. The text itself never changes.
- **Do people still declare the rights, or does a machine read them from the SQL?** People declare them in the contract. The machine reads the SQL and says when the two differ, also when a right is there and nothing uses it.
- **Can Postgres enforce rights and owners by itself, and what does that cost?** Yes. A role for each request takes 15% inside Postgres, and nothing that could be measured over HTTP. Rows of an owner (row-level security) take 27% for one row and 6% for a page of 50. Owners are task 2.3.
- **Can several handlers write at the same time, and what if they change the same row?** Yes. One is stopped and runs again, by itself. A query that finds its rows by a unique key and reads nothing else does not have to be stopped: there Postgres lets one wait for the other.
- **How do we know which rows a query has changed?** Postgres says so, through triggers that only exist in the database of `./check`. They also see what a CTE, an upsert or a cascade changes. A running app does not have them and does not need them.
- **Does a story need Postgres, and how much slower does that make `./check`?** Yes. Every file of stories runs in one transaction that is undone at the end, so nothing is left. 31 lines take about 30 ms, natively and in the sandbox each.
