# 4. Stories are tried on handlers that are wrong

Accepted on 2026-12-24, and built on the same day. Task 4.1 of the plan. Making SQL wrong comes with [ADR 6](0006-handlers-can-use-all-of-sql.md).

## Why

`./check` knows that every operation has a story. It does not know whether that story would notice a mistake. A story that deletes a note, and never looks whether it is gone, also passes with a handler that deletes nothing.

Before this was built, the handlers of `notes` were made wrong in one place at a time, in 28 ways:

| Stories | Mistakes they notice |
|---|---|
| The ones that were there | 24 of 28 |
| The fewest that `./check` lets pass | 13 of 28 |

Those fewest stories do reach every one of the 28 places. So counting which lines a story reaches would not have helped.

Two of the four that got past those stories were a real gap. In line 15 of `notes.odin`, `<` could become `<=`, and then a search may answer with more notes than `limit` allows.

## Decision

`./check` has a step `caught`, after `stories`. It makes the handlers wrong in one place at a time and runs the stories on each. A mistake that no story notices fails the step, with its file and line. Then somebody adds a story, or writes down why no request can show the difference.

- All mistakes go into one module for the sandbox, each behind a number. The number that is switched on decides which one is there. So there is one build, however many mistakes there are.
- A mistake is tried on every story that reaches its place, until one gives another answer. The other stories cannot notice it, because up to that place the handler is the right one.
- A crash, or a loop that never ends, counts as noticed. The sandbox stops such a loop after about a quarter of a second.
- Before anything else the stories run with no mistake switched on, and have to pass. So the copy does what the real handlers do.
- **Each line of a story has a limit of work of its own.** The copy asks at every place whether a mistake is switched on, and it is built the fast way and not to run fast. So it takes more work than the real handler: up to 5 times for most requests, and 31 times for a loop that only calculates. With the usual limit, a mistake that changes no answer could be stopped for that reason alone, and would count as noticed. So the run without a mistake also measures how much more work each line is than with the real handler, and the limit of that line grows by as much. That run itself may take 100 times the usual limit. When it takes more, `./check` says that the copy is the reason and not the handler.
- **What the compiler refuses is left out**, and only that. `size >= 0` cannot become `size >= -1` when `size` has no numbers below zero. `./check` says how many there are.
- When anything has changed, all of it runs again: a handler, a story, the contract or the framework. When nothing has, the last result still counts, as in the step `test`.
- From the first query of [ADR 6](0006-handlers-can-use-all-of-sql.md) on, the step makes SQL wrong as well. Otherwise nothing would look at the logic that moves there.
- The program that `./release` builds has nothing of this in it.

## What it looks like

`contract.tsp` and the handlers stay as they are, and there is no new word. This is what `./check` said about `notes` the first time:

```
caught    FAILED
    notes/notes.odin:11: no story notices when `len(found) < limit` is `len(found) <= limit`, the first of 2
    notes/notes.odin:12: no story notices when `limit = limit` is left out
    notes/notes.odin:15: no story notices when `len(found) < limit` is left out
    notes/notes.odin:15: no story notices when `len(found) < limit` is `len(found) <= limit`, the second of 2
```

With the fewest stories, it also said:

```
    notes/notes.odin:54: no story notices when `hetianxia.drop(&caps.notes, input.id)` is left out
```

When no story even comes to a line, it says `no story gets here`.

One story closes both gaps in line 15. It is `notes/stories/full_page.tsv`:

```
# A page never has more than its limit, also when the last look at the table finds more than fits.
2026-12-23T09:00:00Z	-	POST /notes	{"title":"eggs"}	200	{"id":1,"title":"eggs","body":""}	?
2026-12-23T09:00:01Z	-	POST /notes	{"title":"milk"}	200	{"id":2,"title":"milk","body":""}	?
2026-12-23T09:00:02Z	-	POST /notes	{"title":"goat milk"}	200	{"id":3,"title":"goat milk","body":""}	?
2026-12-23T09:00:03Z	-	POST /notes	{"title":"oat milk"}	200	{"id":4,"title":"oat milk","body":""}	?
2026-12-23T09:00:04Z	-	GET /notes	{"q":"milk","limit":2}	200	[{"id":2,"title":"milk","body":""},{"id":3,"title":"goat milk","body":""}]	-
```

The other two change no answer. They are in `notes/uncaught.txt`, with the reason:

```
# Mistakes that no request can show, and why. ./check compares this with what it finds, and ./accept asks a
# human about it.

notes_list: `len(found) < limit` is `len(found) <= limit`, the first of 2
notes_list: `limit = limit` is left out
    More notes are read than the page needs, and none of them is used. The answer is the same.
```

