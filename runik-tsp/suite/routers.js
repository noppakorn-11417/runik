// Gives every app of runik/router_suite a router of its own, and some more apps that it makes up. The result is a package
// of tests, which asks the routers what the suite asks:
//
//	node runik-tsp/suite/routers.js build/routers [seed]
//	odin test build/routers
import { mkdir, readFile, readdir, rm, writeFile } from "node:fs/promises";
import { dirname, join, relative } from "node:path";
import { fileURLToPath } from "node:url";
import { writeRouter } from "../src/router.js";

const [out, seed = "1"] = process.argv.slice(2);
const suite = join(dirname(fileURLToPath(import.meta.url)), "../../runik/router_suite");
const FIELDS = ["a", "b", "c", "d", "e", "f"];
// An app with another method cannot come from a contract, so it has no router.
const METHODS = ["GET", "POST", "PUT", "PATCH", "DELETE"];

// The apps of a text: for each, the operations as the emitter has them. As in the suite, a parameter has the name of its
// place, and two with the same name keep one name. A route that is added before the first request belongs to its app.
function appsOf(text) {
  const apps = [];
  let isAsked = false;
  for (const [kind, first, second = ""] of text.split("\n").map((line) => line.split("\t"))) {
    if (kind === "app") {
      apps.push([]);
      isAsked = false;
    }
    isAsked ||= kind === "ask";
    if (kind !== "route" && !(kind === "add" && second === "opens" && !isAsked)) continue;
    const [method, path] = [first.slice(0, first.indexOf(" ")), first.slice(first.indexOf(" ") + 1)];
    const types = kind === "route" && second !== "" ? second.split(" ") : [];
    const names = [];
    const parts = path.split("/").map((part) => {
      if (!part.startsWith(":") || part.length === 1) return part;
      if (!names.includes(part)) names.push(part);
      return `:${FIELDS[names.indexOf(part)]}`;
    });
    apps.at(-1).push({ pattern: `${method} ${parts.join("/")}`, input: names.map((_, i) => ({ name: FIELDS[i], type: types[i] ?? "string" })) });
  }
  return apps;
}

// Apps whose routes are made of a few words, so that many of them are nearly the same.
function makeUpApps(count) {
  let state = BigInt(seed);
  const below = (n) => {
    state = BigInt.asUintN(64, state * 6364136223846793005n + 1442695040888963407n);
    return Number((state >> 33n) % BigInt(n));
  };
  const any = (list) => list[below(list.length)];
  const WORDS = [":", ":", "a", "b", "ab", "ba", "a-b", "items", "itemz", "item", "item-s", "ค้น", "ค้า", "items-of-more-than-sixteen-letters", "items-of-more-than-sixteen-letterz", ""];
  const lines = [""];
  for (let app = 0; app < count; app++) {
    lines.push("app\tmade up");
    const from = below(10);
    const words = WORDS.slice(from, from + 3 + below(6)).concat(":");
    const known = new Set();
    for (let route = 0; route <= below(40); route++) {
      const parts = Array.from({ length: 1 + below(5) }, () => any(words));
      const line = `${any(["GET", "GET", "POST", "DELETE"])} /${parts.join("/")}`;
      if (known.has(line)) continue;
      known.add(line);
      let place = 0;
      const count = parts.filter((part) => part === ":").length;
      const types = count === 1 ? any(["", "i64", "i32", "bool"]) : count === 2 ? any(["", "i64 i64", "i64 text", "text i64"]) : "";
      lines.push(`route\t${line.replace(/\/:/g, () => `/:${FIELDS[place++]}`)}\t${types}`);
    }
  }
  return `${lines.join("\n")}\n`;
}

await rm(out, { recursive: true, force: true });
await mkdir(out, { recursive: true });
const root = relative(out, join(suite, ".."));

const write = async (kind, text) => {
  const apps = appsOf(text);
  const isPossible = (operations) => operations.every(({ pattern }) => METHODS.includes(pattern.split(" ")[0]));
  for (const [i, operations] of apps.entries()) {
    if (!isPossible(operations)) continue;
    const name = `${kind}_${i}`;
    const odin = writeRouter({ package: "routers", scalars: [], steps: [], operations }, root).replace('@(private = "file")\nrouter ::', `${name} ::`);
    // Each of them would like to be the only one of its program.
    const [, routes] = /routed_by\(router, (0x[0-9a-f]+)\)/.exec(odin);
    await writeFile(join(out, `${name}.odin`), `${odin.slice(0, odin.indexOf("@(init"))}${name.toUpperCase()} :: ${routes}\n`);
  }
  return [
    `${kind} :: proc(app: ^runik.App, number: int) {`,
    "\tswitch number {",
    ...apps.flatMap((operations, i) => isPossible(operations) ? [`\tcase ${i}: app.router = {find = ${kind}_${i}, routes = ${kind.toUpperCase()}_${i}}`] : []),
    "\t}",
    "}",
    "",
  ];
};

const names = (await readdir(suite)).filter((name) => name.endsWith(".tsv")).sort();
const files = (await Promise.all(names.map((name) => readFile(join(suite, name), "utf8")))).join("\n");
const madeUp = makeUpApps(300);
await writeFile(join(out, "made_up.tsv"), madeUp);
await writeFile(join(out, "routers.odin"), [
  "// Written by runik-tsp/suite/routers.js.",
  "package routers",
  "",
  `import "${root}"`,
  `import "${root}/router_suite"`,
  'import "core:testing"',
  "",
  "@(test)",
  "every_request_goes_where_it_should :: proc(t: ^testing.T) {",
  "\trouter_suite.run(t, files)",
  "}",
  "",
  "@(test)",
  "made_up_requests_go_where_the_rule_says :: proc(t: ^testing.T) {",
  "\trouter_suite.compare(t, router_suite.files(), 60, files)",
  "}",
  "",
  "@(test)",
  "made_up_routes_follow_the_rule_too :: proc(t: ^testing.T) {",
  '\trouter_suite.compare(t, {#load("made_up.tsv", string)}, 200, made_up)',
  "}",
  "",
  ...(await write("files", files)),
  ...(await write("made_up", madeUp)),
].join("\n"));
