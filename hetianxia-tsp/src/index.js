import { createTypeSpecLibrary, emitFile, paramMessage, resolvePath } from "@typespec/compiler";
import { readContract } from "./read.js";
import { writeOdin } from "./odin.js";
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
    // Known, so that a contract can be written ahead of the framework. The emitter refuses them.
    owner: () => {},
    unique: () => {},
    calls: () => {},
  },
};

export async function $onEmit({ program, emitterOutputDir, options }) {
  const contract = readContract(program, $lib);
  if (!contract || program.hasError()) return;
  const openApi = await writeOpenApi(program, contract);
  if (program.hasError() || program.compilerOptions.noEmit) return;
  await emitFile(program, { path: resolvePath(emitterOutputDir, "contract.gen.odin"), content: writeOdin(contract, options.hetianxia ?? "../hetianxia") });
  await emitFile(program, { path: resolvePath(emitterOutputDir, "openapi.json"), content: openApi });
}
