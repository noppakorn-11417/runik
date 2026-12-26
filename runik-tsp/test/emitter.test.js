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
    return { told, odin: await read("contract.gen.odin"), router: await read("router.gen.odin"), openApi: await read("openapi.json") };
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
  const { told, odin, router } = await generate(join(here, "everything/contract.tsp"));
  assert.deepEqual(told, []);
  assert.equal(odin, await readFile(join(here, "everything/contract.gen.odin"), "utf8"));
  assert.equal(router, await readFile(join(here, "everything/router.gen.odin"), "utf8"));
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

test("an app with logins says who may call, so that nobody forgets a door", async () => {
  const head = 'import "@typespec/http";\nimport "runik-tsp";\nusing Http;\nusing Runik;\n';
  const session = '@token("30d") model Session { user: int64; }\n@route("/a") @get op a(): void;';
  const forgotten = await generateText(`${head}@service namespace Forgotten;\n${session}`);
  assert.deepEqual(forgotten.told, ["6: say who may call, so that nobody forgets it: @useAuth(Cookie<Session>) or @useAuth(Bearer<Session>) on the namespace, and @useAuth(NoAuth) on what is open to everybody"]);
  const asked = await generateText(`${head}@service @useAuth(Bearer<Session>) namespace Asked;\n${session}`);
  assert.deepEqual(asked.told, []);
  assert.match(asked.odin, /runik\.token\(app, Session, "30d"\)/);
  assert.match(asked.odin, /caller: Session,/);
  assert.deepEqual(JSON.parse(asked.openApi).paths["/a"].get.responses["401"].content["application/json"].schema, { $ref: "#/components/schemas/Unauthenticated" });
  const open = await generateText(`${head}@service @useAuth(NoAuth) namespace Open;\n${session}`);
  assert.deepEqual(open.told, []);
  assert.doesNotMatch(open.odin, /caller/);
  const stored = await generateText(`${head}@service @useAuth(Bearer<Session>) @database("sqlite") namespace Stored;\n@table("sessions") @token("30d") model Session { id: Id; }`);
  assert.deepEqual(stored.told, ["6: a token is no row of a table: give it a model of its own, with the id of the row in it"]);
});

