import "@typespec/http";
import "../src/index.js";

using TypeSpec.Reflection;

/** The words a contract may use besides those of TypeSpec and its HTTP library. */
namespace Runik;

/** The id of a row. The framework hands them out, counting from 1 for each table. */
scalar Id extends int64;

/**
 * The hash of a password, for a field of a table. No operation takes one or answers with one. A handler makes it with
 * `runik.hash`, and `runik.fits` says whether a text is the password.
 */
scalar Password extends string;

// One way an operation can fail. Give it a name of its own, and the same name in lower case as the code:
//
//   model NotFound is Failure<404, "not_found">;
//
// This is not a doc comment, because every failure would inherit it.
@error
model Failure<Status extends int32, Code extends string> {
  @TypeSpec.Http.statusCode _: Status;

  /** What went wrong, for programs. */
  error: Code;

  /** What went wrong, for people. */
  message: string;
}

/** An answer that sends a browser to another page of the app, such as back to the list after a form. */
model SeeOther {
  @TypeSpec.Http.statusCode _: 303;

  /** Where the browser goes on: a path of the app, as in `/notes/5`. */
  @TypeSpec.Http.header location: string;
}

/**
 * The database that keeps the rows of this app: the name of its adapter, a folder below `runik`, as in
 * `@database("postgres")`. An app without tables has none.
 */
extern dec database(target: Namespace, name: valueof string);

/**
 * Rows of this model are stored in the table with this name. It needs a field `id: Id`, and everything
 * else that holds such an id says whose it is, as in `after?: Note.id`.
 */
extern dec table(target: Model, name: valueof string);

/**
 * Rows of this model stand in data/<name>.json of the app: a JSON list of rows in the order of their ids. Nobody
 * writes them, and no database has them: an operation reads them with `@reads`, as it reads a table.
 */
extern dec data(target: Model, name: valueof string);

/**
 * Rows are looked for by this field, so the database keeps them sorted by it. On a model it names the
 * fields that rows are looked for by together, in their order: `@index("customer", "placed")`.
 */
extern dec index(target: ModelProperty | Model, ...fields: valueof string[]);

/** The operation may read rows of these tables. */
extern dec reads(target: Operation, ...tables: Model[]);

/** The operation may add rows to these tables. */
extern dec creates(target: Operation, ...tables: Model[]);

/** The operation may replace rows of these tables. */
extern dec updates(target: Operation, ...tables: Model[]);

/** The operation may remove rows from these tables. */
extern dec deletes(target: Operation, ...tables: Model[]);

/**
 * What the app knows of whoever calls, and for how long that is good: `@token("30d")`. It travels sealed, as a
 * PASETO, and a handler finds it in `caps.caller`. Each field is one number, text, bool, enum, time or id. The
 * namespace of the service then says who may call, as in `@useAuth(Bearer<Session>)`, and an operation that is open
 * to everybody says `@useAuth(NoAuth)`.
 */
extern dec token(target: Model, life: valueof string);

/** The token of the caller comes in the header Authorization. As an answer it is a new token, as a text. */
@holds(Caller)
model Bearer<Caller extends {}> is TypeSpec.Http.BearerAuth;

/**
 * The token of the caller comes in a cookie, which a browser keeps and no script can read. As an answer it is a new
 * one. `LoginPage` is where a browser that asks for a page without a login is sent to: `Cookie<Session, "/login.html">`.
 * Everybody has to be able to see that page.
 */
@holds(Caller)
model Cookie<Caller extends {}, LoginPage extends string = "">
  is TypeSpec.Http.ApiKeyAuth<TypeSpec.Http.ApiKeyLocation.cookie, "__Host-session">;

/** An answer that takes the cookie of the caller away. The handler returns nothing. */
@holds(Caller)
model NoCookie<Caller extends {}> {}

/** What is in a token that travels like this. Only for the models above. */
extern dec holds(target: Model, caller: Model);

/**
 * An operation without an address, that runs before or after the operations that name it, as a part of their turn. It
 * has rights and failures of its own, and a handler like any other. Its parameters come from the input of the
 * operation, by name and type. What it returns is in the caps of the handler, in a field with its name.
 */
extern dec step(target: Operation);

/**
 * This step looks up again who is calling, when the token of the caller is older than this: `@every("5m")`. It runs
 * before everything else. Its parameters are fields of the token, and what it returns is the caller from then on. Its
 * failures have the status 401, and no operation names them. It may only read. An operation that has to be sure says
 * `@before` with this step, and then it runs every time. For all operations that is `@every("0s")`.
 */
extern dec every(target: Operation, age: valueof string);

/**
 * These steps run before the handler, in this order: `@before(member)`. Each can end the request with a failure, which
 * the operation has to name. On an interface or a namespace this holds for all of its operations: first come the steps
 * of the namespace, then those of the interface, then those of the operation.
 */
extern dec before(target: Operation | Interface | Namespace, ...steps: Operation[]);

