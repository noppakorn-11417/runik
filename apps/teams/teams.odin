package teams

import "../../runik"
import "core:fmt"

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
	return runik.find(&caps.notes, "team", input.team, newest = true, limit = 50)
}

team_notes_create :: proc(caps: ^Team_Notes_Create_Caps, input: Team_Notes_Create_Request) -> Team_Notes_Create_Answer {
	note := runik.create(&caps.notes, Note{team = input.team, title = input.title})
	runik.tell(&caps.note_made, Note_Made{input.team, note})
	return {location = fmt.aprintf("/teams/%d/notes/%d", note.team, i64(note.id)), note = note}
}

team_notes_read :: proc(caps: ^Team_Notes_Read_Caps, input: Team_Notes_Read_Request) -> (answer: Team_Notes_Read_Answer, err: Team_Notes_Read_Error) {
	note, found := runik.read(&caps.notes, input.id)
	if !found || note.team != input.team {
		return {}, No_Such_Note{"this team has no such note"}
	}
	return {etag = fmt.aprintf(`"%d"`, i64(note.id)), note = note}, nil
}

team_notes_live :: proc(caps: ^Team_Notes_Live_Caps, input: Team_Notes_Live_Request) -> []Note {
	return runik.find(&caps.notes, "team", input.team, newest = true, limit = 50)
}

team_notes_search :: proc(caps: ^Team_Notes_Search_Caps, input: Team_Notes_Search_Request) -> []Note {
	return runik.query(&caps.sql, #load("queries/search.sql", string), Note, input.team, input.title)
}
