# 15. A story can come first, from trying, or from a review

24 December 2026. Status: Proposed. Task 4.7. Comes after ADR 6.

## Why

A story is the thing a human agrees to. Today it can only be written last. `./accept` refuses while anything fails, and a story of an operation without a handler fails. So the handler is there first, and whoever writes the story copies what the handler answered. A wrong answer is copied too. ADR 4 found stories like that.

And two good sources of stories are thrown away. Somebody tries the running app with a few requests, sees that it is right, and nothing of it is kept. A reviewer says "this should be 409", the code is changed, and nothing stops the same mistake next month.

## Decision

1. **A story can be accepted before its handler exists.** `./check` runs without the handler, checks everything about the story that needs no handler, and then lists what has to be written.
2. **`./story <name>` makes a story from what somebody just tried.** It keeps the last requests and only those before them that their answers need.
3. **A comment of a review that corrects an answer becomes a story line.** The reviewer types the right answer, not the whole line.

A machine writes down, a human says whether it is right. That stays the job of `./accept`, for all three.

## What it looks like

The contract gets a new operation:

```typespec
/** Puts a note at the top of the list. Pinning it again changes nothing. */
@post @route("/{id}/pin") @reads(Note) @updates(Note)
pin(@path id: Note.id): Note | NotFound;
```

The story comes next, and there is no handler yet:

```
# A pinned note comes first, and the others stay in their order.
2026-12-24T09:00:00Z	-	POST /notes	{"title":"milk"}	200	{"id":1,"title":"milk","body":"","pinned":false}	?
2026-12-24T09:00:01Z	-	POST /notes	{"title":"bread"}	200	{"id":2,"title":"bread","body":"","pinned":false}	?
2026-12-24T09:00:02Z	-	POST /notes/:id/pin	{"id":2}	200	{"id":2,"title":"bread","body":"","pinned":true}	[["put","notes",{"id":2,"title":"bread","body":"","pinned":true}]]
```

`./check` ends with exit code 3, which is new. Nothing failed, but something is missing:

```
compile   MISSING
    notes/contract.gen.odin:52: nobody has written notes_pin :: proc(caps: ^Notes_Pin_Caps, input: Notes_Pin_Request) -> (Note, Notes_Pin_Error)
stories   MISSING
    notes/stories/pins.tsv:4: POST /notes/:id/pin waits for notes_pin. It has to give the 3 accepted answers of pins.tsv 4 5 6
accepted  WAITS for ./accept
    notes/stories/pins.tsv: no human has accepted it yet
```

A human runs `./accept`. Whoever writes the handler has a list of what to write and of the answers it has to give. When the handler is right, `./check` is 0, and nobody is asked a second time.

**What is checked without a handler.** The operation exists. The input fits. The answer has the status and the type that the contract gives. A failure is one that the operation has, and it writes nothing. Every write is allowed by the rights of the operation. A new row has the next id. Then the writes of the line are done as it says, so the lines after it see the right rows. In the trial eight stories with a mistake each were refused, each with its own message.

**How the framework knows that a handler is missing.** With what Odin has: the generated file says `notes_pin when #defined(notes_pin) else nil`, and only for `./check` and for trying. `./serve` and a release do not build without all handlers, as today.

**From trying.** `./serve notes --record` answers from an empty store of its own and writes every request to a file (that is there since ADR 6). Then:

```
$ curl -X POST http://127.0.0.1:8080/notes -d '{"title":"dentist"}'
$ curl -X PATCH http://127.0.0.1:8080/notes/2 -d '{"title":"dentist"}'
$ ./story same_title 2
notes/stories/same_title.tsv: 2 requests, and 1 of the 40 before them that they need
```

The rows get the ids that they have in the short story, also inside inputs and answers. No guess is needed for that: every table has its own type for its ids (ADR 5). The name of the story stands for "I tried this". Whether each answer is right is what `./accept` asks.

**From a review.** The page of ADR 16 offers it next to each line of a story. It takes the lines up to there and the answer as it is now, and the reviewer changes the answer. A message of a failure may stay open with `?`, because a reviewer who asks for a 409 does not know its text yet.

## What we measured

On the framework of the morning of 24 December, with rows in memory:

| | |
|---|---|
| 20 random records of 505 requests, made into stories | 20 of 20 pass, also in the sandbox |
| Lines of such a story | 15 in the middle, from 8 to 65 |
| Tries to get there | 224 in the middle |
| 48 comments of real reviews | 24 became story lines, 3 became rules (task 4.3), 21 neither |
| Of the 21 | 10 about how the code is written, 6 need another contract first, 5 about how many rows are read |
| Of the 16 lines that correct an answer | 14 fail on the handler they talk about: the reviewer was right |
| What the reviewer types | 28 characters in the middle, 13% of writing the line by hand |

So 27 of the 38 comments that are not about how the code is written became a story or a rule. The plan asks for 8 of 10. Leaving the message of a failure open helps, and rules about cost would take the other five (task 4.3). Without them we do not get there.

With Postgres every try costs about half a millisecond for a line, so a story from a long record takes 2 to 3 seconds and not 0.2. That is worked out from the stories we run today, not measured.

## What a reviewer sees

One more fact next to a story: **agreed before its handler existed**, or not. `./accept` writes the handlers that were missing into `accepted.txt`, so it can be read there later and does not depend on how somebody commits. Lines that were agreed before are the ones to trust more. Lines that came later are the ones to read twice.

## What it costs

- A new status, `MISSING`, and exit code 3, which everybody who reads the result of `./check` has to know.
- About 650 lines of Odin in the trial, 420 of them for making a record short. A release does not run them.
- A handler that has to change for a new story still fails that story, and `./accept` refuses. Its owner takes the old handler out first. Then it counts as missing. We did this in the trial and it is honest: nobody has written the new one yet.

## What can go wrong, and what notices it

| It can go wrong | Noticed by |
|---|---|
| A story is accepted that no handler can ever satisfy | The checks above for what a machine can see. The rest shows when somebody writes the handler. Then the story has to change, and `./accept` asks again |
| A missing handler gets into a release | The release does not compile. A new gate patch takes a handler away and expects `MISSING` |
| The short story passes for another reason than the long record | Every kept line has to answer as it did in the record, at every try |
| Somebody accepts what was only written down | Nothing. The file says in its first line that the answers are what the app gave. It is why `./accept` shows it |

## What else we thought about

- **Stand-ins for missing handlers in a generated file.** More files, and somebody has to delete them. `#defined` is one word of Odin.
- **Let `./accept` go ahead when a story fails.** Then a wrong handler and a missing one look the same.
- **Let `./accept` make the commit**, so that the history shows what came first. It would mix a decision of a human with the state of a working copy. A line in `accepted.txt` says the same.
- **Keep the whole record as a story.** 505 lines that nobody reads.

## Done when

- A human accepts the story of a new operation without a handler, and `./check` says what is left to write.
- Five requests with `curl` become a story that passes, with one command.
- The comments of the next ten real reviews: how many become a story or a rule. The plan asks for 8.
- The time of `./story` on Postgres is measured and stands here.

## Questions of the task

- **How is a story accepted before the handler, when `./accept` refuses a `FAILED`?** A missing handler is `MISSING`, not `FAILED`.
- **How does trying on rows that are there already become a short story from nothing?** Trying starts from an empty store and everything is written down, so every row has a line that made it. We do not make stories from a database that was there before: the rows of a user do not belong into a repository.
- **How does a comment become a story or a rule?** Part 3 above for stories. Rules are task 4.3.
