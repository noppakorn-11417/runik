# 11. Whoever writes a handler waits less and looks up less

Postponed on 2026-12-24, until `./check` takes more than 5 seconds after one changed handler, or people start to need several rounds until it passes. Task 4.8 of the plan. Nothing of this is built yet. The numbers come from a trial outside this repository.

## Why

We did not know how many rounds it takes until `./check` passes, and what costs the time. So ten times somebody who had never seen the project got a contract, a request of two to four sentences and `AGENTS.md`, and added a feature to `notes`: pinned notes, a trash, labels, a change of all titles at once, a report. Five features, each done twice, by two kinds of writers: one is quick, the other thorough.

| | Quick (5 features) | Thorough (5 features) |
|---|---|---|
| The first handlers passed `./check` | 5 of 5 | 5 of 5 |
| Story lines that they never saw, and that a right answer passes | 105 of 105 | 105 of 105 |
| From the request to the end | 3 to 5 minutes | 15 to 83 minutes |
| Waited for `./check`, on a busy machine | about 1 minute | 4 to 7 minutes |
| Read the source of the framework, to find out what `AGENTS.md` does not say | 2 of 5 | 5 of 5 |
| Made their handlers wrong by hand, to see whether their stories notice | 0 of 5 | 5 of 5, up to 95 times |

So there are no rounds left to save: the first one passes. What costs time is waiting, looking things up, and work that `./check` could do.

One thing went wrong without anybody being told. The quick report counts words by going through all notes. It passes every story. With 300 notes of 150 words it answers 500, because that is more work than a request may do.

## Decision

- **`./check` does not do again what cannot come out differently.** Every step keeps a list of the files it has read, and runs again when one of them has changed. The compiler itself says which files it read. Steps that do not need each other run at the same time.
- **`./check --stories`** runs the stories and nothing else, for those who try things.
- **`./check` says how far an operation goes.** Every story measures how much work a request is and how many rows it has read. When the work grows with the rows, `./check` tries it with more and more copies of the rows of the story, and there is a line about it:

```
stories   ok
    notes/report.odin:7: GET /notes/report goes through all of `notes`. With rows like those in the stories it stops working somewhere between 12,000 and 16,000 of them
```

- **`AGENTS.md` says what the writers had to look up:**
  - `find` cannot look for a field that is empty or not empty.
  - `strings.to_lower` and sorting are slow in the sandbox. A request can do them for about 30,000 words.
  - A story may write a time without its milliseconds.
  - When the request changes what an existing operation does, the stories of that operation change too, and only in the lines that the request is about.
  - How `./check --stories` is used.
- **[ADR 4](0004-stories-are-tried-on-wrong-handlers.md) makes the wrong handlers.** Five of the ten writers made them by hand.

## What it looks like

`contract.tsp`, handlers and stories stay as they are. `./check` prints the same as today.

A reviewer sees one thing more: the line about an operation that goes through a whole table. A reviewer can skip nothing new because of this ADR. But the changes come sooner.

## What can go wrong, and what catches it

| What can go wrong | What catches it |
|---|---|
| A step is skipped that would have failed | The 14 patches of `gate/`, 23 other changes and 4 changes that were taken back were run both ways. The output and the exit code were the same every time. `./gate/run` keeps comparing the two |
| Somebody changes a file in `.odin/core` by hand | Nothing. Those files are compared by size and time, because there are thousands. `./setup` brings back the right ones |
| A story passes or fails by the speed of the machine | It is remembered the way it came out. `./check --all` runs everything |
| The line about rows is wrong, because rows in the stories are smaller than real ones | It says "with rows like those in the stories". It is a hint, and never fails |

## What will be measured

On a quiet Mac:

| `./check` after | Today | Then |
|---|---|---|
| one changed handler | 3.6 s, at worst 4.8 | 3.0 s, at worst 3.1 |
| no change | 3.9 to 5.3 s | 0.1 s |
| everything new | 24 s | 15 s |

The plan wants 5 seconds or less after one changed handler. That already holds today, but not by much.

When it is built, the same is done again with five other features that are equally hard and that nobody has seen: `b1` to `b5` of the trial.

## What else there was

- **Run only the steps that a change can reach, decided by a list that we write.** Simpler, and wrong as soon as somebody forgets to add a file to the list. The compiler never forgets.
- **Build without optimization while somebody is working.** The module builds in 0.3 seconds and not in 0.5. But then the sandbox runs another program than the one that is released.
- **A program that stays open and watches the files.** That is `./dev` in [ADR 5](0005-a-handler-is-ordinary-odin.md), and it is for trying things by hand. What decides has to start from nothing.

## A rule of the plan that should change

The plan calls this done when the number of rounds is a third lower. It is one round already, so that cannot happen. Instead, with the five new features:

- every first handler passes `./check`, and every unseen story line passes,
- the time spent waiting for `./check` is half of what it was,
- nobody reads the source of the framework.

## Questions of the plan

- **Which messages send somebody the wrong way, and what should they say?** None did. The two that they saw were "this handler is missing", with the line to write, and "the contract does not let this operation delete Note: it has no @deletes(Note)". Both were understood at once. What sent them the wrong way was silence: about the report that stops working, and about what `find` cannot do.
- **Which steps can `./check` skip when only a handler has changed, with the same result?** `contract` and `test`: nothing that they read has changed. The others need the handler.

## Before this is picked up again

- The three new conditions are not decided yet.
- There is a fourth one: a handler that passes its stories and fails when there is a lot of data has to be named. That was the only mistake that the trial found.
