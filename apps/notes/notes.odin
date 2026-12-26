package notes

import "../../runik"

notes_list :: proc(caps: ^Notes_List_Caps, input: Notes_List_Request) -> []Note {
	return runik.query(&caps.sql, #load("queries/list.sql", string), Note, input.q, input.after.? or_else 0, input.limit)
}

notes_read :: proc(caps: ^Notes_Read_Caps, input: Notes_Read_Request) -> (Note, Notes_Read_Error) {
	return runik.read(&caps.notes, input.id, Not_Found{"no such note"})
}

notes_create :: proc(caps: ^Notes_Create_Caps, input: Notes_Create_Request) -> Note {
	return runik.create(&caps.notes, Note{title = input.title, body = input.body})
}

notes_rename :: proc(caps: ^Notes_Rename_Caps, input: Notes_Rename_Request) -> (note: Note, err: Notes_Rename_Error) {
	note = runik.read(&caps.notes, input.id, Not_Found{"no such note"}) or_return
	note.title = input.title
	runik.update(&caps.notes, note)
	return
}

notes_delete :: proc(caps: ^Notes_Delete_Caps, input: Notes_Delete_Request) {
	runik.drop(&caps.notes, input.id)
}
