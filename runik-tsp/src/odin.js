// Writes the Odin file of a contract. The result only depends on the contract, down to the last space.

const comment = (docs, indent = "") => docs.map((line) => `${indent}//${line === "" ? "" : ` ${line}`}`);

const struct = (name, fields) => {
  if (fields.length === 0) return [`${name} :: struct {}`];
  const width = Math.max(...fields.map((field) => field.name.length)) + 2;
  return [
    `${name} :: struct {`,
    ...fields.flatMap(({ name, wire, from, to, type, rule, fallback, docs }) => {
      const tags = [
        wire !== undefined && wire !== name ? `json:"${wire}"` : "",
        from !== undefined ? `from:"${from}"` : "",
        to !== undefined ? `to:"${to}"` : "",
        rule ? `rule:"${rule}"` : "",
        fallback !== undefined ? `default:"${fallback}"` : "",
      ].filter((tag) => tag !== "").join(" ");
      return [...comment(docs ?? [], "\t"), `\t${`${name}:`.padEnd(width)}${type}${tags === "" ? "" : ` \`${tags}\``},`];
    }),
    "}",
  ];
};

// What runs before an operation or after it, and how each of them can fail.
const around = (word, steps) => steps.length === 0 ? "" : `${word} it: ${steps.map(({ step, errors, taken }) => {
  const failures = [...errors, ...taken];
  return failures.length === 0 ? step : `${step}, which can answer ${failures.join(" and ")}`;
}).join("; ")}.`;

// The ways that a token travels, as Runik calls them.
const CARRIERS = { Bearer: ".Bearer", Cookie: ".Cookie", NoCookie: ".No_Cookie" };
const GIVES = {
  Bearer: (data) => `The client gets a token with the ${data} in it.`,
  Cookie: (data) => `The client gets a cookie with the ${data} in it.`,
  NoCookie: () => "The cookie of the client goes away.",
};

// What the client gets that is no JSON: another status, another type, and headers.
const besides = (status, content, answer) => {
  const headers = (answer?.fields ?? []).filter(({ from }) => from === "header").map(({ wire }) => wire);
  const last = headers.pop();
  const parts = [
    ...(content !== undefined ? [content.split(";")[0]] : []),
    ...(last === undefined ? [] : [headers.length === 0 ? `the header ${last}` : `the headers ${headers.join(", ")} and ${last}`]),
  ].join(" and ");
  if (status === undefined && parts === "") return [];
  return [`// The client gets ${[status === undefined ? "" : `a ${status}`, parts].filter((text) => text !== "").join(" with ")}.`];
};

// What an operation with a stream finds in its caps of the pieces before.
const piecesBefore = ({ streamsIn, streamsOut, data }) => {
  if (streamsIn && data !== "") return [{ name: "so_far", type: data }];
  if (streamsOut) return [{ name: "sent", type: `runik.Sent(${data === "runik.Bytes" ? data : data.slice("[]".length)})` }];
  return [];
};
const isInPieces = ({ streamsIn, streamsOut, data, maxSize }) => {
  if (streamsIn) return [`// Its body comes piece by piece, up to ${maxSize?.said}, and each piece is a turn. The last one gets nothing${data === "" ? "." : ", and gives the answer."}`];
  if (streamsOut) return ["// Its answer goes out piece by piece, and each piece is a turn, until one returns nothing."];
  return [];
};

const isGivenAllHeaders = ({ input }) => input.some(({ from }) => from === "headers") ? ["// It gets all headers of the request but those with a login, so no cache keeps its answer for anybody else."] : [];

const RIGHTS = ["Read", "Create", "Update", "Delete"];
const set = (rights) => `{${rights.map((right) => `.${right}`).join(", ")}}`;

// `queries` says whether the app has a folder queries with SQL in it, and `web` names the folders of web that have
// files.
export function writeOdin({ package: name, token, scalars, enums, models, failures, tables, steps, operations }, runik, queries, web = []) {
  const blocks = [
    ["// Generated from contract.tsp. Do not edit: change contract.tsp and run ./generate.", `package ${name}`],
    [`import "${runik}"`],
    ...(tables.length > 0 ? [tables.map(({ row }) => `${row}_Id :: distinct runik.Id`)] : []),
    ...scalars.map(({ name, docs, type }) => [...comment(docs), `${name} :: distinct ${type}`]),
    ...enums.map(({ name, docs, members }) => [
      ...comment(docs),
      `${name} :: enum {`,
      ...members.flatMap((member) => [...comment(member.docs, "\t"), `\t${member.name},`]),
      "}",
    ]),
    ...models.map(({ name, docs, fields }) => [...comment(docs), ...struct(name, fields)]),
  ];
  if (failures.length > 0) {
    blocks.push(failures.flatMap(({ name, status, docs }) => [...comment(docs), `${name} :: distinct runik.Failure(${status})`]));
  }
  const heardAt = (type) => operations.find(({ hears }) => hears === type).pattern.slice("GET ".length);
  for (const operation of [...steps, ...operations]) {
    const { name, pattern, docs, step, every, caps, gifts, tells, before = [], after = [], input, data, answer, status, content, errors, taken, waits, hashes, takes, gives, hears } = operation;
    const parameters = [`caps: ^${name}_Caps`, ...(input.length > 0 ? [`input: ${name}_Request`] : [])].join(", ");
    const results = [data, errors.length > 0 ? `${name}_Error` : ""].filter((result) => result !== "");
    const returns = results.length === 0 ? "" : results.length === 1 ? ` -> ${results[0]}` : ` -> (${results.join(", ")})`;
    blocks.push([
      `// ${pattern}`,
      ...comment(docs),
      ...(every !== undefined ? [every === "0s"
        ? "// It says who is calling. Its input is from their token, and it runs before everything else."
        : `// It says who is calling, when their token is older than ${every}. Its input is from that token.`] : []),
      ...(before.length + after.length > 0 ? [`// ${[around("Before", before), around("After", after)].filter((text) => text !== "").join(" ")}`] : []),
      ...isInPieces(operation),
      ...isGivenAllHeaders(operation),
      ...(taken.length > 0 ? [`// The framework itself answers ${taken.join(" and ")}, when the value is there already.`] : []),
      ...besides(status, content, answer),
      ...(gives !== undefined ? [`// ${GIVES[gives](data)}`] : []),
      ...(hears !== undefined ? [`// Over a WebSocket this is the first message, and every ${hears} that somebody tells comes behind it.`] : []),
      ...tells.map(({ type }) => `// Whoever listens at ${heardAt(type)} hears a ${type} that it tells.`),
      `${name} :: #type proc(${parameters})${returns}`,
      ...struct(`${name}_Caps`, [
        { name: "now", type: "runik.Time" },
        ...(step !== undefined ? [{ name: "operation", type: "string" }] : []),
        ...(takes.length > 0 ? [{ name: "caller", type: token.model }] : []),
        ...piecesBefore(operation),
        ...gifts,
        ...tells.map(({ name, type }) => ({ name, type: `runik.Tell(${type})` })),
        ...caps.map(({ table, row, rights }) => ({
          name: table,
          type: `runik.Cap(${row}, ${row}_Id, ${set(rights)}, ${errors.length > 0 ? `${name}_Error` : "runik.No_Failure"})`,
        })),
        // SQL may do what the operation may do with all of its tables together. No database has the rows of @data.
        ...(caps.some(({ data }) => !data)
          ? [{
            name: "sql",
            type: `runik.Sql(${set(RIGHTS.filter((right) => caps.some(({ rights, data }) => !data && rights.includes(right))))}, ${errors.length > 0 ? `${name}_Error` : "runik.No_Failure"})`,
          }]
          : []),
        ...(hashes ? [{ name: "passwords", type: `runik.Passwords(${errors.length > 0 ? `${name}_Error` : "runik.No_Failure"})` }] : []),
        ...(waits ? [{ name: "wait", type: "runik.Wait" }] : []),
      ]),
      ...(input.length > 0 ? struct(`${name}_Request`, input) : []),
      ...(answer?.name !== undefined ? struct(answer.name, answer.fields) : []),
      ...(errors.length > 0 ? [`${name}_Error :: union {${errors.join(", ")}}`] : []),
    ]);
  }
  blocks.push([
    "contract :: proc(app: ^runik.App) {",
    ...(operations.some(({ page }) => page !== undefined) ? ['\trunik.pages(app, #load_directory("pages"))'] : []),
    ...(token !== undefined ? [`\trunik.token(app, ${token.model}, "${token.life}")`] : []),
    ...tables.flatMap(({ name, row, indexes, uniques, data }) => data ? [`\trunik.data(app, "${name}", ${row})`] : [
      `\trunik.table(app, "${name}", ${row})`,
      ...uniques.map(({ field, failure }) => `\trunik.unique(app, ${row}, "${field}"${failure === undefined ? "" : `, ${failure}`})`),
      ...indexes.map((fields) => `\trunik.index(app, ${row}, ${fields.map((field) => `"${field}"`).join(", ")})`),
    ]),
    ...steps.map(({ pattern, name, handler, taken, every }) =>
      `\trunik.step(${[
        "app", `"${pattern}"`, name, handler,
        ...(taken.length > 0 ? [`taken = {${taken.join(", ")}}`] : []),
        ...(every !== undefined ? [`every = "${every}"`] : []),
      ].join(", ")})`),
    ...operations.map(({ pattern, name, handler, taken, form, maxSize, status, says, content, page, takes, login, gives, hears, before, after, limit }) =>
      `\trunik.route(${[
        "app", `"${pattern}"`, name, handler,
        ...(taken.length > 0 ? [`taken = {${taken.join(", ")}}`] : []),
        ...(form ? ["form = true"] : []),
        ...(maxSize !== undefined ? [`max_size = ${String(maxSize.bytes).replace(/\B(?=(\d{3})+$)/g, "_")}`] : []),
        ...(status !== undefined ? [`status = ${status}`] : []),
        ...(says.length > 0 ? [`says = {${says.map(([header, value]) => `{"${header}", ${JSON.stringify(value)}}`).join(", ")}}`] : []),
        ...(content !== undefined && content !== "application/json" ? [`content = "${content}"`] : []),
        ...(page !== undefined ? [`page = "${page}"`] : []),
        ...(takes.length > 0 ? [`takes = {${takes.map((carrier) => CARRIERS[carrier]).join(", ")}}`] : []),
        ...(login !== undefined ? [`login = "${login}"`] : []),
        ...(gives !== undefined ? [`gives = ${CARRIERS[gives]}`] : []),
        ...(hears !== undefined ? [`hears = {${hears}}`] : []),
        ...(before.length > 0 ? [`before = {${before.map(({ step }) => `"${step}"`).join(", ")}}`] : []),
        ...(after.length > 0 ? [`after = {${after.map(({ step }) => `"${step}"`).join(", ")}}`] : []),
        ...(limit !== undefined ? [`at_most = {${limit.times}, "${limit.window}", "${limit.field}"}`] : []),
      ].join(", ")})`),
    ...(queries ? ['\trunik.queries(app, #load_directory("queries"))'] : []),
    // In the sandbox the files would only be copied before every turn.
    ...(web.length > 0 || tables.some(({ data }) => data)
      ? [
        "\twhen ODIN_OS != .Freestanding {",
        ...tables.filter(({ data }) => data).map(({ name, row }) => `\t\trunik.data_rows(app, ${row}, #load("data/${name}.json", string))`),
        ...web.map((folder) => `\t\trunik.web(app, ${JSON.stringify(folder)}, #load_directory(${JSON.stringify(folder)}))`),
        "\t}",
      ]
      : []),
    "}",
  ]);
  blocks.push(["main :: proc() {", "\trunik.run(contract)", "}"]);
  blocks.push([
    "// The sandbox starts here instead.",
    "when ODIN_OS == .Freestanding {",
    "\t@(export)",
    '\tturn :: proc "c" () {',
    "\t\trunik.run(contract)",
    "\t}",
    "}",
  ]);
  return `${blocks.map((lines) => lines.join("\n")).join("\n\n")}\n`;
}

// Writes the file that puts the adapter of the database into the program. It is all that names a database,
// and the module of the sandbox is built without it.
export function writeDatabase({ package: name, database }, runik) {
  return [
    "#+build !freestanding",
    "// Generated from contract.tsp. Do not edit: change contract.tsp and run ./generate.",
    `package ${name}`,
    "",
    `// The database of this app, from @database("${database}"). The handlers do not know which one it is.`,
    `import _ "${runik}/${database}"`,
    "",
  ].join("\n");
}
