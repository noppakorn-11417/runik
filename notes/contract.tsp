import "@typespec/http";
import "hetianxia-tsp";

using Http;
using Hetianxia;

@service(#{ title: "Notes" })
@database("postgres")
namespace Notes;

model NotFound is Failure<404, "not_found">;
model TitleTaken is Failure<409, "title_taken">;

@table("notes")
model Note {
  id: Id;
  @unique(TitleTaken) title: string;
  body: string;
}

@route("/notes")
interface Notes {
  /**
   * Notes whose title contains q, in the order they were made.
   * `limit` is the size of a page. `after` is the last note of the page before.
   */
  @get
  @reads(Note)
  list(@query q?: string = "", @query after?: Note.id, @query @minValue(1) @maxValue(100) limit?: int32 = 50): Note[];

  @get
  @reads(Note)
  read(@path id: Note.id): Note | NotFound;

  @post
  @creates(Note)
  create(@minLength(1) @maxLength(80) title: string, body?: string = ""): Note | TitleTaken;

  /** Gives a note another title. No two notes may have the same one after a rename. */
  @patch
  @reads(Note)
  @updates(Note)
  rename(@path id: Note.id, @minLength(1) @maxLength(80) title: string): Note | NotFound | TitleTaken;

  /** Deleting a note that is not there succeeds. */
  @delete
  @deletes(Note)
  delete(@path id: Note.id): void;
}
