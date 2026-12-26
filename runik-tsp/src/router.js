// Writes the router of a contract: Odin code that knows the routes of this contract and no others. The words it uses are
// in runik/router.odin. The result only depends on the contract.

const isParameter = (part) => part.startsWith(":") && part.length > 1;

// A text as its bytes, one character for each, because the path of a request is bytes too.
const bytesOf = (text) => String.fromCharCode(...new TextEncoder().encode(text));
const written = (bytes, quote) =>
  quote + [...bytes].map((c) => (c === quote || c === "\\" ? `\\${c}` : c < " " || c > "~" ? `\\x${c.charCodeAt(0).toString(16).padStart(2, "0")}` : c)).join("") + quote;

// The number that runik/router.odin has for the routes of an app: FNV-1a with 64 bits, over each pattern and a line feed.
// The steps are among them, because the contract names them first and the numbers of the operations go on behind them.
export function hashOfRoutes(routes) {
  let hash = 0xcbf29ce484222325n;
  for (const c of bytesOf(routes.map(({ pattern }) => `${pattern}\n`).join(""))) {
    hash = BigInt.asUintN(64, (hash ^ BigInt(c.charCodeAt(0))) * 0x100000001b3n);
  }
  return `0x${hash.toString(16).padStart(16, "0")}`;
}

// The parts of all paths as a tree. A node is what can come behind the parts that lead to it: other fixed parts, one
// parameter whatever it is called, and the operations of the path that ends there.
function treeOf(operations, first, isInteger) {
  const node = () => ({ fixed: new Map(), parameter: undefined, isNumber: true, path: "", routes: [] });
  const root = node();
  for (const [i, { pattern, input }] of operations.entries()) {
    const [method, path] = pattern.split(" ");
    let here = root;
    for (const part of path.split("/").slice(1)) {
      if (isParameter(part)) {
        here.parameter ??= node();
        here.isNumber &&= isInteger(input.find(({ name, wire }) => (wire ?? name) === part.slice(1))?.type);
        here = here.parameter;
      } else {
        if (!here.fixed.has(part)) here.fixed.set(part, node());
        here = here.fixed.get(part);
      }
    }
    if (here.path === "") here.path = path;
    // Whoever asks for a WebSocket sends a GET.
    here.routes.push({ method: method === "WS" ? "GET" : method, number: first + i });
  }
  return root;
}

// What an address can do, as `match` in runik/turn.odin says it: a HEAD is a GET without the body, and nobody has to write a
// handler for OPTIONS.
const allowOf = (routes) => [...routes.flatMap(({ method }) => (method === "GET" ? ["GET", "HEAD"] : [method])), "OPTIONS"].join(", ");

export function writeRouter({ package: name, scalars, steps, operations }, runik) {
  const INTEGERS = ["i8", "i16", "i32", "i64", "u8", "u16", "u32"];
  // An own type for a number counts as well, and so does the id of a table. With a text the router is slower, not wrong.
  const isInteger = (type = "") =>
    INTEGERS.includes(type) || type.endsWith("_Id") || scalars.some((scalar) => scalar.name === type && isInteger(scalar.type));

  const lines = [];
  let ends = 0;
  const plus = ([base, more], count) => [base, more + count];
  const place = ([base, more]) => (base === "" ? `${more}` : more === 0 ? base : `${base} + ${more}`);

  // Each place in the path is the end of a part that has no fixed length, and how many bytes come behind it.
  const comeTo = (node, at, depth, tab) => {
    if (node.routes.length > 0) {
      lines.push(`${tab}if runik.ends(target, ${place(at)}) { // ${node.path}`, `${tab}\tfound.end = ${place(at)}`);
      for (const { method, number } of node.routes) lines.push(`${tab}\tif method == .${method} {return ${number}}`);
      lines.push(`${tab}\trunik.other_methods(found, "${allowOf(node.routes)}")`, `${tab}}`);
    }
    if (node.fixed.size > 0 || node.parameter !== undefined) {
      lines.push(`${tab}if runik.goes_on(target, ${place(at)}) {`);
      goOn(node, at, depth, `${tab}\t`);
      lines.push(`${tab}}`);
    }
  };

  // Behind a slash the fixed parts come first, because they win. Fixed parts that only lead to each other are one text.
  const goOn = (node, at, depth, tab) => {
    const texts = [...node.fixed].map(([part, next]) => {
      let text = bytesOf(`/${part}`);
      while (next.routes.length === 0 && next.parameter === undefined && next.fixed.size === 1) {
        const [[more, behind]] = next.fixed;
        text += bytesOf(`/${more}`);
        next = behind;
      }
      return { text, next };
    });
    pick(texts, at, depth, tab);
    if (node.parameter === undefined) return;
    const [from, to] = [plus(at, 1), `end_${++ends}`];
    lines.push(`${tab}if ${to} := runik.${node.isNumber ? "number" : "text"}_part(target, ${place(from)}, &found.values[${depth}]); ${to} > ${place(from)} {`);
    comeTo(node.parameter, [to, 0], depth + 1, `${tab}\t`);
    lines.push(`${tab}}`);
  };

  // One or two texts are compared as they are. Of more, the byte that tells most of them apart picks some.
  const pick = (texts, at, depth, tab) => {
    if (texts.length > 2) {
      const shortest = Math.min(...texts.map(({ text }) => text.length));
      const kinds = Array.from({ length: shortest }, (_, i) => new Set(texts.map(({ text }) => text[i])).size);
      const best = kinds.indexOf(Math.max(...kinds));
      if (kinds[best] > 1) {
        lines.push(`${tab}if len(target) > ${place(plus(at, best))} {`);
        halve(texts, best, at, depth, `${tab}\t`);
        lines.push(`${tab}}`);
        return;
      }
    }
    for (const { text, next } of texts) {
      lines.push(`${tab}if runik.has_text(target, ${place(at)}, ${written(text, '"')}) {`);
      comeTo(next, plus(at, text.length), depth, `${tab}\t`);
      lines.push(`${tab}}`);
    }
  };

  const halve = (texts, best, at, depth, tab) => {
    const kinds = [...new Set(texts.map(({ text }) => text[best]))].sort();
    if (kinds.length === 1) return pick(texts, at, depth, tab);
    const middle = kinds[kinds.length >> 1];
    lines.push(`${tab}if target[${place(plus(at, best))}] < ${written(middle, "'")} {`);
    halve(texts.filter(({ text }) => text[best] < middle), best, at, depth, `${tab}\t`);
    lines.push(`${tab}} else {`);
    halve(texts.filter(({ text }) => text[best] >= middle), best, at, depth, `${tab}\t`);
    lines.push(`${tab}}`);
  };

  comeTo({ ...treeOf(operations, steps.length, isInteger), routes: [] }, ["", 0], 0, "\t");
  return [
    "#+build !freestanding",
    "// Generated from contract.tsp. Do not edit: change contract.tsp and run ./generate.",
    `package ${name}`,
    "",
    `import "${runik}"`,
    "",
    "// router finds the operation for a request, by its number in the contract.",
    '@(private = "file")',
    'router :: proc "contextless" (target: string, method: runik.Method, found: ^runik.Found) -> int {',
    '\tfound.allow = ""',
    ...lines,
    "\treturn -1",
    "}",
    "",
    '@(init, private = "file")',
    'use_router :: proc "contextless" () {',
    `\trunik.routed_by(router, ${hashOfRoutes([...steps, ...operations])})`,
    "}",
    "",
  ].join("\n");
}
