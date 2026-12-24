import "@typespec/http";
import "runik-tsp";

using Http;
using Runik;

@service(#{ title: "Shop" })
@database("postgres")
namespace Shop;

model NotFound is Failure<404, "not_found">;
model NotOpen is Failure<409, "not_open">;
model NotInStock is Failure<409, "not_in_stock">;

enum OrderState { open, paid, sent }
enum OrderSort { newest, biggest, customer }

/** What a client wants. What it costs is up to the shop. */
model Wanted { item: string; @minValue(1) @maxValue(1000000) count: int64; }

/** The price is what one of the item cost when the order was placed. */
model Line { item: string; count: int64; price: int64; }

@table("customers")
model Customer { id: Id; name: string; }

@table("orders")
@index("customer", "placed")
@index("state", "placed")
model Order { id: Id; customer: Customer.id; state: OrderState; total: int64; @index placed: utcDateTime; paid?: utcDateTime; lines: Line[]; }

@table("comments")
model Comment { id: Id; @index order: Order.id; parent?: Comment.id; text: string; written: utcDateTime; }

@table("stock")
model Stock { id: Id; @unique item: string; left: int64; price: int64; }

/** An order with the name of its customer. */
model OrderView { id: Order.id; customer: string; state: OrderState; total: int64; placed: utcDateTime; }
model StateCount { state: OrderState; orders: int64; total: int64; }
model Entry { id: Order.id; placed: utcDateTime; total: int64; balance: int64; }
model Sold { item: string; count: int64; income: int64; }
model Remark { id: Comment.id; depth: int64; text: string; }

@route("/orders")
interface Orders {
  /** Orders in one state or in all of them, placed in a stretch of time, in the order that the client picks. */
  @get @reads(Order, Customer)
  list(@query state?: OrderState, @query from?: utcDateTime, @query until?: utcDateTime, @query sort?: OrderSort = OrderSort.newest, @query @minValue(1) @maxValue(100) limit?: int32 = 50): OrderView[];

  @get @reads(Order, Customer)
  read(@path id: Order.id): OrderView | NotFound;

  /** Places an order, at the prices of this moment. */
  @post @reads(Customer, Stock) @creates(Order)
  create(customer: Customer.id, @minItems(1) @maxItems(50) lines: Wanted[]): Order | NotFound;

  /** Pays an open order and takes what it needs from the stock, which has to have all of it. */
  @post @route("/{id}/pay") @reads(Order, Stock) @updates(Order, Stock)
  pay(@path id: Order.id): Order | NotFound | NotOpen | NotInStock;

  /** Marks every order as sent that was paid more than a day ago. */
  @post @route("/send") @reads(Order) @updates(Order)
  send(): Order.id[];

  @get @route("/{id}/comments") @reads(Comment)
  comments(@path id: Order.id): Remark[];

  /** A comment on an order. With a parent it answers another comment on the same order. */
  @post @route("/{id}/comments") @reads(Order, Comment) @creates(Comment)
  comment(@path id: Order.id, parent?: Comment.id, @minLength(1) text: string): Comment | NotFound;
}

@route("/reports")
interface Reports {
  @get @route("/states") @reads(Order)
  states(): StateCount[];

  @get @route("/items") @reads(Order)
  items(@query from?: utcDateTime): Sold[];
}

@route("/customers")
interface Customers {
  @post @creates(Customer)
  create(@minLength(1) name: string): Customer;

  /** Every order of a customer with the sum up to then. */
  @get @route("/{id}/ledger") @reads(Order)
  ledger(@path id: Customer.id): Entry[];

  /** Customers whose name has all of these words. */
  @get @route("/search") @reads(Customer)
  search(@query @minLength(1) q: string): Customer[];
}

@route("/stock")
interface Stocks {
  /** Adds to the stock of an item and says what one of it costs from now on. The item may be new. */
  @post @route("/{item}") @reads(Stock) @creates(Stock) @updates(Stock)
  add(@path item: string, @minValue(0) @maxValue(1000000) count: int64, @minValue(0) @maxValue(1000000000) price: int64): Stock;
}