test("an operation that is taken over has the same door, or somebody says who may go through", async () => {
  const take = async (more) => {
    const { told, odin } = await generateText(`
      import "@typespec/http"; import "runik-tsp"; using Http; using Runik;
      namespace Elsewhere {
      interface Shelf<T> { @get list(@path team: int64): T[]; }
      @step op check(team: int64): void;
      @before(check) interface Checked { @get list(@path team: int64): int32[]; } }
      @service @useAuth(Bearer<Session>) namespace Doors {
      @token("30d") model Session { user: int64; }
      @step op look(team: int64): void;
      @before(look) interface Lists<T> { @get list(@path team: int64): T[]; }
      @useAuth(NoAuth) namespace Outside { @route("/out") interface Shown { @get show(@path team: int64): void; } }
      ${more} }`);
    return { told, routes: odin?.match(/runik\.route\(.*/g).map((line) => line.replace(/, [A-Z]\w+, \w+/, "")).filter((line) => line.includes("/in/")) };
  };
  const closed = ['runik.route(app, "GET /in/:team", takes = {.Bearer}, before = {"look"})'];
  const known = ['runik.route(app, "GET /in/:team", takes = {.Bearer})'];
  assert.deepEqual(await take('@before(look) @route("/in") interface Taken extends Lists<int32> {}'), { told: [], routes: closed });
  assert.deepEqual(await take('alias Ints = Lists<int32>; @before(look) @route("/in/{team}") op taken is Ints.list;'), { told: [], routes: closed });
  assert.deepEqual(await take('@route("/in") interface Own extends Lists<int32> { @before(look) @get list(@path team: int64): int32[]; }'), { told: [], routes: closed }, "one that is written anew takes over nothing");
  assert.deepEqual(await take('@route("/in") interface Taken extends Lists<int32> {}'), { told: ["12: what Taken takes over from Lists comes without the @before(look) that stands there: say it here too"], routes: undefined });
  assert.deepEqual(await take('@route("/in") interface Taken extends Outside.Shown {}'), { told: ["12: what Taken takes over from Outside has a @useAuth of its own there: say here who may call"], routes: undefined }, "it would be open, although it stands where a login is needed");
  assert.deepEqual(await take('@useAuth(Bearer<Session>) @route("/in") interface Taken extends Outside.Shown {}'), { told: [], routes: known });
  assert.deepEqual(await take('@useAuth(NoAuth) @route("/in") interface Taken extends Outside.Shown {}'), { told: [], routes: ['runik.route(app, "GET /in/:team")'] });
  assert.deepEqual(await take('@route("/in") interface Taken extends Elsewhere.Shelf<int32> {}'), { told: ["12: what Taken takes over from Shelf comes without the @useAuth of Doors: say here who may call"], routes: undefined }, "TypeSpec does not look where it stands now");
  assert.deepEqual(await take('@useAuth(Bearer<Session>) @route("/in") interface Taken extends Elsewhere.Shelf<int32> {}'), { told: [], routes: known });
  assert.deepEqual(await take('@useAuth(Bearer<Session>) @route("/in") interface Taken extends Elsewhere.Checked {}'), { told: ["12: what Taken takes over from Checked comes without the @before(check) that stands there: say it here too"], routes: undefined }, "also a step that is not one of this service");
  assert.deepEqual(await take('alias Ints = Elsewhere.Shelf<int32>; @route("/in/{team}") op taken is Ints.list;'), { told: [], routes: known }, "with `is` it does");
  assert.deepEqual(await take('@before(Elsewhere.check) @route("/in/{team}") @get op far(@path team: int64): void;'), { told: ["12: the step check stands outside of Doors, and only what is in there belongs to the app"], routes: undefined }, "it is a step, but not one of this app");
});

test("a table keeps its place, also when who may call names it first", async () => {
  const { odin } = await generateText(`
    import "@typespec/http"; import "runik-tsp"; using Http; using Runik;
    @service @database("sqlite") @useAuth(Bearer<Session>) namespace Places;
    @table("users") model User { id: Id; }
    @table("logins") model Login { id: Id; user: User.id; }
    @token("30d") model Session { login: Login.id; user: User.id; }
    @route("/a") @get op a(): void;`);
  assert.ok(odin.indexOf('"users"') < odin.indexOf('"logins"'), "the ids of a story depend on it");
});

test("the document says who has to log in, what a stranger hears, and that a token is a text", async () => {
  const { openApi } = await generate(join(here, "everything/contract.tsp"));
  const { paths, components, security } = JSON.parse(openApi);
  const stranger = { $ref: "#/components/schemas/Unauthenticated" };
  assert.deepEqual(security, [{}]);
  assert.deepEqual(components.securitySchemes.Bearer.scheme, "Bearer");
  assert.deepEqual(components.schemas.Unauthenticated.properties.error.enum, ["unauthenticated"]);
  const { get, put, post } = paths["/visit"];
  assert.deepEqual([get.security, put.security, post.security], [[{ Bearer: [] }], [{ Bearer: [] }], undefined], "and what the whole document says is not said again");
  const loggedOut = { $ref: "#/components/schemas/LoggedOut" };
  assert.deepEqual(get.responses["401"].content["application/json"].schema, { anyOf: [stranger, loggedOut] }, "no operation names what the step with @every fails with");
  assert.deepEqual(components.schemas.LoggedOut.properties.error.enum, ["logged_out"]);
  assert.deepEqual(post.responses["401"].content["application/json"].schema, { $ref: "#/components/schemas/WrongPassword" }, "everybody may ask, and one with a wrong password hears so");
  assert.equal(paths["/orders"].get.responses["401"], undefined);
  for (const { responses } of [put, post]) assert.deepEqual(responses["200"].content, { "text/plain": { schema: { type: "string" } } });
  assert.deepEqual(Object.keys(components.schemas).filter((name) => name.includes("Bearer")), [], "nothing is left of the model of TypeSpec");
});

test("a cookie goes out without a body, and a page of another site hears no", async () => {
  const { odin, openApi } = await generate(join(here, "everything/contract.tsp"));
  const { paths, components } = JSON.parse(openApi);
  const { get, post, put, delete: end } = paths["/browser"];
  assert.deepEqual(components.securitySchemes.Cookie.name, "__Host-session");
  assert.deepEqual([get.security, end.security, post.security], [[{ Cookie: [] }, { Bearer: [] }], [{ Cookie: [] }], undefined]);
  for (const { responses } of [post, put, end]) {
    assert.equal(responses["200"], undefined, "not the model that TypeSpec has for a cookie");
    assert.equal(responses["204"].content, undefined);
    assert.equal(responses["204"].headers["Set-Cookie"].required, true);
  }
  assert.deepEqual(Object.keys(components.schemas).filter((name) => name.includes("Cookie")), [], "nothing is left of that model");
  // In an app with cookies this holds for all that may change something, also when it needs no login.
  const crossSite = { $ref: "#/components/schemas/CrossSite" };
  for (const { responses } of [post, put, end, paths["/orders"].post, paths["/visit"].put]) {
    assert.deepEqual(responses["403"].content["application/json"].schema, crossSite);
  }
  assert.equal(get.responses["403"], undefined);
  // A browser is sent to the page for the login, and a program with a header hears a 401.
  assert.equal(get.responses["303"].headers.Location.required, true);
  assert.ok(get.responses["401"]);
  assert.match(odin, /takes = \{\.Cookie, \.Bearer\}, login = "\/login\.html"\)/);
  assert.match(odin, /takes = \{\.Cookie\}, login = "\/login\.html", gives = \.No_Cookie\)/);

  const without = await generateText(`
    import "@typespec/http"; import "runik-tsp"; using Http; using Runik;
    @service @useAuth(Bearer<Session>) namespace Headers;
    @token("30d") model Session { user: int64; }
    @route("/a") @post op a(): void;`);
  assert.deepEqual(Object.keys(JSON.parse(without.openApi).paths["/a"].post.responses), ["204", "401"], "no browser brings a header by itself");
});

