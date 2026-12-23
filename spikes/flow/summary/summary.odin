package summary

import "../../../vow"

Note :: struct {id: vow.Id, body: string, summary: string}

// An Ask is a question for the outside world that has no answer yet. It is an ordinary row, so the
// journal keeps it and a restart finds it again.
Ask :: struct {id: vow.Id, note: vow.Id, text: string}

New_Note :: struct {body: string `rule:"required"`}
Ref :: struct {id: vow.Id}
Answer :: struct {id: vow.Id, text: string}
Saved :: struct {saved: bool, note: Note}

create_note :: proc(new_note: New_Note, fresh: vow.Fresh(Note)) -> (Note, vow.Put(Note)) {
	note := Note{fresh.id, new_note.body, ""}
	return note, {note}
}

list_notes :: proc(notes: vow.Table(Note)) -> []Note {
	return vow.all(notes)
}

delete_note :: proc(ref: Ref) -> vow.Del(Note) {
	return {ref.id}
}

// The first turn only leaves the question. It has no response, so the client keeps waiting.
ask_summary :: proc(notes: vow.Table(Note), ref: Ref, fresh: vow.Fresh(Ask)) -> (vow.Put(Ask), union {vow.Not_Found}) {
	note, found := vow.get(notes, ref.id)
	if !found {
		return {}, vow.Not_Found("no such note")
	}
	return {{fresh.id, note.id, note.body}}, nil
}

list_asks :: proc(asks: vow.Table(Ask)) -> []Ask {
	return vow.all(asks)
}

// The answer arrives as a request of its own. Everything may have changed since the question, so this
// turn reads the note again. A refusal would drop vow.Del(Ask) too and leave the question open.
save_summary :: proc(notes: vow.Table(Note), asks: vow.Table(Ask), answer: Answer) -> (Saved, []vow.Put(Note), vow.Del(Ask), union {vow.Not_Found}) {
	ask, is_open := vow.get(asks, answer.id)
	if !is_open {
		return {}, nil, {}, vow.Not_Found("this question is already answered")
	}
	note, found := vow.get(notes, ask.note)
	if !found {
		return {}, nil, {ask.id}, nil
	}
	note.summary = answer.text
	puts := make([]vow.Put(Note), 1)
	puts[0] = {note}
	return {true, note}, puts, {ask.id}, nil
}
