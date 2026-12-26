import "@typespec/http";
import "runik-tsp";

using Http;
using Runik;

/** An app without a database: nothing is kept, so nothing has to be picked. */
@service(#{ title: "Hello" })
namespace Hello;

model TooLoud is Failure<422, "too_loud">;

/** Ways to say hello. They stand in data/languages.json, and nobody writes them. */
@data("languages")
model Language {
  id: Id;
  name: string;
  word: string;
}

model Greeting {
  text: string;
  at: utcDateTime;
}

@route("/hello")
interface Hello {
  /** Greets somebody, or the world. A name in capitals is too loud. */
  @get
  greet(@query @maxLength(40) name?: string = "world"): Greeting | TooLoud;

  /** The first ways to say hello, as many as asked for. */
  @get
  @route("/languages")
  @reads(Language)
  languages(@query @minValue(1) @maxValue(100) limit?: int32 = 100): Language[];

  /** Adds up what it is given. */
  @post
  @route("/sum")
  sum(@maxItems(100) numbers: int64[]): Total;
}

model Total {
  sum: int64;
  count: int32;
}