test("the document says what the server does", async () => {
  const { told, openApi } = await generateText(`
    import "@typespec/http"; import "runik-tsp"; using Http; using Runik;
    @service @database("sqlite") namespace Said;
    @table("notes") model Note { id: Id; title: string; }
    model ApiKey { @header("X-Api-Key") key: string; }
    model Invalid { line: int32; }
    model TooLarge is Failure<413, "too_large">;
    @step op check(...ApiKey): void;
    @before(check) @get @route("/a") op a(@query q: string): Invalid[];
    @form @post @route("/b") op b(text: string, photos?: File[]): void;
    @maxSize("1KB") @post @route("/c") op c(text: string): void | TooLarge;
    @post @creates(Note) @route("/d") op d(title: string): Note.id;
    @get @route("/e") op e(): { @header("X-Count") count: int32 };
    @get @route("/f") op f(): Note.id[];
    @get @route("/g") op g(): { @header contentType: "application/json"; @body ids: Note.id[] };`);
  assert.deepEqual(told, []);
  const { paths, components } = JSON.parse(openApi);
  const headers = paths["/a"].get.parameters.map((one) => one.$ref === undefined ? one : components.parameters[one.$ref.split("/").at(-1)]).filter((one) => one.in === "header");
  assert.deepEqual(headers.map(({ name, required }) => [name, required]), [["X-Api-Key", true]], "a header that a step reads out of a model");
  assert.deepEqual(Object.keys(components.schemas.Invalid.properties), ["line"], "the model of the contract, and not the one of the framework");
  assert.deepEqual(paths["/a"].get.responses["400"].content["application/json"].schema, { $ref: "#/components/schemas/Runik.Invalid" });
  const { content } = paths["/b"].post.requestBody;
  for (const { schema } of Object.values(content)) {
    const { properties } = schema.$ref === undefined ? schema : components.schemas[schema.$ref.split("/").at(-1)];
    assert.equal(properties.photos.type, "array", "a list of files that may be missing is still a list");
  }
  assert.notEqual(paths["/c"].post.responses["413"].content, undefined, "a failure of its own with the status of ours");
  assert.deepEqual(Object.keys(paths["/d"].post.responses["200"].content), ["text/plain"], "an id is a number");
  for (const path of ["/f", "/g"]) assert.deepEqual(Object.keys(paths[path].get.responses["200"].content), ["application/json"], "a list of ids is JSON");
  assert.deepEqual(Object.keys(paths["/e"].get.responses), ["200"]);
});

