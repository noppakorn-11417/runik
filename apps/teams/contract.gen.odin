// Generated from contract.tsp. Do not edit: change contract.tsp and run ./generate.
package teams

import "../../runik"

User_Id :: distinct runik.Id
Login_Id :: distinct runik.Id
Member_Id :: distinct runik.Id
Note_Id :: distinct runik.Id
Audit_Id :: distinct runik.Id
Photo_Id :: distinct runik.Id

Role :: enum {
	member,
	admin,
}

User :: struct {
	id:       User_Id,
	email:    string,
	password: runik.Password,
	role:     Role,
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

// Who made which note, when, and with which program.
Audit :: struct {
	id:        Audit_Id,
	user:      User_Id,
	at:        runik.Time,
	operation: string,
	note:      Note_Id,
	program:   Maybe(string),
}

// The photo of a note. It has a table of its own, so that a list of notes does not bring all of them along.
Photo :: struct {
	id:       Photo_Id,
	note:     Note_Id,
	contents: runik.Bytes,
	kind:     Maybe(string),
	name:     Maybe(string),
}

// What the app knows of whoever asks.
Session :: struct {
	login: Login_Id,
	user:  User_Id,
	role:  Role,
}

// Somebody has made a note.
Note_Made :: struct {
	team: i64,
	note: Note,
}

// A note that is not there yet. A line that somebody got from `all` is one too: it gets a new number, and this team.
New_Note :: struct {
	title: string `rule:"min=1 max=80"`,
	id:    Maybe(i64),
	team:  Maybe(i64),
}

// How many notes are new.
Brought :: struct {
	count: i64,
}

// Nobody has this address, or it has another password. The answer does not say which.
Wrong_Password :: distinct runik.Failure(401)
// The login of the caller is over: they have logged out, or are no user any more.
Logged_Out :: distinct runik.Failure(401)
// The caller is no member of this team, and hears nothing of its notes.
No_Member :: distinct runik.Failure(403)
// The team has no such note.
No_Such_Note :: distinct runik.Failure(404)
// Nobody has sent a photo of this note.
No_Photo :: distinct runik.Failure(404)

// step sessionOf
// Looks up what is true now.
// It says who is calling, when their token is older than 5m. Its input is from that token.
Teams_Session_Of :: #type proc(caps: ^Teams_Session_Of_Caps, input: Teams_Session_Of_Request) -> (Session, Teams_Session_Of_Error)
Teams_Session_Of_Caps :: struct {
	now:       runik.Time,
	operation: string,
	users:     runik.Cap(User, User_Id, {.Read}, Teams_Session_Of_Error),
	logins:    runik.Cap(Login, Login_Id, {.Read}, Teams_Session_Of_Error),
	sql:       runik.Sql({.Read}, Teams_Session_Of_Error),
}
Teams_Session_Of_Request :: struct {
	login: Login_Id,
}
Teams_Session_Of_Error :: union {Logged_Out}

// step member
// Who is no member of the team hears nothing of its notes.
Teams_Member :: #type proc(caps: ^Teams_Member_Caps, input: Teams_Member_Request) -> (Member, Teams_Member_Error)
Teams_Member_Caps :: struct {
	now:       runik.Time,
	operation: string,
	caller:    Session,
	members:   runik.Cap(Member, Member_Id, {.Read}, Teams_Member_Error),
	sql:       runik.Sql({.Read}, Teams_Member_Error),
}
Teams_Member_Request :: struct {
	team: i64,
}
Teams_Member_Error :: union {No_Member}

// step audit
// Keeps who made a note, and what their program says of itself.
Teams_Audit :: #type proc(caps: ^Teams_Audit_Caps, input: Teams_Audit_Request)
Teams_Audit_Caps :: struct {
	now:       runik.Time,
	operation: string,
	caller:    Session,
	audits:    runik.Cap(Audit, Audit_Id, {.Create}, runik.No_Failure),
	sql:       runik.Sql({.Create}, runik.No_Failure),
}
Teams_Audit_Request :: struct {
	note:    Note `from:"answer"`,
	program: Maybe(string) `json:"user-agent" from:"header"`,
}

// POST /session
// Logs somebody in. The answer brings their cookie.
// The client gets a cookie with the Session in it.
Sessions_Start :: #type proc(caps: ^Sessions_Start_Caps, input: Sessions_Start_Request) -> (Session, Sessions_Start_Error)
Sessions_Start_Caps :: struct {
	now:       runik.Time,
	users:     runik.Cap(User, User_Id, {.Read}, Sessions_Start_Error),
	logins:    runik.Cap(Login, Login_Id, {.Create}, Sessions_Start_Error),
	sql:       runik.Sql({.Read, .Create}, Sessions_Start_Error),
	passwords: runik.Passwords(Sessions_Start_Error),
}
Sessions_Start_Request :: struct {
	email:    string,
	password: string,
}
Sessions_Start_Error :: union {Wrong_Password}

// DELETE /session
// Logs the caller out.
// The cookie of the client goes away.
Sessions_End :: #type proc(caps: ^Sessions_End_Caps)
Sessions_End_Caps :: struct {
	now:    runik.Time,
	caller: Session,
	logins: runik.Cap(Login, Login_Id, {.Delete}, runik.No_Failure),
	sql:    runik.Sql({.Delete}, runik.No_Failure),
}

// GET /teams/:team/notes
// The newest notes of a team.
// Before it: member, which can answer No_Member.
Team_Notes_List :: #type proc(caps: ^Team_Notes_List_Caps, input: Team_Notes_List_Request) -> []Note
Team_Notes_List_Caps :: struct {
	now:    runik.Time,
	caller: Session,
	member: Member,
	notes:  runik.Cap(Note, Note_Id, {.Read}, runik.No_Failure),
	sql:    runik.Sql({.Read}, runik.No_Failure),
}
Team_Notes_List_Request :: struct {
	team: i64,
}

// POST /teams/:team/notes
// Adds a note, and says where it is.
// Before it: member, which can answer No_Member. After it: audit.
// The client gets a 201 with the header location.
// Whoever listens at /teams/:team/notes/live hears a Note_Made that it tells.
Team_Notes_Create :: #type proc(caps: ^Team_Notes_Create_Caps, input: Team_Notes_Create_Request) -> Team_Notes_Create_Answer
Team_Notes_Create_Caps :: struct {
	now:       runik.Time,
	caller:    Session,
	member:    Member,
	note_made: runik.Tell(Note_Made),
	notes:     runik.Cap(Note, Note_Id, {.Create}, runik.No_Failure),
	sql:       runik.Sql({.Create}, runik.No_Failure),
}
Team_Notes_Create_Request :: struct {
	team:    i64,
	title:   string `rule:"min=1 max=80"`,
	program: Maybe(string) `json:"user-agent" from:"header"`,
}
Team_Notes_Create_Answer :: struct {
	location: string `from:"header"`,
	note:     Note `from:"body"`,
}

// GET /teams/:team/notes/:id
// One note. It never changes, so whoever has it already hears only that.
// Before it: member, which can answer No_Member.
// The client gets the header etag.
Team_Notes_Read :: #type proc(caps: ^Team_Notes_Read_Caps, input: Team_Notes_Read_Request) -> (Team_Notes_Read_Answer, Team_Notes_Read_Error)
Team_Notes_Read_Caps :: struct {
	now:    runik.Time,
	caller: Session,
	member: Member,
	notes:  runik.Cap(Note, Note_Id, {.Read}, Team_Notes_Read_Error),
	sql:    runik.Sql({.Read}, Team_Notes_Read_Error),
}
Team_Notes_Read_Request :: struct {
	team: i64,
	id:   Note_Id,
}
Team_Notes_Read_Answer :: struct {
	etag: string `from:"header"`,
	note: Note `from:"body"`,
}
Team_Notes_Read_Error :: union {No_Such_Note}

// PUT /teams/:team/notes/:id/photo
// Keeps the photo of a note, in the place of the one before.
// Before it: member, which can answer No_Member.
Team_Notes_Keep_Photo :: #type proc(caps: ^Team_Notes_Keep_Photo_Caps, input: Team_Notes_Keep_Photo_Request) -> Team_Notes_Keep_Photo_Error
Team_Notes_Keep_Photo_Caps :: struct {
	now:    runik.Time,
	caller: Session,
	member: Member,
	notes:  runik.Cap(Note, Note_Id, {.Read}, Team_Notes_Keep_Photo_Error),
	photos: runik.Cap(Photo, Photo_Id, {.Read, .Create, .Delete}, Team_Notes_Keep_Photo_Error),
	sql:    runik.Sql({.Read, .Create, .Delete}, Team_Notes_Keep_Photo_Error),
}
Team_Notes_Keep_Photo_Request :: struct {
	team:  i64,
	id:    Note_Id,
	photo: runik.File `from:"body"`,
}
Team_Notes_Keep_Photo_Error :: union {No_Such_Note}

// GET /teams/:team/notes/:id/photo
// The photo of a note, as somebody has sent it.
// Before it: member, which can answer No_Member.
// The client gets the header etag.
Team_Notes_Photo :: #type proc(caps: ^Team_Notes_Photo_Caps, input: Team_Notes_Photo_Request) -> (Team_Notes_Photo_Answer, Team_Notes_Photo_Error)
Team_Notes_Photo_Caps :: struct {
	now:    runik.Time,
	caller: Session,
	member: Member,
	notes:  runik.Cap(Note, Note_Id, {.Read}, Team_Notes_Photo_Error),
	photos: runik.Cap(Photo, Photo_Id, {.Read}, Team_Notes_Photo_Error),
	sql:    runik.Sql({.Read}, Team_Notes_Photo_Error),
}
Team_Notes_Photo_Request :: struct {
	team: i64,
	id:   Note_Id,
}
Team_Notes_Photo_Answer :: struct {
	etag:  string `from:"header"`,
	photo: runik.File `from:"body"`,
}
Team_Notes_Photo_Error :: union {No_Such_Note, No_Photo}

// GET /teams/:team/notes/all
// Every note of a team, the oldest first, however many there are.
// Before it: member, which can answer No_Member.
// Its answer goes out piece by piece, and each piece is a turn, until one returns nothing.
Team_Notes_All :: #type proc(caps: ^Team_Notes_All_Caps, input: Team_Notes_All_Request) -> []Note
Team_Notes_All_Caps :: struct {
	now:    runik.Time,
	caller: Session,
	sent:   runik.Sent(Note),
	member: Member,
	notes:  runik.Cap(Note, Note_Id, {.Read}, runik.No_Failure),
	sql:    runik.Sql({.Read}, runik.No_Failure),
}
Team_Notes_All_Request :: struct {
	team: i64,
}

// POST /teams/:team/notes/all
// Adds a note for each line, however many there are. When one is wrong, what came long before it stays.
// Before it: member, which can answer No_Member.
// Its body comes piece by piece, up to 100MB, and each piece is a turn. The last one gets nothing, and gives the answer.
// Whoever listens at /teams/:team/notes/live hears a Note_Made that it tells.
Team_Notes_Bring :: #type proc(caps: ^Team_Notes_Bring_Caps, input: Team_Notes_Bring_Request) -> Brought
Team_Notes_Bring_Caps :: struct {
	now:       runik.Time,
	caller:    Session,
	so_far:    Brought,
	member:    Member,
	note_made: runik.Tell(Note_Made),
	notes:     runik.Cap(Note, Note_Id, {.Create}, runik.No_Failure),
	audits:    runik.Cap(Audit, Audit_Id, {.Create}, runik.No_Failure),
	sql:       runik.Sql({.Create}, runik.No_Failure),
}
Team_Notes_Bring_Request :: struct {
	team:    i64,
	program: Maybe(string) `json:"user-agent" from:"header"`,
	notes:   []New_Note `from:"stream"`,
}

// GET /teams/:team/notes/live
// The newest notes of a team, and from then on every note that somebody makes.
// Before it: member, which can answer No_Member.
// Over a WebSocket this is the first message, and every Note_Made that somebody tells comes behind it.
Team_Notes_Live :: #type proc(caps: ^Team_Notes_Live_Caps, input: Team_Notes_Live_Request) -> []Note
Team_Notes_Live_Caps :: struct {
	now:    runik.Time,
	caller: Session,
	member: Member,
	notes:  runik.Cap(Note, Note_Id, {.Read}, runik.No_Failure),
	sql:    runik.Sql({.Read}, runik.No_Failure),
}
Team_Notes_Live_Request :: struct {
	team: i64,
}

// WS /teams/:team/notes/search
// The newest notes with this in their title. Every message is what stands in the box for the search by now.
// Before it: member, which can answer No_Member.
Team_Notes_Search :: #type proc(caps: ^Team_Notes_Search_Caps, input: Team_Notes_Search_Request) -> []Note
Team_Notes_Search_Caps :: struct {
	now:    runik.Time,
	caller: Session,
	member: Member,
	notes:  runik.Cap(Note, Note_Id, {.Read}, runik.No_Failure),
	sql:    runik.Sql({.Read}, runik.No_Failure),
}
Team_Notes_Search_Request :: struct {
	team:  i64,
	title: string `rule:"max=80"`,
}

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
	runik.table(app, "audits", Audit)
	runik.table(app, "photos", Photo)
	runik.index(app, Photo, "note")
	runik.step(app, "step sessionOf", Teams_Session_Of, teams_session_of, every = "5m")
	runik.step(app, "step member", Teams_Member, teams_member)
	runik.step(app, "step audit", Teams_Audit, teams_audit)
	runik.route(app, "POST /session", Sessions_Start, sessions_start, gives = .Cookie, at_most = {10, "1m", "email"})
	runik.route(app, "DELETE /session", Sessions_End, sessions_end, takes = {.Cookie}, login = "/login.html", gives = .No_Cookie)
	runik.route(app, "GET /teams/:team/notes", Team_Notes_List, team_notes_list, takes = {.Cookie}, login = "/login.html", before = {"member"})
	runik.route(app, "POST /teams/:team/notes", Team_Notes_Create, team_notes_create, status = 201, takes = {.Cookie}, login = "/login.html", before = {"member"}, after = {"audit"})
	runik.route(app, "GET /teams/:team/notes/:id", Team_Notes_Read, team_notes_read, takes = {.Cookie}, login = "/login.html", before = {"member"})
	runik.route(app, "PUT /teams/:team/notes/:id/photo", Team_Notes_Keep_Photo, team_notes_keep_photo, takes = {.Cookie}, login = "/login.html", before = {"member"})
	runik.route(app, "GET /teams/:team/notes/:id/photo", Team_Notes_Photo, team_notes_photo, takes = {.Cookie}, login = "/login.html", before = {"member"})
	runik.route(app, "GET /teams/:team/notes/all", Team_Notes_All, team_notes_all, takes = {.Cookie}, login = "/login.html", before = {"member"})
	runik.route(app, "POST /teams/:team/notes/all", Team_Notes_Bring, team_notes_bring, max_size = 104_857_600, takes = {.Cookie}, login = "/login.html", before = {"member"})
	runik.route(app, "GET /teams/:team/notes/live", Team_Notes_Live, team_notes_live, takes = {.Cookie}, login = "/login.html", hears = {Note_Made}, before = {"member"})
	runik.route(app, "WS /teams/:team/notes/search", Team_Notes_Search, team_notes_search, takes = {.Cookie}, login = "/login.html", before = {"member"})
	runik.queries(app, #load_directory("queries"))
	when ODIN_OS != .Freestanding {
		runik.web(app, "web", #load_directory("web"))
	}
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
