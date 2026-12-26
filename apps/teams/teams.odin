package teams

import "../../runik"
import "core:fmt"

NO_SUCH_NOTE :: "this team has no such note"
NEWEST :: 50 // so many notes a page shows

teams_session_of :: proc(caps: ^Teams_Session_Of_Caps, input: Teams_Session_Of_Request) -> (session: Session, err: Teams_Session_Of_Error) {
	login := runik.read(&caps.logins, input.login, Logged_Out{"log in again"}) or_return
	user := runik.read(&caps.users, login.user, Logged_Out{"this user is gone"}) or_return
	return Session{login = login.id, user = user.id, role = user.role}, nil
}

teams_member :: proc(caps: ^Teams_Member_Caps, input: Teams_Member_Request) -> (Member, Teams_Member_Error) {
	for member in runik.find(&caps.members, "user", caps.caller.user) {
		if member.team == input.team {
			return member, nil
		}
	}
	return {}, No_Member{"this is not your team"}
}

teams_audit :: proc(caps: ^Teams_Audit_Caps, input: Teams_Audit_Request) {
	runik.create(&caps.audits, Audit{user = caps.caller.user, at = caps.now, operation = caps.operation, note = input.note.id, program = input.program})
}

sessions_start :: proc(caps: ^Sessions_Start_Caps, input: Sessions_Start_Request) -> (session: Session, err: Sessions_Start_Error) {
	user: User // stays empty when nobody has this address, and nothing fits an empty hash
	for found in runik.find(&caps.users, "email", input.email) {
		user = found
	}
	runik.fits(&caps.passwords, user.password, input.password, Wrong_Password{"wrong address or password"}) or_return
	login := runik.create(&caps.logins, Login{user = user.id, made = caps.now})
	return Session{login = login.id, user = user.id, role = user.role}, nil
}

sessions_end :: proc(caps: ^Sessions_End_Caps) {
	runik.drop(&caps.logins, caps.caller.login)
}

team_notes_list :: proc(caps: ^Team_Notes_List_Caps, input: Team_Notes_List_Request) -> []Note {
	return runik.find(&caps.notes, "team", input.team, newest = true, limit = NEWEST)
}

team_notes_create :: proc(caps: ^Team_Notes_Create_Caps, input: Team_Notes_Create_Request) -> Team_Notes_Create_Answer {
	note := runik.create(&caps.notes, Note{team = input.team, title = input.title})
	runik.tell(&caps.note_made, Note_Made{input.team, note})
	return {location = fmt.aprintf("/teams/%d/notes/%d", note.team, i64(note.id)), note = note}
}

team_notes_read :: proc(caps: ^Team_Notes_Read_Caps, input: Team_Notes_Read_Request) -> (answer: Team_Notes_Read_Answer, err: Team_Notes_Read_Error) {
	note, found := runik.read(&caps.notes, input.id)
	if !is_note_of(note, found, input.team) {
		return {}, No_Such_Note{NO_SUCH_NOTE}
	}
	return {etag = fmt.aprintf(`"%d"`, i64(note.id)), note = note}, nil
}

// is_note_of says whether a team has a note. A note of another team is as good as none.
is_note_of :: proc(note: Note, found: bool, team: i64) -> bool {
	return found && note.team == team
}

team_notes_keep_photo :: proc(caps: ^Team_Notes_Keep_Photo_Caps, input: Team_Notes_Keep_Photo_Request) -> Team_Notes_Keep_Photo_Error {
	if note, found := runik.read(&caps.notes, input.id); !is_note_of(note, found, input.team) {
		return No_Such_Note{NO_SUCH_NOTE}
	}
	_ = runik.execute(&caps.sql, #load("queries/forget_photo.sql", string), input.id) // there may have been none
	runik.create(&caps.photos, Photo{note = input.id, contents = input.photo.contents, kind = input.photo.content_type, name = input.photo.filename})
	return nil
}

// A photo never changes. Another one has another id, and with it another ETag.
team_notes_photo :: proc(caps: ^Team_Notes_Photo_Caps, input: Team_Notes_Photo_Request) -> (answer: Team_Notes_Photo_Answer, err: Team_Notes_Photo_Error) {
	if note, found := runik.read(&caps.notes, input.id); !is_note_of(note, found, input.team) {
		return {}, No_Such_Note{NO_SUCH_NOTE}
	}
	for photo in runik.find(&caps.photos, "note", input.id) {
		return {etag = fmt.aprintf(`"%d"`, i64(photo.id)), photo = {contents = photo.contents, content_type = photo.kind, filename = photo.name}}, nil
	}
	return {}, No_Photo{"this note has no photo"}
}

team_notes_all :: proc(caps: ^Team_Notes_All_Caps, input: Team_Notes_All_Request) -> []Note {
	return runik.find(&caps.notes, "team", input.team, after = caps.sent.last.id, limit = caps.sent.room)
}

team_notes_bring :: proc(caps: ^Team_Notes_Bring_Caps, input: Team_Notes_Bring_Request) -> Brought {
	notes := make([]Note, len(input.notes))
	for note, i in input.notes {
		notes[i] = {team = input.team, title = note.title}
	}
	runik.create_many(&caps.notes, notes)
	audits := make([]Audit, len(notes))
	for note, i in notes {
		audits[i] = {user = caps.caller.user, at = caps.now, operation = "POST /teams/:team/notes/all", note = note.id, program = input.program}
	}
	runik.create_many(&caps.audits, audits)
	// Who listens has the newest notes in front of them, and no more than that.
	for note in notes[max(0, len(notes) - NEWEST):] {
		runik.tell(&caps.note_made, Note_Made{input.team, note})
	}
	return {count = caps.so_far.count + i64(len(notes))}
}

team_notes_live :: proc(caps: ^Team_Notes_Live_Caps, input: Team_Notes_Live_Request) -> []Note {
	return runik.find(&caps.notes, "team", input.team, newest = true, limit = NEWEST)
}

team_notes_search :: proc(caps: ^Team_Notes_Search_Caps, input: Team_Notes_Search_Request) -> []Note {
	return runik.query(&caps.sql, #load("queries/search.sql", string), Note, input.team, input.title)
}