test("a field can have the name of a type", async () => {
  const { told, odin } = await generateText(`
    import "@typespec/http"; import "runik-tsp"; using Http; using Runik;
    @service namespace Names;
    model Named { string: string; bool: boolean; runik: utcDateTime; other: string; }
    @get op named(): Named;`);
  assert.deepEqual(told, []);
  for (const line of [/^\tstring_: +string `json:"string"`,$/m, /^\tbool_: +bool `json:"bool"`,$/m, /^\trunik_: +runik\.Time `json:"runik"`,$/m]) assert.match(odin, line);
});

test("only a cookie that goes out can make a login fresh for ever", async () => {
  const { told, odin } = await generateText(`
    import "@typespec/http"; import "runik-tsp"; using Http; using Runik;
    @service @useAuth(Cookie<Session>) namespace Cookies;
    @token("30d") model Session { user: int64; }
    model LoggedOut is Failure<401, "logged_out">;
    @step @every("5m") op whoNow(user: int64): Session | LoggedOut;
    @route("/a") @put op renews(): Cookie<Session>;
    @route("/b") @delete op ends(): NoCookie<Session>;`);
  assert.deepEqual(told, []);
  assert.match(odin, /"PUT \/a", .*gives = \.Cookie, before = \{"whoNow"\}\)/);
  assert.match(odin, /"DELETE \/b", .*gives = \.No_Cookie\)/);
});

test("the document has no step, and nothing that only a step has", async () => {
  const { openApi } = await generate(join(here, "everything/contract.tsp"));
  const { paths, components } = JSON.parse(openApi);
  assert.deepEqual(Object.keys(paths).filter((path) => path.includes("-/")), []);
  assert.equal(components.schemas.Look, undefined, "only keepLook writes it");
  assert.ok(components.schemas.CustomerName, "an operation answers with it too");
  // Whoever reads an operation sees every way it can end, also those of its steps.
  assert.deepEqual(Object.keys(paths["/customers/{customer}/orders/{id}"].get.responses).toSorted(), ["200", "400", "401", "402", "404", "409"]);
});

test("the document says that one can come too often, and when to come back", async () => {
  const { openApi } = await generate(join(here, "everything/contract.tsp"));
  const { paths, components } = JSON.parse(openApi);
  const { responses } = paths["/visit"].post;
  assert.deepEqual(responses["429"].content["application/json"].schema, { $ref: "#/components/schemas/TooMany" });
  assert.equal(responses["429"].headers["Retry-After"].schema.type, "integer");
  assert.deepEqual(components.schemas.TooMany.properties.error.enum, ["too_many"]);
  assert.equal(paths["/visit"].put.responses["429"], undefined);
  assert.equal(openApi.includes("Password\""), true, "the failure of a wrong one is there");
  assert.equal(components.schemas.Customer, undefined, "and nothing that has the hash of one");
});

