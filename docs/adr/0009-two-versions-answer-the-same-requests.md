# 9. The old version and the new version answer the same requests

Postponed on 2026-12-24, until there is a real app whose handlers change often. Until then `./fuzz` and `replay` do this work, and find 23 of the 28 wrong handlers. Task 4.2 of the plan. Nothing of this is built yet. The numbers come from a trial outside this repository.

## Why

A story shows the requests that somebody thought of. A change can pass every story and still answer other requests in another way. The diff of the handler does not say which.

In the trial `notes_rename` was changed to look only at the first word of a title. Every story passes. But a note with the title "note 1" can no longer be given the title "note 1" when there is a "note 2".

`./fuzz` and `replay` can find such a change today: requests made from `openapi.json` go to the old version, and the new version replays that journal. In the trial that took 5 to 10 seconds for 1,709 requests, without the builds. It needs Python. What it reports is a line somewhere in a long journal. And of the 28 wrong handlers of ADR 4 it found 23.

## Decision

A new command, `./compare [app] [commit]`, says which answers change between a commit and the working copy.

- **Two versions in one program.** The handlers of the commit come out of git and are built as a second module, with the framework of the working copy. One program has both contracts in it and runs each version in a sandbox of its own, as in production.
- **The same rows, the same time.** Both versions answer every request from the same rows and with the same `caps.now`. The rows only move on by what the old version wrote. So one difference does not cause the next, as in `replay`.
- **The rows come from the stories.** Every state that a story passes through is tried with made-up requests, which change nothing. After its last line a story goes on with made-up requests that are kept. That gives rows that no story has: two notes with one title, a table that is longer than a page.
- **Made-up requests take their values from what is there.** From the rows: an id that exists, the one that comes next, one that was deleted, a text that a row has, one word of it, a part of it, the same beginning with another end. From the stories: what they give the same field. From the contract: both edges of every rule and one step past them. For a number also how many rows there are, one less and one more.
- **What differs comes in groups.** A group is an operation and what changed: `200 -> 409 title_taken`, or `200, but more rows in the answer`, or `204, but it writes nothing now`. A group is one line and one example. At most twelve groups are shown, the ones with another status first.
- **An example is a story.** Lines are taken away from before it for as long as the same difference still shows. What is left starts from an empty store. With the answer that is right it can be pasted into `stories/`.
- **A group says whether a story knows about it.** "A story says so" when a story of the new version has such a request with the new answer. "No story shows it" otherwise.
- **The same two versions give the same report every time.** The requests come from a fixed seed.
- **Rows in Postgres, after task 2.0.** Both versions use one connection and one transaction that is never committed. Every request runs behind a savepoint: first by the new version, which is always undone, then by the old version, which is undone too unless the request is one that is kept. A transaction does not undo a sequence, so the comparison puts the sequences back itself.

The exit code is 0 when no answer differs, 2 when a human has to read something, and 1 when it could not compare. When no commit is given, it is the one in which `accepted.txt` last changed: what a human last agreed to. Task 4.4 compares the contract with the same version.

The report has one more kind of group, at its end: the same answer from other work, which is more rows read or fewer.

Task 4.5 puts this report on the page of the review, under "answers that changed". Task 4.6 runs it for every pull request, against the commit that the pull request starts from.

**What a reviewer sees in addition:** this report. **What a reviewer can skip:** trying requests by hand to find out what a change did, and every group that says "a story says so", because `./accept` shows those lines of the story anyway. A change that should change no answer and gets "no answer differs" needs no reading for that question. That is not a proof, and the numbers below say how far it goes.

The program that `./release` builds has nothing of this in it. In the trial it is 1,500 lines of Odin, next to the 4,300 of the framework without its tests. About 650 of them make the requests, and 250 more are for rows in Postgres.

## What it looks like

`contract.tsp` stays as it is, and a handler gets no new word. This is the change of the trial:

```diff
-	for other in hetianxia.find(&caps.notes, "title", input.title) {
-		if other.id != note.id {
+	for other in hetianxia.find(&caps.notes) {
+		if other.id != note.id && first_word(other.title) == first_word(input.title) {
 			return {}, Title_Taken{"another note has this title"}
```

`./check` passes. `./compare` says this, with a tab where a story has one:

```
notes: 3c61c97 and the working copy
2000 requests, each answered by the old and by the new version from the same rows at the same time, in 89 states of 4 stories
76 answers differ

PATCH /notes/:id  200 -> 409 title_taken: 76 of 408 requests, no story shows it
    2026-12-23T09:00:00Z  -  POST /notes  {"title":"note 1"}  200  {"id":1,"title":"note 1","body":""}  ?
    2026-12-23T09:00:01Z  -  POST /notes  {"title":"note 2"}  200  {"id":2,"title":"note 2","body":""}  ?
    old   2026-12-23T09:00:02Z  -  PATCH /notes/:id  {"id":1,"title":"note 1"}  200  {"id":1,"title":"note 1","body":""}  [["put","notes",{"id":1,"title":"note 1","body":""}]]
    new   2026-12-23T09:00:02Z  -  PATCH /notes/:id  {"id":1,"title":"note 1"}  409  {"error":"title_taken","message":"another note has this title"}  -
```

