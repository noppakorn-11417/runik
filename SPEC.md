# What a turn is

One request is one turn, and so is one message of a [WebSocket](#websockets), and one piece of a [stream](#streams). It goes through one seam, whether it comes from HTTP, a test, a story or a replay:

```
(data, now, operation, input) -> (status, response, writes)
```

## The core and the adapters

- `runik/` is the core. It knows requests, handlers, contracts and stories, and names no database. A test reads every file and fails when a name turns up.
- `runik/postgres` and `runik/sqlite` are the adapters. The line between the core and an adapter is only what `runik/adapter.odin` says, and every adapter has to pass the same tests, in `runik/suite`.
- An app picks its database with `@database("postgres")` or `@database("sqlite")` in the contract. An app without a `@table` needs no database. To move an app to the other one, only that line and the files in `queries/` change, and the handlers and stories stay. `./check` tries `notes`, `shop` and `teams` on both in that way.
- Examples in this project: `apps/notes/`, a small app that uses each word of the framework; `apps/shop/`, an app that needs real SQL; `apps/arena/`, an app that answers with HTML pages and reads tables that somebody else made; `apps/teams/`, an app with logins and steps, where notes belong to a team and go in and out as a stream; `apps/hello/`, an app without a database, with a page in `web/` that calls its operation, and a form that works without a script.
- The data is in the database and nowhere else. An app keeps no copy of it in memory.

They are apart so that an app can use all of the SQL of the database it picked, and the core does not have to stay with what all databases have in common.

## Contract

`contract.tsp` is what a human approves. `./generate` turns it into `contract.gen.odin`, `router.gen.odin`, `openapi.json` and `database.gen.odin` (only for an app with a database). All of them are committed, so an app builds and runs without Node.

- Every operation has types of its own. A handler that does not fit them, uses a right it does not have, or returns a failure that is not declared does not compile.
- The id of each table is a type of its own (`Note_Id`), and using it for another table does not compile. In the contract it is written `Note.id`. `Id` alone is only for the field `id` of the table itself.
- `@unique(TitleTaken) title` means that no two rows may have the same value here. The database sees to that. Whoever comes later gets the failure that is named, and the handler does not have to do anything. If the operation does not declare that failure, the operation is at fault, and the answer is 500.
- `@index("customer", "placed")` says which fields rows are found by. `find` by a field without an index goes through the whole table.
- `unknown` is any JSON, `runik.Json` in Odin: a field, or a whole answer. It is what was sent. An integer stays an integer, and one that does not fit in 64 bits is refused. A number with a fraction or an exponent is a double, comes back as the same double, and is refused when it is too large for one. A text and the name of a member may hold `\u0000` here, and not half of a pair of surrogates. An object keeps its members in their order. Lists and objects go 64 levels deep at most, in a request and in an answer, so that no side runs out of its stack. It cannot be in a table or go to SQL yet.
- The generator refuses everything that the framework cannot do yet, with the line in `contract.tsp`. The whole list is in `runik-tsp/test/refused.tsp`.
- `accepted.txt` keeps the hashes of what a human has accepted: the contract, the `.gen.odin` files and the stories. `./check` says when a file has changed since then. The `.gen.odin` files are compiled into the app, and without Node nothing compares them with `contract.tsp`.
- Only the files that `./generate` writes have a name that ends in `.gen.odin`. The lint refuses any other file with such a name, because every tool leaves these files out.

## The order of things

1. **Match** finds the operation from the method and the path. A path is compared as it comes, so a contract that has one with other letters than those of ASCII writes it as a browser sends it, `/%E0%B8%84%E0%B9%89%E0%B8%99`, and `./generate` says how. When two fit, the one with the earlier fixed segment wins over a parameter. When there is none, the answer is 404, and when the path is right and the method is not, 405. A `HEAD` is answered as a `GET`, without the body. An `OPTIONS` gets a 200, and like a 405 it says in `Allow` what the address can do: `GET, HEAD, POST, OPTIONS`. No handler runs for it, no step and no login. `./generate` writes `router.gen.odin` for the routes of this contract and no others: it goes over the path once, and reads a number in it on the way. An app without that file, whose contract somebody wrote by hand, compares its routes one after the other. Both give the same answers, and `runik/router_suite` asks both. An app does not open with a router that was made for other routes. A path of the contract has at most 16 parameters.
2. **Who is calling** is known before anything else is read, for an operation that needs a login, see [Logins](#logins). Whoever has none gets 401. In an app with cookies, a request that a page of another site has sent gets 403 before that, unless it is a `GET`.
3. **Bind** makes the input. Each field comes from one place: from the path when the pattern has that name, and otherwise from the body for POST, PUT and PATCH, or from the query for GET and DELETE. For POST, PUT and PATCH a field can also come from the query (`@query` in the contract, `from:"query"` in its tag). Any of them can come [in a header](#headers-and-status) (`@header`). And the body can be one value instead of a JSON object (`@body number: int64`, `from:"body"`): a text, a number, a bool or a time is `text/plain` and is read as strictly as a part of the URL (`20`, not ` 20` and not `20\n`), `bytes` are `application/octet-stream` and taken as they come, anything else is JSON. A text has to be UTF-8 without a zero character, bytes can be anything. Names are unique over path, query, headers and body, so a story still writes the input as one object. A value has to fit its type exactly (`5.0` counts as the integer 5, because JSON has only one kind of number). A field that the client did not send, but that has a default in the contract (`limit?: int32 = 50`), gets that value, so the handler, a record and a replay see the value that was really used. A form of HTML is [another way to send a body](#forms). The answer is 400, and nothing is saved, when a field is missing (except a `Maybe`), sent twice, unknown, `null`, of the wrong type, out of range, or against its `rule`.
4. **How often** somebody may ask is counted now, for an operation with `@atMost`, see [Passwords](#passwords). One too many gets 429.
5. **Steps before the handler** run, for an operation that has any, see [Steps](#steps). Each can end the request with a failure. When the token of the caller is old, the first one looks up who that is by now.
6. **Handler** runs in a sandbox where nothing is left of the turn before. It asks the database with the words of the framework: `read`, `exists`, `find`, `create`, `create_many`, `update` and `drop`, or with SQL of the app through `query`, `query_one` and `execute`. It sees what it has just written itself, and other turns do not see it yet. When it returns a failure, everything it wrote is undone. `create_many` makes a list of rows with one question: they get the ids that a `create` for each of them would have given, in the order of the list, and when one of them cannot be there, nothing of the turn stays. An empty list is no question.
7. **Steps after the handler** run when it has succeeded. When one of them fails, what the handler wrote is undone too.
8. **Save** comes first, and the response after it. When the database cannot save, the answer is 503.

**A handler can start again.** When the answer of the database is not there yet, that run of the handler ends right there. Once the answer comes, the handler starts again from its first line, and gets the answers to what it has asked before at once. The time, the input and the answers are the same every time, so it does the same every time. While it waits, no thread stands still, and the app holds on to nothing. A handler that asks something else when it starts again gets a 500.

**Two turns that touch the same row.** The database decides. Turns that write always give the same result as if they had gone one at a time. The one that loses starts the whole turn again, with nothing left of the round before. After it has lost 8 times it gets to run alone, and after more than 64 the answer is 503. While it runs alone, writes to *every* table wait, and not only to those that it touches, because nobody knows at its start what it will write. Turns that have lost that often stand in line, for no longer than the app waits for the database (5 seconds). After that the answer is 503.

## Logins

What an app knows of whoever calls is a model of the contract with `@token("30d")`, such as `Session`. It travels sealed, in a token. `@useAuth(Cookie<Session>)` says that a call needs one, in [a cookie](#the-cookie) that a browser keeps, and `@useAuth(Bearer<Session>)` that it needs one in a header, which is for programs. That stands on the whole namespace, on an interface or on one operation. `Cookie<Session> | Bearer<Session>` takes both, and looks at the header first. A handler finds the `Session` in `caps.caller`, and never sees a token or a key.

- **Nobody forgets a door.** When an app has a `@token`, its namespace has to say who may call, or `./generate` refuses the contract. An operation that is open to everybody says so with `@useAuth(NoAuth)`. The files of `web/` go to everybody.
- **Nor is one left behind.** An interface that `extends` another one, or an operation that `is` another one, takes over the words that stand on the operations, and not those around them. When that would lose a `@before` or an `@after`, or when another `@useAuth` counts where they come from, or none, `./generate` refuses it until the words are said again.
- **A token** is a [PASETO](https://github.com/paseto-standard/paseto-spec) of the kind `v4.local`: sealed with a key of the app, which is the only one that can read or make it. Next to the fields of the `Session` it holds when it was made and when it ends. It comes in the cookie or in the header `Authorization: Bearer <token>`, and has at most 4,000 characters.
- **It is opened outside the sandbox, before the body is read.** So nobody can have the app take 10 MB without a login, also not at an address that nothing has. The connection of a client that is still sending is closed after the answer. A body can take hours to come, so a login is looked at once more when it is there.
- **One answer for every reason.** Without a token, or with one that was changed, is over, or belongs to another app or another key, the answer is 401 with `{"error":"unauthenticated","message":"log in first"}`, the same to the byte. So nobody learns what is wrong with a token. The log says it, once in ten seconds for each reason.
- **A token of another app does not open,** also when it was sealed with the same key: the name of the app and of the model, such as `teams.Session`, is a part of what the seal covers.
- **To give one out,** an operation answers with `Cookie<Session>` or `Bearer<Session>`. Its handler returns a `Session`. The client gets a 204 with the cookie, or the token as a text. It is good for as long as `@token` says, counted from then. An answer of `NoCookie<Session>` takes the cookie away, and its handler returns nothing.
- **Who keeps an answer.** One that belongs to a caller has `Cache-Control: private, no-cache`. One that brings a token or a cookie has `no-store`, and is never compressed.
- **A token works until it is over,** also when the row of its login is gone, unless a step [looks it up again](#a-login-that-is-looked-up-again). To end all of them at once, change the key.

`serve --token-keys <file>` reads the keys, one from each line, as `build/teams_release key` prints them: `k4.local.` and 43 characters. The first one seals, and all of them open. Empty lines and lines that start with `#` are for the reader. The file is looked at once a second, and the next requests get what is new in it. One that is gone or cannot be read changes nothing, and the log says why. So removing the file ends no login: another key in it does. An app with logins does not serve without a key. `./serve` and `./dev` make one in `data/<app>.keys`, which only its owner can read.

- **To change the key,** add the new one as the second line on every server, make it the first, and take the old one out when all of its tokens are over. Nobody notices.
- **When a key got out,** or when a backup of the database was put back, put a new one in its place. Then everybody has to log in again. After a backup the ids of rows count on from where they were then, so an old token could mean the login of somebody else.
- `build/teams_release token --token-keys <file> '{"login":1001,"user":1,"role":"admin"}'` prints a token for somebody, to try an app with.

### A login that is looked up again

A step with `@every("5m")`, such as `sessionOf(login: Login.id): Session | LoggedOut` in `apps/teams/`, says who is calling by now. It runs before everything else when the token of the caller is older than that, as a part of the same turn. Its parameters are fields of the token, and what it returns is the caller from then on. When it fails, the request ends with that failure, which is always a 401. No operation has to name it, and `openapi.json` says it for all that need a login. The step may only read.

- **A fresh token costs no question.** So what an app knows of its callers can be five minutes old: who has logged out gets in for that long, and who is no admin any more still is one. A browser gets a new cookie when the step has run. A program keeps the token that it has, so later the step runs on each of its requests, until an operation gives it a new one.
- **An operation that has to be sure,** such as one for a new password, names the step in `@before(sessionOf)`. Then it runs every time. For all operations that is `@every("0s")`.
- **An operation that gives a token to somebody who has one** gets the step in any case. Otherwise a token could be made fresh again and again, and outlive the logout.
- **A token of another version of the app,** whose fields are not those of the model any more, counts as old, and the step says what goes into the new ones. When it lacks what the step asks for, or when there is no such step, it is as good as none. A token from more than a minute ahead of now counts as old too.
- **In a story a caller counts as fresh.** The step can be asked by itself there, as in `step sessionOf`. When it ended a request, the record has that line too, so a record plays again without its tokens.
- **What does not go together** is refused by `./generate`: a second step like this, one that gives something else than the token holds, one that asks for what is not in there, and an operation that waits and needs a login, because a wait comes before the first question to the database.

### The cookie

```
Set-Cookie: __Host-session=<token>; Max-Age=2592000; Path=/; SameSite=Lax; Secure; HttpOnly
```

- **What the words do.** Because of `__Host-` a browser takes it only over HTTPS and only from this host, and not from a neighbour below the same domain. `HttpOnly` hides it from the scripts of a page. `SameSite=Lax` keeps it out of most requests that a page of another site makes.
- **It needs HTTPS:** `--https`, or a proxy in front of the app. To try an app on one's own machine there is `--plain-cookie`. The cookie is called `session` then and has no `Secure`, because not every browser takes one with it over plain HTTP. `./serve` and `./dev` use that. It does not go together with `--address`. Without it no cookie goes out without `Secure`, whatever `Host` a request has.
- **It is made new** when the step with `@every` has looked the login up: with the time of now, and with the end that the old one had. That is so too when the handler fails after that. When the step finds that the login is gone, the cookie goes away. What the handler gives counts more than what the step does. When a page was on its way while somebody logged out, its answer can bring a cookie again after the logout took it away. That one works until the step looks again, like any other token of a login that is gone.
- **The page for the login.** With `Cookie<Session, "/login.html">` a browser that asks for a page (`@page`) and has no login, or one that is over, is sent there with a 303. Everything else is still a 401, and the script that sent it decides what comes next, as `apps/teams/web/notes.js` does. The app does not open when there is no file of `web/` and no `GET` at that address, or when that `GET` needs a login itself: a browser would go round and round.
- **A page of another site changes nothing.** In an app with cookies everything but a `GET` has to come from a page of the app, also where nobody needs a login. Otherwise the answer is 403 with `cross_site`, before the body is read. A `GET` changes nothing anyway. The app looks at `Sec-Fetch-Site`, which has to be `same-origin` or `none`. Browsers from before 2023 do not send that, and then `Origin` has to be the `Host` that was asked. So a proxy has to pass on the `Host`, or `--origin` has to name the site of the app itself. A request with neither of the two comes from no browser, and may pass.

### Other sites

`serve --origin https://www.example.com` names another site whose pages may call the app, with or without logins. The option can be there more than once. Such a page passes the check above, and its browser shows it the answers, because they have the headers of CORS. The `OPTIONS` that a browser sends by itself before some of these requests gets a 204, and one from anywhere else hears only [what the address can do](#the-order-of-things), so the browser does not send the request. It allows the headers that the contract reads, and the page sees those that the answers have. A site is written as a browser says it: in small letters, with a port only when that is not the usual one, and with nothing behind it.

A browser brings the cookie along only from the same site, such as another subdomain. From anywhere else it takes `Bearer`.

### Passwords

A field of a table can be a `Password`, which is the hash of one. An operation with `@hashes` has `caps.passwords`, and its handler makes a hash with `runik.hash(&caps.passwords, text)` and checks one with `runik.fits(&caps.passwords, hash, text, Wrong_Password{"..."}) or_return`.

- **The hash** is one of Argon2id, as a text that says how it was made: `$argon2id$v=19$m=19456,t=2,p=1$<salt>$<tag>`. These are the smallest settings that OWASP recommends. Hashes of Argon2id with other settings work too, up to 256 MB, so a table of another app can be taken over.
- **A hash takes about 10 ms, and nobody waits for that but its own request.** Two threads do nothing else. The turn ends without keeping anything, and lets go of its connection. When the hash is there the turn starts from nothing, asks the same again, and gets the answer at once. So an app checks about 200 passwords in a second, whatever else it does. Whoever would wait for more than 5 seconds gets a 503, and the log says why once in ten seconds. One turn may ask about ten hashes.
- **An empty hash fits nothing, and to say so takes as long.** So a handler that finds nobody with an address looks at the password all the same, and no client learns which addresses are there. That holds for hashes which this app has made. One that was taken over with other settings takes another time, and that time says that somebody is there.
- **A hash stays in its table.** No operation can take a `Password` or answer with one, also not inside of another model: `./generate` refuses it. When a handler writes one to the log, as with `%v` of a row, only `$argon2id$...` comes out.
- **In a story** the hash of `eggs` is `plain:eggs`, which can be read and takes no time. It is the same in a record and in `replay`. A running app takes no such hash. When a hash in the database is none that it can read, nothing fits it, and the log says that there is one.

**How often somebody may try** stands in the contract: `@atMost(10, "1m", "email")` lets ten requests with the same `email` through in a minute. One more gets a 429 with `{"error":"too_many",...}`, and `Retry-After` says in how many seconds to come back. The minute begins with the first of them.

- The app counts before the turn, because a handler that fails undoes everything it wrote. It counts every request that fits the contract, also one that succeeds. Texts that differ only in the case of a to z count as one.
- It counts in memory, so each server counts for itself, and it forgets when it stops. Each operation has 65,536 counters and never more. Two values that share one count as one, which only makes the limit stricter, and nobody outside can work out which those are.
- Somebody else can use this to keep a user from logging in for a minute, so the number must not be too small. A story and `replay` count nothing.

## Steps

A step is an operation with `@step` in the contract. It has rights, queries and failures, and its handler looks like any other. It has no address, so no client can call it. `@before(member)` and `@after(audit)` say where it runs: at one operation, at all of an interface, or at all of a namespace. Other frameworks call this middleware.

- **What it gets.** Its parameters come from the input of the operation, by name and type: `member(team: int64)` fits every operation that takes a `team: int64`. `caps.caller` is there as in any operation, and `caps.operation` says for which one it runs, such as `POST /teams/:team/notes`.
- **Before the handler** it can end the request with a failure. What it returns is in the caps of the handler, in the field with its name: `caps.member`. Other steps do not get it, because each of them can also run where this one does not.
- **After the handler** it can get what the operation answers, in a parameter with `@answer`. It can write and it can fail, and then nothing of the turn is saved. It cannot change the answer, and it does not run when the handler has failed.
- **The order.** First come the steps before the handler: those of the namespace, then of the interface, then of the operation. After the handler it is the other way around. Several in one `@before` or `@after` run in the order in which they stand there.
- **All of it is one turn,** with one time, one transaction and one instance of the sandbox. The limits of a turn count for all of it together. A turn that starts again begins with the first line of the first step.
- **Each has its own rights.** What only a step may do, the handler cannot do, and the other way around. The program outside the sandbox knows what runs and in which order, and holds each question to the rights of the one that runs now. So does the database. A turn is one that writes when its handler or any of its steps may write.
- **An operation names the failures of its steps,** as in `Note[] | NoMember`, so whoever reads it sees all that it can answer. The handler itself cannot fail with these.
- **At a `GET`** a step before the handler may only read. One after it may also add rows, to keep who looked at what. Every such `GET` is a turn that writes, and on SQLite those go one at a time.
- **What does not go together** is refused by `./generate`, with the line: a step with a page, with a wait or with steps of its own; one with the name of a table; one that needs a caller, where everybody may call; and a step that asks the database before a handler that waits.

## WebSockets

With `@messages` on an operation its address is a WebSocket, and every message is a turn of it. This one looks for notes while somebody types:

```typespec
@messages
@route("/search")
@reads(Note)
search(@path team: int64, @maxLength(80) title: string): Note[] | NoMember;
```

What stands in the path and in the query comes once, with the `GET` that asks for the WebSocket, and so does the login. Everything else comes with each message, here `{"title":"egg"}`. The pattern of such an operation begins with `WS`, also in a story and in the log: `WS /teams/:team/notes/search`.

- **A message gets the answer that a `POST` with this body would get.** It has the same steps, rights and limits, a transaction of its own, and a line in the log and in a record. A failure is an answer too, also a 400 or a 500, and the connection stays open after it. A client knows one by its field `error`, so the answer of such an operation cannot have a field with this name.
- **The answers come in the order of the messages.** The next message of a client is read when the one before has its answer. Nobody else waits for that.
- **Text or binary.** JSON goes out as text, and only text is taken for it. An answer that is one text, number, bool or time is the whole message, as over HTTP. An operation that takes `bytes` takes both kinds. When it answers with `bytes`, they go out as what the message came as, or as binary when they are no UTF-8. An operation that answers nothing answers with an empty text.
- **An answer that is no JSON has no place for a failure.** There a failure ends the connection, and the code says which: 4000 and the status, such as 4400.
- **Who gets a WebSocket** is decided before it opens, and whoever gets none has an answer like any other: 401 without a login, 403 for a page of another site, 400 when the path or the query does not fit, 503 when there is no room for one more. A request that does not ask for a WebSocket gets a 426.
- **The login is looked at again before every message.** When the token is over, or its key is not in the file any more, the connection ends with 4401. When it is older than `@every` says, that step runs first, and what it returns is who is calling from then on. When it fails, the connection ends with 4401 too. So somebody who has logged out is out as soon as anywhere else.
- **A page of another site gets none, in every app.** It could read all that comes, because a browser does not keep that from it, as it does with the answer to a request. So here the rule of [the cookie](#the-cookie) also counts for a `GET` and without any login, and `--origin` names who may. Chromium says only `Origin` with a WebSocket and not `Sec-Fetch-Site`. So behind a proxy that does not pass on the `Host`, everything works but the WebSockets. The log says so, with both names. The proxy has to pass on `Upgrade` and `Connection` as well.
- **Over HTTPS as well.** On the port of `--https` it is a `wss`, and all of this is the same. A browser opens a connection of its own for it.
- **What does not go together** is refused by `./generate`: `@messages` with a verb such as `@post`, with `@page`, with `@waits`, with an answer that is a token, and at an address that has a `GET`.

In `openapi.json` the address has the `GET` that asks for the WebSocket, and `x-messages` says what a client sends and what comes back, because OpenAPI has no words for that.

### Telling others

An operation can tell something to everybody who listens at an address. `@tells` says what it tells. A `Live` in the answer of a `GET` says that somebody can go on listening there, and to what:

```typespec
model NoteMade {
  team: int64;
  note: Note;
}

@get
@route("/live")
@reads(Note)
live(@path team: int64): Live<Note[], NoteMade> | NoMember;

@post
@creates(Note)
@tells(NoteMade)
create(@path team: int64, title: string): Note | NoMember;
```

The handler of `create` says `runik.tell(&caps.note_made, Note_Made{input.team, note})`. Whoever asks `/teams/7/notes/live` for a WebSocket gets the notes as the first message, and then every `NoteMade` of team 7, as text. Without the wish for a WebSocket it is a `GET` like any other, and its handler does not know the difference.

- **Who hears it stands in what is told.** The parameters in the path of the address are fields of the model, by name and type. It goes to everybody at the address that they give, and each model is heard at one address.
- **It goes out when the whole turn is saved.** Nobody hears of an operation that fails, and one that starts again has told nothing before. Telling asks the database nothing, so an operation without a table can do it too. So can a step, and an operation with `@messages`. A `GET` cannot, because any page can send one.
- **Nobody misses something and does not know.** Everybody at an address hears all that is told there, in the same order, or their connection ends. They count as there before the `GET` runs. So something can be in the first message and come once more behind it, and a page has to expect that: `apps/teams/web/notes.js` looks at the id. When a connection has ended, the page comes back, and the new first message has what it missed. `apps/teams/web/listen.js` does that, and can be copied as it is.
- **Two requests at the same time** may be told the other way round than they were saved. Where that matters, the row counts its changes, and what is told has the number.
- **Whoever listens is looked at again,** although they send nothing: as soon as their login is older than `@every` says, or every five minutes where nothing says it. The turn that has let them in runs once more, down to its handler, and nothing of it is saved. When it fails, the connection ends with 4000 and the status, such as 4401 after a logout and 4403 for somebody who has left the team. When nobody can say, as without a database, what is told waits until somebody can, and after five minutes the connection ends with 4503. An address without a login and without steps is open to everybody, and nobody there is looked at again.
- **When the database does not say whether a change was saved,** the client that sent it gets a 503 as always. Everybody who would have heard of it gets a 4503, and comes back to see. When it was surely not saved, they hear nothing.
- **Every message is JSON,** also the first one of an operation that answers a `GET` with a bare text: a WebSocket has nothing that could say what it is.
- **Postgres carries it across processes using the same schema.** A tell is a transactional `NOTIFY`, so another app process hears it only after the change commits. If a listener may have missed messages during a disconnect or queue overflow, its connection ends with 4503 and it reconnects for a fresh first message. SQLite delivery remains within one process. A change made outside Runik does not publish a Live message.
- **How much.** One request can tell 1 MB in all, and each time counts as one of the 1,000 questions that it may ask. When 1 MB waits for a client, it is not told any more: the connection ends without a word, and the log says 4408. Whoever only listens and sends a message all the same gets a 1008.
- **What does not go together** is refused by `./generate`: a `Live` for another verb than `GET`, one whose first message is `bytes` or a page, a model that nobody hears, that is heard twice, or that has no field for a parameter of the path.

In a story and in a record it stands behind the rows, in the column `writes`: `["tell","/teams/:team/notes/live",{"team":7,"note":{...}}]`. So `caught` notices when a handler forgets to tell. In `openapi.json` the `GET` has `x-live` for what comes behind its answer.

### The end of a connection

When a connection ends, the close frame says why:

| Code | When | What a client does |
|---|---|---|
| 1001 | the app ends, such as for a new version | comes again |
| 1002, 1007 | the client broke the protocol, or sent a text that is no UTF-8 | has a mistake to fix |
| 1003 | it sent binary where the contract wants text | has a mistake to fix |
| 1008 | it sent a message to an address where it can only listen | has a mistake to fix |
| 1009 | its message was larger than 1 MB | sends less at once |
| 4401 | its login is over | logs in |
| 4408 | its message took too long to arrive | comes again |
| 4503 | nobody can say whether it may still listen, or whether it has heard everything, or there is no memory for its message or for its answer | comes again |
| 4000 and another status | the message failed, and an answer of this kind has no place for that, or it may not listen any more | what it does after this status |

Whoever comes again waits a moment first, longer each time, and not as long as all the others: when an app starts again, all of its clients come back to it.

The log has a line for the request with a 101, one for every message, and one for the end, which has the id of the first: `4k2-a17 WS /ws closed 1001 after 12.3s, messages: 5 in, 5 out`. A 1005 there is a goodbye without a code, and a 1006 is an end without a goodbye. A 4408 is also there when the client did not read what waits for it, or gave no sign of life. Then the connection ends without a word. What was told counts as out, and a look at somebody who listens has no line.

- A message can have 1 MB, and has 20 seconds to arrive, and one more for each 500 bytes that have come. But nobody waits longer than 20 seconds for the next byte.
- What waits to be read or to go out counts with the requests of the thread. Who needs more than there is has to leave, and half of it is for those who need little.
- When 1 MB of answers waits for a client, no more of its messages are read until it has taken some.
- A client that says nothing gets a ping within 30 seconds, and has to give a sign of life by the next one. Every browser does that by itself. Each ping of a client gets a pong. Only when more than 1 KB waits for it already, a new pong takes the place of the last one.

## What a client may send

- The first line and the header of a request can be up to 16 KB, and a body up to 10 MB, or what [`@maxSize`](#streams) says. More gets 414, 431 or 413.
- What a request takes is in memory until it is answered: what came, what the handler makes of it, and the answer. All requests together may hold half of the memory of the machine, or of the container, and each thread has an equal part of that. Whoever needs more gets 503, and a client that does not even fit as a connection is closed. A request that takes more than 8 KB only gets the first half of a part, so small ones are answered meanwhile. The log says when it happens.
- The kernel holds what a client sent and the app has not read yet, and what a client has not taken of its answer. That comes on top. On Linux all of it together may be a quarter of the memory. When it is more, those with more than an equal part of that lose their connection, and nobody else. Runik looks ten times a second, and a small container can be full before that: in one of 256 MB, 2,048 clients on the same machine that each sent 1 MB as fast as they could had the app killed. So put a proxy that limits connections in front of a small one.
- A thread with 512 connections or more closes the connection of a client right after it refused it. Who still sends then may find it closed before reading why.
- Whoever sends slowly is cut off: a header and a body have 20 seconds each, and one more for each 500 bytes that come. A header has 40 at most.
- A `Host` that cannot be the name of a host gets 400, and so does a request without one, or with two.

## The SQL of an app

One SQL statement is one file in `<app>/queries/`. It is the SQL of the database that the app picked, all of it. The handler only sends the values of `$1`, `$2` and so on along with it (`?1`, `?2` on SQLite), so a text from a client can never become SQL.

- **Who may do what.** A query may do what the contract lets its operation do, and no more. There are two guards: Postgres reads every query before the app opens, and at run time the query uses the role of the operation. A query that touches a table outside the contract, asks for the clock or a random value (`now()`, `random()`), or asks about the insides of Postgres keeps the app from opening, with the file and the line.
- **A column goes into the field with its name.** Every column needs a field, and every field needs a column. The column `rating_score` can go into `score` inside of `rating`, when no field has the whole name.
- **`queries.txt`** says which operation asks each query, where each value comes from, which tables and columns it touches, and what is worth knowing, such as that it goes through a whole table. `./generate` writes it, `./check` compares it, and a human accepts it with `./accept`.
- **Limits.** A query that takes longer than 5 seconds is stopped, and the answer is 500. A query waits at most half a second for a lock. When it does not get it by then, the whole turn starts again. An answer can be up to 16 MB.
- **The order of text.** Text columns that the app makes are sorted by their bytes, the same on every machine. For the order of a language, such as Thai, write `order by name collate th`.

## Headers and status

**Of a request.** `@header ifNoneMatch?: string` in the contract is the header `If-None-Match`, and `@header("X-Signature") signature: string` is one with any other name. To the handler it is a field of the input like the others.

- It is one number, text, bool, enum or time, with limits and a default like any field, and it is read as strictly as a part of the URL. Nothing in it is decoded. A time is written as HTTP writes it: `Sat, 26 Dec 2026 16:23:41 GMT`.
- One that is missing or does not fit gets 400 with its name. When a text comes twice, the field has both, with `, ` between them. Anything else that comes twice gets 400. A header that the contract does not name changes nothing, because every browser sends some of its own.
- A step can read one, such as an `X-Api-Key`. Then every operation where it runs has this field in its input, and nobody writes it again.
- The answer to a `GET` names the headers that it reads in `Vary`, so no cache gives it to somebody who has sent something else.
- With a WebSocket they come once, with the `GET` that asks for it, and count for every message.
- **All of them** come as a list with `@headers fields: Header[]`, for an app that shows, signs or passes on what it got. A `runik.Header` has a `name` in small letters and a `value`. They stand in the order of their names, and one that came twice is there twice. `Authorization`, `Cookie` and `Proxy-Authorization` are left out, because a handler never sees a login. The answer to a `GET` says `Vary: *` then, so no cache gives it to anybody else. They are what the client says, the `host` too, so nobody may trust them. A step, a message and a `Live` cannot have it.
- An app cannot read `Cookie`, `Authorization` when it has a `@token`, `Host`, `Content-Type`, and those about the connection, such as `Content-Length` and `Upgrade`. `./generate` refuses them.

**Of an answer.** What is the same every time stands only in the contract, as in `@statusCode _: 201` or `@header cacheControl: "public, max-age=60"`, and the handler does not know of it. What changes is a field of what the handler returns:

```typespec
create(title: string): {
  @statusCode _: 201;
  @header location: string;
  @body note: Note;
} | TitleTaken;
```

- **The handler returns** `Notes_Create_Answer{location = "/notes/5", note = note}`. The type has the name of its model, or that of the operation when the model has none. Without `@body` all fields that are no headers are the body. The models of TypeSpec work too, as in `CreatedResponse & LocationHeader & Body<Note>`, and `SeeOther` of Runik is a 303 with a `location`, for the way back to a page after a form.
- **An operation succeeds in one way:** with 200 to 299, or with 301, 302, 303, 307 or 308 and a `Location`. All of these save what the handler wrote.
- **A value that cannot stand in a header is a 500,** and nothing is saved: a line break or another control character, a letter outside of ASCII, or a space around it. So nobody gets a header of their own into an answer.
- **`Location` is a path of the app.** A whole address, or one that begins with `//`, is a 500, so a handler that sends somebody to `input.next` cannot send them to another site. Where that is wanted, the contract says `@header location: url`.
- **`ETag` and `Last-Modified`:** a client that has the answer already (`If-None-Match`, `If-Modified-Since`) gets a 304 without a body. The handler has run by then, so this saves the way and not the work. Without a `cacheControl` such an answer has `no-cache`, so a client asks every time.
- **A `string` or `bytes` can have a type of its own,** as in `@header contentType: "text/csv"`. It goes out with `X-Content-Type-Options: nosniff`, and unless it is an image, a sound, a film, a font, a PDF, JSON, CSV or plain text also with `Content-Security-Policy: sandbox`, so that no script in it runs in the name of the app. An SVG is no image here. HTML is only for a page, where every value is escaped.
- **Behind a login** a `Cache-Control` has to say `private` or `no-store`. Without one it is `private, no-cache`.
- **The framework writes some itself,** and `./generate` refuses them: `Content-Length`, `Content-Encoding`, `Vary`, `Set-Cookie`, `Date`, those of CORS and those about the connection.
- A token, a message, an answer with a `Live` and a step have no status and no headers of their own. `./generate` refuses `NoCookie<Session> & SeeOther`: joined like this TypeSpec keeps the properties alone, and nobody would be logged out. After a logout the page sends its browser on.
- A `File` or a `Stream` goes out with headers as the `@body` next to them, as in `{ @header etag: string; @body photo: File }`, and not joined with `&` or `...`.

## Forms

An operation with `@form` also takes what a `<form>` of HTML sends, as `application/x-www-form-urlencoded` or as `multipart/form-data`, without a script. It takes JSON as before, and the `Content-Type` says which it is. The handler cannot tell them apart, and a story writes the input as JSON.

```typespec
@form
@post
@route("/count")
@page("pages/counted.html")
count(@maxLength(2000) text?: string = "", files: File[], isLong?: boolean = false): Counted | NoText;
```

- **Each field is one value, a `File`, or a list of these.** A name that comes several times is a list. A list that does not come is empty.
- **A form says some things in another way than a script,** and the framework makes the same input of both:

| In a form | In the input |
|---|---|
| a number, a time, a bool or a word of an enum that was left empty comes as an empty text | it is not there: the default counts, or it is a `Maybe` without a value |
| a ticked box without a `value` comes as `on` | `true` |
| a box that is not ticked does not come at all | it is not there. So `./generate` wants to know what it is then: `isLong?: boolean = false` |
| a line break in a text comes as `\r\n` | `\n`, so `@maxLength` counts what the browser has counted |
| a field for a file where nobody picked one comes with an empty name and no bytes | it is not there |
| a number comes as somebody has typed it, such as `05`, `.5`, `5.0` or `1e3` | `5`, `0.5`, `5` and `1000`. A whole number with a fraction is a 400 |

- **A time needs its zone.** `<input type="datetime-local">` sends `2026-12-26T16:23`, and nobody knows where that clock hangs. So for a `utcDateTime` it is a 400, and a page that has one needs a line of script that sends the time with its zone. Otherwise take it as a text.
- **A `File`** is `runik.File` in Odin: `contents`, and a `content_type` and a `filename` that may be missing. Both are what the client says. The name can be anything, and nobody has looked whether the bytes are what the type says. In JSON its bytes are base64. A form needs `enctype="multipart/form-data"` for one, and without it gets a 400 that says so. It can also be [a whole body or a whole answer](#files).
- **Everything else is as with JSON:** a field that nobody knows, one that comes twice or does not fit gets 400 with its name. So a button with a `name` needs a field in the contract. The path, the query and the headers are what they are, and none of them can come in the form.
- **The reader of `multipart` takes what a browser sends** ([RFC 7578](https://www.rfc-editor.org/rfc/rfc7578)), and guesses nothing. A filter in front of an app has a reader of its own, and when the two see different parts, somebody gets something past it. So these get a 400: a request with two `Content-Type`, a form or a text in another charset than UTF-8, a text that says it is `application/octet-stream`, a file with bytes and an empty name, bytes before the first boundary, anything but one `\r\n` behind the last, a line that ends in a bare `\n`, `--boundary` in the middle of a line, a part without a name, a header or a parameter that is there twice, a header that goes on in the next line, a `Content-Length` of a part that is not right, a `Content-Transfer-Encoding` that changes the bytes, a name without quotes or with a backslash, and `filename*`: send the name as UTF-8 in `filename`. A part has at most 8 KB of headers, and a form at most 1,000 parts and 10 MB. `%22`, `%0D` and `%0A` in a name are a quote and the halves of a line break, as browsers write them.
- **What was tried:** the bodies of Chromium, curl, Node and httpx are in `runik/forms/`, byte for byte. Of 200,000 forms that a script made and spoiled, none that Runik takes means something else to Go, Node or Python, but for a few differences that `tools/fuzz/form/compare/compare.py` names.
- **A page of another site can send a form without asking.** In an app with cookies that is a 403, before the body is read. An app without logins that a network can reach takes it.
- **A failure is still JSON,** so without a script the browser shows that. A page that wants more sends the form itself: `fetch(form.action, { method: "POST", body: new FormData(form) })`.

## Files

`File` of TypeSpec is `runik.File` in Odin: its `contents`, and a `content_type` and a `filename` that may be missing. It has three places: [a field of a form](#forms), a whole body, and a whole answer.

```typespec
@put @route("/{id}/photo")
keepPhoto(@path id: Note.id, @body photo: File): void | NoSuchNote;

@get @route("/{id}/photo")
photo(@path id: Note.id): { @header etag: string; @body photo: File } | NoSuchNote;
```

- **It comes in** as the bytes of the body, whatever they are, with the `Content-Type` as its `content_type`. That is what a script sends with `fetch(address, { method: "PUT", body: file })`. A request has no place for a name, so that is missing. An empty body is a file with nothing in it.
- **It goes out** as it is, never compressed. With a `filename` a browser saves it, and without one it shows it. A name with letters outside of ASCII goes out as RFC 8187 says. A `/`, a `\`, a control character, and one that turns the letters behind it around, are a `_`, and a name is cut after 255 bytes.
- **A client can ask for a part of it** with `Range` and `If-Range`, as with a file of `web/`. The handler runs for each part and reads all of the file, so a small part costs as much as the whole.
- **It may be from somebody else, so nothing in it runs in the name of the app.** It always has `X-Content-Type-Options: nosniff`. Every type has `Content-Security-Policy: sandbox`, which stops its scripts and gives them no login, but for those that no browser shows as a page: images other than SVG, sounds, films, fonts, PDF, JSON, CSV and plain text. JavaScript goes out as `text/plain`, so that no page can load it. What is no type goes out as `application/octet-stream`, and so do several at once (`image/png, text/html`), of which a browser takes the last, and a `multipart`, whose parts have types of their own. What stands behind the first `;` stays away when it has a comma in it, for the same reason: `video/webm;codecs=vp8,opus`, which a browser says about a film that it has recorded, goes out as `video/webm`. Otherwise whoever may upload a photo could upload a page that acts as the login of whoever opens it.
- **With a step that takes it too** a file has room up to about 8 MB. The steps and the handler of a request share the 16 MB that it may read, and each gets a copy of its own. More is a 500, and a story with a small file does not show it. So such an operation says `@maxSize("8MB")`, and more gets a 413. The same goes for a step that is given the answer when that is a file.
- **It is kept in a table** with a field for each part: `contents: bytes`, `kind?: string`, `name?: string`, as `apps/teams` does. A row comes with all of its bytes, so they belong in a table of their own, and not in the one that is shown as a list. What a turn reads, holds and writes has a limit of 16 MB, and a file one of 10 MB. So a handler that puts a large file in the place of another one must not read the old one: a query can delete it.
- **In a story** it is an object, as in JSON: `{"filename":"a.png","contentType":"image/png","contents":"iVBO..."}`.
- It is not a part of another answer, no page, no message, and no row. There `bytes` do.

## Streams

A `Stream<T>` is a body that comes piece by piece, or an answer that goes out like that. It is for what is too large to be there at once, such as an import or an export with a million rows.

```typespec
@post @route("/all") @maxSize("100MB") @creates(Note)
bring(@path team: int64, @body notes: Stream<NewNote>): Brought | NoMember;

@get @route("/all") @reads(Note)
all(@path team: int64): Stream<Note> | NoMember;
```

**Every piece is a turn,** with all that a turn has: what it writes is saved before the next piece begins, and it starts again when another turn is in its way. So the handler says what to do with some rows, and never holds all of them:

```odin
team_notes_bring :: proc(caps: ^Team_Notes_Bring_Caps, input: Team_Notes_Bring_Request) -> Brought {
	notes := make([]Note, len(input.notes))
	for note, i in input.notes {
		notes[i] = {team = input.team, title = note.title}
	}
	runik.create_many(&caps.notes, notes)
	return {count = caps.so_far.count + i64(len(notes))}
}

team_notes_all :: proc(caps: ^Team_Notes_All_Caps, input: Team_Notes_All_Request) -> []Note {
	return runik.find(&caps.notes, "team", input.team, after = caps.sent.last.id, limit = caps.sent.room)
}
```

| | Between client and app | In the handler |
|---|---|---|
| `Stream<Note>`, and any other type that is JSON | one value of JSON on each line, `application/jsonl` | `[]Note` |
| `Stream<string>` | one text on each line, `text/plain`, or what `@header contentType: "text/csv"` says | `[]string` |
| `Stream<bytes>` | the bytes as they are, `application/octet-stream` | `runik.Bytes` |

- **A body** goes to one turn after the other. What a turn returns is `caps.so_far` for the next one, up to 64 KB of it. After the last piece one more turn runs, which gets nothing, and what that returns is the answer. So an empty body is one turn.
- **A line** has 256 KB at most. The last one needs no line break at its end. An empty line of JSON is no value, and an empty line of text is an empty text. A `\r` at the end of a text and a byte order mark in front of the first one fall away.
- **A wrong line** gets 400 with its number, counted from 1: `line 17: title: min=1`. The turn of the piece that it came in does not run, and the pieces before that are saved. So whoever has to know what is saved gives each row a number of their own, or takes a table of its own for an import.
- **An answer** goes on until a turn returns nothing. `caps.sent` has the `last` row that went out, the `count` of all of them, and how much `room` the next piece has. For bytes there is no `last`: they go on after `count`.
- **A failure of the first piece** is one like any other, with its status. Behind it the client has a status and a part of the answer already. So the connection ends without the end that every answer in pieces has, which tells the client that something is missing: `fetch` fails, and so does `curl`. A client of HTTP/1.0, which knows no such end, gets a reset. The log says why.
- **How much a piece has** is for the framework to say. The first one has up to 500 lines or 100 rows. After that it follows what the turn before has used of its limits, how long it took and how large its rows were: up to 5,000 rows, about 256 KB, and a quarter of a second. A piece that was too much for one turn after all, or took too long, or has more than 512 KB in several rows, is undone and made again with a quarter of it, and the client hears nothing of that.
- **Nothing piles up.** The next piece is read when this one is saved, and the next rows are made when the client has taken these. Whoever sends slowly holds about 100 KB of memory, and the beginning of a line that has no end yet. Whoever reads slowly holds a piece of up to 512 KB, or one row that is larger, and neither of them a transaction of the database. All of that counts with the [requests of the thread](#what-a-client-may-send). When there is no room for more, a new stream gets 503. One that has begun may go on until three quarters of the part of its thread are taken, and breaks off after that. So new ones do not end those that have begun.
- **The login** is looked at before each piece. When it is over, whoever sends gets 401 for the rest, and whoever reads gets no more. For `@atMost` a stream is one request. The [steps](#steps) run with every piece.
- **`@maxSize("100MB")`** says how large a body may be, in KB, MB or GB. A `Stream` needs one. Any other operation with a body can have less than the usual 10 MB with it. More gets 413.
- **Where it cannot be.** A request has a stream in or one out, and not both. An answer in pieces belongs to a `GET`, has the status 200, and no header that the handler makes, because its header has gone before the handler knows the rest. A form, a page, a message, a `Live` and a token have no stream. An answer in pieces is never compressed.
- **In a story** a stream is a list with all of it, `{"team":7,"notes":[{"title":"eggs"},...]}`, and the rows that it wrote stand there by table and by id. Each line runs twice, in pieces of 1, 2, 4, 8 rows and so on, and in one piece. Both have to come to the same, because nobody knows how the network cuts a body. An answer with more rows than `caps.sent.room`, or one that goes on far behind what the line has, fails there. When a line is wrong, a story refuses all of them.
- **In a record** it is one line, when it is over. Of one that did not come to its end, only the rows that it has written are there. While somebody records, the app answers nothing else until the stream is over.
- **In the log** it is one line, with how many pieces it had: `200 5012.1ms, pieces: 51`. A client that went away has the status `-`.

## Answers that are one value

An operation that answers with one text, number, bool or time (`sum(...): int64`) answers `text/plain; charset=utf-8`, written as in a URL: `55`, `true`, `2026-12-23T09:00:02.000Z`, a text as it is. One that answers with `bytes` answers `application/octet-stream`, with the bytes as they are. Anything else is JSON. In a story, a record and `replay` the column `response` is JSON in every case: `55`, `"a text"`, and base64 for bytes.

`bytes` is `runik.Bytes` in Odin, because `[]u8` is a list of small numbers. In JSON it is base64, as TypeSpec says. They cannot be a part of the URL.

**In a table** `bytes` are a field like any other, such as `data: bytes` or `data?: bytes`: a `bytea` in Postgres, and a blob in SQLite. They go to the database and back as they are, also as `$1` of a query and as a column of its rows. A story, a record and a file of `@data` have them in base64.

- They cannot be `@unique` or in an `@index`, and `find` cannot look for them.
- Only the field itself can be `bytes`. A list or a model inside of a row is JSON, so `./generate` refuses `bytes` in there.
- A row comes with all of its bytes, and a turn reads 16 MB at most. So large ones belong in a table of their own, and not in the one that is shown as a list. A turn can make a row of 10 MB, or read one and answer with it, and has no room for a second one.

## HTML pages

With `@page("pages/note.html")` on an operation, the client gets an HTML page instead of JSON. A page is written in Mustache: `{{name}}`, `{{#list}}...{{/list}}`, `{{^list}}...{{/list}}` for when there is nothing, and `{{! a remark }}`. A failure is still answered as JSON.

- Every value is escaped, and that cannot be switched off. Where escaping is not enough to be safe (in a script, in a style, in `onclick`, outside of quotes, at the beginning of an address in `href`), a value is not allowed at all, and the app does not open.
- A section ends where it began: around whole tags, whole attributes, or a part of what is in the quotes of one. So a value is at the same place whether the section is there or not. Where it would not be, the app does not open.
- One thing it does not see: inside of `<noscript>`, `<select>`, `<svg>` and `<math>`, a browser can find an end in the quotes of an attribute, as in `<noscript><a title="</noscript>...">`, and what comes behind it is then something else than it looks. Nobody writes that by mistake, but look for it in a page that you did not write.
- A name that the answer does not have, or a page that no operation uses, also keeps the app from opening.
- A page can be up to 16 MB.

## The folder web

The files in the folder `web/` of an app go to a browser as they are: HTML pages, CSS, JavaScript, pictures, fonts. All of them are inside the program, so there is one file to deploy.

- A `GET` or `HEAD` of a path that no operation has gets the file at that path, with a `Content-Type` from the end of its name and an `ETag`, which is the hash of the file. A browser that has the file already sends `If-None-Match`, and gets a 304 without the file. `Cache-Control: no-cache` makes it ask every time, so a file that changed is seen at once.
- The `index.html` of a folder is also at the path of the folder: `web/index.html` is at `/`.
- When a file and an operation have the same path, the app does not open, and says which two are in the way of each other.
- Only a file that is there can be asked for. A path is looked up, and is never made into the name of a file, so `..` does not lead out of the folder. A file whose name starts with a dot is not sent.
- `serve --header "Content-Security-Policy: default-src 'self'"` puts this header into the answer with every page and every file of `web/`. The option can be there more than once. The headers that the framework writes itself, such as `Cache-Control` and those of `--origin`, cannot be set like that. When the contract has the same header at an operation, that one counts. The pages of `apps/teams/` work with the line above, because their scripts are files of their own.
- `./generate` sees whether an app has the folder `web` and which folders are in it, and writes that into `contract.gen.odin`. After a new folder, run `./generate` again. The files do not go into the module of the sandbox, because the app makes its memory new for every turn.

## Compression

`serve --compress` sends answers and files of `web/` as brotli or gzip to a client that takes that. It is off unless it is asked for, and then nothing is compressed and no request costs more. We recommend it [in production](README.md#in-production), except for an app as in "Why it is off" below.

- **What.** An answer of an operation that is JSON, HTML or text (`text/csv` too), and a file of `web/` that is text: HTML, CSS, JavaScript, JSON, SVG, XML, Markdown, WebAssembly, a manifest or plain text. Never `bytes`, a `File`, a picture, a font or anything else that is compressed already, and never an answer or a file of less than 1 KB, which fits into the first packet anyway. A result that would not be shorter is not sent either.
- **Who takes what.** `Accept-Encoding` is read as RFC 9110 says: weights, `q=0` for "not this one", `*` for every coding that it does not name, `identity`, any case, spaces, and several lines of it. The coding with the highest weight wins, and brotli when gzip weighs the same, because it is smaller. The answer goes out as it is when the client weighs `identity` more, or takes neither: it never gets 406. Without `Accept-Encoding` nothing is compressed.
- **Headers.** An answer that could have been compressed has `Vary: Accept-Encoding`, also when this one was not, so that a cache keeps one for each kind of client. `Content-Length` is that of what goes out, also for `HEAD`.
- **ETag.** A compressed file of `web/` has an ETag of its own: the ETag of the file with `-br` or `-gzip` at its end. It stays strong, because these bytes stay the same while the program runs. So a cache never takes one for the other, a browser that has the file as brotli hears 304, and `Range` and `If-Range` count the bytes of what goes out. The `ETag` that a handler gives becomes a weak one (`W/"5"`) with an answer that is compressed, because it stands for other bytes then. `If-None-Match` takes both.
- **When.** An answer is compressed on the request that it answers, with brotli at quality 2 or gzip at level 6. A file of `web/` is compressed once, when the app opens, at the highest levels: brotli 11 and gzip 12, which takes about two seconds for each MB of text. `./dev` takes the levels of answers for files, so that it still takes over a saved file within a second.
- **Memory.** Each thread of the server keeps its encoders, and uses them again for every answer: 1 MB for brotli, which is what brotli needs at its level for the largest answer, and 844 KB for gzip, each the first time that the thread needs it. An answer takes room as large as itself for its compressed form, from the memory of its request. An encoder that fails, for want of memory or anything else, sends the answer as it was.
- **Why it is off.** Compression makes the length of an answer depend on what is in it. When an answer holds a secret, such as a token, next to something that the client sent, somebody who can make a browser send requests and sees how long the answers are can find the secret a letter at a time, also over TLS (BREACH). An answer that brings the token of a login is never compressed, whether it comes as a text or in a cookie. Leave it off for an app with such answers, or keep its secrets out of answers that repeat what a client sent.

## Changing an app while it runs

`./dev [app] [port]` opens an app as `./serve` does, with the same database, and watches the files of the app. What it does when one is saved depends on the file:

| Saved | What happens |
|---|---|
| a handler, or a query in `queries/` | the lint reads it, the module of the sandbox is built, and the contract is read again. When a query changed, the database reads every query first, as when an app opens |
| a file in `pages/` or `web/` | the contract is read again, and an HTML page is read with the type of its answer, as when an app opens |
| `contract.tsp` | the emitter writes its `.gen.odin` files again, which counts as the next save |
| a `.gen.odin` file, or the framework | a new program is built and tried, and gets the port that is open |

- When that works, the requests that are being answered end with the old handlers, and those that come in the meantime wait. The new handlers, queries, pages and files take over between two requests. No request is lost, and the rows stay, because the app keeps its database.
- When it does not work (something does not compile, the lint refuses it, the database does not take a query, or a page cannot be read), the app answers as before, and the terminal says what is wrong, with the file and the line.
- A handler with a type that the program does not have yet, such as a struct for the rows of a query, also needs a new program, because values go from the sandbox to the program in the types of the program.
- A program of `./dev` reads queries, pages and the files of `web/` from the folder of the app, and not from inside itself.
- All of this is behind one switch, `DEV` in `runik/question.odin`. A program of `./release` has none of it.
- A client that keeps its connection open loses it when a new program gets the port, as when a server closes. It can connect again at once.

## Rows that come with the app

- `@data("name")` on a model instead of `@table`: its rows stand in `data/name.json` of the app, a JSON list of rows, sorted by id and each id once. The file is inside the program, as the pages are, and is read once when the app opens. `serve --data <folder>` reads `<folder>/name.json` instead.
- Nobody writes these rows: `@creates`, `@updates`, `@deletes`, `@unique`, `@index` and SQL are refused by the emitter. An operation reads them with `@reads` and the same words as a table.
- The core answers `read`, `exists` and `find` of these rows itself, at once and without waiting. No adapter sees such a table: not when it opens, not in the rights of an operation, not in `queries.txt`. An app with nothing but `@data` has no `database.gen.odin` and opens without `DATABASE_URL`.
- A file that does not fit its model, or an id that is not after the one before, keeps the app from opening, with the file and the row. In a story the rows are there from the start. `./dev` takes over a changed file.

## Sandbox

`./release` compiles the handlers into a WebAssembly module and puts it inside the program, and the handlers run in there. A program that is built the ordinary way runs the handlers directly, for debugging and for AddressSanitizer. The handler files are the same ones. `./check` runs every story both ways, and a difference in a single column is a failure.

- An instance is used again, but after every turn the app makes its memory what it was when it was new: the stack, every byte that was handed out to that turn, and what it wrote into the data of the module. So a global variable does not get from one request to the next. An instance where a turn broke, or that handed out more than 1 MB, is thrown away.
- A turn starts with 1.5 KB of the stack, so that only those are wiped. A handler that goes deeper traps and keeps nothing. It runs again from its first line with 4 KB, and if need be with all 64 KB, with the answers that it had, and its work counts once. Its operation starts with that much from then on. Nobody can tell: the answer, what it wrote and the log are those of one run.
- The data of the module is read-only for the processor. A turn has no need to write there, so mostly nothing has to be copied back. When a handler writes into a global variable, the write is done, and the page with that variable is copied back after this turn and all later ones. The constants, which the compiler puts into the data segments `.rodata` and `.odinti`, are another matter. What a handler gets of a constant is a copy (`days := DAYS` is an array on its stack). A module that writes there all the same, by itself or with the copies that wasmtime does for it, gets the write done, and its turn fails with "it writes into the constants of its module". The instance is thrown away, so no turn after it sees the write.
- What is not wiped is memory that was never handed out, and the stack beyond what the turn started with. A handler that passes the lint cannot write there, but a module that somebody made by hand can, so use only modules from `./release`. Under AddressSanitizer, `./check` looks at all of the memory after every turn.
- A module reaches the outside in two ways: `ask`, to ask the database or tell it to do something, and `take`, to receive the answer. So it cannot open a file, use the network or read the clock by itself. A module that wants anything else does not start. The lines of the log and the seed of random numbers go through `ask` as well.
- Every question is compared with the rights in the contract again at run time, and every pointer that comes out has to point inside the memory of the module. A `runik.Json` that comes out has to be one of its kinds, and no deeper than 64 levels, also when a list of it is in itself.
- When the app opens, it compares its own contract with that of the module (tables, operations and how types lie in memory). When they differ, it does not open.

These are the limits of one turn. Going over one gives a 500. The first time that an operation uses more than half of a limit, the app warns on stderr:

| What | How much |
|---|---|
| Work from the first line to the last | 200 million instructions (about 0.1 seconds). Asking the database costs 200 more for each question, and 1 for every 4 bytes that go in or out |
| Work of all the starts together | 1,000 million instructions (about 0.5 seconds). A handler starts again each time an answer comes, so work that it does again counts again |
| Questions | 1,000, writes included. `create_many` is one, however many rows it makes |
| Memory | 16 MB, with a stack of 64 KB in it |
| Data that is read | 16 MB |
| Data that is written, together with the answer | 16 MB |

For now, safety comes before speed. The plan is a way in Odin alone that protects as well, without WebAssembly.

## The log and random numbers

A handler uses `core:log` (`debugf`, `infof`, `warnf`, `errorf`) and `core:math/rand` (`int_max`, `float64`, `choice`, `shuffle`) as any Odin code does. The framework gives every turn a logger and a generator of its own, in the sandbox and without it.

**The log.** The lines of a turn stay with it until it is over. Then they come out on stderr together with its result, also when it got a 500 or crashed. When a handler starts again, because it waits for an answer or lost to another turn, the lines of the run that did not end are thrown away, and the next run writes them again. So each line comes out once. It says the time of the turn, the id of the request, the operation and the status:

```
2026-12-25T09:00:00.123Z 4k2-a17 PATCH /notes/:id 409 warn notes/notes.odin:40: note 1 has this title
2026-12-25T09:00:00.123Z 4k2-a17 PATCH /notes/:id 409 1.4ms
```

- The text stays on one line, and a line break in it becomes `\n`. So what a client sends cannot look like the line of another request.
- What a handler did wrong (a 500) and the warning that an operation used more than half of a limit come out the same way. So do the warnings of `core:http/server`, such as that it cannot take a connection because the process has no file handles left.
- In the sandbox the lines count towards the data that is written together with the answer.
- `caught` makes no mistakes in a line of the log, because no answer shows it.

**A line for each request.** `serve` writes one as soon as the answer is known: the time, the id, the operation (and not the path, which may have an id or a name in it that somebody typed), the status, how long it took, and "started 3 times" when the whole turn started more than once. The input is not in it. A request that fits no operation has `-` instead of the pattern.

- The id is three characters for this run of the program, letters for the thread that took the request (a to z, then two), and a number that counts the requests of that thread, such as `4k2-a17`. An answer of 500 or 503 has it in the header `X-Request-Id` too, so whoever sees the error can say which request it was.
- Each thread collects its lines, and writes them when a round of its event loop ends, or when there are more than 64 KB of them. So a busy server does not have to call the system for every request.
- `serve --quiet` leaves these lines out. What handlers log, and what went wrong, still comes out. We recommend it [in production](README.md#in-production).
- Stories, `replay` and `caught` have neither these lines nor ids.

**The log of a story** belongs to the line that made it, and is shown only below a line that got the wrong answer, so that the result does not drown in it. When `./check` runs the stories the second time and in the sandbox, every line has to log the same, to the letter.

**Random numbers** come from the ChaCha8 of `base:runtime`, in the sandbox and without it. It gets a seed of 32 bytes when a handler asks for its first number:

| Where | Where the seed comes from |
|---|---|
| A running app | the machine, another one for every request. So nobody outside can work the numbers out from the time and the request |
| A handler that starts again | the same seed as before, and so the same numbers |
| A story | the line itself: its time and its request (SHA-256). So it gets the same numbers every time, even when somebody adds a line above it |
| `replay` of a record | the eighth column of the line |

A request that asks for no number has no seed, and pays nothing for it.

## Waiting

An operation with `@waits` in the contract has a field `wait: runik.Wait` in its caps, and its handler may let time pass with `runik.wait(&caps.wait, 250 * runik.MILLISECOND)`. Without the decorator, `runik.wait` does not compile.

- A wait is a question like the others. The run of the handler ends there, a timer of the event loop of the thread of the turn starts it again, and then the answer is there. Nobody waits on a thread meanwhile. A handler that runs in the program itself waits inside its question, as it does for the database, on the thread that `serve --native` keeps for that.
- A turn that starts from nothing, because it lost against another one or needed the hash of a password, does not wait for the same time again.
- Never too early: the handler goes on only when the whole time has passed on the clock that never goes back, counted from when it asked. A timer of the system that fires early starts a new timer for the rest. A wait of 0 goes on at once, without a timer.
- Less than nothing, or more than a minute, is a 500. So is a wait after the first question to the database, because the turn would hold its connection for nothing. Before it, a turn that waits holds nothing.
- A handler that waits for another time when it starts again is at fault, as for any other question.
- Stories, `replay`, `serve --record` and `caught` do not wait at all: the time of a turn there is the one in its line. `caps.now` does not move while a turn waits, live or not.
- A server that closes answers the turns that wait when their time has passed, so it takes as long as the longest wait, at most a minute.
- `core:nbio` keeps its timers in a heap of its own: one entry of 16 bytes for each wait, and log(n) to add or take one. 32,000 waits at once are nothing to it.

## Postgres

`DATABASE_URL` says where the database is. The user in it has to own the tables and be able to create roles. The app talks to Postgres through `libpq`. It needs the connection of this owner only to open: Postgres reads every query for every role that has SQL ahead of time, and then the app closes that connection. So no request waits for it, or fails when it breaks.

An app with queries opens only on Postgres 17 and 18. The check of a query reads the form that Postgres itself keeps of it, and another version may write that in another way: on 16, a change of every row with `where id = id` went through without a warning. An app without queries opens on any version.

PgBouncer works in session mode only. Each connection of the app has statements that were prepared on it, and settings of its own (how long to wait, the time zone). In transaction mode the next statement may go to another connection of the server, which has neither.

**Tables**

- Each `@table` is one table and each field one column, with the same names as in the JSON. A list or a model inside is `jsonb`, a time is `timestamptz`, `bytes` are `bytea`, and Postgres counts the `id`.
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

A turn that finds no free connection waits in line, and who comes first is served first. It waits no longer than the app waits for the database (5 seconds), and no more than 8,192 turns wait on one thread. Beyond that the answer is 503, and stderr says why. A turn that has waited too long gets no connection any more, because nobody waits for its answer. When a connection breaks while a turn waits for its answer, that turn gets a 503, and the next request connects again. So does one that waits for a Postgres that stands still, as when its disk hangs: it has 6 seconds to say something. The way to the server and back, measured when a connection is made, does not count as the time of a query.

## SQLite

SQLite is inside the program of the app, so there is nothing to install and no server to start. `DATABASE_URL` is the path of the file, such as `data/notes.db`. What is said above about tables, about tables of somebody else and about rights holds here too. This is different:

- **SQL** is that of SQLite. A time is a number of microseconds: `date(placed / 1000000, 'unixepoch', '+7 hours')` is the day in Thailand. A list or a model inside is text, for `json_each`, and `bytes` are a blob.
- **Rights.** SQLite has no roles. While it reads a query, it asks the adapter about every table and column that the query touches, and the adapter answers from the contract. What it does not ask about, such as an id that a query writes by itself, the adapter finds in the program that SQLite makes of the query. That program can look different in another version, so an app uses the one that `./setup` builds.
- **Writing** is one turn at a time. One thread takes the turns that wait, saves what they wrote with one write to the disk, and then all of them get their answers. So no turn is in the way of another, but a slow one makes the others wait. That is why a turn has the writer for 1 second, from when it gets it until its handler is done. In a story and with `--record`, where nobody else waits, it is as long as the app waits for the database. A statement that is still running then is stopped, and the answer is 500. When the handler itself took that long, what it wrote is not saved, and the answer is 503. No more than 4,096 turns wait, and none longer than the app waits for the database (5 seconds). Beyond that the answer is 503.
- **Reading** goes on in every thread at once, and does not wait for writing. A query that reads for long moves to one of two threads for slow work, and is stopped after 5 seconds.
- **The file** can be used by several programs at the same time, when they run on the same machine. Next to it are two more, `-wal` and `-shm`. They belong to it while an app has it open, so to copy the rows, ask SQLite (`.backup`) and not the file system. Stop the app before a backup is put back in the place of the file: an app that is open keeps writing to the file it opened, and what it writes then is lost with it.
- **A table that was there before** has to count its ids with `autoincrement` when operations both create and delete its rows, because without it SQLite gives the id of a deleted row again. A table `without rowid` cannot be used. In both cases the app does not open, and says why.

## What is guaranteed

| What | What it means |
|---|---|
| Atomicity | All of what a turn writes is saved, or none of it |
| Isolation | Turns that write give the same result as one at a time. A turn that only reads sees all data as of the same moment. Nobody sees work that is half done, and reading does not wait for writing |
| Durability | An answer of 200 means that the database has saved it. It is not lost when the app dies |
| Id | The id of a row that was once saved is never used again, even when the row is deleted. Numbers can be skipped |
| Replay | With the same input, time and data, the same handler gives the same answer |

## A handler that breaks the rules

The answer is 500, and everything it wrote is thrown away, when it calls `runik.update` for a row that is not there, when it writes a value that could not be read back (NaN, a time after the year 9999, an enum value without a name, a text that is not UTF-8 or has a zero character in it, a `runik.Json` deeper than 64 levels), when a header of its answer has something in it that [cannot stand there](#headers-and-status), or when the response has a slice that points into the handler's own stack.

In the sandbox the following also give a 500, and no other request is affected: an index out of bounds, a division by zero, a loop that never ends, a procedure that calls itself without end, and going over a limit. The cause and the place are written to stderr.

Without the sandbox an index out of bounds kills the process, because Odin has no recover. The database still undoes the work that was not finished. With `--record`, the file gets a line with status 500 first, so `replay` can make it crash again.

## Stories, records and replay

One line for each turn, in seven columns with a tab between them. A **story** is a file where a human writes what has to happen. A **record** is a file where `serve --record <file>` writes down what really happened while somebody tried the app. Both have the same form, and `replay` plays either:

```
time  caller  operation  input  status  response  writes
2026-12-23T09:00:02.000Z  -  PATCH /notes/:id  {"id":2,"title":"six eggs"}  200  {"id":2,...}  [["put","notes",{"id":2,...}]]
```

- A column with nothing in it is `-`.
- `caller` is who sends the request, as JSON with what the handler gets in `caps.caller`. It is never a token, so stories and `replay` need no key. For an operation that everybody may call it is `-`. When it is `-` for one that needs a login, the answer is the 401 of the framework.
- For an operation that answers with a token, `response` is what is in it.
- A header of a request is in the input, under its name in small letters: `{"id":1,"if-none-match":"\"5\""}`. An answer with headers has all that the handler returned in `response`, and its own status in `status`: `201  {"location":"/notes/1","note":{"id":1,...}}`. A 304 is a 200 here, because only the client hears that nothing is new.
- A step can be asked by itself: `operation` is its name, as in `step member`, and `input` its parameters. At an operation the stories have to show each failure of its steps. That a step succeeds counts wherever it ran.
- `writes` is the rows that changed, each once and as it is at the end of the turn, in the order in which they were first touched: `["put", table, row]` or `["drop", table, id]`. Behind them stands what it [told others](#telling-others), in its order: `["tell", address, value]`.
- Stories, replays and records use a place of their own. On Postgres that is a schema called `runik_try_<number>` in the database that `DATABASE_URL` names, and on SQLite a file in the folder of the machine for temporary files. It starts empty, does not touch the rows of the app, and is gone at the end. If the program dies on the way, the next run deletes it.
- When the file of `--record` is there already, the app starts from the rows that the file tells of, and adds its lines at the end.
- After each line, `replay` makes the rows what the file says. So one difference does not make the later lines differ too.
- A story can have `?` in the column `writes` when it does not matter. It can also have empty lines, and lines that start with `#`.
- The JSON in a story can have any spaces, and its fields in any order.
- For an operation that answers with an HTML page, `response` is the data that goes into the page. When it is written as one text (`"<!DOCTYPE html>..."`), it is the whole page as the client gets it. Each such operation needs at least one line that shows the whole page.
- The record of a turn that asked for random numbers has an eighth column: the seed, as 64 hex digits. A line with seven columns, such as a story that somebody wrote or an older record, works as before, and gets its seed from the line.
- A line with `-` as its operation has only the column `writes`. It puts rows there that exist without any request, such as those of a table that the app only reads.
- In a story the ids of the tables start apart: the first table at 1, the second at 1001, and so on. When a handler or a query takes the id of the wrong table, it finds no row, and the story fails.

`<app>/memory.txt` says how much memory in the sandbox a request of each operation takes at most in the stories. The numbers are the same on every machine, rounded up to a power of two and at least 1 KB. When an operation takes more than that, the step `stories` fails. `./generate` writes the new size, for a human to look at and to accept with `./accept`. It keeps the old one for as long as that is enough, and makes it smaller when less than a quarter of it is used, so a small change does not change the file. Twice as much is always seen, and less than that may not be. The numbers are only as good as the data in the stories.

The step `caught` of `./check` looks at whether the stories notice a handler that is wrong. It writes a copy of the handlers and the SQL that has every small mistake it can make, switches them on one at a time, and runs the stories. Then it lets each operation do without each of its steps, one at a time. A mistake that no story notices needs another story, or a reason in `<app>/uncaught.txt`, which a human has to accept with `./accept`. This copy is not in the program that `./release` builds.

In a block with nothing in it to make wrong, such as a `case` that only returns a value, the mistake is to stop the program right there, so every story that gets there notices it. When none does, `./check` says "no story goes into ...", and somebody has to write one that does.

## Commands

```
./setup                          builds the pinned compiler, SQLite, brotli and libdeflate, and downloads wasmtime (once, the first time)
./serve [app] [port]             opens an app at 127.0.0.1 (default notes 8080), with Postgres if the app uses it. On SQLite the rows are in data/<app>.db
./dev [app] [port]               like ./serve, and takes over what is saved while the app runs
./release [app]                  builds the program for production, which runs the handlers in the sandbox
./generate [app]                 turns contract.tsp into code and writes queries.txt (needs Node)
./check [--json] [--strict] [app] checks everything, in 8 steps. --strict counts a step that was skipped, or ran only in part, as failed (for CI)
./accept [app]                   a human accepts the contract, stories, queries.txt and memory.txt that check waits for
build/notes_release serve [port] opens only the app, with the database that DATABASE_URL names
    --address <address>          opens it at another address of the machine, such as 0.0.0.0 in a container, or ::1
    --https <port>               answers HTTPS on this port as well, with --certificate <file> and --key <file>
    --token-keys <file>          the keys of an app that has logins, see Logins
    --plain-cookie               gives out a cookie for logins that works without HTTPS, to try an app on this machine
    --origin <site>              lets pages of another site call the app, such as https://www.example.com
    --header <line>              adds a header to every page and every file of web, see The folder web
    --quiet                      writes no line for each request. Recommended in production
    --compress                   sends answers and files of web as brotli or gzip to a client that takes that, see Compression
    --no-database                opens it without its database: an operation with a table answers 503, the others work
    --record <file>              tries the app in a place of its own, and writes every request as a line of a story
build/notes_release migrate <directory>
                                 applies versioned SQL migrations from the directory to DATABASE_URL
build/teams_release key          prints a new key for --token-keys
build/teams_release token <who>  prints a token for somebody, with --token-keys <file>
build/notes replay <file>        runs the handlers of now against a record or a story, and says what differs
build/notes stories <dir>        runs every story, and says which outcomes have no story yet
./gate/run                       breaks the app in one way after the other, and sees that check notices at the right step
./fuzz                           sends requests made from openapi.json to an app in the sandbox, then replays them without it (needs uv)
```

`build/notes`, which `./check` makes, has no sandbox. So it refuses to `serve`, unless it is told to with `serve --native`, which is for measuring speed and for debugging. `build/notes_release`, which `./release` makes, has the sandbox. The other commands work the same in both.

`serve` opens an app at 127.0.0.1 unless it is told otherwise, so no other machine gets in. For an app that has to be reached from elsewhere, such as one in a container, there is `--address 0.0.0.0`. Whoever can reach it can use every operation that needs no login, and an app without `@token` has no other. So whoever opens such an app to a network has to put something in front of it that asks first. `./serve` is always at 127.0.0.1. `--record` does not go together with `--address`, because a record writes everything that a client sends into a file. With an address that cannot be read, such as one with a port in it or the name of a machine, the app does not open, and says why.

`migrate <directory>` applies files named `<version>_<name>.sql`, in increasing numeric version order, using the database named by `DATABASE_URL`. Keep every applied file in the directory: Runik checks its SHA-256 checksum and refuses edited or missing migrations. All pending files and their history records are applied in one transaction; do not put transaction-control statements in a migration. The history table is `runik_migrations` in the PostgreSQL schema or SQLite database file. This command is explicit and does not replace the schema changes that Runik makes from the contract when the app opens. SQL is specific to the database adapter, and the migration files must be present on the machine that runs the command. Set `DATABASE_URL`, then run `build/notes_release migrate apps/notes/migrations`.

`serve --https 8443 --certificate <file> --key <file>` answers HTTPS on the second port and plain HTTP on the first, on the same address, with the same handlers, the same threads and the same line for each request. A shutdown ends both. The certificate is a PEM file with its chain, and the key a PEM file of its own. They are read when the app opens; when one cannot be read, or the key does not belong to the certificate, the app does not open, and says which. While the app runs it looks at both files once a second: a new pair is taken over by the connections that come afterwards, without a restart, and those that are open keep the pair they began with. A pair that does not fit yet, such as a certificate whose key is still being written, changes nothing, and is said once. `--https` without a certificate or a key, or on the port of plain HTTP, does not open, and says what is missing. `./dev` answers plain HTTP only.

What HTTPS is, with nothing to choose: TLS 1.2 and 1.3, nothing older. For TLS 1.2 only ECDHE with an AEAD cipher (AES-GCM or ChaCha20-Poly1305); TLS 1.3 has no other kind. No renegotiation and no compression. ALPN gives `http/1.1` to a client that offers it, and nothing to one that does not, which means the same; there is no HTTP/2. Session tickets have one key for every thread, so a client comes back without a full handshake. A handshake has 10 seconds, and a client that stalls in one holds up nobody: no thread waits for it. The server closes a connection with close_notify. An idle connection gives its buffers back to OpenSSL until it has something to read or to write. The server is a copy of Odin's `core:http/server` in `runik/http/`, with HTTPS and a smaller idle connection added, until Odin has them; its first file says what differs. HTTPS needs OpenSSL 3 (`libssl.so.3`, or `libssl.3.dylib` of Homebrew on macOS, or the file that `LIBSSL` names) when the app opens with `--https`, and not otherwise: it is loaded then, not built into the program.

For an app on Postgres, `./check`, the stories and `./fuzz` use `runik_test` in the Postgres of `compose.yaml`, or what `RUNIK_TEST_DATABASE` names. An app on SQLite needs no Docker.

## What is not guaranteed yet

- The sandbox only protects against handlers. A bug in the framework itself can still bring the app down.
- An operation that reads a whole table starts to give 500 when the data outgrows the limit. The contract has to split it into pages.
- A record keeps inputs and responses as text, secrets included. So it is for trying an app, and not for production.
- An `id` does not say which row was saved first. A client that asks only for what is "newer than the last id I saw" may miss a row that was saved later. Let it ask for a few from before that as well.
- Postgres limits temporary files to 64 MiB per backend, in addition to the statement timeout and answer-size limit. SQLite has a time, work-step and answer-size limit, but no temporary-storage cap yet; SQLite's available heap limit is process-wide and is not imposed because it could make unrelated requests fail.
- PostgreSQL carries Live messages between Runik app processes using the same schema; SQLite does not. Changes made outside Runik are not published to Live listeners.
- Nobody outside can work out a random number, but a record has the seed. So a random number is not for passwords or tokens. `core:crypto` is not in `vocabulary.txt` yet.
- The log has no limit per second yet, so a handler that writes a lot in a loop makes stderr long. In the sandbox there is the limit of 16 MB for each turn.