test("steps run from the outside to the inside and back, in the order in which they stand", async () => {
  const { told, odin } = await generateText(`
    import "@typespec/http"; import "runik-tsp"; using Http; using Runik;
    @service @before(a, b) @after(h) @after(i) namespace Order;
    @step op a(): void; @step op b(): void; @step op c(): void; @step op d(): void; @step op e(): void;
    @step op f(): void; @step op g(): void; @step op h(): void; @step op i(): void;
    namespace Inner {
      @before(c) @after(g) interface Places {
        @before(d) @before(e) @after(f) @route("/x") @get x(): void;
      }
    }
    @route("/y") @get op y(): void;`);
  assert.deepEqual(told, []);
  assert.match(odin, /"GET \/x", .*before = \{"a", "b", "c", "d", "e"\}, after = \{"f", "g", "h", "i"\}\)/);
  assert.match(odin, /"GET \/y", .*before = \{"a", "b"\}, after = \{"h", "i"\}\)/);
});

test("who is calling is looked up before everything else, and always where a token goes out", async () => {
  const { told, odin } = await generateText(`
    import "@typespec/http"; import "runik-tsp"; using Http; using Runik;
    @service @useAuth(Bearer<Session>) @before(first) namespace Fresh;
    @token("30d") model Session { user: int64; }
    model LoggedOut is Failure<401, "logged_out">;
    @step @useAuth(NoAuth) op first(): void;
    @step @every("0s") op whoNow(user: int64): Session | LoggedOut;
    @route("/a") @get op believes(): void;
    @route("/b") @get @before(whoNow) op isSure(): void;
    @route("/c") @put op renews(): Bearer<Session>;
    @route("/d") @post @useAuth(NoAuth) op logsIn(): Bearer<Session>;`);
  assert.deepEqual(told, []);
  assert.match(odin, /runik\.step\(app, "step whoNow", Fresh_Who_Now, fresh_who_now, every = "0s"\)/);
  assert.match(odin, /"GET \/a", .*before = \{"first"\}\)/);
  assert.match(odin, /"GET \/b", .*before = \{"whoNow", "first"\}\)/);
  assert.match(odin, /"PUT \/c", .*before = \{"whoNow", "first"\}\)/);
  assert.match(odin, /"POST \/d", .*before = \{"first"\}\)/);
});

test("the document says which headers come and go, and what a status means", async () => {
  const { told, odin, openApi } = await generateText(`
    import "@typespec/http"; import "runik-tsp"; using Http; using Runik;
    @service namespace Said;
    model Note { title: string; }
    @step op known(@header("X-Program") program: string): void;
    @before(known) @route("/notes") interface Notes {
      @get read(@header ifNoneMatch?: string): { @header etag: string; @header cacheControl: "no-cache"; @body note: Note };
      @post create(title: string): CreatedResponse & LocationHeader & Body<Note>;
      @put back(): SeeOther;
      @route("/all") @get all(@headers all: Header[]): string; }`);
  assert.deepEqual(told, []);
  const { get, post, put } = JSON.parse(openApi).paths["/notes"];
  const headers = ({ parameters = [] }) => parameters.map(({ name, in: place, required }) => `${name} ${place} ${required}`);
  assert.deepEqual(headers(get), ["if-none-match header false", "X-Program header true"]);
  assert.deepEqual(headers(put), ["X-Program header true"]);
  assert.deepEqual([get, post, put].map(({ responses }) => Object.keys(responses)), [["200", "304", "400"], ["201", "400"], ["303", "400"]]);
  assert.deepEqual(Object.keys(get.responses["200"].headers), ["etag", "cache-control"]);
  assert.deepEqual(post.responses["201"].headers.location.schema, { type: "string" });
  // Of one that gets all of them nobody knows which these are.
  assert.deepEqual(headers(JSON.parse(openApi).paths["/notes/all"].get), ["X-Program header true"]);
  assert.match(odin, /all: +\[\]runik\.Header `from:"headers"`,/);
  // A step says once which headers it reads, and all that it runs before have them.
  assert.equal(odin.match(/program: +string `json:"x-program" from:"header"`/g).length, 5);
});

