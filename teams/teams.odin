package teams

import "../runik"

sessions_end :: proc(caps: ^Sessions_End_Caps) {
	runik.drop(&caps.logins, caps.caller.login)
}

team_notes_list :: proc(caps: ^Team_Notes_List_Caps, input: Team_Notes_List_Request) -> ([]Note, Team_Notes_List_Error) {
	if !has_team(runik.find(&caps.members, "user", caps.caller.user), input.team) {
		return nil, No_Member{"this is not your team"}
	}
	return runik.find(&caps.notes, "team", input.team, newest = true, limit = 50), nil
}

team_notes_create :: proc(caps: ^Team_Notes_Create_Caps, input: Team_Notes_Create_Request) -> (Note, Team_Notes_Create_Error) {
	if !has_team(runik.find(&caps.members, "user", caps.caller.user), input.team) {
		return {}, No_Member{"this is not your team"}
	}
	return runik.create(&caps.notes, Note{team = input.team, title = input.title}), nil
}

// has_team says whether one of these memberships is in the team.
has_team :: proc(memberships: []Member, team: i64) -> bool {
	for member in memberships {
		if member.team == team {
			return true
		}
	}
	return false
}
