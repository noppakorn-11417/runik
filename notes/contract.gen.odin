// Generated from contract.tsp. Do not edit: change contract.tsp and run ./generate.
package notes

import "../hetianxia"

Note_Id :: distinct hetianxia.Id

Note :: struct {
	id:    Note_Id,
	title: string,
	body:  string,
}

Not_Found :: distinct hetianxia.Failure(404)
Title_Taken :: distinct hetianxia.Failure(409)

// GET /notes
// Notes whose title contains q, in the order they were made.
// `limit` is the size of a page. `after` is the last note of the page before.
Notes_List :: #type proc(caps: ^Notes_List_Caps, input: Notes_List_Request) -> []Note
Notes_List_Caps :: struct {
	now:   hetianxia.Time,
	notes: hetianxia.Cap(Note, Note_Id, {.Read}, hetianxia.No_Failure),
}
Notes_List_Request :: struct {
	q:     string `default:""`,
	after: Maybe(Note_Id),
	limit: i32 `rule:"min=1 max=100" default:"50"`,
}

// GET /notes/:id
Notes_Read :: #type proc(caps: ^Notes_Read_Caps, input: Notes_Read_Request) -> (Note, Notes_Read_Error)
Notes_Read_Caps :: struct {
	now:   hetianxia.Time,
	notes: hetianxia.Cap(Note, Note_Id, {.Read}, Notes_Read_Error),
}
Notes_Read_Request :: struct {
	id: Note_Id,
}
Notes_Read_Error :: union {Not_Found}

// POST /notes
// The framework itself answers Title_Taken, when the value is there already.
Notes_Create :: #type proc(caps: ^Notes_Create_Caps, input: Notes_Create_Request) -> Note
Notes_Create_Caps :: struct {
	now:   hetianxia.Time,
	notes: hetianxia.Cap(Note, Note_Id, {.Create}, hetianxia.No_Failure),
}
Notes_Create_Request :: struct {
	title: string `rule:"min=1 max=80"`,
	body:  string `default:""`,
}

// PATCH /notes/:id
// Gives a note another title. No two notes may have the same one after a rename.
// The framework itself answers Title_Taken, when the value is there already.
Notes_Rename :: #type proc(caps: ^Notes_Rename_Caps, input: Notes_Rename_Request) -> (Note, Notes_Rename_Error)
Notes_Rename_Caps :: struct {
	now:   hetianxia.Time,
	notes: hetianxia.Cap(Note, Note_Id, {.Read, .Update}, Notes_Rename_Error),
}
Notes_Rename_Request :: struct {
	id:    Note_Id,
	title: string `rule:"min=1 max=80"`,
}
Notes_Rename_Error :: union {Not_Found}

// DELETE /notes/:id
// Deleting a note that is not there succeeds.
Notes_Delete :: #type proc(caps: ^Notes_Delete_Caps, input: Notes_Delete_Request)
Notes_Delete_Caps :: struct {
	now:   hetianxia.Time,
	notes: hetianxia.Cap(Note, Note_Id, {.Delete}, hetianxia.No_Failure),
}
Notes_Delete_Request :: struct {
	id: Note_Id,
}

contract :: proc(app: ^hetianxia.App) {
	hetianxia.table(app, "notes", Note)
	hetianxia.unique(app, Note, "title", Title_Taken)
	hetianxia.route(app, "GET /notes", Notes_List, notes_list)
	hetianxia.route(app, "GET /notes/:id", Notes_Read, notes_read)
	hetianxia.route(app, "POST /notes", Notes_Create, notes_create, taken = {Title_Taken})
	hetianxia.route(app, "PATCH /notes/:id", Notes_Rename, notes_rename, taken = {Title_Taken})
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