The reviewer says which of the two is right. Here it is the old one, and with that line the example is a story. The old handler passes it and the new one fails it:

```
# A note can get the title it has, also when another title starts with the same word.
2026-12-23T09:00:00Z	-	POST /notes	{"title":"note 1"}	200	{"id":1,"title":"note 1","body":""}	?
2026-12-23T09:00:01Z	-	POST /notes	{"title":"note 2"}	200	{"id":2,"title":"note 2","body":""}	?
2026-12-23T09:00:02Z	-	PATCH /notes/:id	{"id":1,"title":"note 1"}	200	{"id":1,"title":"note 1","body":""}	[["put","notes",{"id":1,"title":"note 1","body":""}]]
```

When the contract changes, there are four more kinds of group. These come from four other changes of the trial, each shown without its example:

```
GET /count  is new, so there is nothing to compare: 118 requests (118 x 200)

DELETE /notes/:id  is gone: 259 requests got an answer before (253 x 204, 6 x 400 invalid)

GET /notes  is refused now: limit: max=50: 58 of 690 requests (before: 58 x 200)

GET /notes  takes what was refused: newest: unknown field: 285 of 903 requests (now: 285 x 200)
```

With rows in Postgres the report is the same. In `shop` of the trial of task 2.0, `orders.sql` got `o.placed <= $3` where it had `<`. Two long rows are cut here:

```
GET /orders  200, but more rows in the answer: 23 of 386 requests, a story says otherwise, line 17 of shop/stories/shop.tsv
    2026-12-23T09:00:00Z  -  POST /customers  {"name":"Ann Lee"}  200  {"id":1,"name":"Ann Lee"}  ?
    2026-12-23T09:00:01Z  -  POST /customers  {"name":"Bo Lee Ann"}  200  {"id":2,"name":"Bo Lee Ann"}  ?
    2026-12-23T09:00:06Z  -  POST /orders  {"customer":2,"lines":[{"item":"tea","count":1,"price":30}]}  200  {"id":1,...}  ?
    old   2026-12-24T09:00:08Z  -  GET /orders  {"state":"open","until":"2026-12-23T09:00:06Z","sort":"newest"}  200  []  -
    new   2026-12-24T09:00:08Z  -  GET /orders  {"state":"open","until":"2026-12-23T09:00:06Z","sort":"newest"}  200  [{"id":1,"customer":"Bo Lee Ann",...}]  -
```

## What can go wrong, and what catches it

| What can go wrong | What catches it |
|---|---|
| Two versions that are the same are said to differ | A test compares a commit with itself, and nothing may differ. In the trial: 10 runs with 10 seeds, in memory and in Postgres, and none differed |
| It finds nothing any more, and nobody sees it | A new patch in `gate/`, the rename above: `./compare` has to answer with one group about `PATCH /notes/:id`. And the wrong handlers of ADR 4 are tried the same way: 26 of 28 show today |
| A handler of the new version never ends | The sandbox stops it after 0.03 to 0.1 seconds, and that is a difference like any other, `200 -> 500 fault`. After 20 of them the operation is not tried again, and the report says so |
| Postgres refuses the SQL of the new version | The same: `200 -> 500 fault`, with the words of Postgres. The savepoint is undone and the comparison goes on. Seen in the trial |
| The old handlers do not build with the framework of today | `./compare` says that the old version does not build and ends with 1. A change of the framework itself is not compared here: it has its own tests, `./gate/run` and `./fuzz` |
| The contract changed | Requests are made from both contracts. What only one of them takes is in a group of its own and is never kept |
| A table changed its shape | A new field that may be missing works: the rows of the old version are given to the new one by name. Seen in memory and in Postgres. A column that is gone, or has another type, keeps an app from opening today, and then `./compare` ends with 1 and says why. That part was not tried, and it waits for task 2.6 |
| The two versions hand out other ids, because a sequence does not go back with a transaction | The comparison reads every sequence after a request that is kept, and puts it back after one that is undone. Without that, two builds of the same code differed in 298 of 2,000 answers |
| Thousands of savepoints end up inside each other | A savepoint is released after it was undone |
| Something else on the server holds a lock, and the comparison waits | In the trial one comparison waited 13 minutes while every other program on the machine stood still. The cause was not seen. Roles belong to the whole server, and other programs there made roles with the same names. So the comparison gets a database and roles of its own, and a time limit |
| An example stays long | It is shown with its first six and its last six lines, and how many are left out. Making it shorter stops after a fixed number of requests |
| A value that matters is in no row, no story and no rule, such as `> 1000` in a handler | Nothing here. The step of ADR 4 says when no story notices that boundary. A story with that value then gives it to the comparison too |
| Somebody takes "no answer differs" for a proof | The first line says how many requests were tried. Of the mistakes of ADR 4 that change an answer, every one showed, and that is counted again whenever the way of making requests changes |

