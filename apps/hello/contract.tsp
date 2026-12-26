import "@typespec/http";
import "runik-tsp";

using Http;
using Runik;

/** An app without a database: nothing is kept, so nothing has to be picked. */
@service(#{ title: "Hello" })
namespace Hello;

model TooLoud is Failure<422, "too_loud">;

/** There is no text to count, or the file is none. */
model NoText is Failure<422, "no_text">;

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

  /** Counts the words of a text and of files. The form for it is in web/count.html, and works without a script. */
  @form
  @post
  @route("/count")
  @page("pages/counted.html")
  count(@maxLength(2000) text?: string = "", files: File[], isLong?: boolean = false): Counted | NoText;
}

model Total {
  sum: int64;
  count: int32;
}

model Counted {
  texts: CountedText[];
  words: int32;
}

model CountedText {
  name: string;
  words: int32;

  /** Only when somebody has asked for it. */
  longest?: string;
}
