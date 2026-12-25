// Generated from contract.tsp. Do not edit: change contract.tsp and run ./generate.
package teams

import "../runik"

User_Id :: distinct runik.Id
Login_Id :: distinct runik.Id
Member_Id :: distinct runik.Id
Note_Id :: distinct runik.Id

Role :: enum {
	member,
	admin,
}

User :: struct {
	id:    User_Id,
	email: string,
	role:  Role,
}

// Somebody has logged in, and has not logged out again.
Login :: struct {
	id:   Login_Id,
	user: User_Id,
	made: runik.Time,
}

Member :: struct {
	id:   Member_Id,
	user: User_Id,
	team: i64,
}

Note :: struct {
	id:    Note_Id,
	team:  i64,
	title: string,
}

// What the app knows of whoever asks.
Session :: struct {
	login: Login_Id,
	user:  User_Id,
	role:  Role,
}

// The caller is no member of this team, and hears nothing of its notes.
No_Member :: distinct runik.Failure(403)

// DELETE /session
// Logs the caller out.
Sessions_End :: #type proc(caps: ^Sessions_End_Caps)
Sessions_End_Caps :: struct {
	now:    runik.Time,
	caller: Session,
	logins: runik.Cap(Login, Login_Id, {.Delete}, runik.No_Failure),
	sql:    runik.Sql({.Delete}, runik.No_Failure),
}

// GET /teams/:team/notes
// The newest notes of a team.
Team_Notes_List :: #type proc(caps: ^Team_Notes_List_Caps, input: Team_Notes_List_Request) -> ([]Note, Team_Notes_List_Error)
Team_Notes_List_Caps :: struct {
	now:     runik.Time,
	caller:  Session,
	members: runik.Cap(Member, Member_Id, {.Read}, Team_Notes_List_Error),
	notes:   runik.Cap(Note, Note_Id, {.Read}, Team_Notes_List_Error),
	sql:     runik.Sql({.Read}, Team_Notes_List_Error),
}
Team_Notes_List_Request :: struct {
	team: i64,
}
Team_Notes_List_Error :: union {No_Member}

// POST /teams/:team/notes
Team_Notes_Create :: #type proc(caps: ^Team_Notes_Create_Caps, input: Team_Notes_Create_Request) -> (Note, Team_Notes_Create_Error)
Team_Notes_Create_Caps :: struct {
	now:     runik.Time,
	caller:  Session,
	members: runik.Cap(Member, Member_Id, {.Read}, Team_Notes_Create_Error),
	notes:   runik.Cap(Note, Note_Id, {.Create}, Team_Notes_Create_Error),
	sql:     runik.Sql({.Read, .Create}, Team_Notes_Create_Error),
}
Team_Notes_Create_Request :: struct {
	team:  i64,
	title: string `rule:"min=1 max=80"`,
}
Team_Notes_Create_Error :: union {No_Member}

contract :: proc(app: ^runik.App) {
	runik.token(app, Session, "30d")
	runik.table(app, "users", User)
	runik.unique(app, User, "email")
	runik.table(app, "logins", Login)
	runik.index(app, Login, "user")
	runik.table(app, "members", Member)
	runik.index(app, Member, "user")
	runik.table(app, "notes", Note)
	runik.index(app, Note, "team")
	runik.route(app, "DELETE /session", Sessions_End, sessions_end, takes = {.Bearer})
	runik.route(app, "GET /teams/:team/notes", Team_Notes_List, team_notes_list, takes = {.Bearer})
	runik.route(app, "POST /teams/:team/notes", Team_Notes_Create, team_notes_create, takes = {.Bearer})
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