## Which mistakes

| Mistake | How many in `notes` |
|---|---|
| A condition is always true, or always false | 9 |
| Something is left out: a write, an assignment, `append`, `break`, `continue` | 6 |
| A missing value always gets its default, as in `input.limit.? or_else 50` | 4 |
| A boundary moves: `<` and `<=`, `>` and `>=`, `..<` and `..=` | 3 |
| One side of `&&` or `\|\|` is left out | 2 |
| `after`, `limit` or `newest` is left out of a `find` | 2 |
| A number is one higher, also one that has a name. Next to `<` and `>=` it is one lower | 2 |
| `==` and `!=`, `+` and `-`, `*` and `/`, `true` and `false` change places | 0 |

These are not made:

- **Mistakes that another one covers.** A condition that is turned around is noticed whenever "always true" and "always false" are. Without such doubles there are 28 mistakes and not 34, and the same gaps show.
- **The same boundary twice.** `x < 4` is the same mistake as `x <= 3`, which is made already. So the number in `x < 3` becomes 2 and not 4. The same goes for `3 > x`.
- **A default that is one lower.** With `or_else -1` instead of `or_else 0`, `notes` answers every request the same.
- **Another text in an error.** Every story compares it already.
- **Another field of the same type.** A story notices that, unless both fields have the same value in it. This kind is worth adding when such a mistake gets past the stories once.

## What can go wrong, and what catches it

| What can go wrong | What catches it |
|---|---|
| The copy does something else than the real handlers | The stories run on it first with no mistake switched on |
| A mistake is made in the wrong way, and the copy does not build | `./check` has an app of its own, `tools/mistakes/all_of_odin`, whose handlers use everything the lint allows. `./check` tries all 164 mistakes in them, and 17 of them, known by name, have to be the ones that no story notices |
| The step finds nothing any more, and nobody sees it | `gate/untold.patch` takes the end of a story away. `./check` has to say `caught FAILED`, about a handler that did not change |
| A mistake counts as noticed for the wrong reason | Only another answer, another write, a crash or the limit of work counts, and that limit is measured for each line. When the module does not open, the step fails |
| A loop keeps `./check` busy for ever | The limit of work in the sandbox. Two of the 28 are such loops |
| A reason stays in `uncaught.txt` after the handler has changed | A line that fits no mistake fails the step, and so does one that a story does notice (`gate/excuse.patch`) |
| A reason is not true | Only a human can see that. `./accept` shows the line and the reason |

## What it costs

Seconds for one `./check`, after a change and with nothing to download. An Apple silicon Mac that does nothing else, the middle one of five or six:

| | `notes`, 5 operations | An app with 50 operations |
|---|---|---|
| Mistakes | 28 | 280 |
| Without the step | 2.6 | 5.6 |
| With it | 3.1 | 7.1 |
| The most that the step may add | 3 | 10 |

There is no CI yet. In a Linux container with 2 cores, about what a CI machine has, the step adds 1.5 seconds to 3.9, and 11 to 20. So with 50 operations it takes a second too long there. Nearly all of that are loops that never end and ask for rows in every round. Each list has two of them. ADR 6 wants to stop a request after 1,000 questions. With that the 280 mistakes take 0.4 seconds there and not 5, and the same ones are found.

## What else there was

- **One build for each mistake.** The simplest, and the compiler would throw out what does not fit. But an app with 50 operations takes about 29 seconds.
- **Change the finished module.** No build at all. By then the compiler has moved and merged the code, so nobody could say which line is wrong.
- **Run the mistakes natively.** Faster still. But one crash, or one loop that never ends, takes the whole run down.
- **Look only at what changed since the last commit.** Fast, and wrong: taking a story away leaves a handler less tested that nobody touched.

## Questions of the plan

- **Which mistakes are worth making?** The ones in the table above.
- **Who accepts a mistake that changes no answer, and where is that kept?** Whoever writes the handler puts it in `uncaught.txt` with the reason, and a human accepts it with `./accept`. `accepted.txt` keeps the hash of that file, as it does for a story.
- **What stops somebody from copying the answers of a wrong handler into a story?** This step does not. A story that was copied from a wrong handler notices every other mistake, only not that one. What would stop it is the order: a story that a human accepts before there is a handler cannot be a copy. Today `./accept` refuses while a handler is missing. This changes a rule of task 4.5, "nothing can be accepted while something FAILED", so it is proposed there: a missing handler would be the one exception. Until then `./accept` shows every new line of a story, and task 4.3 adds rules that do not come from examples.
