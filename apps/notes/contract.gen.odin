// Generated from contract.tsp. Do not edit: change contract.tsp and run ./generate.
package notes

import "../../runik"

Note_Id :: distinct runik.Id

Note :: struct {
	id:    Note_Id,
	title: string,
	body:  string,
}

Not_Found :: distinct runik.Failure(404)
Title_Taken :: distinct runik.Failure(409)

// GET /notes
// Notes whose title contains q, in the order they were made.
// `limit` is the size of a page. `after` is the last note of the page before.
Notes_List :: #type proc(caps: ^Notes_List_Caps, input: Notes_List_Request) -> []Note
Notes_List_Caps :: struct {
	now:   runik.Time,
	notes: runik.Cap(Note, Note_Id, {.Read}, runik.No_Failure),
	sql:   runik.Sql({.Read}, runik.No_Failure),
}
Notes_List_Request :: struct {
	q:     string `default:""`,
	after: Maybe(Note_Id),
	limit: i32 `rule:"min=1 max=100" default:"50"`,
}

// GET /notes/:id
Notes_Read :: #type proc(caps: ^Notes_Read_Caps, input: Notes_Read_Request) -> (Note, Notes_Read_Error)
Notes_Read_Caps :: struct {
	now:   runik.Time,
	notes: runik.Cap(Note, Note_Id, {.Read}, Notes_Read_Error),
	sql:   runik.Sql({.Read}, Notes_Read_Error),
}
Notes_Read_Request :: struct {
	id: Note_Id,
}
Notes_Read_Error :: union {Not_Found}

// POST /notes
// The framework itself answers Title_Taken, when the value is there already.
Notes_Create :: #type proc(caps: ^Notes_Create_Caps, input: Notes_Create_Request) -> Note
Notes_Create_Caps :: struct {
	now:   runik.Time,
	notes: runik.Cap(Note, Note_Id, {.Create}, runik.No_Failure),
	sql:   runik.Sql({.Create}, runik.No_Failure),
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
	now:   runik.Time,
	notes: runik.Cap(Note, Note_Id, {.Read, .Update}, Notes_Rename_Error),
	sql:   runik.Sql({.Read, .Update}, Notes_Rename_Error),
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
	now:   runik.Time,
	notes: runik.Cap(Note, Note_Id, {.Delete}, runik.No_Failure),
	sql:   runik.Sql({.Delete}, runik.No_Failure),
}
Notes_Delete_Request :: struct {
	id: Note_Id,
}

contract :: proc(app: ^runik.App) {
	runik.table(app, "notes", Note)
	runik.unique(app, Note, "title", Title_Taken)
	runik.route(app, "GET /notes", Notes_List, notes_list)
	runik.route(app, "GET /notes/:id", Notes_Read, notes_read)
	runik.route(app, "POST /notes", Notes_Create, notes_create, taken = {Title_Taken})
	runik.route(app, "PATCH /notes/:id", Notes_Rename, notes_rename, taken = {Title_Taken})
	runik.route(app, "DELETE /notes/:id", Notes_Delete, notes_delete)
	runik.queries(app, #load_directory("queries"))
}

main :: proc() {
	runik.run(contract)
}

// The sandbox starts here instead.
when ODIN_OS == .Freestanding {
	@(export)
	turn :: proc "c" () {
		runik.run(contract)
	}
}
