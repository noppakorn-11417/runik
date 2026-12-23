package notes

import "../hetianxia"
import "core:strings"

notes_list :: proc(caps: ^Notes_List_Caps, input: Notes_List_Request) -> []Note {
	q := input.q.? or_else ""
	found: [dynamic]Note
	for note in hetianxia.find(&caps.notes) {
		if strings.contains(note.title, q) {
			append(&found, note)
		}
	}
	return found[:]
}

notes_read :: proc(caps: ^Notes_Read_Caps, input: Notes_Read_Request) -> (Note, Notes_Read_Error) {
	note, found := hetianxia.read(&caps.notes, input.id)
	if !found {
		return {}, Not_Found{"no such note"}
	}
	return note, nil
}

notes_create :: proc(caps: ^Notes_Create_Caps, input: Notes_Create_Request) -> Note {
	return hetianxia.create(&caps.notes, Note{title = input.title, body = input.body.? or_else ""})
}

notes_rename :: proc(caps: ^Notes_Rename_Caps, input: Notes_Rename_Request) -> (Note, Notes_Rename_Error) {
	note, found := hetianxia.read(&caps.notes, input.id)
	if !found {
		return {}, Not_Found{"no such note"}
	}
	for other in hetianxia.find(&caps.notes, "title", input.title) {
		if other.id != note.id {
			return {}, Title_Taken{"another note has this title"}
		}
	}
	note.title = input.title
	hetianxia.update(&caps.notes, note)
	return note, nil
}

notes_delete :: proc(caps: ^Notes_Delete_Caps, input: Notes_Delete_Request) {
	hetianxia.drop(&caps.notes, input.id)
}
