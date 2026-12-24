// Reads a program into the plain description that odin.js writes out. Everything the framework cannot do
// is refused here, with the place in the .tsp file, so that nothing is promised and then not kept.

import {
  getDoc,
  getMaxItemsAsNumeric,
  getMaxLengthAsNumeric,
  getMaxValueAsNumeric,
  getMaxValueForScalar,
  getMinItemsAsNumeric,
  getMinLengthAsNumeric,
  getMinValueAsNumeric,
  getMinValueForScalar,
  isArrayModelType,
  isNullType,
  isRecordModelType,
  isTemplateDeclaration,
  isTemplateInstance,
  isVoidType,
} from "@typespec/compiler";
import { getAllHttpServices } from "@typespec/http";
import { KEYWORDS, isPlain, snake, typeName } from "./names.js";

const SCALARS = {
  string: "string",
  boolean: "bool",
  int8: "i8",
  int16: "i16",
  int32: "i32",
  int64: "i64",
  uint8: "u8",
  uint16: "u16",
  uint32: "u32",
  float32: "f32",
  float64: "f64",
  utcDateTime: "hetianxia.Time",
};

// What to write instead of a scalar that has no exact counterpart.
const INSTEAD = {
  integer: "int64",
  safeint: "int64",
  uint64: "int64",
  float: "float64",
  numeric: "float64",
  decimal: "an int64 that counts the smallest unit",
  decimal128: "an int64 that counts the smallest unit",
  offsetDateTime: "utcDateTime",
  plainDate: "utcDateTime",
  plainTime: "an int32 that counts minutes",
  duration: "an int64 that counts seconds",
  bytes: "string",
  url: "string",
};

// The decorators whose meaning the framework or the OpenAPI document keeps.
const DOCS = ["@doc", "@summary", "@docFromCommentDecorator"];
const KNOWN = {
  Namespace: [...DOCS, "@service", "@route", "@server", "@tag"],
  Interface: [...DOCS, "@route", "@tag"],
  Operation: [
    ...DOCS, "@route", "@tag", "@returnsDoc", "@errorsDoc", "@get", "@put", "@post", "@patch", "@delete",
    "@reads", "@creates", "@updates", "@deletes",
  ],
  Model: [...DOCS, "@table"],
  Enum: DOCS,
  EnumMember: DOCS,
  Scalar: DOCS,
  ModelProperty: [...DOCS, "@path", "@query", "@body", "@minLength", "@maxLength", "@minValue", "@maxValue", "@minItems", "@maxItems"],
};
const LATER = { "@owner": "phase 2", "@unique": "phase 2", "@calls": "phase 2", "@useAuth": "phase 2", "@secret": "phase 2" };

const RIGHTS = ["Read", "Create", "Update", "Delete"];
const BODILESS = ["get", "delete", "head"];

