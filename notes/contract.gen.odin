// Generated from contract.tsp. Do not edit: change contract.tsp and run ./generate.
package notes

import "../hetianxia"

Note :: struct {
	id:    hetianxia.Id,
	title: string,
	body:  string,
}

Not_Found :: distinct hetianxia.Failure(404)
Title_Taken :: distinct hetianxia.Failure(409)

// GET /notes
// Notes whose title contains q, or all of them, in the order they were made.
// `limit` is the size of a page, 50 when it is left out. `after` is the last note of the page before.
Notes_List :: #type proc(caps: ^Notes_List_Caps, input: Notes_List_Request) -> []Note
Notes_List_Caps :: struct {
	now:   hetianxia.Time,
	notes: hetianxia.Cap(Note, {.Read}),
}
Notes_List_Request :: struct {
	q:     Maybe(string),
	after: Maybe(hetianxia.Id),
	limit: Maybe(i32) `rule:"min=1 max=100"`,
}

// GET /notes/:id
Notes_Read :: #type proc(caps: ^Notes_Read_Caps, input: Notes_Read_Request) -> (Note, Notes_Read_Error)
Notes_Read_Caps :: struct {
	now:   hetianxia.Time,
	notes: hetianxia.Cap(Note, {.Read}),
}
Notes_Read_Request :: struct {
	id: hetianxia.Id,
}
Notes_Read_Error :: union {Not_Found}

// POST /notes
Notes_Create :: #type proc(caps: ^Notes_Create_Caps, input: Notes_Create_Request) -> Note
Notes_Create_Caps :: struct {
	now:   hetianxia.Time,
	notes: hetianxia.Cap(Note, {.Create}),
}
Notes_Create_Request :: struct {
	title: string `rule:"min=1 max=80"`,
	body:  Maybe(string),
}

// PATCH /notes/:id
// Gives a note another title. No two notes may have the same one after a rename.
Notes_Rename :: #type proc(caps: ^Notes_Rename_Caps, input: Notes_Rename_Request) -> (Note, Notes_Rename_Error)
Notes_Rename_Caps :: struct {
	now:   hetianxia.Time,
	notes: hetianxia.Cap(Note, {.Read, .Update}),
}
Notes_Rename_Request :: struct {
	id:    hetianxia.Id,
	title: string `rule:"min=1 max=80"`,
}
Notes_Rename_Error :: union {Not_Found, Title_Taken}

// DELETE /notes/:id
// Deleting a note that is not there succeeds.
Notes_Delete :: #type proc(caps: ^Notes_Delete_Caps, input: Notes_Delete_Request)
Notes_Delete_Caps :: struct {
	now:   hetianxia.Time,
	notes: hetianxia.Cap(Note, {.Delete}),
}
Notes_Delete_Request :: struct {
	id: hetianxia.Id,
}

contract :: proc(app: ^hetianxia.App) {
	hetianxia.table(app, "notes", Note)
	hetianxia.route(app, "GET /notes", Notes_List, notes_list)
	hetianxia.route(app, "GET /notes/:id", Notes_Read, notes_read)
	hetianxia.route(app, "POST /notes", Notes_Create, notes_create)
	hetianxia.route(app, "PATCH /notes/:id", Notes_Rename, notes_rename)
	hetianxia.route(app, "DELETE /notes/:id", Notes_Delete, notes_delete)
}

main :: proc() {
	hetianxia.run(contract)
}

// The sandbox starts here instead.
when ODIN_OS == .Freestanding {
	@(export)
	turn :: proc "c" () {
		hetianxia.run(contract)
	}
}
