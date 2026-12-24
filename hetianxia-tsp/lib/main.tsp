import "@typespec/http";
import "../src/index.js";

using TypeSpec.Reflection;

/** The words a contract may use besides those of TypeSpec and its HTTP library. */
namespace Hetianxia;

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
 * Rows of this model are stored in the table with this name. It needs a field `id: Id`, and everything
 * else that holds such an id says whose it is, as in `after?: Note.id`.
 */
extern dec table(target: Model, name: valueof string);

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

/** No two rows may have the same value here. Not supported yet. */
extern dec unique(target: ModelProperty, failure: Model);

/** What to ask another service, or a job of our own, once the operation has succeeded. Not supported yet. */
extern dec calls(target: Operation, ...operations: Operation[]);
