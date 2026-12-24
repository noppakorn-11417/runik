import "@typespec/http";
import "../src/index.js";

using TypeSpec.Reflection;

/** The words a contract may use besides those of TypeSpec and its HTTP library. */
namespace Runik;

/** The id of a row. The framework hands them out, counting from 1 for each table. */
scalar Id extends int64;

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

/** What to ask another service, or a job of our own, once the operation has succeeded. Not supported yet. */
extern dec calls(target: Operation, ...operations: Operation[]);
