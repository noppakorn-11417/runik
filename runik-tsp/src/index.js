import { readdir } from "node:fs/promises";
import { dirname, join } from "node:path";
import { createTypeSpecLibrary, emitFile, getSourceLocation, paramMessage, resolvePath } from "@typespec/compiler";
import { $bodyIgnore, setRoute } from "@typespec/http";
import { readContract } from "./read.js";
import { writeDatabase, writeOdin } from "./odin.js";
import { writeOpenApi } from "./openapi.js";
import { writeRouter } from "./router.js";

export const $lib = createTypeSpecLibrary({
  name: "runik-tsp",
  diagnostics: {
    // The framework could not keep this promise, so it must not be made.
    unsupported: { severity: "error", messages: { default: paramMessage`${"message"}` } },
    // Two parts of the contract cannot both be true.
    contradiction: { severity: "error", messages: { default: paramMessage`${"message"}` } },
  },
  state: {
    tables: { description: "model to the name of its table" },
    data: { description: "model to the name of the file of its rows" },
    rights: { description: "operation to what it may do with tables" },
    database: { description: "namespace to the name of its adapter" },
    indexes: { description: "model or property to the lists of fields that rows are looked for by" },
    uniques: { description: "property to the failure when its value is taken" },
    pages: { description: "operation to the file of the page that its answer goes into" },
    waits: { description: "operations that may let time pass" },
    forms: { description: "operations that also take what a form of HTML sends" },
    sizes: { description: "operation to how large its body may be" },
    messages: { description: "operations that have their turns from the messages of a WebSocket" },
    hears: { description: "answer for whoever goes on listening to the model that comes behind it" },
    tells: { description: "operation to the models that it may tell to whoever listens" },
    hashes: { description: "operations that may make and check the hash of a password" },
    limits: { description: "operation to how often somebody may ask it" },
    tokens: { description: "model to how long a token with it lives" },
    holds: { description: "way that a token travels to the model that is in it" },
    steps: { description: "operations that run before or after others" },
    ages: { description: "step that looks up who is calling to how old a token may get before that" },
    before: { description: "operation, interface or namespace to the steps that run first, and where that is said" },
    after: { description: "the same for the steps that run last" },
    answers: { description: "parameters of steps that are what the operation answers" },
    headers: { description: "parameters that get all headers of a request" },
  },
  emitter: {
    options: {
      type: "object",
      additionalProperties: false,
      properties: {
        runik: { type: "string", nullable: true, description: "where the generated file finds the framework, ../runik by default" },
      },
      required: [],
    },
  },
});

const grant = (right) => (context, operation, ...models) => {
  const rights = context.program.stateMap($lib.stateKeys.rights);
  rights.set(operation, [...(rights.get(operation) ?? []), ...models.map((model) => ({ right, model }))]);
};

// TypeSpec comes by the decorators of a thing from the last one to the first, and steps run as they stand there.
const around = (word) => (context, target, ...steps) => {
  const said = context.program.stateMap($lib.stateKeys[word]);
  said.set(target, [...steps.map((step) => ({ step, at: context.decoratorTarget })), ...(said.get(target) ?? [])]);
};

export const $decorators = {
  Runik: {
    table: (context, model, name) => context.program.stateMap($lib.stateKeys.tables).set(model, name),
    data: (context, model, name) => context.program.stateMap($lib.stateKeys.data).set(model, name),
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
    page: (context, operation, file) => context.program.stateMap($lib.stateKeys.pages).set(operation, file),
    waits: (context, operation) => context.program.stateSet($lib.stateKeys.waits).add(operation),
    form: (context, operation) => context.program.stateSet($lib.stateKeys.forms).add(operation),
    maxSize: (context, operation, size) => context.program.stateMap($lib.stateKeys.sizes).set(operation, size),
    messages: (context, operation) => context.program.stateSet($lib.stateKeys.messages).add(operation),
    hears: (context, model, then) => context.program.stateMap($lib.stateKeys.hears).set(model, then),
    tells: (context, operation, ...models) => {
      const tells = context.program.stateMap($lib.stateKeys.tells);
      tells.set(operation, [...(tells.get(operation) ?? []), ...models]);
    },
    hashes: (context, operation) => context.program.stateSet($lib.stateKeys.hashes).add(operation),
    atMost: (context, operation, times, window, field) => {
      const limits = context.program.stateMap($lib.stateKeys.limits);
      limits.set(operation, [...(limits.get(operation) ?? []), { times, window, field }]);
    },
    token: (context, model, life) => context.program.stateMap($lib.stateKeys.tokens).set(model, life),
    holds: (context, model, caller) => context.program.stateMap($lib.stateKeys.holds).set(model, caller),
    // TypeSpec wants an address for every operation, and takes two without one for the same. The emitter drops it.
    step: (context, operation) => {
      context.program.stateSet($lib.stateKeys.steps).add(operation);
      setRoute(context, operation, { path: `/-/${operation.name}`, shared: false });
    },
    every: (context, operation, age) => context.program.stateMap($lib.stateKeys.ages).set(operation, age),
    before: around("before"),
    after: around("after"),
    answer: (context, property) => context.program.stateSet($lib.stateKeys.answers).add(property),
    // To TypeSpec this is no part of the request, because nobody knows which headers those are.
    headers: (context, property) => {
      context.program.stateSet($lib.stateKeys.headers).add(property);
      context.call($bodyIgnore, property);
    },
    // Known, so that a contract can be written ahead of the framework. The emitter refuses them.
    owner: () => {},
    calls: () => {},
  },
};

// The folders of web that have files, at any depth, in the order of their names. A name that starts with a dot is
// not for browsers.
async function webFolders(app) {
  const folders = [];
  const look = async (folder) => {
    const entries = await readdir(join(app, folder), { withFileTypes: true }).catch(() => []);
    const visible = entries.filter((entry) => !entry.name.startsWith(".")).sort((a, b) => (a.name < b.name ? -1 : a.name > b.name ? 1 : 0));
    if (visible.some((entry) => entry.isFile())) folders.push(folder);
    for (const entry of visible) {
      if (entry.isDirectory()) await look(`${folder}/${entry.name}`);
    }
  };
  await look("web");
  return folders;
}

export async function $onEmit({ program, emitterOutputDir, options }) {
  const contract = readContract(program, $lib);
  if (!contract || program.hasError()) return;
  const openApi = await writeOpenApi(program, contract);
  if (program.hasError() || program.compilerOptions.noEmit) return;
  const runik = options.runik ?? "../runik";
  // The SQL of an app is in the folder queries next to its contract, wherever the files are written.
  const folder = join(dirname(getSourceLocation(contract.namespace).file.path), "queries");
  const queries = (await readdir(folder).catch(() => [])).some((file) => file.endsWith(".sql"));
  const web = await webFolders(dirname(folder));
  await emitFile(program, { path: resolvePath(emitterOutputDir, "contract.gen.odin"), content: writeOdin(contract, runik, queries, web) });
  // The sandbox gets a request that has its operation already, so it is built without the router.
  await emitFile(program, { path: resolvePath(emitterOutputDir, "router.gen.odin"), content: writeRouter(contract, runik) });
  // The one line that picks the database is in a file of its own, which the sandbox is built without.
  if (contract.database !== undefined) {
    await emitFile(program, { path: resolvePath(emitterOutputDir, "database.gen.odin"), content: writeDatabase(contract, runik) });
  }
  await emitFile(program, { path: resolvePath(emitterOutputDir, "openapi.json"), content: openApi });
}