test("the document says how the fields of a form come", async () => {
  const { told, odin, openApi } = await generateText(`
    import "@typespec/http"; import "runik-tsp"; using Http; using Runik;
    @service namespace Sent;
    model Note { title: string; isNew?: boolean = false; }
    interface Notes {
      @form @route("/plain") @post plain(@body note: Note): void;
      @form @route("/lists") @post lists(tags: string[]): void;
      @form @route("/files") @post files(title: string, tags: string[], photo: File, more: File[]): void;
      @route("/json") @post json(title: string): void; }`);
  assert.deepEqual(told, []);
  assert.match(odin, /"POST \/files", Notes_Files, notes_files, form = true\)/);
  assert.match(odin, /"POST \/json", Notes_Json, notes_json\)/);
  const { paths, components } = JSON.parse(openApi);
  const bodies = (path) => paths[path].post.requestBody.content;
  const [JSON_, FORM, PARTS] = ["application/json", "application/x-www-form-urlencoded", "multipart/form-data"];
  assert.deepEqual(Object.keys(bodies("/json")), [JSON_]);
  assert.deepEqual(Object.keys(bodies("/plain")), [JSON_, FORM, PARTS]);
  assert.deepEqual(bodies("/plain")[FORM], { schema: { $ref: "#/components/schemas/Note" } });
  assert.ok(components.schemas.Note);
  // A list with nothing in it does not come at all.
  assert.deepEqual([JSON_, FORM, PARTS].map((type) => bodies("/lists")[type].schema.required), [["tags"], undefined, undefined]);
  // A file needs its own encoding, and is base64 only in JSON.
  assert.deepEqual(Object.keys(bodies("/files")), [JSON_, PARTS]);
  const { [JSON_]: json, [PARTS]: parts } = bodies("/files");
  assert.deepEqual(parts.schema.required, ["title", "photo"]);
  assert.deepEqual(parts.schema.properties.photo, { contentMediaType: "application/octet-stream" });
  assert.deepEqual(parts.schema.properties.more, { type: "array", items: { contentMediaType: "application/octet-stream" } });
  assert.deepEqual(json.schema.properties.photo.properties.contents, { type: "string", contentEncoding: "base64" });
  assert.deepEqual(json.schema.properties.more.items, json.schema.properties.photo);
});

test("the document says what comes and goes piece by piece, and how much of it may come", async () => {
  const { told, odin, openApi } = await generateText(`
    import "@typespec/http"; import "runik-tsp"; using Http; using Runik;
    @service namespace Rows;
    model Note { title: string; }
    model Taken { count: int64; }
    @route("/notes") interface Notes {
      @post @maxSize("1GB") take(@query isTrial?: boolean = false, @body notes: Stream<Note>): Taken;
      @get all(): Stream<Note>; }
    @route("/names") interface Names {
      @post @maxSize("10MB") take(@body names: Stream<string>): int32;
      @get sheet(): { @header contentType: "text/csv"; @body names: Stream<string> }; }
    @route("/small") @put @maxSize("4KB") op small(text: string): void;`);
  assert.deepEqual(told, []);
  assert.match(odin, /"POST \/notes", .*, max_size = 1_073_741_824\)/);
  assert.match(odin, /"PUT \/small", .*, max_size = 4_096\)/);
  assert.match(odin, /notes: +\[\]Note `from:"stream"`/);
  assert.match(odin, /so_far: +Taken,/);
  assert.match(odin, /sent: +runik\.Sent\(Note\),/);
  const { paths, components } = JSON.parse(openApi);
  const note = { "application/jsonl": { schema: { $ref: "#/components/schemas/Note" } } };
  assert.deepEqual(paths["/notes"].post.requestBody, { required: false, content: note }); // a body of no lines is one too
  assert.deepEqual(paths["/notes"].get.responses["200"].content, note);
  assert.ok(components.schemas.Note);
  assert.deepEqual(paths["/names"].post.requestBody.content, { "text/plain": { schema: { type: "string" } } });
  assert.deepEqual(paths["/names"].get.responses["200"].content, { "text/csv": { schema: { type: "string" } } });
  const tooMuch = (path, verb) => paths[path][verb].responses["413"]?.description;
  assert.deepEqual([tooMuch("/notes", "post"), tooMuch("/names", "post"), tooMuch("/small", "put"), tooMuch("/notes", "get")], ["The body has more than 1GB.", "The body has more than 10MB.", "The body has more than 4KB.", undefined]);
});

