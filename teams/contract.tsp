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

/** What the app knows of whoever asks. */
@token("30d")
model Session {
  login: Login.id;
  user: User.id;
  role: Role;
}

@route("/session")
interface Sessions {
  /** Logs the caller out. */
  @delete
  @deletes(Login)
  end(): void;
}

@route("/teams/{team}/notes")
interface TeamNotes {
  /** The newest notes of a team. */
  @get
  @reads(Note, Member)
  list(@path team: int64): Note[] | NoMember;

  @post
  @creates(Note)
  @reads(Member)
  create(@path team: int64, @minLength(1) @maxLength(80) title: string): Note | NoMember;
}
