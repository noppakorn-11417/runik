// Run with: node --test runik-tsp/test
import assert from "node:assert/strict";
import { mkdtemp, readFile, rm, writeFile } from "node:fs/promises";
import { tmpdir } from "node:os";
import { dirname, join } from "node:path";
import { test } from "node:test";
import { fileURLToPath } from "node:url";
import { NodeHost, compile, getSourceLocation } from "@typespec/compiler";

const here = dirname(fileURLToPath(import.meta.url));

// Compiles a file and gives back what it was told, as "line: message", and what it wrote.
async function generate(file) {
  const out = await mkdtemp(join(tmpdir(), "runik-tsp-"));
  try {
    const program = await compile(NodeHost, file, {
      emit: ["runik-tsp"],
      options: { "runik-tsp": { "emitter-output-dir": out, runik: "../../../runik" } },
    });
    const told = program.diagnostics.map(({ message, target }) => {
      const place = getSourceLocation(target);
      const line = place && place.file.path === file ? place.file.getLineAndCharacterOfPosition(place.pos).line + 1 : 0;
      return `${line}: ${message}`;
    });
    const read = (name) => readFile(join(out, name), "utf8").catch(() => undefined);
    return { told, odin: await read("contract.gen.odin"), openApi: await read("openapi.json") };
  } finally {
    await rm(out, { recursive: true });
  }
}

// The same for a text. It has to be inside the project to find its imports.
async function generateText(text) {
  const file = join(here, `.${process.pid}.tsp`);
  await writeFile(file, text);
  try {
    return await generate(file);
  } finally {
    await rm(file);
  }
}

test("a contract that uses everything comes out as expected", async () => {
  const { told, odin } = await generate(join(here, "everything/contract.tsp"));
  assert.deepEqual(told, []);
  assert.equal(odin, await readFile(join(here, "everything/contract.gen.odin"), "utf8"));
});

test("everything else is refused, at the line where it is", async () => {
  const file = join(here, "refused.tsp");
  const lines = (await readFile(file, "utf8")).split("\n");
  const expected = lines.flatMap((line, i) => {
    const [, messages] = line.split("//! ");
    return messages && i > 0 ? messages.split(" | ").map((message) => `${i + 1}: ${message}`) : [];
  });
  expected.push("0: a table belongs in the namespace of the service"); // in elsewhere.tsp
  const { told, odin } = await generate(file);
  const differences = {
    missing: expected.filter((message) => !told.includes(message)),
    unexpected: told.filter((message) => !expected.includes(message)),
  };
  assert.deepEqual(differences, { missing: [], unexpected: [] });
  assert.equal(odin, undefined, "a refused contract must not be written");
});

test("tables need a database, and a database needs tables", async () => {
  const head = 'import "@typespec/http";\nimport "runik-tsp";\nusing Runik;\n';
  const lost = await generateText(`${head}@service namespace Lost;\n@table("things") model Thing { id: Id; }`);
  assert.deepEqual(lost.told, ['4: a table needs a database to be in: name one on the namespace, as in @database("postgres")']);
  const empty = await generateText(`${head}@service @database("postgres") namespace Empty;`);
  assert.deepEqual(empty.told, ["4: nothing is stored, so there is no database to pick: drop @database, or add a @table"]);
  const odd = await generateText(`${head}@service @database("../x") namespace Odd;\n@table("things") model Thing { id: Id; }`);
  assert.deepEqual(odd.told, ["4: ../x cannot be the name of a database: it is the name of a folder below runik"]);
});

test("a contract is one service", async () => {
  const none = await generateText('import "runik-tsp";\nnamespace Lost;');
  assert.deepEqual(none.told, ["0: a contract has one namespace with @service, this one has 0"]);
  const two = await generateText('import "@typespec/http";\nimport "runik-tsp";\n@service namespace A {}\n@service namespace B {}');
  assert.deepEqual(two.told, ["0: a contract has one namespace with @service, this one has 2"]);
});

test("every operation with an input documents the 400 that the framework answers", async () => {
  const { openApi } = await generate(join(here, "everything/contract.tsp"));
  const { paths, components } = JSON.parse(openApi);
  const invalid = { $ref: "#/components/schemas/Invalid" };
  const statuses = (path, verb) => Object.keys(paths[path][verb].responses).toSorted();
  assert.deepEqual(statuses("/orders", "post"), ["200", "400"]);
  assert.deepEqual(statuses("/orders/{id}/pay", "post"), ["204", "400", "404", "409"]);
  assert.deepEqual(statuses("/ping", "get"), ["200"], "nothing to get wrong");
  assert.deepEqual(paths["/orders"].post.responses["400"].content["application/json"].schema, invalid);
  assert.deepEqual(components.schemas.Invalid.properties.error.enum, ["invalid"]);
  assert.deepEqual(paths["/orders/{id}/page"].get.responses["200"].content, { "text/html": { schema: { type: "string" } } });
  // HTTP/1.1 does not tell an empty body from none, and empty bytes are bytes. An empty number is no number.
  assert.equal(paths["/echo"].post.requestBody.required, false);
  assert.equal(paths["/add"].post.requestBody.required, true);
  assert.deepEqual(Object.keys(paths["/add"].post.requestBody.content), ["text/plain"]);
  assert.deepEqual(Object.keys(paths["/add"].post.responses["200"].content), ["text/plain"]);
  assert.deepEqual(Object.keys(paths["/echo"].post.responses["200"].content), ["application/octet-stream"]);
  const { count } = components.schemas.OrderLine.properties;
  assert.deepEqual([count.minimum, count.maximum], [1, 99], "the limits of the contract win");
  const { uTiny, single } = components.schemas.Numbers.properties;
  assert.deepEqual([uTiny.minimum, uTiny.maximum], [0, 255], "a number has the limits of its type");
  assert.deepEqual([single.minimum, single.maximum], [-0.5, 3.4028234663852886e38]);
  const defaults = paths["/orders"].get.parameters.map(({ schema }) => schema.default);
  assert.deepEqual(defaults, ["paying", undefined, 50, -0.5, "ไข่ 1"], "a client sees what happens when it leaves something out");

  const own = await generateText(`
    import "@typespec/http"; import "runik-tsp"; using Http; using Runik;
    @service namespace Own;
    model BadLuck is Failure<400, "bad_luck">;
    @route("/a") @get op a(@query x: string): void | BadLuck;`);
  assert.deepEqual(own.told, []);
  assert.deepEqual(JSON.parse(own.openApi).paths["/a"].get.responses["400"].content["application/json"].schema, {
    anyOf: [invalid, { $ref: "#/components/schemas/BadLuck" }],
  });
});
