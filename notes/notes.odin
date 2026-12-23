package notes

import "../vow"
import "core:strings"

Note :: struct {id: vow.Id, title: string, body: string}
Draft :: struct {title: string `rule:"required max=80"`, body: Maybe(string)}
Retitle :: struct {id: vow.Id, title: string `rule:"required max=80"`}
Search :: struct {q: Maybe(string)}
Ref :: struct {id: vow.Id}

list_notes :: proc(notes: vow.Table(Note), search: Search) -> []Note {
	q := search.q.? or_else ""
	found: [dynamic]Note
	for note in vow.all(notes) {
		if strings.contains(note.title, q) {
			append(&found, note)
		}
	}
	return found[:]
}

get_note :: proc(notes: vow.Table(Note), ref: Ref) -> (Note, union {vow.Not_Found}) {
	note, found := vow.get(notes, ref.id)
	if !found {
		return {}, vow.Not_Found("no such note")
	}
	return note, nil
}

create_note :: proc(draft: Draft, fresh: vow.Fresh(Note)) -> (Note, vow.Put(Note)) {
	note := Note{fresh.id, draft.title, draft.body.? or_else ""}
	return note, {note}
}

retitle_note :: proc(notes: vow.Table(Note), change: Retitle) -> (Note, vow.Put(Note), union {vow.Not_Found, vow.Conflict}) {
	note, found := vow.get(notes, change.id)
	if !found {
		return {}, {}, vow.Not_Found("no such note")
	}
	for other in vow.all(notes) {
		if other.title == change.title && other.id != note.id {
			return {}, {}, vow.Conflict("another note has this title")
		}
	}
	note.title = change.title
	return note, {note}, nil
}

delete_note :: proc(ref: Ref) -> vow.Del(Note) {
	return {ref.id}
}
