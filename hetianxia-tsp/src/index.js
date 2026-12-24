import { createTypeSpecLibrary, emitFile, paramMessage, resolvePath } from "@typespec/compiler";
import { readContract } from "./read.js";
import { writeDatabase, writeOdin } from "./odin.js";
import { writeOpenApi } from "./openapi.js";

export const $lib = createTypeSpecLibrary({
  name: "hetianxia-tsp",
  diagnostics: {
    // The framework could not keep this promise, so it must not be made.
    unsupported: { severity: "error", messages: { default: paramMessage`${"message"}` } },
    // Two parts of the contract cannot both be true.
    contradiction: { severity: "error", messages: { default: paramMessage`${"message"}` } },
  },
  state: {
    tables: { description: "model to the name of its table" },
    rights: { description: "operation to what it may do with tables" },
    database: { description: "namespace to the name of its adapter" },
    indexes: { description: "model or property to the lists of fields that rows are looked for by" },
    uniques: { description: "property to the failure when its value is taken" },
  },
  emitter: {
    options: {
      type: "object",
      additionalProperties: false,
      properties: {
        hetianxia: { type: "string", nullable: true, description: "where the generated file finds the framework, ../hetianxia by default" },
      },
      required: [],
    },
  },
});

const grant = (right) => (context, operation, ...models) => {
  const rights = context.program.stateMap($lib.stateKeys.rights);
  rights.set(operation, [...(rights.get(operation) ?? []), ...models.map((model) => ({ right, model }))]);
};

export const $decorators = {
  Hetianxia: {
    table: (context, model, name) => context.program.stateMap($lib.stateKeys.tables).set(model, name),
    reads: grant("Read"),
    creates: grant("Create"),
    updates: grant("Update"),
    deletes: grant("Delete"),
    database: (context, namespace, name) => context.program.stateMap($lib.stateKeys.database).set(namespace, name),
    index: (context, target, ...fields) => {
      const indexes = context.program.stateMap($lib.stateKeys.indexes);
      indexes.set(target, [...(indexes.get(target) ?? []), fields]);
    },
    unique: (context, property, failure) => context.program.stateMap($lib.stateKeys.uniques).set(property, failure ?? null),
    // Known, so that a contract can be written ahead of the framework. The emitter refuses them.
    owner: () => {},
    calls: () => {},
  },
};

export async function $onEmit({ program, emitterOutputDir, options }) {
  const contract = readContract(program, $lib);
  if (!contract || program.hasError()) return;
  const openApi = await writeOpenApi(program, contract);
  if (program.hasError() || program.compilerOptions.noEmit) return;
  const hetianxia = options.hetianxia ?? "../hetianxia";
  await emitFile(program, { path: resolvePath(emitterOutputDir, "contract.gen.odin"), content: writeOdin(contract, hetianxia) });
  // The one line that picks the database is in a file of its own, which the sandbox is built without.
  if (contract.database !== undefined) {
    await emitFile(program, { path: resolvePath(emitterOutputDir, "database.gen.odin"), content: writeDatabase(contract, hetianxia) });
  }
  await emitFile(program, { path: resolvePath(emitterOutputDir, "openapi.json"), content: openApi });
}