## What it costs

About 1,600 lines of Odin: 450 make the requests, 500 make the groups and the report, 300 run both versions, and 250 are for rows in Postgres. They are in the framework, because the comparison has to give both versions the same rows, but `./release` leaves them out. The JSON, the contract, the sandbox and the stories are used as they are.

## What will be measured

The trial, on an Apple silicon Mac, with nothing else running. Each time was taken three times or more.

| | `notes`, 5 operations | Ten copies of `notes`, 50 operations | `shop`, 13 operations, rows in Postgres |
|---|---|---|---|
| Requests | 2,000 | 19,580 | 2,000 |
| Both versions answer them | 0.03 to 0.05 s | 0.2 to 0.5 s | 2.0 to 3.6 s |
| `./compare`, all of it, with its three builds | 0.9 to 4.2 s | 1.8 to 3.2 s | 3.5 to 6.8 s |
| Limit of the plan | 10 s | | |

What it finds, of the 28 wrong handlers of ADR 4:

| | They show |
|---|---|
| The stories of today, as tests | 24 |
| `./compare` | 26 by another answer, the other 2 by the rows they read |

Those 2 are the ones that change no answer.

After it is built, the same is measured for `notes` and for the first real app, on this Mac and in CI: the time of `./compare`, and how many of the wrong handlers show. At Gate 4: whether reviewers find a planted change of an answer faster with this report than with the diff.

## What else there was

- **Requests from `openapi.json` over HTTP, then `replay`.** This is what there is today. 5 to 10 seconds for 1,709 requests, and 23 of the 28 show. A request cannot be tried without being kept, so an example is a line deep in a journal.
- **Requests from the contract alone, made inside the framework.** As fast as what is proposed. 24 of 28: there are never 51 notes at once, and no note is ever renamed to the title it has.
- **Only the requests that the stories have, on every state of every story.** 24 of 28, the same as the stories find as tests. Nothing shows that needs a value no story has.
- **Values from the rows, but from an empty store and not from the stories.** 25 or 26 of 28. In four of five runs there were never 51 notes.
- **Two programs, and a journal between them.** It would also work when the framework changed. But the program that makes the requests has to see the rows of the other one, and has to try a request without keeping it. That is a protocol between two programs, where one program needs none. It was not tried.
- **Rows in Postgres: a database for each version, made from one template, or a schema for each.** As fast: 0.5 to 0.7 and 0.3 to 0.4 seconds to get ready, then 2,000 requests in 1.9 to 3.9 seconds. But each version keeps what it wrote itself. After the first difference in what was written they no longer start from the same rows. In the trial a `where` that lost a condition gave 6 groups where one transaction gave 1.
- **Requests from production.** The plan rules that out, and such requests hold what people typed.

## Questions of the plan

- **Where do the starting rows come from, so that the cases turn up that are easy to get wrong?** From the stories, and from made-up requests that go on where a story ends. The values come from the rows, from the stories and from the rules of the contract. Of 2,000 requests on `notes`, 460 met rows where a text is there twice, 81 got a page that ends before its limit, 179 had a value at the edge of its rule, and 83 renames met a title that was taken. With only the requests of the stories those numbers are 0, 15, 39 and 13. Rows of somebody else could not be tried, because nobody can log in yet. With task 2.3 a made-up request goes out twice: as the caller who owns the row that it names, and as another one. The callers come from the stories.
- **How is a new operation shown, which has no old version?** As a group of its own: "is new, so there is nothing to compare", with how often it answered what, and one example. Its requests are never kept, so the rows stay those of the old version. It does not change the exit code. Its stories are what checks it.
- **What happens when the contract changed so that an old request cannot be sent?** Requests are made from both contracts. One that the old version answered and the new contract refuses is in a group "is refused now", with the rule that refuses it. It counts as a difference, because this is what breaks for a client. One that only the new contract takes is in a group "takes what was refused". An operation that is gone is in a group "is gone". Two refusals with other words are not a difference.

No rule of the plan stands in the way of this. One addition is proposed: when task 2.0 is done, the three lines of "done when" of task 4.2 are measured again with rows in Postgres.

## Before this is picked up again

- It uses what every database has to be able to do after [ADR 6](0006-handlers-can-use-all-of-sql.md): undo a request, including the next id.
- It has to say whether `replay` and `./fuzz` are still needed next to it.
