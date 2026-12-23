# Adding a feature

You write pure handlers in `notes/`. The framework in `vow/` reads each handler's signature and does the rest: HTTP, JSON, validation, locking, storage, the journal. `notes/manifest.txt` lists every route and what it may read, change and refuse.

1. Write the handler in `notes/`, in an existing file or a new one that starts with `package notes`.
2. Add a line `vow.route("METHOD /path/:param", handler)` to `notes/main.odin`.
3. Add request lines to `notes/examples.txt`.
4. Run `./check` and fix every step that says `FAILED`. The full output of a step is in `build/<step>.log`.

You are done when the only complaints left say `WAITS` (exit code 2; 0 means nothing changed, 1 means something `FAILED`). Those wait for a human to run `./accept`. Read the differences they show: they are what your code really does. If they are not what was asked for, the code is wrong.

Do not run `./accept`, and do not edit `manifest.txt`, `vocabulary.txt` or the indented lines of `examples.txt`.

If `.odin/` is missing, run `./setup` once.

## Handlers

```odin
package notes

import "../vow"

Rename :: struct {id: vow.Id, title: string `rule:"required max=80"`}

rename_note :: proc(notes: vow.Table(Note), change: Rename) -> (Note, vow.Put(Note), union {vow.Not_Found}) {
	note, found := vow.get(notes, change.id)
	if !found {
		return {}, {}, vow.Not_Found("no such note")
	}
	note.title = change.title
	return note, {note}, nil
}
```

The signature is the contract. Parameters are what the handler needs, in any order:

| Parameter | Meaning |
|---|---|
| `vow.Table(Row)` | read rows: `vow.get(table, id) -> (Row, bool)`, `vow.all(table) -> []Row` in id order. Both return copies |
| `vow.Fresh(Row)` | `.id` is an unused id. Needs a `vow.Put(Row)` among the results |
| one struct | the request. `:id` in the path fills the field `id`. The other fields come from the JSON body of a POST, PUT or PATCH, and from the query of any other method. Every field has to be sent, except a `Maybe(T)`. Unknown fields are refused |

Results are what it gives, in any order:

| Result | Meaning |
|---|---|
| `vow.Put(Row)`, `vow.Del(Row)` | add or replace a row, remove a row by id. The only way state changes |
| `[]vow.Put(Row)`, `[]vow.Del(Row)` | the same, for none or many rows: `append(&gone, vow.Del(Row){row.id})`, then return `gone[:]` |
| a union of `vow.Invalid`, `vow.Forbidden`, `vow.Not_Found`, `vow.Conflict` | the ways to refuse: 400, 403, 404, 409. Each holds a text. Refusing drops every effect |
| anything else, at most one | the response body, status 200. Without it the status is 204 |

- A row is a struct with a field `id: vow.Id`. A new row type is a new table; there is nothing to register.
- One handler may read and change several tables. Rows do not know about each other: if deleting one must delete others, its handler returns those effects too.
- Ids count from 1 for each row type. A refused request uses up the id it was given.
- A new field on a row type that is in use has to be a `Maybe(T)`, because stored rows have no value for it. Do not remove, rename or retype a field. The app would refuse to open its database until a human has moved the data.
- Removing an id that is not there succeeds. If it should be a 404, look first.
- Rows, requests and responses hold numbers (not `u64` or `uint`), bools, strings, enums, structs and slices of those.
- A field may also be a `Maybe(T)`. Read it with `draft.body.? or_else ""`. Without a value it is left out of the JSON; `null` is refused.
- A request field may carry a rule, such as `rule:"required max=80"` on a text or `rule:"min=1 max=100"` on a number. `required` refuses an empty text or list, and zero. Text is measured in characters, a slice in elements. Everything else is a check in the handler.
- The framework answers 400 by itself when a request does not fit its struct or breaks a rule. Put `vow.Invalid` in the union only if the handler returns it.

## Examples

`examples.txt` is one story. Its requests run in order, from an empty store. You write only the lines that start in the first column:

```
POST /notes {"title":"milk","body":"2 bottles"}
GET /notes?q=milk
```

Every route needs an example of its success and one of each refusal in its union; `./check` fails without them. That is the minimum. Pick requests where a wrong handler would give a different answer: a filter needs a row that matches and one that does not, an order needs rows added in another order, "ignoring case" needs two cases. Adding requests at the end leaves the earlier answers alone.

## What the lint allows

Plain Odin over values: `if`, `for`, `switch`, structs, enums, unions, slices, `[dynamic]T`, `make`, `append(&xs, x)`, procedure literals. Memory belongs to the turn, so nothing is freed. From outside a feature may use only the names in `vocabulary.txt`.

Not available: pointers, global variables, `map`, `context`, `defer`, casts other than `T(x)`, attributes, directives, and any import that is not in `vocabulary.txt`. If you cannot do without one of these, stop and say so.

# Working on the framework

`SPEC.md` describes a turn. After a change in `vow/` or `tools/`, run `./gate/run` as well: it breaks the app in seven ways and shows that `./check` notices each at the right step.
