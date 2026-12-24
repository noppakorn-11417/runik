# 10. Nothing gets into `main` that `./check` does not like

Postponed on 2026-12-24, until the beta. The repository is private until then, and whoever pushes runs `./check` and `./gate/run` before. Two mistakes that this trial found are fixed now: an app that starts right after another one, and `./gate/run` with a story that waits. Task 4.6 of the plan. Nothing of this is built yet. The numbers come from a trial outside this repository.

## Why

Nobody has to run `./check` before a change gets into `main`. It is a habit, and habits are forgotten on the day that matters.

`./check` also has a third answer besides good and bad: "a human still has to look at this". On a page of GitHub there is only green and red.

## Decision

1. **Every push and every pull request runs `./check`, `./gate/run` and `./fuzz`** on a machine of GitHub, with a real Postgres.
2. **`main` is protected.** Only a pull request gets in, and only when both statuses below are green. GitHub does this for a public repository, or for a private one that pays. For this repository it said no on 2026-12-24: `403 Upgrade to GitHub Pro or make this repository public to enable this feature.`
3. **There are two statuses.** `check` is red when something is broken. `accepted` stays yellow as long as a human has not run `./accept`, and names the file that waits.
4. **Every problem is shown at its line** in the changes of the pull request.
5. **The compiler is kept between runs.** Building it takes longer than everything else in `./setup`. It is built again when the version in `./setup` changes.

## What it looks like

Contract, handler and story stay as they are. What is new is what somebody sees who wants to merge. These come from the trial:

| The change | `check` | `accepted` | At the line |
|---|---|---|---|
| A handler reads past the end of a list | red, `FAILED: stories` | green | `notes/notes.odin:27` 8 is out of range 0..<2 |
| A handler changes something it has no right to | red, `FAILED: compile` | green | `notes/notes.odin:31` the contract does not let this operation update Note |
| Somebody edits the generated file by hand | red, `FAILED: contract` | yellow | `notes/contract.gen.odin:33` this is not what contract.tsp says |
| A handler does something wrong, and the story was changed to agree | green | yellow, `waits for ./accept: notes/stories/rename.tsv` | `rename.tsv` it changed since a human accepted it |
| The same, and somebody ran `./accept` in the pull request | green | green, `accepted in this pull request` | `accepted.txt` was it the right person? |

The fourth row is the reason for the second status. With one status it would be all green, and only a careful reader would notice.

## What a reviewer sees

Two statuses instead of none, and the problems where they are. A reviewer can skip running anything. A green `check` with a yellow `accepted` means: read the files that it names, nothing else is wrong.

## What it gives

Today there is no run at all. In the trial, on two cores and 8 GB as GitHub gives them:

| | Seconds |
|---|---|
| Installing LLVM and the library of Postgres | 32 to 132, mostly the network |
| Building the compiler, the first time | 70 |
| Taking the one that was kept | 2 |
| `./check` from nothing | 24 |
| `./gate/run` | 209 |
| `./fuzz` | 13 to 27 |

That is 5 to 6 minutes for a push. Two thirds of it is `./gate/run`, and [ADR 11](0011-whoever-writes-a-handler-waits-less.md) makes that shorter.

GitHub gives a private repository 2,400 minutes a month for nothing on these machines. That is enough for about 200 pushes to an open pull request, because each of them runs twice. A public repository has no limit, and gets machines that are twice as big.

These were containers on a Mac. GitHub's own machines may be slower, so we look at the real times in the first week.

## What can go wrong, and what catches it

| What can go wrong | What catches it |
|---|---|
| The writer of a change also runs `./accept` | `accepted` says that it happened in this pull request. Who it was, only a human can judge |
| A change makes `./check` itself more lenient | Nothing does this by machine. The files of `./check` are in the changes, and whoever merges has to read them. GitHub can ask a certain person to look at certain files, and we switch that on for `tools/`, `gate/` and `.github/` |
| A download fails, and a run is red for nothing | The step that failed has a name of its own. Running it again is one click |
| A test fails by itself, and soon nobody trusts red any more | One did in the trial, in 3 of 18 runs. When an app starts right after another one has ended, Postgres may still hold the lock of the old one, and the new app gives up. That can also happen to somebody who restarts a real app. The app has to wait for the lock for up to a second. This is fixed first |
| An action of somebody else is replaced by a bad one | Each of the four is pinned by its commit |
| `./gate/run` complains about a change that is fine | It did in the trial. Ten of its 14 patches failed as soon as a story waited for `./accept`. The copy that it works on now accepts everything first. That belongs to this task |
| A patch of `gate/` does not fit any more, because the change touched the same lines | `./gate/run` says which one. Whoever changed the lines writes the patch again |

## What else there was

- **Leave `main` open, and let a robot put it back.** After each push to `main` that fails, the workflow adds a commit with the files of the last good one. This was tried and works, and it is free. But `main` is broken for six minutes each time, and a robot may write to it.
- **Only warn.** Also free. The run is red, and anybody can merge anyway. This is what we get until `main` can be protected.
- **`./check` before every push, on the machine of the writer.** It costs nothing. But one flag skips it, and the button on GitHub never runs it.
- **"Waits for a human" is red as well.** Simple. But then every pull request is red while somebody reads it, and nobody can tell broken from waiting.
- **"Waits for a human" is green, with a note in the summary.** Nobody opens the summary of a green run.

## A rule of the plan that depends on the owner

"A pull request that fails cannot be merged" is not possible for a private repository that does not pay. There are three ways:

| | Costs | Gives |
|---|---|---|
| The repository becomes public | Nothing | Real protection, and no limit on minutes. An entry on [HttpArena](0008-an-entry-on-httparena.md) needs this anyway. Everybody can read the code |
| GitHub Pro | About $4 a month | Real protection, 3,000 minutes |
| As it is | Nothing | A red mark, and somebody who looks at it |

The first one is what we would do. Everything in this proposal except point 2 works with all three.

## Questions of the plan

- **Is `./check` with the answer 2 a pass?** For `check`, yes: nothing is broken. For `accepted`, no. Nothing gets into `main` before both are green, so everything in `main` has been accepted.

## Before this is picked up again

- `accepted` gets green when somebody runs `./accept` in the same pull request, also when that is the one who wrote the change. That has to be closed, together with the page for reviews (task 4.5).
- `./check`, `./gate/run` and `./fuzz` run with every database that the framework supports.
