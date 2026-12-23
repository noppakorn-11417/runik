// Generated from contract.tsp. Do not edit: change contract.tsp and run ./generate.
package notes

import "../vow"

Note :: struct {
	id:    vow.Id,
	title: string,
	body:  string,
}

Not_Found :: distinct vow.Failure(404)
Title_Taken :: distinct vow.Failure(409)

// GET /notes
// Every note whose title contains q, or every note.
Notes_List :: #type proc(caps: ^Notes_List_Caps, input: Notes_List_Request) -> []Note
Notes_List_Caps :: struct {
	now:   vow.Time,
	notes: vow.Cap(Note, {.Read}),
}
Notes_List_Request :: struct {
	q: Maybe(string),
}

// GET /notes/:id
Notes_Read :: #type proc(caps: ^Notes_Read_Caps, input: Notes_Read_Request) -> (Note, Notes_Read_Error)
Notes_Read_Caps :: struct {
	now:   vow.Time,
	notes: vow.Cap(Note, {.Read}),
}
Notes_Read_Request :: struct {
	id: vow.Id,
}
Notes_Read_Error :: union {Not_Found}

// POST /notes
Notes_Create :: #type proc(caps: ^Notes_Create_Caps, input: Notes_Create_Request) -> Note
Notes_Create_Caps :: struct {
	now:   vow.Time,
	notes: vow.Cap(Note, {.Create}),
}
Notes_Create_Request :: struct {
	title: string `rule:"min=1 max=80"`,
	body:  Maybe(string),
}

// PATCH /notes/:id
// Gives a note another title. No two notes may have the same one after a rename.
Notes_Rename :: #type proc(caps: ^Notes_Rename_Caps, input: Notes_Rename_Request) -> (Note, Notes_Rename_Error)
Notes_Rename_Caps :: struct {
	now:   vow.Time,
	notes: vow.Cap(Note, {.Read, .Update}),
}
Notes_Rename_Request :: struct {
	id:    vow.Id,
	title: string `rule:"min=1 max=80"`,
}
Notes_Rename_Error :: union {Not_Found, Title_Taken}

// DELETE /notes/:id
// Deleting a note that is not there succeeds.
Notes_Delete :: #type proc(caps: ^Notes_Delete_Caps, input: Notes_Delete_Request)
Notes_Delete_Caps :: struct {
	now:   vow.Time,
	notes: vow.Cap(Note, {.Delete}),
}
Notes_Delete_Request :: struct {
	id: vow.Id,
}

contract :: proc(app: ^vow.App) {
	vow.table(app, "notes", Note)
	vow.route(app, "GET /notes", Notes_List, notes_list)
	vow.route(app, "GET /notes/:id", Notes_Read, notes_read)
	vow.route(app, "POST /notes", Notes_Create, notes_create)
	vow.route(app, "PATCH /notes/:id", Notes_Rename, notes_rename)
	vow.route(app, "DELETE /notes/:id", Notes_Delete, notes_delete)
}

main :: proc() {
	vow.run(contract)
}
