import "@typespec/http";
import "runik-tsp";

using Http;
using Runik;

/**
 * The tasks of https://http-arena.com. The two that read a database find tables that are not ours: they are there
 * before the app starts, with 100,000 items and 200 fortunes in them.
 */
@service(#{ title: "HttpArena" })
@database("postgres")
namespace Arena;

@table("items")
model Item {
  id: Id;
  name: string;
  category: string;
  price: int32;
  quantity: int32;
  active: boolean;
  tags: string[];
  rating_score: int32;
  rating_count: int32;
}

@table("fortune")
model Fortune {
  id: Id;
  message: string;
}

model Rating {
  score: int32;
  count: int32;
}

/** An item as a client gets it: what the table has in two columns is one thing here. */
model ItemView {
  id: Item.id;
  name: string;
  category: string;
  price: int32;
  quantity: int32;
  active: boolean;
  tags: string[];
  rating: Rating;
}

model Items {
  items: ItemView[];
  count: int32;
}

model FortunePage {
  fortunes: Fortune[];
}

/** An item of data/dataset.json. The three there are examples: `serve --data <folder>` reads the real ones. */
@data("dataset")
model Offer {
  id: Id;
  name: string;
  category: string;
  price: int32;
  quantity: int32;
  active: boolean;
  tags: string[];
  rating: Rating;
}

model Priced {
  ...Offer;

  /** Its price, times how many there are, times m. */
  total: int64;
}

model Prices {
  items: Priced[];
  count: int32;
}

/** The sum of two numbers. */
@get
@route("/baseline11")
op sum(@query a: int64, @query b: int64): int64;

/** The sum of two numbers and the one in the body. */
@post
@route("/baseline11")
op add(@query a: int64, @query b: int64, @body number: int64): int64;

/** Items with a price from min to max. There are never more than 50, and never less than 1 is asked for. */
@get
@route("/async-db")
@reads(Item)
op items(@query min?: int32 = 10, @query max?: int32 = 50, @query limit?: int32 = 50): Items;

/** All fortunes and one that is added here, sorted by their bytes, as a page. */
@get
@route("/fortunes")
@reads(Fortune)
@page("pages/fortunes.html")
op fortunes(): FortunePage;

/** Answers with ms after that many milliseconds. Nobody waits on a thread meanwhile. */
@get
@route("/delay/{ms}")
@waits
op delay(@path @minValue(0) @maxValue(60000) ms: int32): int32;

/** The first items of the dataset, and what they cost. */
@get
@route("/json/{count}")
@reads(Offer)
op prices(@path @minValue(0) @maxValue(50) count: int32, @query m: int64): Prices;

/**
 * Any JSON, with every list in it turned around, and then its last k elements moved to the front: k = 1 makes
 * [a, b, c, d] into [a, d, c, b].
 */
@post
@route("/json")
op reorder(@query @minValue(0) k: int64, @body document: unknown): unknown;

/** Sends back what came. */
@post
@route("/echo")
op echo(@body data: bytes): bytes;

/** What the suites that look at the protocol ask for: https://http-arena.com/docs/test-profiles/compliance/ */
@route("/spec")
interface Spec {
  /** A text that is always the same. */
  @get
  hello(): string;

  /** Sends back what came. */
  @post
  echo(@body data: bytes): bytes;

  /** Every header of the request, one on each line. */
  @get
  @route("/headers")
  headers(@headers fields: Header[]): string;

  /** The same for a request with a body, at which nobody looks. */
  @post
  @route("/headers")
  headersAndBody(@headers fields: Header[], @body data: bytes): string;
}

/** Sends back every message, text as text and bytes as bytes. */
@messages
@route("/ws")
op ws(@body message: bytes): bytes;
