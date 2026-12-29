# Architecture

Each connection belongs to one thread, and so does every request that comes in on it. A request becomes a turn: an operation, its input and the time go in, and a status, an answer and changed rows come out. When a handler has to wait for the database, its run ends right there. When the database has answered, the handler starts again from its first line, and what it has asked before is answered at once. So its thread serves other requests meanwhile, and all that is kept of a handler that waits is what it has asked and what it has heard.

An app is a contract, handlers and stories. The contract, `contract.tsp`, says what every operation takes, what it answers and what it may touch. A handler is the procedure behind one operation. A story is a file with requests and what has to come back, and it is how an app is tested.

[SPEC.md](SPEC.md) says what a turn guarantees, and [AGENTS.md](AGENTS.md) how to write an app. This page says how the code does it.

## Follow a request

1. **Take the connection.** One thread of the server gets it, and it stays with this thread until it closes. What a request waits for comes back to the event loop there, so a request ends on the thread where it began.
2. **Find the operation.** The method and the path pick an operation of the contract. When it needs a login, the token of the request is opened now, before a long body is read. Then the path, the query and the body become the input. What does not fit the contract is answered here, with 400, 401, 404 or 405, and no handler hears of it.
3. **Run the handler.** It runs in a WebAssembly sandbox. Its `caps` hold the rights that the contract gives it, and they are its only way to data. A word such as `runik.read` puts a question, and the adapter of the app's database answers it. Steps that the contract puts before the handler or after it run in the same way, one after the other.
4. **Save, then answer.** When the handler has returned, the adapter saves what it wrote. Only then does the client get its answer. When the handler returns a failure, nothing of what it wrote stays.

## Dependency rule

The core names no database. It is every file that lies directly in [runik/](runik). A test reads all of them, and fails when the name of a database turns up. What the core knows of a database is the struct `Adapter` in [adapter.odin](runik/adapter.odin): its name, how to open and close it, how to begin, ask and finish a turn, and two more for the stories and the checks. The package of an adapter gives its `Adapter` to the core before `main` starts, so an app picks its database with one import, which `./generate` writes from `@database("postgres")` or `@database("sqlite")` in the contract. An app without a database, such as [apps/hello/](apps/hello), has no adapter. The module with the handlers does not have that import, so they are built the same way for every database. In the other direction an adapter may use what the core knows of tables, rows and JSON.

Each library that does not come from Odin is there for one purpose:

| Library | For | How it gets into an app |
|---|---|---|
| [skadi](https://github.com/noppakorn-11417/skadi-http) | HTTP/1.1, and the event loop of every thread | its source is in [runik/skadi/](runik/skadi) |
| wasmtime | the sandbox | in every program of `./release` and `./dev` |
| SQLite | the adapter of SQLite | in the program of an app that picks it |
| libpq | the adapter of Postgres | loaded when the app opens |
| OpenSSL 3 | `serve --https` | loaded when the app opens with it |
| brotli, libdeflate | `serve --compress` | in every program |

[setup](setup) pins the compiler and everything that goes into a program. Reading a contract needs Node, and no program has any of that.

A handler may depend on far less: the words of [words.odin](runik/words.odin), and about 50 procedures of Odin's `core`. [vocabulary.txt](vocabulary.txt) has the name of each, and the lint, a step of `./check`, refuses all others.

## Layering

| Responsibility | Where |
|---|---|
| The example apps: contracts, handlers, queries, pages, stories | [apps/notes/](apps/notes), [apps/shop/](apps/shop), [apps/arena/](apps/arena), [apps/teams/](apps/teams), [apps/hello/](apps/hello) |
| From `contract.tsp` to Odin and OpenAPI | [runik-tsp/](runik-tsp) |
| What handlers and generated contracts are written with | `words.odin`, `question.odin` and `contract.odin` in [runik/](runik) |
| Turns, input and answers, the sandbox, stories, the log | the other files of [runik/](runik) |
| One database each: tables, rights, queries, transactions | [runik/postgres/](runik/postgres), [runik/sqlite/](runik/sqlite) |
| What every adapter has to do, as tests | [runik/suite/](runik/suite) |
| What the router has to answer, as tests | [runik/router_suite/](runik/router_suite) |
| The server in front: the port, the threads, and reading requests and writing answers | [runik/skadi/](runik/skadi) |
| The server behind it: what a request goes through, streams, long bodies, TLS | [runik/http/](runik/http), [runik/https/](runik/https) |
| The two of them together | [runik/host.odin](runik/host.odin) |
| WebSockets: who is connected and what waits for them, and their frames | [runik/live/](runik/live), [runik/ws/](runik/ws) |
| Whoever waits for a socket: a connection to Postgres, a WebSocket | [runik/waits/](runik/waits) |
| Timers, and what one thread tells another | `core:nbio` of Odin |
| `./check`, and ways to break an app that it has to notice | [tools/](tools), [gate/](gate) |

An adapter knows nothing of HTTP, and the server nothing of turns. [serve.odin](runik/serve.odin) makes a turn of a request, [messages.odin](runik/messages.odin) makes one of each message of a WebSocket, [pipe.odin](runik/pipe.odin) one of each piece of a stream, [listen.odin](runik/listen.odin) looks after those who only listen, and [turn.odin](runik/turn.odin) takes a turn through the handler and the adapter.

`words.odin`, `question.odin` and `contract.odin` are compiled twice: into the program, and into the module that runs in the sandbox. `guest.odin` is only in the module, and every other file only in the program.

There are two servers in one, on the same threads. [skadi](runik/skadi) is in front. It has the port, reads what comes and writes what goes out, with few calls to the kernel for each request. Behind it is a copy of Odin's own `core:http/server` with a few changes, which stand at the top of [server.odin](runik/http/server.odin). It knows what a request goes through: who is calling, files, compression, streams. A request reaches it in one of two ways, and [host.odin](runik/host.odin) decides which:

- **As a visit.** skadi has read the request, and sends the answer. In between it goes through the same procedures as a request that came to the server behind. This is the way of nearly all of them.
- **Handed over.** Whoever asks for more than one request and one answer goes to the server behind with the whole connection, and with every byte that was read of it, and stays there: a WebSocket, a stream, a body of more than 64 KB, and a body that somebody sends who may have to log in first, when it is longer than 16 KB or nobody knows how long it is. [guest.odin](runik/http/guest.odin) takes both kinds in.

A client cannot tell the difference, and a test sends 80 kinds of requests to both servers to see to that. HTTPS has its own port in the server behind. `./dev` has only that one, because it takes over the port from the program before.

A thread sleeps in the event loop of skadi. That one also waits for the sockets of Postgres and of WebSockets ([waits](runik/waits)), so one call to the kernel is for all of them. The event loop of `core:nbio` goes round inside of it whenever something is there: it has the timers, what other threads tell, and the connections of the server behind. On Linux that one is always epoll, also when skadi has io_uring: a ring inside of another loop does not say everything that happens in it, and on Linux 7.0 its clients waited for ever (`IN_FRONT` in [host.odin](runik/host.odin)).

[live](runik/live) takes over the connection of a request that wants a WebSocket, and keeps it on its thread. It knows what came and what waits to go out, but not what a message means: a procedure of the `Address` gets each one, and the next comes when that says so. [ws](runik/ws) finds the messages in the bytes. It does no I/O and takes no memory. When something comes for many at once, they take it in rounds: first all of them receive, then all are answered, and then everything is sent. That is because the kernel and the sandbox push each other out of the caches of the processor. A room is a name, and [rooms.odin](runik/live/rooms.odin) knows who sits in it on which thread. One lock, held for as long as it takes to look up a room and to leave the news with each of its threads, puts everything that is told into one order for everybody. Each thread makes one frame of it and gives that to all who sit there. With HTTPS the server hands over the TLS of the connection too. Then [direct.odin](runik/live/direct.odin) asks that instead of the socket. It never waits, and says what the socket has to be ready for before it makes sense to ask again. For the server such a connection still counts: when it spreads new ones over the threads, for the memory that a thread may hold, and when the thread ends.

No client can keep what the others need. A message has 1 MB, and as long to arrive as the body of a request. A client for whom 1 MB waits is not read until it has taken some of that. After 16 messages in a row the others have their turn. The heartbeat gets to everybody once in 30 seconds, a hundredth of them at a time, and closes who has given no sign of life since the last time: sometimes the kernel does not say that a client is gone. When the app ends, everybody hears 1001 and has a second to go.

## A turn

```
(data, now, operation, input) -> (status, response, writes)
```

- **One way in.** HTTP, the tests, the stories and `replay`, which plays recorded requests again, all go through `start` in [turn.odin](runik/turn.odin). Whoever brings a turn gives it an operation, an input, a time and memory, and hears how it ended. So what a story shows is what a request does.
- **A message is the body of a request.** For each WebSocket [messages.odin](runik/messages.odin) keeps what its request said: the path and the query as text, and who sends it. Every message goes through `read_turn` with those, as the body of a request does, so an input is put together in one way and not in two. Before that `still_holds` compares the login with the time and the keys of now, and what the step with `@every` finds takes its place. The turn has an arena of the connection, which is empty between two messages. `Route.messages` is all that says what an operation is: to `match` it is a `GET`, and to `bind` it has a body.
- **A stream is one turn after the other.** [stream.odin](runik/stream.odin) keeps what lies between them (`Flow`): the beginning of a line whose end has not come, what the handler has returned for the next turn, and how much a piece may have. [pipe.odin](runik/pipe.odin) is the end of it where the client is. While a turn has a piece of the body, nothing more is read, and no rows are made before the client has the last ones, so one piece is in memory and no more. Even that goes back before anybody waits for the client. A turn that was too much says so in `Turn.is_too_large`, whether the core, the sandbox or the adapter has found it, and `settle` makes a smaller one of the same rows. A story and a record have all of a stream in one line, so `Flow` also adds up what its turns have written.
- **What a turn tells waits for the save.** `runik.tell` only writes it down in the turn (`Turn.tells`), as JSON and with the name of the room, and `finished` gives it to `live` when the adapter has saved the rest. Whoever wants to listen sits down before the turn of their `GET` begins ([listen.odin](runik/listen.odin)). What comes meanwhile is kept for them, and goes out behind the first message. A timer looks at them again: it is the same turn once more, with `Turn.stays`, so nothing of it is saved. Until it is over, what is told is kept in the same way.
- **The contract is data.** When an app opens, the generated `contract` tells the core every table, index and operation. The rest is in the types of a handler: its `caps` say what the operation may do, its input what a request has to bring, and its results what it can answer.
- **A step is an operation without an address.** It is a `Route` like the others, so an adapter gives it rights of its own, and stories find it by its name. `Route.order` says what a turn of an operation runs: the steps before the handler, the handler, the steps after it. `runs_now` is the one that the turn has come to, and only its rights, its SQL and its failures count. What one returns for another stays in the turn (`Turn.given`). A run that starts again gives the same, so the first one is kept.
- **An old token makes a turn longer, and no operation.** Whether the step with `@every` runs is known before the turn begins, from the time in the token (`open_token`). Then the turn runs `Route.when_old`, which has that step in front, and what it returns is who is calling (`Turn.renewed`). Such a turn needs the database also when its operation does not, and in Postgres a snapshot, which its operation does not get from then on.
- **Every word is a question.** It becomes an `Ask`, and the adapter answers it with a `Step`, as it does the beginning and the end of a turn. (That has nothing to do with the steps of a contract.) It only hears of turns whose operation has a table.
  - `Done`: the answer is there, and the handler goes on.
  - `Waits`: it comes later. The run of the handler ends, and the adapter calls `went_on` when the answer is there, on the thread of the turn, or `went_on_there` on any other one.
  - `Again`: the turn has to start from nothing, because another one was in its way, or because it needs a transaction or another thread after all (see [The databases](#the-databases)).
  - `Taken`: a value that has to be unique is there already. The client gets the failure that the contract names for this, or a 500 when it names none.
  - `Refused`: the handler is at fault, and the answer is 500.
  - `Lost`: the database cannot be reached or did not save, and the answer is 503.
- **Starting again keeps the answers.** The turn has every answer in the order of the questions (`Turn.heard`), and a new run of the handler hears them from there. Each question has to be the one that stood in its place before, down to the values in it (`same_question`). When it is another one, or when somebody else in the turn asks it, the answer is 500. So a handler cannot tell that it was cut short.
- **Starting from nothing forgets them,** because somebody may have changed the rows since. After 64 times the turn gives up with 503.
- **A wait is a question too,** but for the event loop, which sets a timer. `runik.wait` has to come before all other questions, because a turn on Postgres takes a connection only with its first one. With SQLite a turn has its connection from the start, and one that may write keeps all other changes waiting. A story does not wait at all.
- **The hash of a password is a question as well,** and no adapter hears of it (`ask_of_hash` in [password.odin](runik/password.odin)). Two threads work hashes out. A turn ends without keeping anything before it waits for one, so it holds neither a connection nor, on SQLite, the only one that writes. Then it starts from nothing, and `Turn.hashed` has what it knows by now. That does not count as losing against another turn.
- **Time and chance belong to the turn.** The time is read once, when the request comes. The seed for random numbers is drawn when the handler first wants a number, and it stays the same when the handler starts again. In a story both come from its line, so it always gives the same.
- **The log belongs to the turn too.** Its lines wait in it, and those of a run that was cut short are dropped. When the turn is over, they come out together, each once, with the id, the operation and the status of the request.
- **Rights are checked three times.** The words for a table only take a `Cap` with the right for it, so a handler without the right does not compile. The outside of the sandbox compares every question with the contract once more. And in the database every statement runs with the rights of the operation or the step that asks, and no others.
- **Rows of `@data` are inside the program.** The core answers for them itself, at once, and no adapter hears of them.
- **Stories need a store of their own,** which starts empty and is gone afterwards. Turns go one at a time there, and the adapter also says which rows each has changed.

## The sandbox

A handler that crashes, never ends or takes too much memory fails its own request, and no other. [sandbox.odin](runik/sandbox.odin) is the outside of the sandbox, and [guest.odin](runik/guest.odin) the inside.

- **One source, built twice.** `./release` builds the app for `freestanding_wasm64p32` first, and puts the module that comes out into the program. An `int` is as wide in there, and plain data lies in memory the same way. Only a pointer is different: 4 bytes, counted from the start of the module's memory. So a value crosses as a copy with its pointers moved, and is never written as text in between.
- **Two ways out.** `ask` puts a question and says how long the answer is. `take` has the answer written where the module has made room for it. A module that wants anything else from outside does not start. So there is no file, no network and no clock in there.
- **The program says what runs next.** When a step or a handler has returned, the answer to that is the next one of the turn, or nothing. So a module can neither leave out a step nor go back to one, and between two of them its rights change.
- **A token stays outside.** The program opens it, and only what was in it goes in, as the input does. So a handler that somebody took over finds no token and no key. `core:crypto` also says that it cannot keep its timing secret in WebAssembly.
- **Nothing that comes out is trusted.** Every address and every length has to lie inside the module's memory, and every question has to be one that the contract allows. When the app opens, a fingerprint shows whether the module has the same tables, operations and types.
- **Used again, and as good as new.** An instance is the module with a memory of its own. Making one takes longer than what most handlers do in it, so a thread keeps the one it had. After each run its memory is made what it was: the stack that the run had and all memory that was handed out are zeroed. The data of the module is read-only for the processor, because a run changes nothing there. When a handler does, as with a global variable, the page is copied back from then on. An instance whose handler crashed is thrown away, and so is one that had more than 1 MB in use.
- **It finds its work on its desk.** What a run is to do, and its input, lie where its memory begins before it starts. So most handlers leave the sandbox once, with their answer.
- **A small stack first.** A run starts with 1.5 KB of stack, because all of that is zeroed after it. A handler that needs more is stopped there and runs again with 4 KB, and then with 64 KB. When that helps, every later turn of its operation starts with as much.
- **Work is counted, not time.** One run may do 200 million instructions, and all runs of a turn together 1,000 million. Each question costs 200 of them, and one more for every 4 bytes that go in or out. The memory ends at 16 MB. The first time that an operation uses more than half of one of these, the log says so.
- **No check for each address.** An instance has 4 GB of addresses to itself, which is as far as a pointer of 4 bytes can reach. Where there is no memory behind them, the processor stops the handler.
- **Without it.** A program that was built the ordinary way runs its handlers itself, for a debugger and for AddressSanitizer. Such a handler cannot be cut short, so it waits inside its question. Handlers that may wait share one thread for that, one turn after the other.

## What a connection holds

An idle connection holds less than 300 bytes in the server in front. In the one behind it the struct of a connection has 512 bytes for the beginning of the next request, and with HTTPS comes what OpenSSL keeps for it. When bytes come, it takes blocks of memory from its thread, and gives them back when the answer is sent. So a busy thread needs only a few blocks, however many connections it has.

The rules for the blocks, in [arena.odin](runik/http/arena.odin):

- **Every thread has its own,** so nothing is locked. A request gets the block that came back last, because that is the one most likely to be in the cache of the processor.
- **They are kept by size:** 4 KB, 8 KB and so on up to 16 MB, a list for each. Anything larger comes from the heap and goes back there.
- **They go back.** A thread keeps at most 64 MB of blocks that nobody uses, or less when its requests may hold little. Every 15 seconds it frees half of those that lay unused all that time, and never more than 16 MB at once. `malloc` would keep that memory, so now and then the thread has it handed to the system.
- **They count.** A thread knows how much its requests hold, and refuses who would take more than its part.

A turn has no memory of its own. Its input, the answers of the database and the response lie in the blocks of its request, and all of it is free when the answer is sent. A text in the body is not copied when it has no escape in it: the input points into the body. The texts in rows from Postgres stay where libpq has put them, so its results live as long as the turn.

### What has a limit

| What | At most | Beyond that |
|---|---|---|
| The head of a request | 16 KB, 128 headers, 20 seconds, or up to 40 with HTTPS | 414, 431 or 408 |
| A body | 10 MB | 413 |
| All requests and WebSockets together | half of the memory of the machine, or of its container, with an equal part for each thread. A request or a WebSocket that holds more than 8 KB gets more while the others hold less than half of a part | 503, or 4503 for a WebSocket |
| Connections | each counts as 8 KB of the part of its thread, or 32 KB with HTTPS | the connection ends |
| What the kernel has for all connections: what they sent and nobody has read yet, and what they were sent and have not taken | on Linux, a quarter of the memory of the machine, or of its container | those for which it has more than an equal part lose their connection |
| A client that is slow | 20 seconds for a request, and one more for every 500 bytes of its body. 20 seconds in which it takes nothing of its answer. In the server behind it gets one second back for every 4 KB that it takes | 408. In the middle of an answer the connection ends |
| A connection that waits for its next request | 20 seconds | the connection ends |
| A TLS handshake | 10 seconds | the connection ends |
| A turn | 1,000 questions, 16 MB read, 16 MB written together with the answer, and the work that [the sandbox](#the-sandbox) counts | 500 |
| One question | 5 seconds in the database | 500 |
| A Postgres that says nothing while it has something to answer | 6 seconds, because it says so itself when a question has had its 5 | the connection breaks, see [below](#postgres) |
| A turn that has the writing connection of SQLite | one second | 500 when a question is stopped, 503 when the handler took that long |
| A lock in Postgres | half a second | the turn starts from nothing |
| Turns that wait for a connection to Postgres | 5 seconds, and 8,192 on each thread | 503 |
| Turns that wait to write to SQLite, or for a thread for slow work | 5 seconds, and 4,096 of each in the whole program | 503 |

The kernel takes what a client sends before anybody reads it, up to 6 MB for each. That counts for the container, so clients that send and never read their answers could have the whole program killed. So each thread looks at the sum ten times a second, once there are enough connections for that. Only a client that has much waiting there can lose its connection (`_watch_kernel` in [server.odin](runik/http/server.odin)). When the process has no file handles left, nobody comes in until somebody has left, or for 50 ms. The log warns of it.

## Serving a connection

1. **Threads.** There is one for each processor, with an event loop of its own: io_uring on Linux from 6.12 on, epoll on an older one or where io_uring is not allowed, as in a container with the usual settings, and kqueue on macOS.
   - There are fewer when Postgres does not have two connections for each. The app takes half of what the server allows, or as many as `DATABASE_CONNECTIONS` says. With `--record` there is one thread, so that the lines stand in the order in which things happened.
   - What would hold up a loop has a thread of its own: making a connection to Postgres, and with SQLite the writer, the two for slow work, and one that tells turns when they have waited too long.
2. **Accepting.** On Linux each thread has a socket of its own on the port, and the kernel throws dice for whoever comes. A thread keeps the connection, unless another one has clearly fewer: then that one gets it. WebSockets, streams and HTTPS count there too. So nobody has many while others have none, and no thread has to wait for the one that lets in: a single one lets in some 140,000 in a second, and 64 threads can answer more short connections than that. On macOS the first thread lets everybody in.
3. **HTTPS** is a second port for the same threads and handlers, and OpenSSL does the TLS. There eight threads accept from the same socket, and on Linux with more threads there are more sockets on the port. A thread that has more connections than the average asks for one at a time, and the others for up to 32 at once. The files of the certificate are looked at once a second. A new pair counts for the connections that come after it, and the open ones keep theirs.
4. **Reading.** HTTP/1.0 and HTTP/1.1, and one request of a connection at a time. The head and all of the body are read before the turn begins, unless the body is a stream. Bytes of the next request wait until the answer is there. The answers to requests that came together go out together.
5. **The operation** (`match` in [turn.odin](runik/turn.odin)). When two patterns fit, the one with the earlier fixed segment wins, so `/notes/overdue` goes before `/notes/:id`. A `HEAD` is answered as a `GET`, without the body. An `OPTIONS` fits none, and hears which methods the patterns have that fit best. When no pattern fits, a `GET` may still ask for a file of `web/`. Those are inside the program, each with an ETag.
6. **Who is calling** (`admit` in [token.odin](runik/token.odin)). In an app with logins this comes between the head and the body of a request, or behind a body of up to 16 KB, which costs no more than a head: it finds the operation, and when that needs a login it opens the token from the header or the cookie. A client without a good one gets its 401 there, and the server ends the connection when a body was on its way. In an app with cookies, what a page of another site has sent ends here too, with a 403 ([cookie.odin](runik/cookie.odin)). An app that names other sites with `--origin` answers their `OPTIONS` here. The keys are in a list that a thread reads without a lock. When the file changes, a new list takes its place, and the old one stays until the app closes, because somebody may still look at it.
7. **The input** ([bind.odin](runik/bind.odin)). The pattern says what comes from the path. The rest comes from the body, or from the query when the method has no body, unless the contract says otherwise, such as in a header. Where the contract has `@form`, the body can be a form ([form.odin](runik/form.odin)), whose parts point into the body and are not copied. The values are read right into the struct that the handler gets. What is missing, unknown, there twice or against its rule is a 400.
8. **How often** (`one_too_many` in [limit.odin](runik/limit.odin)). For an operation with `@atMost` a counter goes up, which a hash with a secret key picks from 65,536. It is one atomic operation, and no thread waits for another one.
9. **The turn.** The handler runs on this thread, and the other connections of the thread wait while it does. The limit on its work ends a run after about a tenth of a second. With SQLite the questions run here as well. When the client goes away, the turn goes on to its end all the same, and only its answer is lost.
10. **The answer** is JSON, a page, a text or bytes, as the contract says. What the handler returns for a header is taken out of it and looked at first ([headers.odin](runik/headers.odin)), and one that cannot stand there fails the turn before anything is saved. A file goes out with a type and a name that can do no harm, whatever its sender has said ([file.odin](runik/file.odin)). When the client has this answer already, only a 304 goes out. All of it is in memory before its first byte goes out, unless it is a stream. A page is read once, when the app opens, and every value in it is escaped. With `--compress` a page, a text or JSON of 1 KB or more goes out as brotli or gzip to a client that takes that. A 500 and a 503 have the id of the request in `X-Request-Id`. When a step has looked up the login behind a cookie, or a handler has given one out, the new cookie goes into the head of this answer, and then nobody may keep it and it is not compressed.
11. **Afterwards** the connection waits for its next request, unless one side wants it closed. Then the server ends its half first, and gives the client a second to end the other. So the client can still read the whole answer. With HTTPS that is half a second, and a thread with 512 connections or more ends both at once, so a client that still sends may miss something.
12. **Shutdown.** The first Ctrl-C or SIGTERM stops accepting and closes the idle connections. Requests that are under way get their answers, with `Connection: close`. There is no deadline for all of them, only the limits that each has, so a stream goes on for as long as its client takes. A second signal ends the program at once.
13. **Observability.** Each request writes one line to stderr, unless `--quiet` leaves it out: the time, its id, the operation, the status and how long it took. One that the server could not read to its end, such as a body that is too large, has none. An id such as `4k2-a17` names the run of the program, the thread, and the number of the request on that thread. The line has the operation and not the path, because somebody may have typed a name into a path. A thread writes its lines together, once in a round of its loop. With `--record` every turn also becomes a line of a story, which `replay` can play.

## The databases

Both adapters answer the same questions and pass the same tests. The contract decides which kind a turn is: an operation that may create, update or delete is one that writes, also when it changes nothing this time. The rest is different:

| | Postgres | SQLite |
|---|---|---|
| Where the rows are | on a server | in a file, and SQLite is in the program |
| A turn that reads | asks one question without a transaction, or several in a snapshot, and waits for every answer | sees one moment of the file, and waits for nothing |
| Turns that write | go at the same time. One that is in the way of another starts from nothing | go one after the other, and are saved together |
| Who guards the rights | Postgres: each set of rights has a role | the adapter: SQLite asks it about the tables and columns of a statement, and it finds the rest in the program that SQLite makes of it |
| A question that takes long | has a connection to itself once that is known, and is stopped after 5 seconds | moves to another thread and is stopped after 5 seconds. In a turn that writes it is stopped after one |

### Postgres

- **Connections.** Each thread may have 2 to 8 of its own, and makes one when it needs it. Another thread logs in and prepares every statement of the app there, so the event loop never waits for Postgres.
- **Many questions in one packet.** libpq is in pipeline mode. Short questions of many turns follow each other on one or two shared connections. The first goes out at once, and those that come while it is out go together, once in a round of the event loop. A question is short when Postgres lately had an answer within half a millisecond. A transaction or a long question has a connection to itself.
- **No transaction for one question.** The first question of a turn that only reads goes out alone. When its handler asks a second one, both have to see the same moment. So the turn starts again in a snapshot, and later turns of this operation begin with one.
- **Turns that lose.** Turns that write are serializable, so Postgres refuses one of two that are in each other's way. Those that lost go one after the other on their thread. One that has lost 8 times takes a lock that keeps all other writers of the app out, so nobody is in its way any more.
- **A connection that breaks.** Every turn that waits for an answer on it gets a 503, and the next question that needs it makes a new one. A server can also stand still, as when its disk hangs. Then its system still takes what is sent to it, so nothing looks broken. That is why a connection counts as broken when it has said nothing for too long. When that fails, the thread makes none for 50 ms, and then for longer and longer, up to 2 seconds. A question that finds no connection meanwhile is a 503 at once.

### SQLite

- **Reading.** Each thread has connections that only read. A turn takes one until it is over. The file is in WAL mode, so a turn that reads never waits for one that writes.
- **Reading for long.** A question gets 100,000 steps of SQLite on the thread that serves, which is about 3 ms. When it needs more, the turn starts from nothing, and its questions run on one of two threads for slow work.
- **Writing.** There is one connection that writes, and one thread hands it to the turns that wait, one after the other. Each handler still runs on its own thread, inside a savepoint. When no more turns wait, or after 5 ms or 512 turns, all of it is saved with one write to the disk. Only then do those that succeeded get their answers.
- **A slow writer** makes all others wait. So a turn may have the connection for one second. When SQLite has to stop it, that can undo what the turns before it wrote, and those start from nothing.

### The SQL of an app

- The database reads every query when the app opens, before the first request. A query that uses a table outside the contract, or has the clock or a random value in it, keeps the app from opening, with the file and the line.
- What an operation may do with a query depends on its rights. `./check` asks the database about each query that a handler asks, and `queries.txt` says what came out. One that goes beyond the rights is a 500 when it is asked all the same.
- To read a query means to look into the inner form that the database gives it. Another version may write that in another way, so an app with queries opens on Postgres 17 and 18 only, and SQLite is pinned.
- The module has only the hash of each query, not its text. So a handler can run the files in `queries/` and no other SQL.

## From the contract to the program

1. **`./generate`** reads `contract.tsp` and writes `contract.gen.odin`, `router.gen.odin`, `openapi.json` and, for an app with a database, `database.gen.odin`. They are in git, so an app builds without Node. After that it writes `queries.txt` and `memory.txt`, which say what the queries do and how much memory each operation takes.
2. **The compiler** holds the handlers to the contract. Each operation has types of its own, and so has the id of each table.
3. **`./release`** builds the module, and then the program with the module, the queries, the pages and the files of `web/` inside. This one file is all that a server needs, besides libpq for Postgres and OpenSSL for HTTPS.
4. **Opening** goes from the contract to the module, then to the tables, the rights and the queries, and last to the port. When something does not fit, the app says what, and does not open.
5. **`./dev`** does the same while the app runs ([dev.odin](runik/dev.odin)). A new handler or query needs a new module, and the database reads a new query first. A page or a file of `web/` or `data/` is only read again. The program takes all of them over between two requests. When the contract, the core or the adapter has changed, or a handler has a type that the program does not know, a new program is built and tried, and takes over the port of the old one. When something does not compile or does not open, the app answers as before. A program of `./release` has none of this in it.

## How a mistake is noticed

- **`./check`** does it in eight steps, which [AGENTS.md](AGENTS.md) lists. [tools/check](tools/check) is the program. The steps `queries`, `test` and `caught` do not run again while the files that they cover are the same.
- **Stories** run three times: in the program itself, once more there with the lines that the first run wrote down, and then in the sandbox. Status, answer, rows and log have to be the same each time. Together the stories have to show every operation succeed, every failure, and every query.
- **`caught`** looks at the stories. [tools/mistakes](tools/mistakes) writes a copy of the handlers and the queries with every small mistake that it can make. One is switched on at a time, and then a story has to fail, or `uncaught.txt` has to say why none can.
- **`./gate/run`** looks at `./check`. It has 47 patches. Each breaks something, and names the steps that have to notice, no more and no fewer.
- **`./fuzz`** sends requests made from `openapi.json`, good ones and bad ones, to an app in the sandbox, under AddressSanitizer. Every answer has to be one that the contract allows. Then it plays the record of all turns without the sandbox, and the answers have to be the same.
- **CI** runs `./check` for the four apps on every push. When the framework, the tools or `notes` have changed, it also runs `./gate/run` and `./fuzz`.

## What has to stay true

| Rule | What it is good for |
|---|---|
| The core names no database | an app writes its queries in the SQL of its own database |
| The answer goes out after the change is saved | a 200 means that it is there |
| With the same answers a handler does the same | it can start again, be replayed, and be tried with a mistake in it |
| A handler reaches data and the time only through its `caps` | the contract can say what it may do |
| A turn goes on where it began | two threads never work on the same turn at the same time |
| An app keeps no row of its database in memory | several programs can serve the same database |

## Where things are

The files are in `runik/` when nothing else is said.

| Topic | Code |
|---|---|
| The way of a turn from its start to its end | `turn.odin` |
| The line between the core and a database | `adapter.odin` |
| What a contract tells the core | `contract.odin`, `routes.odin`, `tables.odin` |
| Finding the operation for a request | `router.odin`, and the `router.gen.odin` of an app, which `runik-tsp/src/router.js` writes |
| Input, JSON and forms | `bind.odin`, `json.odin`, `form.odin` |
| Words, and the questions they become | `words.odin`, `question.odin` |
| The sandbox | `sandbox.odin`, `guest.odin`, `wasmtime/` |
| Streams: bodies and answers in pieces | `stream.odin`, `pipe.odin` |
| Requests and answers | `serve.odin`, `headers.odin`, `file.odin`, `web.odin`, `page.odin`, `compress.odin` |
| Who is calling: tokens and their keys | `token.odin`, `paseto/paseto.odin` |
| The hash of a password, and the threads that work it out | `password.odin` |
| How often somebody may ask | `limit.odin` |
| Rows that come with the app | `data.odin` |
| Time, random numbers, the log, the memory of a turn | `time.odin`, `chance.odin`, `log.odin`, `memory.odin` |
| The commands of a program | `command.odin` |
| Stories, records, `replay` | `stories.odin`, `journal.odin` |
| Mistakes that a story has to notice | `caught.odin`, `tools/mistakes/` |
| `./dev` | `dev.odin`, `dev_darwin.odin`, `dev_linux.odin` |
| Which of the two servers does what | `host.odin`, `http/guest.odin` |
| The server in front: a connection from its first byte to its last | `skadi/core/server.odin`, and `skadi/head/` for the head of a request |
| Its threads, who comes to which of them, and their event loop | `skadi/crew/`, `skadi/door/`, `skadi/loop/` |
| The server behind it: connections, HTTPS, shutdown | `http/server.odin` |
| Reading a request there, sending an answer | `http/scanner.odin`, `http/respond.odin`, and the headers of both in `http/server.odin` |
| Blocks of memory, limits for clients | `http/arena.odin`, `http/limits.odin` |
| TLS | `https/https.odin`, `http/nbio_tls/` |
| Postgres: connections, and turns on them | `postgres/line.odin` |
| Postgres: opening, tables, rights, `begin`, `ask` and `finish` | `postgres/postgres.odin` |
| Postgres: what a query may do, and what it does | `postgres/queries.odin`, `postgres/plans.odin` |
| SQLite: connections and turns | `sqlite/turns.odin` |
| SQLite: tables, statements | `sqlite/sqlite.odin` |
| SQLite: what a query may do, and what it does | `sqlite/rights.odin` |
| How a field goes into a column and comes back | `postgres/values.odin`, `sqlite/values.odin` |
| What every adapter has to do | `suite/suite.odin` |
| What the router has to answer | `router_suite/router_suite.odin` and the `.tsv` files next to it |
| Tests of the core and of the sandbox | `runik_test.odin`, `page_test.odin`, `sandbox_test/` |
| From `contract.tsp` to Odin and OpenAPI | `runik-tsp/src/` |
| The steps of `./check` | `tools/check/`, `tools/lint/`, `tools/queries/` |