/**
 * These steps run in this order when the handler has succeeded, and before anything is saved: when one of them fails,
 * nothing is. First come those of the operation, then those of the interface, then those of the namespace.
 */
extern dec after(target: Operation | Interface | Namespace, ...steps: Operation[]);

/** On a parameter of a step that runs after the handler: it is what the operation answers. */
extern dec answer(target: ModelProperty);

/** One header of a request, for `@headers`. Its name is in small letters. */
model Header {
  name: string;
  value: string;
}

/**
 * On a parameter of an operation: it is a list of all headers of the request, `fields(@headers fields: Header[]): string`. They
 * come in the order of their names, and one that came twice is there twice. Those with a login are left out: Authorization,
 * Cookie and Proxy-Authorization. No cache keeps the answer for anybody else, because it says `Vary: *`. For one header with a name
 * there is `@header`.
 */
extern dec headers(target: ModelProperty);

/** The handler may make and check the hash of a password: `runik.hash` and `runik.fits`. */
extern dec hashes(target: Operation);

/**
 * At most so many requests in this time with the same value in this field of the input: `@atMost(10, "1m", "email")`.
 * One more is answered with a 429, which says when to come back. Texts that differ only in the case of a to z count as
 * one, and each server counts for itself.
 */
extern dec atMost(target: Operation, times: valueof int32, window: valueof string, field: valueof string);

/** Whose row this is. Not supported yet. */
extern dec owner(target: ModelProperty);

/**
 * No two rows have the same value here. The database sees to that, and the framework answers with the
 * failure when an operation would break it: no handler has to look. Without a failure no operation is
 * meant to run into it.
 */
extern dec unique(target: ModelProperty, failure?: Model);

/**
 * The answer goes into this page of HTML, a file in the folder `pages` next to the contract, written in Mustache:
 * `@page("pages/note.html")`. Every value is escaped. A page with a name that the answer does not have keeps the
 * app from opening.
 */
extern dec page(target: Operation, file: valueof string);

/**
 * The operation may let time pass, with `runik.wait(&caps.wait, 250 * runik.MILLISECOND)`: at most a minute, and
 * before it asks the database. Nobody waits on a thread meanwhile.
 */
extern dec waits(target: Operation);

/**
 * The operation also takes what a `<form>` of HTML sends, as `application/x-www-form-urlencoded` or as
 * `multipart/form-data`, and JSON as before. Each field is one value, a `File`, or a list of these. To the handler it is
 * the same, however it came.
 */
extern dec form(target: Operation);

/**
 * A body that comes piece by piece, or an answer that goes out like that: `addAll(@body notes: Stream<NewNote>): Added` and
 * `all(): Stream<Note>`. Each piece is a turn of the operation with a transaction of its own, so the memory stays the same
 * however long the whole is. A `Stream<string>` has a text in each line, and a `Stream<bytes>` is bytes as they are. Of anything
 * else each line is one, as JSON.
 *
 * When it comes in, the handler gets one piece after the other, and what it has returned for those before in `caps.so_far`. At
 * the end it runs once more with nothing, and what it returns then is the answer. Such an operation has a `@maxSize`.
 *
 * When it goes out, which is for a GET, the handler runs until it returns nothing. In `caps.sent` it finds the last row that went
 * out, how many there were, and how many have room in the next piece.
 */
model Stream<T> is Array<T>;

/**
 * How much the body may have: `@maxSize("1GB")`, or a number of KB or MB. More gets a 413. A `Stream` in needs one. A body that
 * is read at once has 10 MB without it, and with it less: `@maxSize("4KB")`.
 */
extern dec maxSize(target: Operation, size: valueof string);

/**
 * An answer for whoever wants to go on listening: `live(@path team: int64): Live<Note[], NoteMade>`. The request can ask
 * for a WebSocket. Then `First` is the first message, and every `Then` that an operation tells comes behind it. A request
 * that does not ask for one is an ordinary GET, and gets `First`.
 *
 * The parameters in the path are fields of `Then`, by name and type, and they say who hears it: `{ team: 7, ... }` goes to
 * everybody at `/teams/7/notes/live`. Each model is heard at one address.
 */
@hears(Then)
model Live<First, Then extends {}> {
  @TypeSpec.Http.body _: First;
}

/** What comes behind the first message. Only for the model above. */
extern dec hears(target: Model, then: Model);

/**
 * The handler may tell this, with `runik.tell`. It goes out once everything is saved, to whoever listens at the address
 * that has it in its `Live`. Nobody hears of an operation that failed.
 */
extern dec tells(target: Operation, ...models: Model[]);

/**
 * The address is a WebSocket, and every message is a turn of this operation. What stands in the path and in the query
 * comes once, with the request for it, and everything else with each message, as it would in a body. The answers come in
 * the order of the messages, and by its field `error` a client knows that a message has failed.
 */
extern dec messages(target: Operation);

/** What to ask another service, or a job of our own, once the operation has succeeded. Not supported yet. */
extern dec calls(target: Operation, ...operations: Operation[]);
