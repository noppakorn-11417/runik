import "@typespec/http";
import "runik-tsp";

using Http;
using Runik;

/** Notes that belong to a team. Only its members read and write them. */
@service(#{ title: "Teams" })
@database("postgres")
@useAuth(Bearer<Session>)
namespace Teams;

/** The caller is no member of this team, and hears nothing of its notes. */
model NoMember is Failure<403, "no_member">;

enum Role {
  member,
  admin,
}

@table("users")
model User {
  id: Id;
  @unique email: string;
  role: Role;
}

/** Somebody has logged in, and has not logged out again. */
@table("logins")
model Login {
  id: Id;
  @index user: User.id;
  made: utcDateTime;
}

@table("members")
model Member {
  id: Id;
  @index user: User.id;
  team: int64;
}

@table("notes")
model Note {
  id: Id;
  @index team: int64;
  title: string;
}

/** Who made which note, and when. */
@table("audits")
model Audit {
  id: Id;
  user: User.id;
  at: utcDateTime;
  operation: string;
  note: Note.id;
}

/** What the app knows of whoever asks. */
@token("30d")
model Session {
  login: Login.id;
  user: User.id;
  role: Role;
}

/** Who is no member of the team hears nothing of its notes. */
@step
@reads(Member)
op member(team: int64): Member | NoMember;

/** Keeps who made a note. */
@step
@creates(Audit)
op audit(@answer note: Note): void;

@route("/session")
interface Sessions {
  /** Logs the caller out. */
  @delete
  @deletes(Login)
  end(): void;
}

@route("/teams/{team}/notes")
@before(member)
interface TeamNotes {
  /** The newest notes of a team. */
  @get
  @reads(Note)
  list(@path team: int64): Note[] | NoMember;

  @after(audit)
  @post
  @creates(Note)
  create(@path team: int64, @minLength(1) @maxLength(80) title: string): Note | NoMember;
}
