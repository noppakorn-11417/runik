# 16. One page says where to look

24 December 2026. Status: Proposed. Task 4.5, the first version. Comes after ADR 6.

## Why

A plain diff gives every line the same weight. A new right to delete rows looks like a renamed variable. Whoever reviews has to find out alone which lines are dangerous, which lines a story already proves, and which lines no story would miss. That is what takes the time, and what gets missed.

`./check` knows most of the answer already. It knows the rights, the queries, the stories, and since ADR 4 the lines that can be wrong without a story noticing. It says so in many places, and only when something fails.

## Decision

1. **`./review` writes one HTML file**, `build/review/notes.html`. It compares the working copy with the last version that a human accepted. You open it from the disk. It needs no server and asks the network for nothing.
2. **What is dangerous comes first**: new rights, clients that break, answers that changed, and accepted stories that say something else now.
3. **Nothing is hidden without a word.** What needs no eyes is folded, with the reason and the number of lines, and everything opens.
4. **It judges nothing and accepts nothing.** Accepting stays `./accept`, by a human.

## What it looks like

These two pictures are from the trial, on a real change: "Deleted notes go to a trash".

![The top of the page: what was asked for, how much there is to look at, and the dangerous things first](0016-first.png)

Each item is one sentence with its proof under it, and a box to tick. Below that, for each operation, what the contract says stands next to what the stories show. Then comes the code:

![One operation: the contract before and now, the stories that show it, and the handler with the stories that notice each line](0016-handler.png)

`✓ 4 empty_trash 10, notes 11, 12` next to a line means: four mistakes were tried on this line, and these lines of stories notice them. A line that nobody would miss has a mark in another color and says which mistake.

From top to bottom:

| Part | What is in it | Where it comes from |
|---|---|---|
| Look here first | New rights, on tables and in queries. Clients that break. Answers that changed. Accepted story lines that say something else now | The two contracts, `queries.txt` of ADR 6, `./fuzz` with `replay`, `accepted.txt` |
| Then look at | New stories, new queries, lines that no story notices | `git`, the steps `queries` and `caught` |
| Contract | A table of the operations, then the changed lines | The two contracts |
| Stories | As conversations: asked, answered, written. A list is a table, so a missing row shows. "29 days later" stands between two lines | The stories. Each line says whether it was agreed before its handler existed (ADR 15) |
| Handlers and queries | By operation, with the marks above. Queries stand there in full | The step `caught` |
| Folded | Generated code, accepted stories that did not change, and why each is folded | |

The first list also comes out as text, for a terminal and for a pull request:

```
look first
  notes/contract.tsp:78   the new DELETE /notes/trash may read and delete from notes
  notes/contract.tsp:55   DELETE /notes/:id may now read and change notes, and may no longer delete from notes
  DELETE /notes/:id       answers differently: 227 of 336 requests. Line 7 of empty_trash.tsv says so
```

## How it knows that an answer changed

`./compare` is kept for later (ADR 9), so the first version uses what is there. It takes the requests of `./fuzz` on the old version and replays them on the new one. Answers that differ are put together by operation, and one example for each is made short the way ADR 15 does it.

This has a gap, and the page says it at each new operation. The rows of the replay are the ones that the old version wrote. What only the new version writes is never there. In the trial the new `restore` answered 404 in 322 of 331 requests and never 200. For what is new, only its stories speak.

## What we saw in the trial

We made pages for two real changes of `notes`, each a new feature:

| | a1: pinned notes | a2: a trash |
|---|---|---|
| Lines in the diff | 362 | 323 |
| Lines the page asks to read | 85 | 117 |
| Things to look at first, then, and folded | 0, 6, 8 | 4, 13, 7 |
| Mistakes tried on the handlers, and noticed by a story | 75, 57 | 82, 64 |
| Requests compared, and answers that differ | 2,728, 0 | 2,904, 227, all in one group |

"Lines the page asks to read" is our own count: changed lines of the contract, new and changed story lines, marked lines of code, and examples. **It does not show that a review gets faster or finds more.** Nobody has reviewed with it yet. That is what Gate 4 measures, after the beta.

It took about 3 seconds for `notes` and 10 for a shop with 94 mistakes to try. The computer was busy with other work, so take that as a size and not as a measurement.

## What it costs

- The trial has about 2,600 lines, in Python, with 200 lines of style and 200 of script. Here it will be a tool in Odin like the others, `tools/review`. It is not part of the framework and not in a release.
- It builds the old version too, so a page needs about two `./check`.
- The step `caught` stops at the first story that notices a mistake. For the page it has to go on and name them all, so it is slower there.

## What can go wrong, and what notices it

| It can go wrong | Noticed by |
|---|---|
| The page leaves out something dangerous | Its own tests: for each kind of dangerous change a small project, and the item that has to be there. The changes of `gate/` are the first ones |
| A reviewer trusts "folded" and a mistake is in there | Only what is generated or was accepted before is folded. `./check` compares the first with the contract and the second with `accepted.txt` |
| Text of the app runs as a script in the page | Everything is escaped, and the page forbids itself every script but its own. A test puts `<script>` into a title |
| The last accepted version does not build, because a story was accepted before its handler (ADR 15) | The page takes the last accepted version that builds, and says which one |

## What else we thought about

- **In the terminal.** Handler and stories side by side need width, and a list of rows wants a table. The short text covers the case where somebody only wants to know whether to look.
- **As a comment on a pull request.** GitHub shows no second column, and the repository has no pull requests yet. The short text can go there with task 4.6.
- **A small web server.** A file is enough to read. A server would have to be started, and stopped.
- **Let a model say what is dangerous.** Then somebody has to review that.

## Done when

The plan says: the first version is used to review five real changes. After each we write down what the page did not show and what nobody needed, and the page is changed once. The second version adds rules (task 4.3) and whom a change of the contract breaks (task 4.4).

## Questions of the task

- **A web page, a terminal, or a comment?** A page in a file, and its first part as text.
- **Can it show next to each line of a handler which story proves it?** Yes, from the step `caught`. For a line on which no mistake can be tried it says nothing.
- **How is an agent kept from accepting for a human?** Not here. The page has no button for it. The plan has that in task 4.6, where a pull request needs the approval of another account.
