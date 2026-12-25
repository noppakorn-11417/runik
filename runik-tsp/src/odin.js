// Writes the Odin file of a contract. The result only depends on the contract, down to the last space.

const comment = (docs, indent = "") => docs.map((line) => `${indent}//${line === "" ? "" : ` ${line}`}`);

const struct = (name, fields) => {
  if (fields.length === 0) return [`${name} :: struct {}`];
  const width = Math.max(...fields.map((field) => field.name.length)) + 2;
  return [
    `${name} :: struct {`,
    ...fields.flatMap(({ name, wire, from, type, rule, fallback, docs }) => {
      const tags = [
        wire !== undefined && wire !== name ? `json:"${wire}"` : "",
        from !== undefined ? `from:"${from}"` : "",
        rule ? `rule:"${rule}"` : "",
        fallback !== undefined ? `default:"${fallback}"` : "",
      ].filter((tag) => tag !== "").join(" ");
      return [...comment(docs ?? [], "\t"), `\t${`${name}:`.padEnd(width)}${type}${tags === "" ? "" : ` \`${tags}\``},`];
    }),
    "}",
  ];
};

const RIGHTS = ["Read", "Create", "Update", "Delete"];
const set = (rights) => `{${rights.map((right) => `.${right}`).join(", ")}}`;

// `queries` says whether the app has a folder queries with SQL in it, and `web` names the folders of web that have
// files.
export function writeOdin({ package: name, token, scalars, enums, models, failures, tables, operations }, runik, queries, web = []) {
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
  for (const { name, pattern, docs, caps, input, data, errors, taken, waits, takes, gives } of operations) {
    const parameters = [`caps: ^${name}_Caps`, ...(input.length > 0 ? [`input: ${name}_Request`] : [])].join(", ");
    const results = [data, errors.length > 0 ? `${name}_Error` : ""].filter((result) => result !== "");
    const returns = results.length === 0 ? "" : results.length === 1 ? ` -> ${results[0]}` : ` -> (${results.join(", ")})`;
    blocks.push([
      `// ${pattern}`,
      ...comment(docs),
      ...(taken.length > 0 ? [`// The framework itself answers ${taken.join(" and ")}, when the value is there already.`] : []),
      ...(gives !== undefined ? [`// The client gets a token with the ${data} in it.`] : []),
      `${name} :: #type proc(${parameters})${returns}`,
      ...struct(`${name}_Caps`, [
        { name: "now", type: "runik.Time" },
        ...(takes.length > 0 ? [{ name: "caller", type: token.model }] : []),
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
        ...(waits ? [{ name: "wait", type: "runik.Wait" }] : []),
      ]),
      ...(input.length > 0 ? struct(`${name}_Request`, input) : []),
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
    ...operations.map(({ pattern, name, handler, taken, page, takes, gives }) =>
      `\trunik.route(${[
        "app", `"${pattern}"`, name, handler,
        ...(taken.length > 0 ? [`taken = {${taken.join(", ")}}`] : []),
        ...(page !== undefined ? [`page = "${page}"`] : []),
        ...(takes.length > 0 ? [`takes = {${takes.map((carrier) => `.${carrier}`).join(", ")}}`] : []),
        ...(gives !== undefined ? [`gives = .${gives}`] : []),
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