export function readContract(program, lib) {
  // Point at the name of a thing: with decorators above it, it starts some lines earlier.
  const report = (code) => (target, message) =>
    lib.reportDiagnostic(program, { code, format: { message }, target: target.node?.id ?? target });
  const refuse = report("unsupported");
  const contradict = report("contradiction");

  const [services, diagnostics] = getAllHttpServices(program);
  program.reportDiagnostics(diagnostics);
  const declared = services.filter((service) => service.namespace.name !== "");
  if (declared.length !== 1) {
    refuse(program.getGlobalNamespaceType(), `a contract has one namespace with @service, this one has ${declared.length}`);
    return undefined;
  }
  const { namespace, operations } = declared[0];
  const tableNames = program.stateMap(lib.stateKeys.tables);
  const rights = program.stateMap(lib.stateKeys.rights);

  // Everything ends up in one Odin package, so two things cannot have one name there.
  const taken = new Map([["contract", undefined], ["main", undefined], ["hetianxia", undefined]]);
  const claim = (name, target) => {
    if (taken.has(name)) contradict(target, `${name} is already the name of something else in the generated file`);
    taken.set(name, target);
    return name;
  };

  const docs = (type) => getDoc(program, type)?.trim().split("\n").map((line) => line.trim()) ?? [];

  const checkDecorators = (type) => {
    for (const { definition, decorator, node } of type.decorators ?? []) {
      const name = definition?.name ?? `@${decorator.name.replace(/^\$/, "")}`;
      if (KNOWN[type.kind]?.includes(name)) continue;
      if (type.kind === "Scalar") refuse(node ?? type, `put ${name} on the fields that have this type`);
      else refuse(node ?? type, LATER[name] ? `${name} comes with ${LATER[name]} of the plan` : `the framework cannot do ${name}`);
    }
  };

  const isFailure = (type) =>
    type.kind === "Model" && isTemplateInstance(type) && type.name === "Failure" && type.namespace?.name === "Hetianxia";

  const isId = (type) => type.kind === "Scalar" && type.name === "Id" && type.namespace?.name === "Hetianxia";

  // The type of the ids of a table, when this is the field `id` of its rows, or a copy that `...` made of it.
  const idOf = (property) => {
    for (let at = property; at; at = at.sourceProperty) {
      if (at.name === "id" && at.model && tableNames.has(at.model) && models.has(at.model)) return `${models.get(at.model)}_Id`;
    }
    return undefined;
  };

  // The Odin type of a field, a response or an element. After a mistake it goes on as if it were an int.
  const odinType = (type, target) => {
    switch (type.kind) {
      case "ModelProperty": // as in `after: Note.id`
        if (idOf(type)) return idOf(type);
        refuse(target, `only the id of a table can be named like this, as in Note.id: write the type of ${type.name} itself`);
        return "int";
      case "Scalar":
        if (isId(type)) {
          if (target.kind === "ModelProperty" && idOf(target)) return idOf(target);
          contradict(target, "say whose id this is, as in Note.id");
          return "int";
        }
        if (type.namespace?.name === "TypeSpec" && SCALARS[type.name]) return SCALARS[type.name];
        if (scalars.has(type)) return scalars.get(type);
        refuse(target, INSTEAD[type.name] && type.namespace?.name === "TypeSpec"
          ? `the framework has no ${type.name}: use ${INSTEAD[type.name]}`
          : `the framework cannot hold ${type.name}, which is not declared in the service`);
        return "int";
      case "Enum":
        if (enums.has(type)) return enums.get(type);
        break;
      case "Model":
        if (isArrayModelType(type)) return `[]${odinType(type.indexer.value, target)}`;
        if (isRecordModelType(type)) {
          refuse(target, "the framework has no maps: use a list of models that have a name and a value");
          return "int";
        }
        if (models.has(type)) return models.get(type);
        if (failures.has(type) || isFailure(type)) {
          contradict(target, "a failure is something to return, not something to keep");
          return "int";
        }
        if (type.name === "") {
          refuse(target, "give this model a name");
          return "int";
        }
        if (isTemplateInstance(type)) {
          refuse(target, `give this model a name, as in: model ${type.name}Of... is ${type.name}<...>`);
          return "int";
        }
        break;
      case "Union":
        refuse(target, [...type.variants.values()].some((variant) => isNullType(variant.type))
          ? "the framework has no null: make the field optional with ?"
          : "the framework has no unions here: use an enum for a choice of words, or a model with optional fields");
        return "int";
    }
    const isElsewhere = type.kind === "Model" || type.kind === "Enum";
    refuse(target, `the framework cannot hold ${type.name ?? `a ${type.kind.toLowerCase()}`}${isElsewhere ? ", which is not declared in the service" : ""}`);
    return "int";
  };

  // rule:"min=1 max=80". One pair of words serves numbers, the length of a text and the size of a list.
  const rules = (property) => {
    const limit = (word, ...numbers) => {
      const number = numbers.find((candidate) => candidate !== undefined);
      if (number === undefined) return [];
      if (number.asNumber() === null) refuse(property, `the limit ${number} is too precise to compare with`);
      return [`${word}=${number}`];
    };
    return [
      ...limit("min", getMinLengthAsNumeric(program, property), getMinItemsAsNumeric(program, property), getMinValueAsNumeric(program, property)),
      ...limit("max", getMaxLengthAsNumeric(program, property), getMaxItemsAsNumeric(program, property), getMaxValueAsNumeric(program, property)),
    ].join(" ");
  };

  // A default is written the way it would stand in a URL, which the framework can read already.
  const readDefault = (property) => {
    const { valueKind, value } = property.defaultValue;
    let text;
    switch (valueKind) {
      case "StringValue": text = value; break;
      case "BooleanValue": text = String(value); break;
      case "NumericValue": text = value.toString(); break;
      case "EnumValue": text = value.name; break;
    }
    // It ends up in the tag of a field, where Odin does not take anything apart.
    if (text === undefined || text.includes("`") || JSON.stringify(text) !== `"${text}"`) {
      refuse(property, "a default is a number, true or false, a word of an enum, or a text without quotes, \\ and line breaks");
      return "";
    }
    const size = valueKind === "StringValue" ? [...value].length : valueKind === "NumericValue" ? value.asNumber() : undefined;
    const least = getMinLengthAsNumeric(program, property) ?? getMinValueAsNumeric(program, property);
    const most = getMaxLengthAsNumeric(program, property) ?? getMaxValueAsNumeric(program, property);
    if (size < least?.asNumber() || size > most?.asNumber()) contradict(property, `the default ${JSON.stringify(text)} breaks the limits of ${property.name}`);
    return text;
  };

  const readField = (property, { wire = property.name, isInput = false } = {}) => {
    checkDecorators(property);
    let name = snake(property.name);
    if (KEYWORDS.has(name)) name += "_";
    if (!isPlain(name)) refuse(property, `${property.name} cannot be the name of a field: use letters and digits`);
    const hasDefault = property.defaultValue !== undefined;
    if (hasDefault && !isInput) refuse(property, "only what a client sends can have a default");
    const type = odinType(property.type, property);
    if (getMinValueForScalar(program, property) ?? getMaxValueForScalar(program, property)) refuse(property, "the framework cannot limit a time");
    return {
      name,
      wire,
      type: property.optional && !hasDefault ? `Maybe(${type})` : type,
      rule: rules(property),
      fallback: hasDefault ? readDefault(property) : undefined,
      docs: docs(property),
    };
  };

  const readFields = (model) => {
    const fields = [...model.properties.values()].map((property) => readField(property, { isInput: bodies.has(model) }));
    const names = new Set();
    for (const [i, property] of [...model.properties.values()].entries()) {
      if (names.has(fields[i].name)) contradict(property, `two fields are called ${fields[i].name} in Odin`);
      names.add(fields[i].name);
    }
    return fields;
  };

  // Names first, because models refer to each other in any order.
  const bodies = new Set(operations.map(({ parameters }) => parameters.body?.type));
  const scalars = new Map();
  const enums = new Map();
  const models = new Map();
  const failures = new Map();
  const namespaces = [];
  const visit = (space) => {
    namespaces.push(space);
    checkDecorators(space);
    for (const type of space.enums.values()) enums.set(type, claim(typeName(type.name), type));
    for (const type of space.models.values()) {
      if (isTemplateDeclaration(type)) continue;
      if (type.sourceModel && isFailure(type.sourceModel)) failures.set(type, claim(typeName(type.name), type));
      else models.set(type, claim(typeName(type.name), type));
      if (tableNames.has(type) && models.has(type)) claim(`${models.get(type)}_Id`, type);
    }
    for (const type of space.unions.values()) refuse(type, "the framework has no unions: use an enum for a choice of words");
    for (const type of space.scalars.values()) scalars.set(type, claim(typeName(type.name), type));
    for (const type of space.interfaces.values()) if (!isTemplateDeclaration(type)) checkDecorators(type);
    for (const child of space.namespaces.values()) visit(child);
  };
  visit(namespace);

  const contract = { package: snake(namespace.name), scalars: [], enums: [], models: [], failures: [], tables: [], operations: [] };

  // A type of its own for a number or a text, so that a price is not a count.
  for (const [type, name] of scalars) {
    checkDecorators(type);
    const base = type.baseScalar;
    if (!base) refuse(type, `say what ${type.name} is made of, as in: scalar Money extends int64`);
    else if (isId(base)) contradict(type, "every table has a type for its ids already, as in Note.id");
    else if (base.name === "utcDateTime") refuse(type, "a time is always a utcDateTime");
    else contract.scalars.push({ name, docs: docs(type), type: odinType(base, type) });
  }

  for (const [type, name] of enums) {
    checkDecorators(type);
    const members = [...type.members.values()];
    for (const member of members) {
      checkDecorators(member);
      if (KEYWORDS.has(member.name)) refuse(member, `${member.name} is a word of Odin: choose another name`);
      else if (!/^[A-Za-z_][A-Za-z0-9_]*$/.test(member.name)) refuse(member, `${member.name} cannot be a name in Odin: use letters, digits and _`);
      if (member.value !== undefined && member.value !== member.name) refuse(member, "a member of an enum stands for its own name");
    }
    contract.enums.push({ name, docs: docs(type), members: members.map((member) => ({ name: member.name, docs: docs(member) })) });
  }

  for (const [type, name] of models) {
    checkDecorators(type);
    if (type.baseModel) refuse(type, `the framework has no inheritance: write \`...${type.baseModel.name}\` to take over its fields`);
    if (type.indexer) refuse(type, "the framework has no maps: use a list of models that have a name and a value");
    contract.models.push({ name, docs: docs(type), fields: readFields(type) });
  }

  for (const [type, name] of failures) {
    checkDecorators({ ...type, decorators: type.decorators.filter(({ definition }) => definition?.name !== "@error") });
    const [status, code] = type.sourceModel.templateMapper.args.map((arg) => arg.value ?? arg.type?.value);
    if (!Number.isInteger(status) || status < 400 || status > 499) {
      contradict(type, `a failure is the client's to solve, so its status is 400 to 499 and not ${status}`);
    }
    if (code !== snake(type.name)) contradict(type, `the code of ${type.name} is "${snake(type.name)}", not "${code}"`);
    if (type.properties.size > 3) refuse(type, "a failure has a message and nothing else");
    contract.failures.push({ name, status, docs: docs(type) });
  }

  const tables = new Map();
  for (const [type, table] of tableNames) {
    if (!models.has(type)) {
      refuse(type, "a table belongs in the namespace of the service");
      continue;
    }
    if (!isPlain(table) || KEYWORDS.has(table) || table === "now") refuse(type, `${table} cannot be the name of a table`);
    if ([...tables.values()].includes(table)) contradict(type, `two models are stored in the table ${table}`);
    const id = type.properties.get("id");
    if (!id || id.optional || !isId(id.type)) {
      contradict(id ?? type, `the rows of ${table} need a field \`id: Id\``);
    }
    tables.set(type, table);
  }
  const inOrder = [...models.keys()].filter((type) => tables.has(type));
  contract.tables = inOrder.map((type) => ({ name: tables.get(type), row: models.get(type) }));

  for (const http of operations) {
    const operation = readOperation(http);
    contract.operations.push(operation);
  }
  return contract;

  function readOperation(http) {
    const op = http.operation;
    checkDecorators(op);
    const verb = http.verb;
    const name = claim(typeName(`${op.interface?.name ?? op.namespace.name}_${op.name}`), op);
    const handler = name.toLowerCase();
    claim(handler, op);

    for (const segment of http.path.split("/")) {
      if (/[{}]/.test(segment) && !/^\{[A-Za-z_][A-Za-z0-9_]*\}$/.test(segment)) {
        refuse(op, `${segment}: a parameter takes up a whole part of the path, and its name is letters and digits`);
      }
    }
    if (/\{[+/#.;]/.test(http.uriTemplate)) refuse(op, "a parameter stands for one part of the path and nothing more");
    if (verb === "head") refuse(op, "the framework cannot do HEAD");

    return {
      name,
      handler,
      pattern: `${verb.toUpperCase()} ${http.path.replace(/\{([^}]+)\}/g, ":$1")}`,
      docs: docs(op),
      caps: readCaps(op, verb),
      input: readInput(http),
      ...readAnswers(op),
    };
  }

  function readCaps(op, verb) {
    const granted = rights.get(op) ?? [];
    for (const { right, model } of granted) {
      if (!tables.has(model)) contradict(op, `@${{ Read: "reads", Create: "creates", Update: "updates", Delete: "deletes" }[right]}(${model.name}): ${model.name} has no @table`);
      if (verb === "get" && right !== "Read") contradict(op, `a GET changes nothing, so it cannot have the right to ${right.toLowerCase()} ${model.name}`);
    }
    return inOrder
      .map((type) => ({
        table: tables.get(type),
        row: models.get(type),
        rights: RIGHTS.filter((right) => granted.some((grant) => grant.model === type && grant.right === right)),
      }))
      .filter(({ rights }) => rights.length > 0);
  }

  // Path, query and body come together in one struct. The framework takes the query of a GET or DELETE and
  // the body of everything else, so each field has one place.
  function readInput(http) {
    const isBodiless = BODILESS.includes(http.verb);
    const fields = [];
    const names = new Map();
    const add = (property, wire, parameter = property) => {
      const field = readField(property, { wire, isInput: true });
      if (names.has(field.name) || [...names.values()].includes(field.wire)) contradict(parameter, `two parts of the input are called ${field.name}`);
      names.set(field.name, field.wire);
      fields.push(field);
    };
    const needsScalar = (property) => {
      if (!["Scalar", "Enum", "ModelProperty"].includes(property.type.kind)) refuse(property, "a part of the URL is one number, text, bool, enum or time");
    };

    for (const property of http.operation.parameters.properties.values()) {
      const part = http.parameters.properties.find((candidate) => candidate.property === property);
      switch (part?.kind) {
        case "path":
          needsScalar(property);
          if (property.optional) refuse(property, "a part of the path is always there");
          add(property, part.options.name);
          break;
        case "query":
          needsScalar(property);
          if (!isBodiless) refuse(property, `a ${http.verb.toUpperCase()} takes its input from the path and the body: drop @query`);
          add(property, part.options.name);
          break;
        case "body":
        case "bodyRoot":
          if (isBodiless) refuse(property, `a ${http.verb.toUpperCase()} has no body: use @query`);
          if (!models.has(property.type)) {
            refuse(property, "the body is a model with a name");
            break;
          }
          if (property.optional) refuse(property, "a body is always there: make its fields optional instead");
          for (const inner of property.type.properties.values()) add(inner, inner.name, property);
          break;
        case "bodyProperty":
          if (isBodiless) refuse(property, `a ${http.verb.toUpperCase()} has no body: put @query before ${property.name}`);
          add(property, property.name);
          break;
        default:
          refuse(property, `the framework cannot read ${part?.kind ?? "this"} into the input: use the path, the query or the body`);
      }
    }
    return fields;
  }

  function readAnswers(op) {
    const parts = [];
    const flatten = (type) => {
      if (type.kind === "Union" && type.name === undefined) for (const variant of type.variants.values()) flatten(variant.type);
      else parts.push(type);
    };
    flatten(op.returnType);

    const errors = [];
    const answers = [];
    for (const type of parts) {
      if (failures.has(type)) errors.push(failures.get(type));
      else if (isFailure(type)) refuse(op, "give this failure a name, as in: model NotFound is Failure<404, \"not_found\">");
      else answers.push(type);
    }
    if (answers.length !== 1) {
      contradict(op, answers.length === 0 ? "say what it answers when it succeeds: a model, a list, or void" : "it answers with one thing when it succeeds");
      return { data: "", errors };
    }
    // TypeSpec sends a bare value as text/plain, and the framework only sends JSON.
    if (["Scalar", "Enum", "ModelProperty"].includes(answers[0].kind)) refuse(op, "answer with a model or a list: a value on its own has no name and cannot grow");
    return { data: isVoidType(answers[0]) ? "" : odinType(answers[0], op), errors };
  }
}
