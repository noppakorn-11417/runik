// Writes the Odin file of a contract. The result only depends on the contract, down to the last space.

const comment = (docs, indent = "") => docs.map((line) => `${indent}//${line === "" ? "" : ` ${line}`}`);

const struct = (name, fields) => {
  if (fields.length === 0) return [`${name} :: struct {}`];
  const width = Math.max(...fields.map((field) => field.name.length)) + 2;
  return [
    `${name} :: struct {`,
    ...fields.flatMap(({ name, wire, type, rule, fallback, docs }) => {
      const tags = [
        wire !== undefined && wire !== name ? `json:"${wire}"` : "",
        rule ? `rule:"${rule}"` : "",
        fallback !== undefined ? `default:"${fallback}"` : "",
      ].filter((tag) => tag !== "").join(" ");
      return [...comment(docs ?? [], "\t"), `\t${`${name}:`.padEnd(width)}${type}${tags === "" ? "" : ` \`${tags}\``},`];
    }),
    "}",
  ];
};

export function writeOdin({ package: name, scalars, enums, models, failures, tables, operations }, hetianxia) {
  const blocks = [
    ["// Generated from contract.tsp. Do not edit: change contract.tsp and run ./generate.", `package ${name}`],
    [`import "${hetianxia}"`],
    ...(tables.length > 0 ? [tables.map(({ row }) => `${row}_Id :: distinct hetianxia.Id`)] : []),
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
    blocks.push(failures.flatMap(({ name, status, docs }) => [...comment(docs), `${name} :: distinct hetianxia.Failure(${status})`]));
  }
  for (const { name, pattern, docs, caps, input, data, errors, taken } of operations) {
    const parameters = [`caps: ^${name}_Caps`, ...(input.length > 0 ? [`input: ${name}_Request`] : [])].join(", ");
    const results = [data, errors.length > 0 ? `${name}_Error` : ""].filter((result) => result !== "");
    const returns = results.length === 0 ? "" : results.length === 1 ? ` -> ${results[0]}` : ` -> (${results.join(", ")})`;
    blocks.push([
      `// ${pattern}`,
      ...comment(docs),
      ...(taken.length > 0 ? [`// The framework itself answers ${taken.join(" and ")}, when the value is there already.`] : []),
      `${name} :: #type proc(${parameters})${returns}`,
      ...struct(`${name}_Caps`, [
        { name: "now", type: "hetianxia.Time" },
        ...caps.map(({ table, row, rights }) => ({
          name: table,
          type: `hetianxia.Cap(${row}, ${row}_Id, {${rights.map((right) => `.${right}`).join(", ")}}, ${errors.length > 0 ? `${name}_Error` : "hetianxia.No_Failure"})`,
        })),
      ]),
      ...(input.length > 0 ? struct(`${name}_Request`, input) : []),
      ...(errors.length > 0 ? [`${name}_Error :: union {${errors.join(", ")}}`] : []),
    ]);
  }
  blocks.push([
    "contract :: proc(app: ^hetianxia.App) {",
    ...tables.flatMap(({ name, row, indexes, uniques }) => [
      `\thetianxia.table(app, "${name}", ${row})`,
      ...uniques.map(({ field, failure }) => `\thetianxia.unique(app, ${row}, "${field}"${failure === undefined ? "" : `, ${failure}`})`),
      ...indexes.map((fields) => `\thetianxia.index(app, ${row}, ${fields.map((field) => `"${field}"`).join(", ")})`),
    ]),
    ...operations.map(({ pattern, name, handler, taken }) => `\thetianxia.route(app, "${pattern}", ${name}, ${handler}${taken.length > 0 ? `, taken = {${taken.join(", ")}}` : ""})`),
    "}",
  ]);
  blocks.push(["main :: proc() {", "\thetianxia.run(contract)", "}"]);
  blocks.push([
    "// The sandbox starts here instead.",
    "when ODIN_OS == .Freestanding {",
    "\t@(export)",
    '\tturn :: proc "c" () {',
    "\t\thetianxia.run(contract)",
    "\t}",
    "}",
  ]);
  return `${blocks.map((lines) => lines.join("\n")).join("\n\n")}\n`;
}

// Writes the file that puts the adapter of the database into the program. It is all that names a database,
// and the module of the sandbox is built without it.
export function writeDatabase({ package: name, database }, hetianxia) {
  return [
    "#+build !freestanding",
    "// Generated from contract.tsp. Do not edit: change contract.tsp and run ./generate.",
    `package ${name}`,
    "",
    `// The database of this app, from @database("${database}"). The handlers do not know which one it is.`,
    `import _ "${hetianxia}/${database}"`,
    "",
  ].join("\n");
}
