// Uses everything the emitter can do. contract.gen.odin next to it is what has to come out.
import "@typespec/http";
import "hetianxia-tsp";

using Http;
using Hetianxia;

/** A shop with one of everything. */
@service(#{ title: "Everything" })
namespace Everything;

/** Where an order is. */
enum OrderState {
  paying,

  /** The money is there. */
  paid,
  handedOver,
}

/** One product in an order. */
model OrderLine {
  @minLength(1) item: string;
  @minValue(1) @maxValue(99) count: int32;
}

@table("orders")
model Order {
  id: Id;
  state: OrderState;

  /**
   * When it was placed.
   * The client does not choose this.
   */
  placedAt: utcDateTime;
  paidAt?: utcDateTime;
  @minItems(1) @maxItems(20) lines: OrderLine[];
  postCode: string;
  `in`: boolean;
}

@table("customers")
model Customer {
  id: Id;
  name: string;
}

model Numbers {
  tiny: int8;
  small: int16;
  medium: int32;
  large: int64;
  uTiny: uint8;
  uSmall: uint16;
  uMedium: uint32;
  @minValue(-0.5) single: float32;
  @maxValue(1000000000000) double: float64;
}

model NewOrder {
  @minItems(1) @maxItems(20) lines: OrderLine[];
  @maxLength(10) postCode?: string;
}

model Empty {}

model Sum {
  value: float64;
}

model NotFound is Failure<404, "not_found">;

/** The order was paid already. */
model AlreadyPaid is Failure<409, "already_paid">;

@route("/orders")
interface Orders {
  @post
  @creates(Order)
  @reads(Customer)
  create(@body order: NewOrder): Order;

  /** Orders in a state, newest first. */
  @get
  @reads(Order)
  list(@query state?: OrderState, @query placedAfter?: utcDateTime, @query @minValue(1) @maxValue(100) limit?: int32): Order[];

  @route("/{id}/lines/{lineNumber}")
  @put
  @updates(Order)
  @reads(Order)
  setLine(@path id: Id, @path @minValue(1) lineNumber: int32, @body line: OrderLine): Order | NotFound | AlreadyPaid;

  /** Fails or says nothing. */
  @route("/{id}/pay")
  @post
  @reads(Order)
  @updates(Order)
  pay(@path id: Id): void | NotFound | AlreadyPaid;

  @delete
  @deletes(Order, Customer)
  remove(@path id: Id, @query("with-customer") withCustomer?: boolean): void;
}

/** Works on nothing but its input. */
@route("/numbers")
@post
op addNumbers(...Numbers): Sum;

namespace Admin {
  @route("/ping")
  @get
  op ping(): Empty;
}
