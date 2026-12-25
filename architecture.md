# Architecture

How Runik is built, and how WebSockets would go into it.

- [What is there](#what-is-there) describes the code of today. What it guarantees is in [SPEC.md](SPEC.md), and how to write an app in [AGENTS.md](AGENTS.md).
- [WebSockets](#websockets) is a design. Nothing of it is in `runik/` yet. It comes out of a trial on 25 December 2026, with two servers in Odin next to uWebSockets. The programs and every number are in `review/websocket/`, which is not in git.

# What is there

## One seam

A request is a turn, and every turn goes through one place, `start` in [turn.odin](runik/turn.odin):

```
(data, now, operation, input) -> (status, response, writes)
```

```
HTTP, a test -------> match --> bind --+
                                       +--> start --> handler <--words--> adapter <--> Postgres, SQLite
a story, a replay --> one line --------+                 |
                                                         +--> save --> over --> the answer
```

So what a story shows is what a request does. Whoever brings a turn gives it the time and the input, and `over` is called when it has its outcome.

## The parts

| Part | What it does | What it does not know |
|---|---|---|
| [runik-tsp/](runik-tsp) | turns `contract.tsp` into Odin and OpenAPI. It needs Node, and only `./generate` runs it | what a handler does |
| [runik/](runik) | the core: routes, input, turns, the sandbox, stories, pages, the log | which database there is |
| [runik/postgres/](runik/postgres), [runik/sqlite/](runik/sqlite) | one adapter each: tables, rights, queries, transactions | HTTP |
| [runik/suite/](runik/suite) | what every adapter has to do, as tests | which adapter it tests |
| [runik/http/](runik/http), [runik/https/](runik/https) | a copy of `core:http/server` with HTTPS, and OpenSSL 3 behind it | turns and contracts |
| [tools/](tools), [gate/](gate) | `./check` and what it uses, and 47 ways to break an app that `./check` has to notice | |
| [notes/](notes), [shop/](shop), [arena/](arena), [hello/](hello) | apps | anything of the core but the words in `vocabulary.txt` |

Where to look in the core:

| To change | Look at |
|---|---|
| how a request finds its operation and its input | `turn.odin`, `routes.odin`, `bind.odin`, `json.odin` |
| the way of a turn from its start to its end | `turn.odin`, `adapter.odin` |
| what HTTP adds: threads, files, compression | `serve.odin`, `web.odin`, `compress.odin` |
| what a handler can say | `words.odin`, `question.odin` |
| the sandbox, from outside and from inside | `sandbox.odin`, `guest.odin` |
| stories, records, and the mistakes that they notice | `journal.odin`, `stories.odin`, `caught.odin` |
| time, random numbers and the log of a turn | `time.odin`, `chance.odin`, `log.odin` |
| `./dev` | `dev.odin`, `dev_darwin.odin`, `dev_linux.odin` |

## A request from end to end

1. A thread of the server accepts the connection and keeps it.
2. `answer` in `serve.odin` finds the operation and reads the input. What does not fit is answered here, with 400, 404 or 405.
3. `start` begins the turn on that thread. The adapter hears of it only when the operation has a table.
4. The handler runs in the sandbox. Each word that it uses is a question to the adapter. When the answer is not there yet, this run of the handler ends. When it comes, `went_on` starts the handler again from its first line, on the same thread and with the answers so far.
5. The adapter saves what the handler wrote. Then `over` is called, and `serve.odin` sends the answer.

## Threads and memory

- There is one thread for each processor, or fewer when the database has too few connections for all. Each has an event loop of `core:nbio`, the connections that it accepted, an instance of the sandbox, and its own connections to Postgres. SQLite is read in every thread and written by one.
- No thread waits for a client, for the database or for a `runik.wait`.
- A turn takes its memory from an arena of its connection, and all of it is free once the answer is sent. A text of the input without an escape in it is a piece of the body, and not a copy.

## What has to stay true

| Rule | What it is good for |
|---|---|
| The core names no database. A test reads every file for that | an app can use all of the SQL of its database |
| The answer goes out after the change is saved | a 200 means that it is there |
| With the same answers a handler does the same | it can start again, be replayed, and be tried with a mistake in it |
| A handler reaches the outside only through the words | the contract can say what it may do |
| A turn goes on where it began | two threads never have the same turn in their hands |
| An app keeps none of its data in memory | several programs can serve the same database |

# WebSockets

## In short

- A connection begins as a request to the HTTP server that is there. `connection_detach` hands over its socket, and it stays on the thread that accepted it.
- A message is a turn, as a request is. What an operation tells other clients goes out after the save, as its answer does.
- Two transports carry the bytes, with the same code above them. `direct` runs wherever Runik runs, and takes about as much of the processor as uWebSockets. `ring` uses io_uring, and is made for Linux 6.12.
- On a busy thread `ring` beats uWebSockets: 1.1 to 1.9 times as many messages per second, with a shorter p99. It does not when messages come one at a time, and in a broadcast they are level.
- `direct` comes first. An app that asks Postgres for every message would hardly notice `ring`.

## The parts

```
contract.tsp         what a message may be, what it may touch, whom an operation may tell
     |
core: turns          (data, now, operation, input) -> (status, response, writes)
     |
live: rooms          who hears what, also in other threads
     |
live: connections <--> ws: codec      bytes <-> messages of RFC 6455
     |
live: transport      direct | ring
     |
http, nbio           the request that asks for a WebSocket, and the event loop
```

| Part | What it does | What it does not know |
|---|---|---|
| `runik/ws/` | finds the messages in the bytes, writes frames, checks all that RFC 6455 asks for. About 550 lines | sockets, memory and time. It does no I/O and allocates nothing |
| `runik/live/`, connections | 192 bytes for each client: where the codec stands, what waits to go out, when something came last. Limits, heartbeat, the end | what a message means |
| `runik/live/`, rooms | who listens to an address, and one frame for all of them | who may listen |
| `runik/live/`, transport | receives, sends, stops reading, ends | what a frame is |
| the core | makes a turn of a message, and a frame of its answer | how the bytes travel |

The line between a connection and its transport is short, because everything above it has to be the same for both. The transport says: these bytes came, the client sends nothing more, what waited is sent. The connection says: send this, stop reading, go on, end.

## The life of a connection

1. **Asked for.** The request is a GET of HTTP/1.1 with `Connection: upgrade`, `Upgrade: websocket`, version 13, one key and no body. Anything else gets 400 or 426. The answer is 101.
2. **Taken over.** `connection_detach` gives the socket, and the bytes that came together with the request. Those are read before all others.
3. **Open.** It is read, except while its turn is not over, and while it does not take what it is sent.
4. **Leaving.** Somebody sent a close frame, or the client broke the protocol. A close frame goes out behind everything else, and then only the sending half of the socket ends. The client ends the other one.
5. **Closed.** What is on its way is taken back. When the last of it has come back, the place is free for somebody else.

The heartbeat goes to every connection once in a period, such as 30 seconds. Who was silent for half of it gets a ping. Who has not answered by the next time is closed, and so is who has not ended its half after a close frame.

## The two transports

| | `direct` | `ring` |
|---|---|---|
| Runs on | macOS and Linux | Linux 6.12 and later, where io_uring is allowed. A variant without the newest part, for 6.1 and later, passes the same checks, but no older kernel was tried |
| Waits with | a poll of nbio for each connection | one receive for each connection, which stays armed (multishot) |
| Receives into | a buffer that the connection borrows from its thread, and gives back when nothing is left in it | buffers that all connections of a thread share. The kernel takes from one only when bytes are there |
| Sends with | one `send` for each connection | one system call for all answers of a round |
| System calls for a small message | 2.1. uWebSockets has the same | 0.02 with 64 busy clients |
| Large messages, from 16 KB on | one connection from the receive to the send, then the next | the same way as `direct` |

When a thread starts, it tries to make the ring with all that it needs. When the kernel says no, it takes `direct`, and the app says so once. In Docker that is the ordinary case, because its usual settings forbid io_uring. A switch picks one of the two for the tests.

### A round of `ring`

nbio has a ring of its own, but none of the three things that make the difference: a receive that stays armed, buffers that the kernel picks from, and a send that says nothing when all went well. So the thread gets a second ring, and an eventfd tells nbio when there is something in it. Then come rounds, 16 at most, so that HTTP gets its turn as well:

1. The bytes that came together with a request.
2. Everything that the kernel has finished. A message that is all there is read where the kernel put it. The rest of one that is not is copied into a buffer of its connection.
3. Twice as many shared buffers, if they ran out.
4. The heartbeat for a hundredth of the connections, if it is due.
5. The answers. Those of one connection lie next to each other in the arena of the round and make one send. What the round tells a room is one piece of memory, and one send for each listener.
6. One system call takes all of it along, and brings what has happened since.

A send only comes back when the socket did not take everything. So its bytes have to stay until the next round is over, and two arenas take turns. An answer from 4 KB on is not copied into one: it goes out at once.

All this would be better inside nbio. As its guest, `ring` pays for the eventfd and for going through two event loops, and that is why it loses when messages come one at a time. With an event loop of its own the same code does a quarter less work than uWebSockets there too.

## Who owns which memory

| Memory | How much | Until when |
|---|---|---|
| Shared buffers of a thread | 4 of 64 KB, and more when they run out | the bytes are read. The kernel gets a buffer again when it was used to its end |
| Buffer of a connection | from 4 KB on, from the pool of its thread | nothing is left in it |
| Arena of a round | what the round answers | the next round is over |
| What a client did not take | up to a limit. From 1 MB on it is not read any more | it is sent, or the connection ends |
| Place of a connection | 192 bytes. While it is idle there is nothing else in the process, but for the poll of nbio with `direct` | nothing of it is on its way any more |
| Input of a turn | a copy of the message, in an arena of the turn | `over` has made a frame of the answer |

## What must not be forgotten

Most of these were learned in the trial by doing without:

| Rule | Without it |
|---|---|
| There is always a heartbeat | Linux 6.12.76 does not tell a receive that stays armed when the client resets the connection right behind its last bytes. The connection stays for ever |
| The heartbeat takes the connections in slices | 20,000 pings at once held up everybody else for 0.17 s |
| Whoever ends a connection takes back what is on its way, and does not rely on `shutdown` | when the client has reset the connection before, `shutdown` wakes nobody, and the place is never free |
| A place is free only when nothing of it is on its way. A completion that nobody waits for carries the generation of its place | it hits the client that came after |
| The bytes that came with the request are read before all others | a client that sends 60 KB right away hears that it broke the protocol |
| After the close frame only the sending half ends | the kernel throws away answers that the client has not read yet |
| What waits and what is on its way count together | a client that does not read holds twice the limit |
| The thread itself asks the ring for what has happened (`DEFER_TASKRUN`), and an eventfd wakes nbio | with `COOP_TASKRUN` and a poll of the ring, one connection in a thousand had bytes in its socket that nobody heard of |
| No client can keep what others need | 64 clients that sent a byte of urgent data silenced a thread |
| Only the first message in an empty inbox wakes another thread | two threads that post to each other can wait forever, because the queue of nbio has 128 places |
| All that a room is told in a round goes to a listener in one send | 100 messages a second to 10,000 clients arrived 2 s late |
| On the port of HTTPS the request is refused | `connection_detach` asserts that there is no TLS, so a single request would end the program |

These were not in the trial, and belong in it:

- How much one connection may send in a round before the others have their turn, how much an inbox may hold, and how many connections there may be.
- `http` spreads new connections by how many each thread has, and does not count those that it has handed over.
- A thread of `http` ends when its own connections have ended. `live` has to send its clients 1001 and wait for them a moment before that, for example in `thread_deinitializer`.

## A message is a turn

`start` and `over` are enough. What `serve.odin` does for a request, `live` does for a message:

```odin
start(new_clone(Turn {
	app    = app,
	route  = route,          // of the address that the client is connected to
	now    = time_now(),
	id     = next_request(), // a message has its line in the log, as a request has
	since  = tick_now(),
	input  = input,          // bound from a copy of the message
	memory = memory,         // an arena for this turn
	ctx    = place,          // of the connection, with its generation: it may be gone when the turn is over
	over   = message_over,   // makes a frame of t.out, and goes on with the next message of this connection
}, memory))
```

- **One turn at a time for each connection.** So the answers come in the order of the messages, and nobody has to number them. Meanwhile the connection is not read, and TCP slows the client down.
- **The message is copied first.** A text of the input may be a piece of it, and the shared buffer goes back to the kernel long before Postgres answers.
- **A 500 is an answer.** The connection stays, as it does with HTTP.
- **A client that leaves changes nothing for its turn.** What it wrote is saved, and the answer is thrown away.

**Telling others** is something that an operation does, like a write. So the contract gives the right to it, it happens only after the save, and a story shows it. A sketch:

```typespec
/** Whoever is connected to the address of a note hears when it gets another title. */
@live("/notes/{id}/live")
model NoteRenamed { id: Note.id; title: string; }

@patch @reads(Note) @updates(Note) @tells(NoteRenamed)
rename(@path id: Note.id, title: string): Note | NotFound | TitleTaken;
```

```odin
runik.tell(&caps.note_renamed, Note_Renamed{note.id, note.title})
```

```
[["put","notes",{"id":7,"title":"milk","body":""}],["tell","/notes/:id/live",{"id":7,"title":"milk"}]]
```

The last one is the column `writes`. It gets one more kind of entry, so a story keeps its form, and `caught` notices a handler that forgets to tell. The address is the room: whoever is connected to `/notes/7/live` hears of note 7, and nobody has to join or leave.

## What has to be decided

| Question | Proposal |
|---|---|
| Does Odin get one first? | A WebSocket server is on the list of future work of [`core:http/server`](https://github.com/odin-lang/Odin/pull/8672). Ask before building. What Odin has then is not needed here, and the codec, the rules above and the way of `ring` could go there |
| Or no WebSocket at all? | When only the server has something to say, server-sent events can do it over the HTTP that is there, also with HTTPS. The right, the word and the story would be the same. Not tried |
| Can one address both answer and tell? | Not at first. Then a client knows what a frame is without an envelope around it |
| `wss`? | At first a proxy in front, as for HTTP/2. Later the server keeps the connection, and `direct` reads and sends through it, because it knows TLS. Odin's own example of an upgrade shows that way too |
| What does a client get first? | Connecting is a turn as well: the GET of that address. Its answer is the first frame, such as the note as it is now. When it fails, the client gets the 404 and no WebSocket. It joins the room before that turn begins, and what the room is told meanwhile comes behind the first frame, so it misses nothing |
| Who may connect? | There is no login yet. Whoever builds it has to look at `Origin` here, because any page in a browser can open a WebSocket to the app |
| Compression (`permessage-deflate`)? | No. A client that offers it goes on without. If it is wanted after all, it is better decided before the codec is built, because it changes how the codec is used |
| An app in several processes? | Each tells its own clients only. `notify` of Postgres could carry it to the others |

## What it brings

`ring` as a multiple of uWebSockets. One thread on one processor of an Apple M5, Linux 6.12.76 in a virtual machine, clients over loopback, medians of 6 to 9 pairs of short runs:

| Load | Messages per second | p99 | Processor for a message | The server's own work |
|---|---|---|---|---|
| 64 B, 64 clients that wait for each answer | 1.35 | 0.48 | 0.74 | 0.93 |
| 64 B, 512 clients | 1.93 | 0.51 | 0.52 | 0.75 |
| 64 B, 4,096 clients | 1.67 | 0.70 | 0.60 | 0.87 |
| 1 KB, 512 clients | 1.92 | 0.53 | 0.52 | 0.81 |
| 64 KB, 64 clients | 1.15 | 0.87 | 0.87 | 0.85 |
| 64 B, 100,000 a second by the clock | the same | 1.04 | 1.10 | 1.32 |
| 256 B to each of 10,000 clients, 100 times a second | the same | 1.05 | 0.99 | not measured |

- **The last column counts.** On loopback the kernel also does the client's part, on the processor of the server, and that part gets cheaper when many answers come at once. Behind a network card it is the work of another machine. So expect 7 to 25 % less work on a busy server, and not half.
- When there is little to do, `ring` takes more than uWebSockets: 1.1 times the processor at 100,000 messages a second by the clock, and 1.1 to 1.6 times at 2,000 to 20,000, where the numbers swing.
- `direct` needs 0.88 to 1.08 times the processor of uWebSockets for these loads.
- An idle connection takes 0.2 KB in the process with `ring`, as with uWebSockets, and 0.7 KB with `direct`. The kernel takes far more.
- A request that reads rows from Postgres takes about 30 µs of a processor on this machine, and a small echo 1 to 3 µs. That is why the turn matters more than the transport.
- Not tried: a real network, x86-64, another kernel, `wss`, turns behind the messages, and a broadcast between the threads of `ring`.

## In which order

| Step | Done when |
|---|---|
| 1. The codec, `runik/ws/` | its tests pass, and Autobahn finds no failure in its 301 cases without compression |
| 2. `direct`, with an echo behind `connection_detach` | attacks get the right answer, rude clients leave nothing behind under AddressSanitizer, and the port of HTTPS refuses |
| 3. The heartbeat and the limits | every way in which a client can leave is noticed |
| 4. A message is a turn | a story shows a message with its answer and its failure, and `gate/` has a patch for each new rule |
| 5. Telling others, also in other threads | a story shows who was told what, and `caught` notices who was not |
| 6. `ring` | everything above passes with both transports, and with io_uring forbidden |

The trial has the code and the checks for 1, 2, 3 and 6. Step 6 can wait until an app needs it, or until nbio can do it.
