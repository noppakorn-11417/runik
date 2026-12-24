# 12. Reviews are timed before they are made faster

Postponed on 2026-12-24, until after the beta. Task 4.0 of the plan. Nothing of this is built yet.

## Why

The goal is that a review takes half the time and finds no fewer mistakes. Nobody knows how long one takes today, or what it finds. Without that, Gate 4 cannot say whether the review page helped.

## Decision

At least three people review ten changes each, from a plain diff. A small program gives them the changes one by one and keeps the time. Five of the ten have a mistake in them. The people know that there may be mistakes, but not how many or where.

### Where the ten changes come from

They are real work. For [ADR 11](0011-whoever-writes-a-handler-waits-less.md) somebody who had never seen the project added features to `notes` from a short request and a contract. Each of those is one change: the contract, the handlers and the stories, as they would come in a pull request. There are ten of them, in two sets that are equally hard:

| First set | Second set | What both have |
|---|---|---|
| Pinned notes, three at most | Archived notes | A new field with a rule |
| A trash that is emptied after 30 days | Reminders that are due and come back | Time |
| Labels, five at most for a note | A checklist | A second table that goes with the note |
| A change of a word in all titles | Merging two notes | Several rows in one request |
| A report of the words used most | A search with an order and pages | One long read |

### How a mistake gets in

By hand, one in each of five changes, and only after the change was right. It is the kind of mistake that gets past `./check` today: the handler is wrong, and the stories say the same wrong thing or do not touch the place. Each one breaks what the request asks for, so a reviewer can find it without knowing more than the request, the contract and the diff.

What the five mistakes are is not written here, because the people who review can read this file. They are in a file that only the person who runs the test has.

### How the time is kept

```
$ ./stopwatch
Change 3 of 10. The request:

    I want to pin my most important notes, so that I find them quickly. Let me pin a note and unpin it again, ...

Press Enter to see the diff. The clock starts then. Press p to pause.

[the diff, in your pager]

Would you merge this? yes / no: no
What is wrong, in a few words? the list of pinned notes ...
Which line? notes/pins.odin:41
```

It writes one line for each change: who, which, how many seconds, yes or no, the words and the line. The person who runs the test compares the words with the list of mistakes. A mistake counts as found when the reviewer names it, whatever the words are. "No" for another reason does not count, and is written down.

## The same again in Gate 4, with changes that nobody has seen

Gate 4 compares the plain diff with the review page. For that ten more changes are made in the same way, with other mistakes. Each person reviews five with the plain diff and five with the page:

| | Five changes with the diff | Five changes with the page |
|---|---|---|
| Persons 1 and 3 | the third set | the fourth set |
| Person 2 | the fourth set | the third set |

So nobody sees a change twice, and a set that turns out harder than the other is once on each side. The first ten changes tell us how long people take today. The third and fourth set tell us whether the page helps, because both sides are measured on the same day and with the same people.

## What will be measured

| | Before | Gate 4 |
|---|---|---|
| Minutes for one change, the middle one of ten | this test | half of it or less |
| Mistakes found, of 5 | this test | not fewer |
| Good changes that were refused, of 5 | this test | not more |

Three people are few. So the numbers of every person are shown, and not only the average. The result counts when all of them point the same way.

## What can go wrong, and what catches it

| What can go wrong | What catches it |
|---|---|
| A mistake is too easy or impossible to find | One more person, who does not count, tries all ten first. A mistake that this person finds in ten seconds, or not even after being told the line, is replaced |
| A change has a mistake that we did not put there | Every change passes story lines that its writer never saw: 13 to 25 for each. What a reviewer names besides is checked by hand, and counts for the reviewer when it is right |
| People get faster with every change | Everybody gets them in another order |
| Somebody is interrupted | The pause, and a note next to the time |
| Reading Odin is new to them, and that is what takes the time | Ten minutes with one page about a handler and a story, and two changes that do not count. Knowing Odin is not asked for |

## What else there was

- **Changes from the history of this repository.** Real as well. But the people who review have seen them, and there are not ten of the same size.
- **Only mistakes that a program made**, as in [ADR 4](0004-stories-are-tried-on-wrong-handlers.md). No work at all, and as many as we like. But they are changes of one word that nobody would write, and `./check` will find most of them soon.
- **Ask people how long a review feels.** Quick, and worth nothing for this goal.

## What the project needs from its owner

Three people who write software and can read SQL, for about an hour and a half each, twice: once now, and once at Gate 4. They must not read the changes before.

## Questions of the plan

- **Where do the ten changes come from?** From ten features that somebody new to the project has added, with five mistakes put in by hand.
- **How can it be done again at Gate 4, when nobody may have seen the changes?** With ten new ones, made in the same way. What is used again is the recipe, the program and the table above, not the changes.

## Before this is picked up again

- This file says how many of the changes have a mistake, and the people who review can read it. The number has to change, and the new one stays outside of this repository.
