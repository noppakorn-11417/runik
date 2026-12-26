import "@typespec/http";
import "runik-tsp";

using Http;
using Runik;

/** Notes that belong to a team. Only its members read and write them. */
@service(#{ title: "Teams" })
@database("postgres")
@useAuth(Cookie<Session, "/login.html">)
namespace Teams;

/** Nobody has this address, or it has another password. The answer does not say which. */
model WrongPassword is Failure<401, "wrong_password">;

/** The login of the caller is over: they have logged out, or are no user any more. */
model LoggedOut is Failure<401, "logged_out">;

/** The caller is no member of this team, and hears nothing of its notes. */
model NoMember is Failure<403, "no_member">;

/** The team has no such note. */
model NoSuchNote is Failure<404, "no_such_note">;

/** Nobody has sent a photo of this note. */
model NoPhoto is Failure<404, "no_photo">;

enum Role {
  member,
  admin,
}

@table("users")
model User {
  id: Id;
  @unique email: string;
  password: Password;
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

/** Who made which note, when, and with which program. */
@table("audits")
model Audit {
  id: Id;
  user: User.id;
  at: utcDateTime;
  operation: string;
  note: Note.id;
  program?: string;
}

/** The photo of a note. It has a table of its own, so that a list of notes does not bring all of them along. */
@table("photos")
model Photo {
  id: Id;
  @index note: Note.id;
  contents: bytes;
  kind?: string;
  name?: string;
}

/** What the app knows of whoever asks. */
@token("30d")
model Session {
  login: Login.id;
  user: User.id;
  role: Role;
}

/** Looks up what is true now. */
@step
@every("5m")
@reads(Login, User)
op sessionOf(login: Login.id): Session | LoggedOut;

/** Who is no member of the team hears nothing of its notes. */
@step
@reads(Member)
op member(team: int64): Member | NoMember;

/** Keeps who made a note, and what their program says of itself. */
@step
@creates(Audit)
op audit(@answer note: Note, @header("User-Agent") program?: string): void;

@route("/session")
interface Sessions {
  /** Logs somebody in. The answer brings their cookie. */
  @useAuth(NoAuth)
  @atMost(10, "1m", "email")
  @hashes
  @post
  @reads(User)
  @creates(Login)
  start(email: string, password: string): Cookie<Session> | WrongPassword;

  /** Logs the caller out. */
  @delete
  @deletes(Login)
  end(): NoCookie<Session>;
}

/** Somebody has made a note. */
model NoteMade {
  team: int64;
  note: Note;
}

/** A note that is not there yet. A line that somebody got from `all` is one too: it gets a new number, and this team. */
model NewNote {
  @minLength(1) @maxLength(80) title: string;
  id?: int64;
  team?: int64;
}

/** How many notes are new. */
model Brought {
  count: int64;
}

@route("/teams/{team}/notes")
@before(member)
interface TeamNotes {
  /** The newest notes of a team. */
  @get
  @reads(Note)
  list(@path team: int64): Note[] | NoMember;

  /** Adds a note, and says where it is. */
  @after(audit)
  @post
  @creates(Note)
  @tells(NoteMade)
  create(@path team: int64, @minLength(1) @maxLength(80) title: string): {
    @statusCode _: 201;
    @header location: string;
    @body note: Note;
  } | NoMember;

  /** One note. It never changes, so whoever has it already hears only that. */
  @get
  @route("/{id}")
  @reads(Note)
  read(@path team: int64, @path id: Note.id): {
    @header etag: string;
    @body note: Note;
  } | NoMember | NoSuchNote;

  /** Keeps the photo of a note, in the place of the one before. */
  @put
  @route("/{id}/photo")
  @reads(Note, Photo)
  @creates(Photo)
  @deletes(Photo)
  keepPhoto(@path team: int64, @path id: Note.id, @body photo: File): void | NoMember | NoSuchNote;

  /** The photo of a note, as somebody has sent it. */
  @get
  @route("/{id}/photo")
  @reads(Note, Photo)
  photo(@path team: int64, @path id: Note.id): {
    @header etag: string;
    @body photo: File;
  } | NoMember | NoSuchNote | NoPhoto;

  /** Every note of a team, the oldest first, however many there are. */
  @get
  @route("/all")
  @reads(Note)
  all(@path team: int64): Stream<Note> | NoMember;

  /** Adds a note for each line, however many there are. When one is wrong, what came long before it stays. */
  @post
  @route("/all")
  @maxSize("100MB")
  @creates(Note, Audit)
  @tells(NoteMade)
  bring(@path team: int64, @header("User-Agent") program?: string, @body notes: Stream<NewNote>): Brought | NoMember;

  /** The newest notes of a team, and from then on every note that somebody makes. */
  @get
  @route("/live")
  @reads(Note)
  live(@path team: int64): Live<Note[], NoteMade> | NoMember;

  /** The newest notes with this in their title. Every message is what stands in the box for the search by now. */
  @messages
  @route("/search")
  @reads(Note)
  search(@path team: int64, @maxLength(80) title: string): Note[] | NoMember;
}
