// Uses everything the emitter can do. contract.gen.odin next to it is what has to come out.
import "@typespec/http";
import "runik-tsp";

using Http;
using Runik;

/** A shop with one of everything. */
@service(#{ title: "Everything" })
@database("postgres")
@useAuth(NoAuth)
namespace Everything;

/** Where an order is. */
enum OrderState {
  paying,

  /** The money is there. */
  paid,
  handedOver,
}

/** An amount in satang, so that it is never a fraction. */
scalar Money extends int64;

scalar PostCode extends string;

/** One product in an order. */
model OrderLine {
  @minLength(1) item: string;
  @minValue(1) @maxValue(99) count: int32;
}

@table("orders")
@index("state", "placedAt")
model Order {
  id: Id;
  state: OrderState;

  /**
   * When it was placed.
   * The client does not choose this.
   */
  @index placedAt: utcDateTime;
  paidAt?: utcDateTime;
  @minItems(1) @maxItems(20) lines: OrderLine[];
  @minValue(0) total: Money;
  customer?: Customer.id;
  related: Order.id[];
  postCode: PostCode;
  `in`: boolean;
}

@table("customers")
model Customer {
  id: Id;
  @unique(NameTaken) name: string;
  @unique code?: string;
  password?: Password;
  photo?: bytes;
}

/** Who has looked at which order. */
@table("looks")
model Look {
  id: Id;
  order: Order.id;
  @unique(SeenAlready) line: string;

  /** What it looked like. */
  picture: bytes;
}

/** What the shop knows of whoever asks. */
@token("12h")
model Visitor {
  customer: Customer.id;
  state: OrderState;
  postCode: PostCode;
  since: utcDateTime;
  nick?: string;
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
  @maxLength(10) postCode?: PostCode = "10110";
  customer?: Customer.id;
}

/** What anybody may know of a customer. */
model CustomerName {
  id: Customer.id;
  name: string;
}

/** An order with the name of its customer next to it. */
model NamedOrder {
  ...Order;
  name: string;
}

model Empty {}

model Sum {
  value: float64;
}

/** Whatever a client sends. */
model Anything {
  value: unknown;
  maybe?: unknown;
  many: unknown[];
}

/** A customer has placed an order. */
model OrderPlaced {
  customer: Customer.id;
  order: Order;
}

/** The clock has struck. */
model Strike {
  times: int32;
}

model NotFound is Failure<404, "not_found">;

/** The order was paid already. */
model AlreadyPaid is Failure<409, "already_paid">;

model NameTaken is Failure<409, "name_taken">;

model OwesUs is Failure<402, "owes_us">;

model SeenAlready is Failure<409, "seen_already">;

/** Whoever asks is no customer any more. */
model LoggedOut is Failure<401, "logged_out">;

model WrongPassword is Failure<401, "wrong_password">;

/** Who a visitor is by now. */
@step
@every("5m")
@reads(Customer)
op visitorNow(customer: Customer.id, nick?: string): Visitor | LoggedOut;

/** A customer who still has to pay for something gets nothing more. */
@step
@reads(Order, Customer)
op inGoodStanding(customer: Customer.id): CustomerName | OwesUs;

/** Looks at the number and gives nothing. */
@step
op smallNumbers(id: Order.id): void | NotFound;

/** Tells everybody that something has happened here. */
@step
@tells(Strike)
op strikeOnce(): void;

/** Only a program that says who it is gets in. */
@step
op knownProgram(@header("X-Program-Key") @maxLength(40) key: string, @header trace?: string = "none"): void | OwesUs;

/** Keeps who looked at an order. */
@step
@useAuth(Bearer<Visitor>)
@creates(Look)
op keepLook(id: Order.id, @answer seen: NamedOrder): void | SeenAlready;

@route("/orders")
interface Orders {
  @post
  @creates(Order)
  @reads(Customer)
  create(@body order: NewOrder): Order;

  /** Orders in a state, newest first. */
  @get
  @reads(Order)
  list(
    @query state?: OrderState = OrderState.paying,
    @query placedAfter?: utcDateTime,
    @query @minValue(1) @maxValue(100) limit?: int32 = 50,
    @query @minValue(-1) discount?: float64 = -0.5,
    @query @maxLength(20) q?: string = "ไข่ 1",
  ): Order[];

  @route("/{id}")
  @get
  @reads(Order, Customer)
  read(@path id: Order.id): NamedOrder | NotFound;

  /** The same for people. */
  @route("/{id}/page")
  @get
  @reads(Order, Customer)
  @page("pages/order.html")
  show(@path id: Order.id): NamedOrder | NotFound;

  @route("/{id}/lines/{lineNumber}")
  @put
  @updates(Order)
  @reads(Order)
  setLine(@path id: Order.id, @path @minValue(1) lineNumber: int32, @body line: OrderLine): Order | NotFound | AlreadyPaid;

  /** Fails or says nothing. */
  @route("/{id}/pay")
  @post
  @reads(Order)
  @updates(Order)
  pay(@path id: Order.id): void | NotFound | AlreadyPaid;

  @delete
  @reads(Order)
  @deletes(Order, Customer)
  remove(@path id: Order.id, @query("with-customer") withCustomer?: boolean = false): void;
}

@route("/customers")
interface Customers {
  /** Gives a customer another name, which no other customer may have. */
  @route("/{id}")
  @patch
  @reads(Customer)
  @updates(Customer)
  rename(@path id: Customer.id, @minLength(1) name: string): CustomerName | NotFound | NameTaken;

  /** A new password. */
  @route("/{id}/password")
  @put
  @reads(Customer)
  @updates(Customer)
  @hashes
  setPassword(@path id: Customer.id, @minLength(8) password: string): void | NotFound;
}

@route("/visit")
@useAuth(Bearer<Visitor>)
interface Visits {
  /** Everybody may begin one, and try ten passwords in a minute for each customer. */
  @useAuth(NoAuth)
  @post
  @reads(Customer)
  @hashes
  @atMost(10, "1m", "customer")
  begin(customer: Customer.id, password: string): Bearer<Visitor> | NotFound | WrongPassword;

  @get
  read(): Visitor;

  /** A new token for the same visitor. */
  @put
  renew(nick?: string): Bearer<Visitor>;
}

/** The same visitor in a browser, which keeps the token and brings it along by itself. */
@route("/browser")
@useAuth(Cookie<Visitor, "/login.html">)
interface Browsers {
  @useAuth(NoAuth)
  @post
  @reads(Customer)
  @hashes
  begin(customer: Customer.id, password: string): Cookie<Visitor> | NotFound | WrongPassword;

  /** Who has no login is sent to the page for it. A program can come with a header. */
  @useAuth(Cookie<Visitor, "/login.html"> | Bearer<Visitor>)
  @get
  @page("pages/visitor.html")
  show(): Visitor;

  /** Longer by another half a day. */
  @put
  renew(): Cookie<Visitor>;

  @delete
  end(): NoCookie<Visitor>;
}

@route("/customers/{customer}/orders/{id}")
@before(inGoodStanding)
@after(keepLook)
@useAuth(Bearer<Visitor>)
interface CustomerOrders {
  /** What a GET answers can be kept too. This one is always sure of who asks. */
  @before(smallNumbers, visitorNow)
  @get
  @reads(Order)
  read(@path customer: Customer.id, @path id: Order.id): NamedOrder | NotFound | OwesUs | SeenAlready;
}

/** Works on nothing but its input. */
@route("/numbers")
@post
op addNumbers(...Numbers): Sum;

/** The body is one number, and the query has two more. */
@route("/add")
@post
op addThree(@query a: int64, @query @minValue(0) b?: int64 = 1, @body number: Money): Money;

/** Gives back what it was given. */
@route("/echo")
@post
op echo(@body data: bytes): bytes;

/** The body is one list of models. */
@route("/lines")
@put
op countLines(@body @maxItems(20) lines: OrderLine[]): Sum;

/** Gives back one value of what it is sent. */
@route("/anything")
@post
op pick(...Anything): unknown;

/** The body is any JSON. */
@route("/keep")
@post
op keep(@body document: unknown): unknown;

/** A customer, with what a cache has to know of the answer. */
model SeenCustomer {
  /** Another one as soon as the name is another one. */
  @header etag: string;

  @header lastModified?: utcDateTime;
  @header cacheControl: "private, max-age=60";
  @body customer: CustomerName;
}

/** What is always there goes to the client by itself, so this is no struct. */
model Accepted {
  @statusCode _: 202;
  @header("X-Queue") queue: "long";
  @body place: int32;
}

@route("/headers")
interface Headers {
  /** Reads headers, and gives some back. */
  @route("/{id}")
  @before(knownProgram)
  @get
  @reads(Customer)
  read(
    @path id: Customer.id,
    @header ifNoneMatch?: string,
    @header ifModifiedSince?: utcDateTime,
    @header("X-Most") @minValue(1) most?: int32 = 10,
  ): SeenCustomer | NotFound | OwesUs;

  /** Says where the new one is. */
  @post
  @creates(Customer)
  create(@minLength(1) name: string): { @statusCode _: 201; @header location: string; @body customer: CustomerName } | NameTaken;

  /** The models of TypeSpec do the same. The step brings its headers along. */
  @before(knownProgram)
  @put
  replace(): (CreatedResponse & LocationHeader & Body<Sum>) | OwesUs;

  /** What is no header is in the body. */
  @route("/flat")
  @post
  flat(name: string): { @statusCode _: 201; @header("X-Left") left: int32; name: string; since: utcDateTime };

  @route("/later")
  @post
  later(): Accepted;

  /** There is nothing to say but the status. */
  @route("/nothing")
  @post
  nothing(): { @statusCode _: 202 };

  @route("/csv")
  @get
  csv(): { @header contentType: "text/csv"; @header contentDisposition: "attachment; filename=\"a.csv\""; @body rows: string };

  @route("/drawing")
  @get
  drawing(): { @header contentType: "image/svg+xml"; @header etag: string; @body image: bytes };

  /** Back to a page after a form. */
  @route("/back")
  @post
  back(id: Customer.id): SeeOther | NotFound;

  /** This one may send somebody to another site. */
  @route("/away")
  @get
  away(): { @statusCode _: 302; @header location: url };

  /** Counts what comes in the head of the request. */
  @route("/count")
  @post
  count(@headers all: Header[], @query least?: int32 = 0, text: string): int32;

  @route("/{id}/page")
  @get
  @reads(Customer)
  @page("pages/customer.html")
  show(@path id: Customer.id): SeenCustomer | NotFound;
}

/** What a form can have comes in a model too. */
model Renaming {
  name: string;
  isLoud?: boolean = false;
}

@route("/forms")
interface Forms {
  /** Takes everything that a form can have, and sends the browser to a page. */
  @form
  @post
  @route("/{id}")
  keep(
    @path id: Customer.id,
    @query next?: string = "/",
    @minLength(1) @maxLength(80) caption: string,
    count?: int32 = 1,
    price?: float64,
    until?: utcDateTime,
    state?: OrderState,
    isNew?: boolean = false,
    isOld?: boolean,
    tags: string[],
    @maxItems(3) counts: int64[],
    photo: File,
    @maxItems(4) more: File[],
    last?: File,
  ): SeeOther | NotFound;

  @form
  @put
  rename(@body form: Renaming): void;

  /** Has nothing in it but a button, so there is no body. All headers can be there beside a form. */
  @form
  @post
  @route("/{id}/press")
  press(@path id: Customer.id, @headers fields: Header[]): void;
}

@route("/files")
interface Files {
  /** Takes any file, as it is. */
  @put
  @route("/{id}")
  keep(@path id: Customer.id, @header ifMatch?: string, @body photo: File): void;

  /** Gives it back under its name. */
  @get
  @route("/{id}")
  show(@path id: Customer.id): { @header etag: string; @header cacheControl: "private"; @body photo: File } | NotFound;

  @get
  @route("/bare")
  bare(): File;
}

/** What came of all the lines. */
model Taken {
  count: int32;
  largest?: Money;
  last: OrderLine[];
}

@route("/rows")
interface Rows {
  /** Takes orders one behind the other, however many there are. */
  @route("/{customer}/orders")
  @useAuth(Bearer<Visitor>)
  @before(inGoodStanding)
  @post
  @maxSize("1GB")
  @atMost(100, "1h", "customer")
  @reads(Customer)
  @creates(Order)
  take(
    @path customer: Customer.id,
    @query isTrial?: boolean = false,
    @header("X-Program") program?: string,
    @body orders: Stream<OrderLine[]>,
  ): { @statusCode _: 201; @header etag: string; @body taken: Taken } | NotFound | OwesUs;

  /** Counts the lines of a text. */
  @route("/count")
  @post
  @maxSize("20MB")
  count(@body lines: Stream<string>): int64;

  /** Every order, and the numbers alone. */
  @route("/orders")
  @get
  @reads(Order)
  all(@query state?: OrderState): Stream<Order> | NotFound;

  @route("/orders/numbers")
  @get
  @reads(Order)
  numbers(): Stream<Order.id>;

  /** All customers, for a spreadsheet. */
  @route("/customers.csv")
  @get
  @reads(Customer)
  sheet(): {
    @header contentType: "text/csv; charset=utf-8";
    @header contentDisposition: "attachment; filename=\"customers.csv\"";
    @body lines: Stream<string>;
  };

  /** Asks for less than others may. */
  @route("/little")
  @post
  @maxSize("4KB")
  little(text: string): void;
}

@route("/talk")
interface Talk {
  /** Finds orders while a customer types. The address comes once, and the rest with each message. */
  @route("/{customer}/orders")
  @useAuth(Bearer<Visitor>)
  @before(inGoodStanding)
  @messages
  @atMost(100, "1m", "customer")
  @reads(Order)
  find(@path customer: Customer.id, @query @minValue(1) most?: int32 = 10, @maxLength(80) item: string): Order[] | OwesUs;

  /** Gives back what it was given, text as text and bytes as bytes. */
  @route("/echo")
  @messages
  echo(@body message: bytes): bytes;

  /** There is nothing in the message, and nothing in the answer. */
  @route("/tick")
  @messages
  tick(): void;

  /** The newest orders of a customer, and from then on every order that they place. */
  @route("/{customer}/live")
  @useAuth(Bearer<Visitor>)
  @before(inGoodStanding)
  @get
  @reads(Order)
  listen(@path customer: Customer.id, @query @minValue(1) most?: int32 = 10): Live<Order[], OrderPlaced> | OwesUs;

  /** Places an order, for everybody who listens to see. */
  @route("/{customer}/orders")
  @after(strikeOnce)
  @put
  @creates(Order)
  @tells(OrderPlaced)
  place(@path customer: Customer.id, @minItems(1) lines: OrderLine[]): Order;

  /** What time it is, and then everybody hears it strike. */
  @route("/clock")
  @get
  clock(): Live<utcDateTime, Strike>;

  /** Every message is told to all who listen to the clock. */
  @route("/hammer")
  @messages
  @tells(Strike)
  hammer(times: int32): void;
}

@after(noteAdmin)
namespace Admin {
  /** Writes a line of the log for everything here. */
  @step
  op noteAdmin(): void;

  /** Answers after a millisecond. */
  @route("/ping")
  @get
  @waits
  op ping(): Empty;
}
