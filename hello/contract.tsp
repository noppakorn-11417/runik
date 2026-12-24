import "@typespec/http";
import "runik-tsp";

using Http;
using Runik;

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

/** The items on offer. They stand in data/dataset.json, and nobody writes them. */
@data("dataset")
model Item {
  id: Id;
  name: string;
  category: string;
  price: int32;
  quantity: int32;
  active: boolean;
  tags: string[];
  rating: Rating;
}

model Rating {
  score: int32;
  count: int32;
}

/** An item as it is offered: with its total for a number of each. */
model Offer {
  id: Item.id;
  name: string;
  category: string;
  price: int32;
  quantity: int32;
  active: boolean;
  tags: string[];
  rating: Rating;
  total: int64;
}

model Listing {
  items: Offer[];
  count: int32;
}

@route("/json")
interface Items {
  /** The first items, each with what `m` of it would cost. */
  @get
  @route("/{count}")
  @reads(Item)
  items(@path @minValue(0) @maxValue(1000) count: int32, @query m?: int64 = 1): Listing;
}
