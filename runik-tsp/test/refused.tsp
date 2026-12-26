// Everything the emitter has to refuse. A comment that starts with //! says what the line has to be told.
import "@typespec/http";
import "runik-tsp"; import "./elsewhere.tsp";

using Http;
using Runik;

@service(#{ title: "Refused" })
@database("postgres")
@useAuth(BearerAuth) //! the framework cannot do BearerAuth: use Cookie<...> or Bearer<...> with the model that has @token, or NoAuth
namespace Refused;

model NotFound is Failure<404, "not_found">;

@table("things")
@index("name", "colour")
model Thing { //! @index: Thing has no field colour
  id: Id;
  name: string;
  extra: unknown; //! a table cannot hold unknown yet: give the field a type
  shapes: Shapes[]; //! a table cannot hold unknown yet: give the field a type
  @unique(Plain) code: string; //! @unique takes a failure of the service, as in: model NameTaken is Failure<409, "name_taken">
  @index tags: string[]; //! only one number, text, bool, enum or time can be in an index
  @unique id2: Thing.id[]; //! only one number, text, bool, enum or time can be unique
}

// Types without an exact counterpart in Odin, JSON and Postgres.
model Scalars {
  a: integer; //! the framework has no integer: use int64
  b: safeint; //! the framework has no safeint: use int64
  c: uint64; //! the framework has no uint64: use int64
  d: decimal; //! the framework has no decimal: use an int64 that counts the smallest unit
  e: numeric; //! the framework has no numeric: use float64
  f: plainDate; //! the framework has no plainDate: use utcDateTime
  g: offsetDateTime; //! the framework has no offsetDateTime: use utcDateTime
  h: duration; //! the framework has no duration: use an int64 that counts seconds
  i: url; //! the framework has no url: use string
}
scalar Blob extends bytes; //! bytes are always bytes
scalar Nothing; //! say what Nothing is made of, as in: scalar Money extends int64
scalar PersonId extends Id; //! every table has a type for its ids already, as in Note.id
scalar Deadline extends utcDateTime; //! a time is always a utcDateTime
scalar Birthday extends plainDate; //! the framework has no plainDate: use utcDateTime
@maxLength(10) //! put @maxLength on the fields that have this type
scalar Short extends string;

model Shapes {
  a: Record<string>; //! the framework has no maps: use a list of models that have a name and a value
  b: { //! give this model a name
    x: int32;
  };
  c: string | null; //! the framework has no null: make the field optional with ?
  d: "red" | "green"; //! the framework has no unions here: use an enum for a choice of words, or a model with optional fields
  e: Page<string>; //! give this model a name, as in: model PageOf... is Page<...>
  f: NotFound; //! a failure is something to return, not something to keep
  g: unknown;
  h: Elsewhere.Stranger; //! the framework cannot hold Stranger, which is not declared in the service
  i: Id; //! say whose id this is, as in Note.id
  k: Id[]; //! say whose id this is, as in Note.id
  l: Thing.name; //! only the id of a table can be named like this, as in Note.id: write the type of name itself
  m: Elsewhere.Stranger.id; //! only the id of a table can be named like this, as in Note.id: write the type of id itself
  n: Elsewhere.Weight; //! the framework cannot hold Weight, which is not declared in the service
  j: Elsewhere.Mood; //! the framework cannot hold Mood, which is not declared in the service
}
model Page<T> {
  rows: T[];
}
model Branch {
  name: string;
  branches: Branch[]; //! Branch cannot be inside of itself: give a list of them, each with the id of the one above it, or use unknown
}
model Hen {
  eggs: Egg[]; //! Hen cannot be inside of itself: give a list of them, each with the id of the one above it, or use unknown
}
model Egg {
  hen?: Hen; //! Egg cannot be inside of itself: give a list of them, each with the id of the one above it, or use unknown
}
model Child extends Thing { //! the framework has no inheritance: write `...Thing` to take over its fields
  more: string;
}
model Open { //! the framework has no maps: use a list of models that have a name and a value
  ...Record<string>;
}
union Either { //! the framework has no unions: use an enum for a choice of words
  string,
  int32,
}

model Fields {
  a?: string = "x"; //! only what a client sends can have a default
  @pattern("[a-z]+") b: string; //! the framework cannot do @pattern
  @minValue(9007199254740993) c: int64; //! the limit 9007199254740993 is too precise to compare with
  @minValue(utcDateTime.fromISO("2026-01-01T00:00:00Z")) d: utcDateTime; //! the framework cannot limit a time
  `e f`: string; //! e f cannot be the name of a field: use letters and digits
  gH: string;
  g_h: string; //! two fields are called g_h in Odin
  @owner i: Thing.id; //! @owner is planned, and not there yet
  @unique(NotFound) j: string; //! @unique belongs in a model with @table
  @secret k: string; //! @secret is planned, and not there yet
}

enum Words {
  `in`, //! in is a word of Odin: choose another name
  `two words`, //! two words cannot be a name in Odin: use letters, digits and _
  one: 1, //! a member of an enum stands for its own name
}

model Server is Failure<500, "server">; //! a failure is the client's to solve, so its status is 400 to 499 and not 500
model Missing is Failure<404, "gone">; //! the code of Missing is "missing", not "gone"
model Detailed is Failure<409, "detailed"> { //! a failure has a message and nothing else
  since: utcDateTime;
}

@table("Bad Name")
model BadName { //! Bad Name cannot be the name of a table
  id: Id;
}
@table("wait")
model Waiting { //! wait cannot be the name of a table
  id: Id;
}
@table("things")
model Again { //! two models are stored in the table things
  id: Id;
}
@table("no_ids")
model NoId { //! the rows of no_ids need a field `id: Id`
  name: string;
}
@table("maybe_ids")
model MaybeId {
  id?: Id; //! the rows of maybe_ids need a field `id: Id`
}
@table("files")
@index("name", "data")
model StoredFile { //! @index: nobody looks for a row by bytes, and data holds some
  id: Id;
  name: string;
  data: bytes;
  pieces: bytes[]; //! a table keeps bytes in a field of their own: a list or a model inside of it is JSON
  part: Attachment; //! a table keeps bytes in a field of their own: a list or a model inside of it is JSON
  parts?: Attachment[]; //! a table keeps bytes in a field of their own: a list or a model inside of it is JSON
  @index head: bytes; //! only one number, text, bool, enum or time can be in an index
  @unique sum?: bytes; //! only one number, text, bool, enum or time can be unique
}
model Attachment {
  data: bytes;
}
model Plain {
  x: int32;
}

// Names that meet in the generated file.
model not_found {} //! Not_Found is already the name of something else in the generated file
model ThingId {} //! Thing_Id is already the name of something else in the generated file
model Contract {}

@route("/caps")
interface Caps {
  @route("/a")
  @get
  @creates(Thing)
  write(): void; //! a GET changes nothing, so it cannot have the right to create Thing

  @route("/b")
  @get
  @reads(Plain)
  untabled(): void; //! @reads(Plain): Plain has no @table

  @route("/c")
  @post
  @calls(Caps.write) //! @calls is planned, and not there yet
  later(): void;
}

@route("/urls")
interface Urls {
  @route("/a/x-{id}")
  @get
  half(@path id: Thing.id): void; //! x-{id}: a parameter takes up a whole part of the path, and its name is letters and digits

  @route("/b/{+rest}")
  @get
  rest(@path rest: string): void; //! a parameter stands for one part of the path and nothing more

  @route("/c")
  @head //! the framework cannot do @head
  head(): void; //! the framework cannot do HEAD
}

@route("/inputs")
interface Inputs {
  @route("/a")
  @get
  list(@query ids: Thing.id[]): void; //! a part of the URL is one number, text, bool, enum or time

  @route("/b")
  @get
  bodied(name: string): void; //! a GET has no body: put @query before name

  @route("/c")
  @delete
  explicit(@body thing: Plain): void; //! a DELETE has no body: use @query

  @route("/d")
  @post
  queried(@query names: string[], @body name: string): void; //! a part of the URL is one number, text, bool, enum or time

  @route("/e")
  @post
  fallback(@body name: string = "nobody"): void; //! a body is always there, so it has no default

  @route("/f")
  @post
  maybe(@body thing?: Plain): void; //! a body is always there: make its fields optional instead

  @route("/f2")
  @post
  optional(@body count?: int32): void; //! a body is always there

  @route("/f4")
  @get
  bytesInUrl(@query data: bytes): void; //! a part of the URL is one number, text, bool, enum or time

  @route("/f3")
  @post
  same(@query name: string, @body name2: Plain[], @query("name2") other: string): void; //! two parts of the input are called other

  @route("/g")
  @get
  cookie(@cookie token: string): void; //! the framework cannot read cookie into the input: use the path, the query, a header or the body

  @route("/h/{x}")
  @put
  twice(@path x: int32, @body thing: Plain): void; //! two parts of the input are called x

  @route("/i")
  @get
  absent(@path id?: Thing.id): void; //! a part of the path is always there | a parameter stands for one part of the path and nothing more | i{id}: a parameter takes up a whole part of the path, and its name is letters and digits

  @route("/j")
  @get
  defaults(
    @query @maxValue(100) limit?: int32 = 500, //! the default "500" breaks the limits of limit
    @query @minLength(1) q?: string = "", //! the default "" breaks the limits of q
    @query since?: utcDateTime = utcDateTime.fromISO("2026-01-01T00:00:00Z"), //! a default is a number, true or false, a word of an enum, or a text without quotes, \ and line breaks
    @query path?: string = "C:\\", //! a default is a number, true or false, a word of an enum, or a text without quotes, \ and line breaks
    @query quote?: string = "`", //! a default is a number, true or false, a word of an enum, or a text without quotes, \ and line breaks
  ): void;

  @route("/k")
  @post
  list_default(names?: string[] = #["a"]): void; //! a default is a number, true or false, a word of an enum, or a text without quotes, \ and line breaks

  @route("/l/{a}/{b}/{c}/{d}/{e}/{f}/{g}/{h}/{i}/{j}/{k}/{l}/{m}/{n}/{o}/{p}/{q}")
  @get
  deep(@path a: int32, @path b: int32, @path c: int32, @path d: int32, @path e: int32, @path f: int32, @path g: int32, @path h: int32, @path i: int32, @path j: int32, @path k: int32, @path l: int32, @path m: int32, @path n: int32, @path o: int32, @path p: int32, @path q: int32): void; //! a path has at most 16 parameters

  @route("/m/ค้นหา")
  @get
  thai(): void; //! ค้นหา: a path has letters, digits and . _ ~ ! $ & ' ( ) * + , ; = : @ -, and everything else as it is sent: %E0%B8%84%E0%B9%89%E0%B8%99%E0%B8%AB%E0%B8%B2

  @route("/m/two words")
  @get
  space(): void; //! two words: a path has letters, digits and . _ ~ ! $ & ' ( ) * + , ; = : @ -, and everything else as it is sent: two%20words

  @route("/m/what#now")
  @get
  hash(): void; //! what#now: a path has letters, digits and . _ ~ ! $ & ' ( ) * + , ; = : @ -, and everything else as it is sent: what%23now

  @route("/m/:id")
  @get
  colon(): void; //! :id: a parameter is written as {id}

  @route("/m/{id}/of/{id}")
  @get
  idTwice(@path id: int32): void; //! the path has {id} twice, and a request gives it one value
}

@route("/answers")
interface Answers {
  @route("/a")
  @get
  unnamed(): Thing | Failure<404, "not_found">; //! give this failure a name, as in: model NotFound is Failure<404, "not_found">

  @route("/b")
  @get
  two(): Plain | Thing; //! it answers with one thing when it succeeds

  @route("/c")
  @get
  only(): NotFound; //! say what it answers when it succeeds: a model, a list, or void

  @route("/e")
  @get
  @page("../secret.html")
  elsewhere(): Plain; //! a page is a file in the folder pages, as in @page("pages/note.html")

  @route("/f")
  @get
  @page("pages/list.html")
  nameless(): Plain[]; //! what goes into a page is a model, so that its values have names
}


// Rows that stand in a file of data: nobody writes them, they are found by their ids, and no database has them.
@data("stock")
@index("item")
model Stock { //! @index belongs in a model with @table: the rows of @data are found in the order of their ids
  id: Id;
  item: string;
  @unique code: string; //! @unique belongs in a model with @table: the rows of @data are found in the order of their ids
}

@table("both_table")
@data("both_file")
model Both { //! rows stand either in a table or in a file of data, not in both
  id: Id;
}

// Who is calling.
@token("a month")
model Pass { //! "a month" is not how long a token lives, which looks like 30d, 12h, 15m or 90s
  thing: Thing.id;
  tags: string[]; //! a field of a token is one number, text, bool, enum, time or id
  raw: bytes; //! a field of a token is one number, text, bool, enum, time or id
  exp: utcDateTime; //! PASETO keeps the names iss, sub, aud, exp, nbf, iat, jti for itself: choose another one for exp
}
@token("1d")
model SecondPass { //! an app has one kind of token, and that is Pass
  x: int32;
}
@table("caller")
model Calling { //! caller cannot be the name of a table
  id: Id;
}
@table("operation")
model Operating { //! operation cannot be the name of a table
  id: Id;
}
@table("passwords")
model Secrets { //! passwords cannot be the name of a table
  id: Id;
}
model Keeps {
  token: Bearer<Pass>; //! a token is a whole answer, and nothing to keep: write Pass for what is in it
}

@route("/passes")
interface Passes {
  @route("/a")
  @useAuth(Bearer<Plain>) //! Plain is not what a token holds: put @token("30d") on the model that is
  @get
  other(): void;

  @route("/b")
  @useAuth(Bearer<Pass> | NoAuth) //! an operation that works with and without a login is planned, and not there yet
  @get
  sometimes(): void;

  @route("/c")
  @useAuth([Bearer<Pass>, BasicAuth]) //! a caller has one token: write Bearer<Session> alone | the framework cannot do BasicAuth: use Cookie<...> or Bearer<...> with the model that has @token, or NoAuth
  @get
  both(): void;

  @route("/d")
  @useAuth(NoAuth)
  @post
  wrong(): Bearer<Plain>; //! Plain is not what a token holds: put @token("30d") on the model that is

  @route("/e")
  @useAuth(NoAuth)
  @get
  @page("pages/pass.html")
  shown(): Bearer<Pass>; //! a token goes out alone, and not in a page

  @route("/f")
  @useAuth(Cookie<Pass, "login.html">) //! "login.html" is no page of this app, which looks like "/login.html"
  @get
  lost(): void;

  @route("/g")
  @useAuth(NoAuth)
  @post
  sends(): Cookie<Pass, "/login.html">; //! an answer sends nobody to /login.html: that page stands in the @useAuth of the operations that need a login

  @route("/h")
  @useAuth(NoCookie<Pass>) //! NoCookie is an answer, and does not say who may call
  @get
  leaves(): void;
}

@route("/stock")
interface Stocks {
  @post @creates(Stock) add(item: string, code: string): Stock; //! nobody writes the rows of Stock: they stand in data/stock.json
}

// Steps.
@step
@reads(Thing)
op look(id: Thing.id): Plain | NotFound;
@step
@creates(Plain)
op adds(): void; //! @creates(Plain): Plain has no @table
@step
@creates(Stock)
op stocks(): void; //! nobody writes the rows of Stock: they stand in data/stock.json
@step
@creates(Again)
op makes(): void;
@step
@updates(Again)
op changes(): void;
@step
op judges(@answer plain: Plain): void;
@step
@useAuth(Bearer<Pass>)
op knows(): void;

@step
@route("/addressed") //! a step cannot have @route: it is a part of the operations that name it
@get //! a step cannot have @get: it is a part of the operations that name it
@waits //! a step cannot have @waits: it is a part of the operations that name it
@page("pages/a.html") //! a step cannot have @page: it is a part of the operations that name it
@before(look) //! a step cannot have @before: it is a part of the operations that name it
@after(look) //! a step cannot have @after: it is a part of the operations that name it
op addressed(): Plain;
@step
op things(): Plain; //! the step things has the name of a table, and a handler could have both in its caps
@step
op now(): Plain; //! now cannot be the name of a step: a handler finds what it gives in caps.now
@step
op asks(
  @query id: Thing.id, //! a parameter of a step cannot have @query: it comes from the input of an operation, and that says it
  @minLength(1) name: string, //! a parameter of a step cannot have @minLength: it comes from the input of an operation, and that says it
  limit?: int32 = 5, //! a parameter of a step has no default: the operation says what is there when a client leaves it out
  @answer plain?: Plain, //! the answer is always there
): void;
@step
op gives(): Bearer<Pass>; //! a step gives no token to the client: return Pass itself
@step
op forgets(): NoCookie<Pass>; //! a step takes no cookie away: that is for the operation

@step
@every("5")
@creates(Again)
op renews(@answer plain: Plain, who: string, tags: int32): Thing | NotFound; //! "5" is not how old a token may get, which looks like 5m, 90s or 0s | @every looks up again who is calling, so it returns a Pass | a step with @every only looks, so it may read and nothing else | a step with @every runs before there is an answer | a step with @every gets its input from the token, and Pass has no who | a step with @every gets its input from the token, and Pass has another type for tags than int32 | a step with @every fails when somebody is logged out, so the status of Not_Found is 401 and not 404
@step
@every("5m")
op renewsToo(): Pass; //! an app looks up in one step who is calling, and that is renews

@route("/steps")
interface Steps {
  @step
  look(): void; //! two steps are called look

  @route("/a")
  @before(Caps.write, look) //! write is no step: put @step on it
  @after(look)
  @post
  again(id: Thing.id): void | NotFound; //! the step look runs twice here

  @route("/b")
  @before(look)
  @post
  lacks(): void | NotFound; //! the step look wants id: Refused.Thing.id, and this operation has no such input

  @route("/c")
  @before(look)
  @post
  differs(id: string): void; //! the step look wants id: Refused.Thing.id, and here it has another type | the step look can fail with Not_Found: say so in what the operation answers

  @route("/d")
  @useAuth(NoAuth)
  @after(knows)
  @post
  open(): void; //! the step knows looks at who is calling, and everybody may call this operation

  @route("/e")
  @before(makes)
  @after(changes)
  @get
  reads(): void; //! before the handler of a GET nothing may change, and the step makes may write | after the handler of a GET a step may read and add rows, and the step changes may do more

  @route("/f")
  @before(look)
  @waits
  @post
  waits(id: Thing.id): void | NotFound; //! @waits has to come before the first question to the database, and the step look asks it before the handler runs

  @route("/g")
  @before(judges)
  @post
  early(): Plain; //! the step judges wants the answer, and it runs before there is one

  @route("/h")
  @after(judges)
  @post
  other(): Thing; //! the step judges wants the answer as Refused.Plain, and that is not what it is here

  @route("/i")
  @post
  marked(
    @answer plain: Plain, //! @answer belongs on a parameter of a step
  ): void;

  @route("/j")
  @every("5m") //! @every belongs on a step, next to @step
  @before(renews)
  @useAuth(NoAuth)
  @post
  openAgain(): void; //! the step renews looks up who is calling, and everybody may call this operation

  @route("/k")
  @after(renews)
  @useAuth(Bearer<Pass>)
  @waits
  @post
  last(): void; //! the step renews looks up who is calling, so it runs before everything else | @waits has to come before the first question to the database, and the step renews may ask it before the handler runs
}

// Who takes over an operation gets the words that stand on it, and not those around it.
@before(look)
@after(knows)
@useAuth(Bearer<Pass>)
interface Guarded {
  @route("/guarded")
  @post
  first(id: Thing.id): void | NotFound;

  @route("/guarded")
  @put
  second(id: Thing.id): void | NotFound;
}
@route("/x")
interface Unguarded extends Guarded {} //! what Unguarded takes over from Guarded comes without the @before(look) that stands there: say it here too | what Unguarded takes over from Guarded comes without the @after(knows) that stands there: say it here too | what Unguarded takes over from Guarded has a @useAuth of its own there: say here who may call
@route("/y")
op unguarded is Guarded.first; //! what unguarded takes over from Guarded comes without the @before(look) that stands there: say it here too | what unguarded takes over from Guarded comes without the @after(knows) that stands there: say it here too | what unguarded takes over from Guarded has a @useAuth of its own there: say here who may call

@before(look)
@useAuth(NoAuth)
namespace Public {
  interface Doors {
    @route("/doors")
    @post
    door(id: Thing.id): void | NotFound;
  }
}
@route("/z")
interface Private extends Public.Doors {} //! what Private takes over from Public comes without the @before(look) that stands there: say it here too | what Private takes over from Public has a @useAuth of its own there: say here who may call

// Passwords, and how often somebody may try one.
scalar Secret extends Password; //! a Password is always a Password

@table("residents")
model Resident {
  id: Id;
  @unique password: Password; //! nobody looks for a row by the hash of its password
  @minLength(8) other?: Password; //! say how long a password is where it comes in: a hash has its own length
  before: Password[]; //! a field holds one Password, and no list of them
  email: string;
}

model ResidentSeen { //! a Password stays in its table, and ResidentSeen is none
  ...Resident;
}

model Keeper {
  resident: Resident;
}

@step
@reads(Resident)
op residentNow(): Resident; //! the hash of a password stays in its table, and Resident holds one

@route("/residents")
interface Residents {
  @route("/a")
  @post
  takes(@body resident: Resident): void; //! the hash of a password stays in its table, and Resident holds one

  @route("/b")
  @get
  shows(): Keeper[]; //! the hash of a password stays in its table, and Keeper[] holds one

  @route("/c")
  @post
  asks(password: Password): void; //! the hash of a password stays in its table, and this holds one

  @route("/d")
  @atMost(4, "1h", "email")
  @atMost(5, "1m", "email")
  @post
  twice(email: string): void; //! an operation has one @atMost

  @route("/e")
  @atMost(0, "a minute", "name")
  @post
  odd(email: string): void; //! @atMost lets somebody ask at least once and at most a million times, and not 0 | "a minute" is no time for @atMost, which looks like 1m, 90s, 1h or 1d | @atMost counts requests with the same name, and this operation has no such input

  @route("/f")
  @atMost(5, "1m", "email")
  @post
  missing(email?: string): void; //! @atMost counts requests with the same email, and that may be missing

  @route("/g")
  @atMost(5, "1m", "emails")
  @post
  many(emails: string[]): void; //! @atMost counts requests with the same emails, and that holds more than one value
}

@step
@atMost(5, "1m", "email") //! a step cannot have @atMost: it is a part of the operations that name it
op limited(email: string): void;

// Messages.
model Wrong {
  error: string;
}

@route("/messages")
interface Messages {
  @route("/a")
  @messages
  @post //! the address of an operation with @messages is a WebSocket, and that has no verb: leave out @post
  verb(text: string): void;

  @route("/b")
  @messages
  @page("pages/pass.html")
  shown(): Plain; //! a message has an answer, and no page

  @route("/c")
  @messages
  @waits
  waits(text: string): void; //! an operation with @messages cannot have @waits

  @route("/d")
  @useAuth(NoAuth)
  @messages
  enters(name: string): Bearer<Pass>; //! a message has an answer, and that cannot be a token: somebody logs in with a request

  @route("/e")
  @messages
  fails(text: string): Wrong; //! by the field error a client knows that a message has failed, and Wrong has one too

  @route("/f/{id}")
  @messages
  taken(@path id: int64, text: string): void; //! a WebSocket begins with a GET, and reads answers that at this address

  @route("/f/{name}")
  @get
  reads(@path name: string): void;
}

@step
@messages //! a step cannot have @messages: it is a part of the operations that name it
op talks(): void;

// Telling others.
model Told {
  id: int64;
  text: string;
}
model ToldToo {
  id: string;
}
model Unheard {
  text: string;
}
model Listener {
  wants: Live<Plain, Told>; //! a Live is a whole answer, and nothing to keep
}
model Things {
  text: string;
}
model Pictured {
  photo: File;
}

@step
@tells(Told)
op tellsAll(): void;

@step
@get //! a step cannot have @get: it is a part of the operations that name it
op lives(): Live<Plain, Told>; //! a step has no address, so nobody can go on listening to it

@route("/live")
interface Listening {
  @route("/a/{id}")
  @get
  hears(@path id: int64): Live<Plain, Told>;

  @route("/b/{id}")
  @get
  again(@path id: int64): Live<Plain, Told>; //! Told is heard at another address already: give this one a model of its own

  @route("/c/{id}/{name}")
  @get
  misfits(@path id: int64, @path name: string): Live<Plain, ToldToo>; //! who hears a Told_Too stands in the path, and its field id has another type than there | who hears a Told_Too stands in the path, and it has no field name

  @route("/d")
  @post
  posts(text: string): Live<Plain, Heard1>; //! somebody goes on listening after a GET, and this is a POST

  @route("/e")
  @get
  @page("pages/live.html")
  shows(): Live<Plain, Heard2>; //! somebody goes on listening to JSON, and not to a page

  @route("/f")
  @get
  @waits
  waits(): Live<Plain, Heard3>; //! an operation that somebody goes on listening to cannot have @waits

  @route("/g")
  @messages
  talks(text: string): Live<Plain, Heard4>; //! every message has an answer of its own, so nothing comes behind one: leave out the Live, or @messages

  @route("/h")
  @get
  bare(): Live<Plain, { text: string }>; //! what comes behind the first message is a model of the service, and { text: string } is none

  @route("/m")
  @get
  raw(): Live<bytes, Heard5>; //! the first message is a text, so it cannot be bytes

  @route("/i")
  @post
  @tells(Unheard)
  whispers(): void; //! nobody can hear Unheard: no operation answers with a Live that has it

  @route("/j")
  @get
  @tells(Told)
  @after(tellsAll)
  gets(): void; //! any page can send a GET, so nothing is told at one | any page can send a GET, so nothing is told at one, and the step tellsAll tells something

  @route("/k")
  @post
  @tells(Things)
  collides(): void; //! a handler tells Things with caps.things, and that is something else already: give the model another name

  @route("/l")
  @get
  things(): Live<Plain, Things>;

  @route("/n")
  @get
  sees(): Live<Plain, Pictured>;

  @route("/n")
  @post
  @tells(Pictured)
  pictures(): void; //! Pictured is told as a message, which has no place for a File: take bytes
}
model Heard1 { text: string; }
model Heard2 { text: string; }
model Heard3 { text: string; }
model Heard4 { text: string; }
model Heard5 { text: string; }

@route("/headers")
interface Headers {
  @route("/a")
  @get
  theirs(
    @header cookie: string, //! the header cookie has the token of the caller in it, and a handler never sees one
    @header authorization: string, //! the header authorization has the token of the caller in it, and a handler never sees one
    @header host: string, //! the header host says whatever a client likes, and a link that is made of it leads to another site
    @header contentLength: int64, //! the header content-length is about the connection, and not for an app
    @header("Sec-WebSocket-Key") key: string, //! the header sec-websocket-key is about the connection, and not for an app
    @header tags: string[], //! a header is one number, text, bool, enum or time
    @header data: bytes, //! a header is one number, text, bool, enum or time
    @header("a b") spaced: string, //! a b cannot be the name of a header: use letters, digits and -
    @header password: Password, //! the hash of a password stays in its table, and this holds one
  ): void;

  @route("/b")
  @post
  typed(@header contentType: "text/csv", @body text: string): void; //! the header content-type is for the framework, which reads the body

  @route("/c")
  @get
  twice(@header("X-Same") a: string, @header("x-same") b: string): void; //! two parts of the input are called b

  @route("/d")
  @before(readsKey, readsKeyAgain)
  @get
  differently(@query key: string): void; //! the step readsKeyAgain reads the header x-key as key, and that is the name of something else here

  @route("/e")
  @before(readsKey)
  @get
  limited(@header @maxLength(10) apiKey: string): void; //! the step readsKey reads the header api-key with another default or other limits

  @route("/f")
  @before(readsKey)
  @get
  elsewhere(@query("api-key") other: string): void; //! the step readsKey reads the header api-key, and here other comes from somewhere else
}
@step op readsKey(@header apiKey: string): void;
@step op readsKeyAgain(@header("X-Key") key: string): void;
@step op saysMore(): { @header etag: string; @body plain: Plain }; //! a step answers no client, so it has no status and no headers

model Seen {
  @header etag: string;
  @body plain: Plain;
}
model KeepsSeen {
  seen: Seen; //! Seen has a status or headers, so it is a whole answer, and nothing to keep
}
model BadParts {
  @statusCode _: 404; //! an answer succeeds with 200 to 299, or with 301, 302, 303, 307 or 308, and not with 404
  @header vary: "Origin"; //! the framework writes the header vary itself
  @header("Access-Control-Allow-Origin") site: "*"; //! the framework writes the header access-control-allow-origin itself
  @header etag: int32; //! an ETag is a text in quotes
  @header lastModified: string; //! the header last-modified is a utcDateTime
  @header list: string[]; //! a header is one number, text, bool, enum or time
  @header thai: "ไข่"; //! "ไข่" cannot stand in a header
  @header sometimes?: "x"; //! the header sometimes is always the same, so it is always there
  @maxLength(5) @header short: string; //! the framework cannot do @maxLength
  @body plain: Plain;
}
model TwoStatuses { //! two parts of the answer are called name2
  @statusCode _: 200 | 201; //! an answer has one status, which stands in the contract
  @header name: string;
  name2: Plain;
  @header("name2") third: string;
}

@route("/said")
interface Said {
  @route("/a") @get bad(): BadParts;
  @route("/b") @get either(): TwoStatuses;
  @route("/c") @get nowhere(): { @statusCode _: 303 }; //! a 303 sends the client somewhere else, so it needs a @header location
  @route("/d") @get full(): { @statusCode _: 204; @body plain: Plain }; //! an answer with a 204 has no body
  @route("/e") @get redirected(): { @statusCode _: 301; @header location: string; @body plain: Plain }; //! an answer with a 301 has no body
  @route("/f") @get known(): { @statusCode _: 304 }; //! the framework answers with a 304 itself, when an answer has an etag or lastModified and the client has it already
  @route("/g") @get part(): { @statusCode _: 206; @body data: bytes }; //! the framework answers with a 206 itself, when a client asks for a part of a file
  @route("/h") @get html(): { @header contentType: "text/html"; @body text: string }; //! HTML comes out of a page, where every value is escaped: @page("pages/note.html")
  @route("/i") @get nonsense(): { @header contentType: "csv"; @body text: string }; //! "csv" is no type of a body, which looks like "text/csv"
  @route("/j") @get any(): { @header contentType: string; @body text: string }; //! say in the contract of what type it is, as in @header contentType: "text/csv"
  @route("/k") @get json(): { @header contentType: "text/csv"; @body plain: Plain }; //! the framework writes this body as JSON: only a string or bytes can be text/csv
  @route("/l") @page("pages/a.html") @get page(): { @header contentType: "text/csv"; @body plain: Plain }; //! a page is always text/html
  @route("/m") @messages message(text: string): { @statusCode _: 201; @body plain: Plain }; //! a message has an answer, and that has no status and no headers
  @route("/n") @get live(): Live<{ @header etag: string; @body plain: Plain }, Heard6>; //! what somebody goes on listening to has no status and no headers of its own | header property will be ignored as it is inside of a @body property. Use @bodyRoot instead if wanting to mix.
  @route("/o") @get shared(): { @header cacheControl: "public, max-age=5"; @body plain: Plain };
  @route("/p") @useAuth(Bearer<Pass>) @get own(): { @header cacheControl: "max-age=5"; @body plain: Plain }; //! who is logged in gets an answer of their own, so its Cache-Control says private or no-store, and not "max-age=5"
  @route("/q") @get hash(): { @header etag: string; @body password: Password }; //! the hash of a password stays in its table, and this holds one
  @route("/r") @post gone(): NoCookie<Pass> & SeeOther; //! NoCookie goes out alone, with no status, headers or body next to it. A page can send its browser on after that
  @route("/s") @post left(): { ...NoCookie<Pass>; ...SeeOther }; //! NoCookie goes out alone, with no status, headers or body next to it. A page can send its browser on after that
  @route("/t") @get listens(): Live<Plain, Heard6> & { @header etag: string }; //! what somebody goes on listening to has no status and no headers of its own
  @route("/u") @get photo(): File & { @header etag: string }; //! a File goes out with a status or headers as the @body next to them, as in { @header etag: string; @body file: File }
  @route("/v") @get photoToo(): { @header etag: string; ...File }; //! a File goes out with a status or headers as the @body next to them, as in { @header etag: string; @body file: File }
  @route("/w") @get child(): SeenChild;
  @route("/x") @get constant(): { @header etag: "v1"; @body plain: Plain }; //! an ETag is a text in quotes
  @route("/y") @get doubled(): { @header("X-A") one: "1"; @header("X-A") two: string; @body plain: Plain }; //! the answer has the header x-a twice
  @route("/z") @get away(): { @statusCode _: 303; @header location?: string }; //! a 303 sends the client somewhere else, so its location is always there
  @route("/aa") @useAuth(Bearer<Pass>) @get spaced(): { @header cacheControl: "private max-age=5"; @body plain: Plain }; //! who is logged in gets an answer of their own, so its Cache-Control says private or no-store, and not "private max-age=5"
  @route("/ab") @post rooted(@bodyRoot thing: Rooted): void; //! the framework cannot do @bodyRoot in a request: write @body, and next to it what comes in a header or the query
}
model Heard6 { text: string; }

scalar Label extends string;
model PathsSendRequest { text: string; } // the name that the input of Paths.send has
@route("/paths")
interface Paths {
  @route("/fine/a-b.c_d~e/items:all,(x)") @get fine(): void;
  @route("/send") @post send(text: string): PathsSendRequest; //! Paths_Send_Request is already the name of something else in the generated file
  @route("/number") @get number(): { @header contentType: "application/json"; @body count: int32 }; //! the framework writes this body as text/plain: only a string or bytes can be application/json
  @route("/label") @get label(): { @header contentType: "application/json"; @body label: Label }; //! the framework writes this body as text/plain: only a string or bytes can be application/json
  @route("/text") @get text(): { @header contentType: "application/json"; @body text: string }; //! nobody looks whether a text or bytes are JSON: answer with a model, a list or unknown
  @route("/lines") @get lines(): { @header contentType: "application/json"; @body lines: Stream<string> }; //! a stream is no JSON as a whole: leave out its type, and rows go out as application/jsonl
}
model SeenChild extends Seen { @header("X-Child") child: string; } //! the framework has no inheritance: write `...Seen` to take over its parts
model Rooted { @header("X-A") a: string; title: string; }

model Inner { text: string; }
model WithFile { photo: File; }

@route("/forms")
interface Forms {
  @form
  @post
  @route("/a")
  all(
    data: bytes, //! a form has no bytes: take a File
    inner: Inner, //! a form has no models inside: each field is one value, a File, or a list of these
    list: Inner[], //! a form has no models inside: each field is one value, a File, or a list of these
    lists: string[][], //! a form has no models inside: each field is one value, a File, or a list of these
    any: unknown, //! a form has no models inside: each field is one value, a File, or a list of these
    png: File<"image/png">, //! the framework takes any File: look at its content_type in the handler
    text: File<string, string>, //! the framework takes any File: look at its content_type in the handler
    isNew: boolean, //! a box that is not ticked does not come at all, so say what it is then: isNew?: boolean = false
    isOld?: boolean = true, //! a box that is not ticked does not come at all, and then isOld would be true: its default is false
    choices: boolean[],
    files: File[],
  ): void;

  @form @post @route("/b") one(@body text: string): void; //! a form has fields with names, so the body cannot be one value
  @form @post @route("/c") whole(@body inner: Outer): void;
  @form @get @route("/d") asked(@query text: string): void; //! a GET has no body, and what a form sends with it comes in the query: leave out @form
  @form @delete @route("/e") dropped(@query text: string): void; //! a DELETE has no body, and what a form sends with it comes in the query: leave out @form
  @form @messages @route("/f") said(text: string): void; //! a message is no form, because a script sends it: leave out @form
  @post @route("/g") json(photo: File): void; //! a File comes in a form or is the whole body: put @form on the operation, or write @body photo: File
  @post @route("/h") inside(@body with: WithFile): void; //! a File comes in a form or is the whole body: put @form on the operation, or take bytes
  @get @route("/j") deep(): WithFile; //! a File is a whole answer: for a part of one take bytes
  @get @route("/k") typed(): { @header contentType: "image/png"; @body photo: File }; //! a File says itself of what type it is, and what it is called | HTTP File body is serialized as a structured model in 'image/png' instead of being treated as the contents of a file because an explicit Content-Type header is defined. Override the `contentType` property of the file model to declare the internal media type of the file's contents, or suppress this warning if you intend to serialize the File as a model.
  @get @route("/l") named(): { @header contentDisposition: "attachment"; @body photo: File }; //! a File says itself of what type it is, and what it is called
  @get @route("/m") live(): Live<File, Heard7>; //! the first message is a text, so it cannot be a File
  @messages @route("/n") message(@body photo: File): bytes; //! a message says no type, so it is no File: take bytes
  @messages @route("/o") answer(text: string): File; //! the answer to a message says no type, so it is no File: answer with bytes
  @get @page("pages/a.html") @route("/p") page(): File; //! what goes into a page is a model, so that its values have names
  @get @route("/q") part(): { @header etag: string; photo: File }; //! a File is a whole answer: for a part of one take bytes
  @get @route("/r") wholePart(): { @header etag: string; @body with: WithFile }; //! a File is a whole answer: for a part of one take bytes
  @put @route("/s") maybe(@body photo?: File): void; //! a body is always there
}
model Heard7 { text: string; }
@table("albums") model Album {
  id: Id;
  photo: File; //! a table keeps no File: give it a field with bytes for the contents, and one each for the type and the name
}
model Outer {
  inner: Inner; //! a form has no models inside: each field is one value, a File, or a list of these
}

model Counted { count: int64; }
model WithStream { rows: Stream<Inner>; } //! a Stream is a whole body or a whole answer, and nothing to keep: write it behind @body, or as what the operation answers
model WithPassword { password: Password; } //! a Password stays in its table, and WithPassword is none

@route("/streams")
interface Streams {
  @post @route("/a") unlimited(@body lines: Stream<Inner>): Counted; //! a body that comes piece by piece needs a limit, so say how much it may be: @maxSize("1GB")
  @post @maxSize("1 GB") @route("/b") size(@body lines: Stream<Inner>): Counted; //! "1 GB" is no size, which looks like 4KB, 20MB or 1GB
  @post @maxSize("0KB") @route("/c") nothing(text: string): void; //! "0KB" is no size, which looks like 4KB, 20MB or 1GB
  @post @maxSize("11MB") @route("/d") atOnce(text: string): void; //! a body that is read at once has 10 MB at most, and not 11MB: take a Stream for more
  @get @maxSize("4KB") @route("/e") asked(@query text: string): void; //! a GET has no body, so it has no @maxSize
  @messages @maxSize("4KB") @route("/f") said(text: string): void; //! a message has 1 MB at most, and no @maxSize
  @post @maxSize("1GB") @route("/g") both(@body lines: Stream<Inner>): Stream<Inner>; //! a request has a stream in or one out, and not both
  @form @post @maxSize("1GB") @route("/h") form(@body lines: Stream<Inner>): Counted; //! a form has fields with names, so the body cannot be one value | a form has fields, and a stream is all of the body: leave out the Stream, or @form
  @page("pages/a.html") @post @maxSize("1GB") @route("/i") page(@body lines: Stream<Inner>): Counted; //! a page is made of all that goes into it, so it does not go with a body that comes piece by piece
  @messages @route("/j") message(@body lines: Stream<Inner>): Counted; //! a body that comes piece by piece needs a limit, so say how much it may be: @maxSize("1GB") | a message is there at once, and so is its answer: leave out the Stream, or @messages
  @messages @route("/k") answer(text: string): Stream<Inner>; //! a message is there at once, and so is its answer: leave out the Stream, or @messages
  @get @route("/l") live(): Live<Stream<Inner>, Heard8>; //! somebody goes on listening after an answer that is there at once, so a Live does not go with an answer that goes out piece by piece
  @post @maxSize("1GB") @route("/m") token(@body lines: Stream<Inner>): Bearer<Pass>; //! a token does not go with a body that comes piece by piece
  @post @route("/n") written(text: string): Stream<Inner>; //! an answer goes out piece by piece only for a GET, which changes nothing, and this is a POST
  @get @page("pages/a.html") @route("/o") rows(): Stream<Inner>; //! what goes into a page is a model, so that its values have names | a page is made of all that goes into it, so it does not go with an answer that goes out piece by piece
  @get @route("/p") other(): { @statusCode _: 203; @body lines: Stream<Inner> }; //! an answer that goes out piece by piece has the status 200, and not 203
  @get @route("/q") tagged(): { @header etag: string; @body lines: Stream<Inner> }; //! an answer that goes out piece by piece has gone before the handler knows all of it, so it has no header like etag: only those that are always the same
  @get @route("/r") always(): { @header etag: "\"a\""; @body lines: Stream<Inner> }; //! an answer that goes out piece by piece has gone before the handler knows all of it, so it has no header like etag: only those that are always the same
  @get @route("/s") json(): { @header contentType: "text/csv"; @body lines: Stream<Inner> }; //! each row of this stream is a line of JSON, so its type is application/jsonl, and not text/csv
  @get @route("/t") csv(): { @header contentType: "text/csv"; @header contentDisposition: "attachment; filename=\"a.csv\""; @body lines: Stream<string> };
  @get @route("/u") streams(): Stream<Stream<Inner>>; //! a Stream is a whole body or a whole answer, and nothing to keep: write it behind @body, or as what the operation answers
  @get @route("/v") files(): Stream<File>; //! a File is a whole answer: for a part of one take bytes
  @get @route("/w") hashes(): Stream<Password>; //! the hash of a password stays in its table, and Stream<Password> holds one
  @post @maxSize("1GB") @route("/x") maybe(@body lines?: Stream<Inner>): Counted; //! a body is always there
  @get @route("/y") body(@body lines: Stream<Inner>): Counted; //! a GET has no body: use @query | a body that comes piece by piece needs a limit, so say how much it may be: @maxSize("1GB")
  @post @maxSize("1GB") @route("/z") count(@body @minItems(1) lines: Stream<Inner>): Counted; //! how much of a stream may come is a number of bytes: @maxSize on the operation
  @post @maxSize("1MB") @route("/a2") field(lines: Stream<Inner>): Counted; //! a Stream is a whole body or a whole answer, and nothing to keep: write it behind @body, or as what the operation answers
}
model Heard8 { text: string; }
@table("sent") model SentRow { id: Id; } //! sent cannot be the name of a table

model FieldOfModel { @headers all: Header[]; } //! @headers belongs on a parameter of an operation
@step op readsAll(@headers all: Header[]): void; //! a parameter of a step cannot have @headers: it comes from the input of an operation, and that says it

@route("/headers-as-a-list")
interface AsList {
  @get @route("/a") texts(@headers all: string[]): void; //! all headers of a request are a list that is always there: @headers all: Header[]
  @get @route("/b") one(@headers all: Header): void; //! all headers of a request are a list that is always there: @headers all: Header[]
  @get @route("/c") maybe(@headers all?: Header[]): void; //! all headers of a request are a list that is always there: @headers all: Header[]
  @get @route("/d") twice(@headers all: Header[], @headers again: Header[]): void; //! another parameter has all headers already
  @messages @route("/e") message(@headers all: Header[], text: string): void; //! a message has no headers of its own, so it does not go with @headers
  @get @route("/f") live(@headers all: Header[]): Live<Inner, Heard9>; //! whoever goes on listening is looked at again when their request is long over: take the headers that you need by their names, and not @headers
  @post @route("/g") list(all: Header[]): void; //! the framework cannot hold Header, which is not declared in the service
  @get @route("/h") back(): Header[]; //! the framework cannot hold Header, which is not declared in the service
}
model Heard9 { text: string; }
