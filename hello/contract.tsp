import "@typespec/http";
import "hetianxia-tsp";

using Http;
using Hetianxia;

/** An app without a database: nothing is kept, so nothing has to be picked. */
@service(#{ title: "Hello" })
namespace Hello;

model TooLoud is Failure<422, "too_loud">;

model Greeting {
  text: string;
  at: utcDateTime;
}

@route("/hello")
interface Hello {
  /** Greets somebody, or the world. A name in capitals is too loud. */
  @get
  greet(@query @maxLength(40) name?: string = "world"): Greeting | TooLoud;

  /** Adds up what it is given. */
  @post
  @route("/sum")
  sum(@maxItems(100) numbers: int64[]): Total;
}

model Total {
  sum: int64;
  count: int32;
}