test("who is calling is in the token, and in no header", async () => {
  const { told } = await generateText(`
    import "@typespec/http"; import "runik-tsp"; using Http; using Runik;
    @service @useAuth(Bearer<Session>) namespace Looked;
    @token("30d") model Session { user: int64; }
    @step @every("5m") op look(user: int64, @header("X-Key") key: string): Session;
    @get op a(): void;`);
  assert.deepEqual(told, ["5: a step with @every gets its input from the token, and x-key is a header"]);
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
  assert.deepEqual(statuses("/orders", "post"), ["200", "400", "403"]);
  assert.deepEqual(statuses("/orders/{id}/pay", "post"), ["204", "400", "403", "404", "409"]);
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

test("an address for messages stands in the document as the GET that asks for its WebSocket", async () => {
  const { openApi } = await generate(join(here, "everything/contract.tsp"));
  const { paths } = JSON.parse(openApi);
  const ref = (name) => ({ $ref: `#/components/schemas/${name}` });

  const find = paths["/talk/{customer}/orders"];
  assert.equal(find.post, undefined); // which TypeSpec takes it for
  assert.deepEqual(find.get.parameters.map(({ name }) => name), ["customer", "most"]);
  assert.equal(find.get.requestBody, undefined);
  assert.deepEqual(Object.keys(find.get.responses), ["101", "400", "401", "403", "426"]);
  assert.deepEqual(find.get.responses["401"].content["application/json"].schema, ref("Unauthenticated"));
  assert.deepEqual(find.get["x-messages"].message["application/json"].schema.required, ["item"]);
  const { anyOf } = find.get["x-messages"].answer["application/json"].schema;
  assert.deepEqual(anyOf.flatMap((schema) => schema.anyOf ?? [schema]), [{ type: "array", items: ref("Order") }, ref("Invalid"), ref("OwesUs"), ref("TooMany")]);

  // A failure has no place in an answer of bytes, and no input leaves nothing to get wrong but the request itself.
  assert.deepEqual(Object.keys(paths["/talk/echo"].get["x-messages"].answer), ["application/octet-stream"]);
  assert.deepEqual(paths["/talk/tick"].get["x-messages"], {});
  assert.deepEqual(Object.keys(paths["/talk/tick"].get.responses), ["101", "400", "403", "426"]);
});

test("the document says what comes behind a first message, and keeps nothing that nobody names", async () => {
  const { openApi } = await generate(join(here, "everything/contract.tsp"));
  const { paths, components } = JSON.parse(openApi);
  const listen = paths["/talk/{customer}/live"].get;
  assert.deepEqual(Object.keys(listen.responses), ["101", "200", "400", "401", "402", "403"]);
  assert.deepEqual(listen.responses["200"].content["application/json"].schema, { type: "array", items: { $ref: "#/components/schemas/Order" } });
  assert.equal(listen.responses["200"].description, "The request has succeeded.");
  assert.deepEqual(listen["x-live"], { "application/json": { schema: { $ref: "#/components/schemas/OrderPlaced" } } });
  assert.deepEqual(Object.keys(components.schemas.OrderPlaced.properties), ["customer", "order"]);
  assert.deepEqual(Object.keys(paths["/talk/clock"].get.responses["200"].content), ["text/plain"]);

  const named = new Set(JSON.stringify(JSON.parse(openApi)).match(/#\/components\/schemas\/[^"]+/g).map((ref) => ref.split("/").at(-1)));
  assert.deepEqual(Object.keys(components.schemas).filter((name) => !named.has(name)), []);
});
