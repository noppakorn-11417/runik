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
  getSourceLocation,
  getTypeName,
  isArrayModelType,
  isNullType,
  isRecordModelType,
  isTemplateDeclaration,
  isTemplateInstance,
  isVoidType,
} from "@typespec/compiler";
import {
  getAllHttpServices,
  getAuthentication,
  getAuthenticationForOperation,
  getHeaderFieldName,
  getStatusCodes,
  isBody,
  isBodyRoot,
  isHeader,
  isStatusCode,
} from "@typespec/http";
import { KEYWORDS, TYPES, isId, isPlain, snake, typeName } from "./names.js";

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
  utcDateTime: "runik.Time",
  bytes: "runik.Bytes",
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
  url: "string",
};

// The decorators whose meaning the framework or the OpenAPI document keeps.
const DOCS = ["@doc", "@summary", "@docFromCommentDecorator"];
const KNOWN = {
  Namespace: [...DOCS, "@service", "@route", "@server", "@tag", "@database", "@useAuth", "@before", "@after"],
  Interface: [...DOCS, "@route", "@tag", "@useAuth", "@before", "@after"],
  Operation: [
    ...DOCS, "@route", "@tag", "@returnsDoc", "@errorsDoc", "@get", "@put", "@post", "@patch", "@delete",
    "@reads", "@creates", "@updates", "@deletes", "@page", "@waits", "@form", "@maxSize", "@messages", "@tells", "@hashes", "@atMost", "@useAuth", "@before", "@after",
  ],
  // An operation with @step, and its parameters.
  Step: [...DOCS, "@step", "@every", "@reads", "@creates", "@updates", "@deletes", "@tells", "@hashes", "@useAuth"],
  StepParameter: [...DOCS, "@answer"],
  AllHeaders: [...DOCS, "@headers"],
  // A header that a step reads, and a part of an answer that is more than a body.
  StepHeader: [...DOCS, "@header", "@minLength", "@maxLength", "@minValue", "@maxValue"],
  AnswerPart: [...DOCS, "@statusCode", "@header", "@body", "@bodyRoot"],
  Model: [...DOCS, "@table", "@data", "@index", "@token"],
  Enum: DOCS,
  EnumMember: DOCS,
  Scalar: DOCS,
  ModelProperty: [...DOCS, "@path", "@query", "@header", "@body", "@minLength", "@maxLength", "@minValue", "@maxValue", "@minItems", "@maxItems", "@unique", "@index"],
};
const LATER = ["@owner", "@calls", "@secret"];

// The fields that the caps of an operation have besides its tables and what its steps give.
const OF_CAPS = ["now", "sql", "wait", "caller", "operation", "passwords", "so_far", "sent"];

// What PASETO keeps for itself in a token.
const TAKEN_CLAIMS = ["iss", "sub", "aud", "exp", "nbf", "iat", "jti"];

// The headers of a request that an app cannot read, each with the reason. Authorization is one of them in an app with
// tokens.
const OF_CONNECTION = "is about the connection, and not for an app";
const NOT_READ = {
  "cookie": "has the token of the caller in it, and a handler never sees one",
  "authorization": "has the token of the caller in it, and a handler never sees one",
  "host": "says whatever a client likes, and a link that is made of it leads to another site",
  "content-type": "is for the framework, which reads the body",
  "content-encoding": "is for the framework, which reads the body",
  ...Object.fromEntries(["content-length", "transfer-encoding", "connection", "upgrade", "expect", "keep-alive", "te", "trailer", "proxy-connection"].map((name) => [name, OF_CONNECTION])),
};

// The headers of an answer that the framework writes itself.
const NOT_WRITTEN = [
  "accept-ranges", "allow", "connection", "content-encoding", "content-length", "content-range", "date", "keep-alive", "retry-after",
  "set-cookie", "trailer", "transfer-encoding", "upgrade", "vary", "www-authenticate", "x-request-id",
];

// How an operation can succeed: with these, and with all from 200 to 299.
const REDIRECTS = [301, 302, 303, 307, 308];

const RIGHTS = ["Read", "Create", "Update", "Delete"];
const MOST_PARAMETERS = 16; // MOST_PARAMS in runik/router.odin
const BODILESS = ["get", "delete", "head"];
const VERBS = ["@get", "@put", "@post", "@patch", "@delete", "@head"];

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
  const dataNames = program.stateMap(lib.stateKeys.data);
  const rights = program.stateMap(lib.stateKeys.rights);
  const indexes = program.stateMap(lib.stateKeys.indexes);
  const uniques = program.stateMap(lib.stateKeys.uniques);
  const pages = program.stateMap(lib.stateKeys.pages);
  const waits = program.stateSet(lib.stateKeys.waits);
  const forms = program.stateSet(lib.stateKeys.forms);
  const sizes = program.stateMap(lib.stateKeys.sizes);
  const messages = program.stateSet(lib.stateKeys.messages);
  const hears = program.stateMap(lib.stateKeys.hears);
  const tells = program.stateMap(lib.stateKeys.tells);
  const hashes = program.stateSet(lib.stateKeys.hashes);
  const limits = program.stateMap(lib.stateKeys.limits);
  const tokens = program.stateMap(lib.stateKeys.tokens);
  const holdsCaller = program.stateMap(lib.stateKeys.holds);
  const stepOps = program.stateSet(lib.stateKeys.steps);
  const ages = program.stateMap(lib.stateKeys.ages);
  const runBefore = program.stateMap(lib.stateKeys.before);
  const runAfter = program.stateMap(lib.stateKeys.after);
  const wantAnswer = program.stateSet(lib.stateKeys.answers);
  const wantHeaders = program.stateSet(lib.stateKeys.headers);
  const database = program.stateMap(lib.stateKeys.database).get(namespace);

  // Everything ends up in one Odin package, so two things cannot have one name there.
  const taken = new Map([["contract", undefined], ["main", undefined], ["runik", undefined]]);
  const claim = (name, target) => {
    if (taken.has(name)) contradict(target, `${name} is already the name of something else in the generated file`);
    taken.set(name, target);
    return name;
  };

  const docs = (type) => getDoc(program, type)?.trim().split("\n").map((line) => line.trim()) ?? [];

  const checkDecorators = (type, kind = type.kind) => {
    for (const { definition, decorator, node } of type.decorators ?? []) {
      const name = definition?.name ?? `@${decorator.name.replace(/^\$/, "")}`;
      if (KNOWN[kind]?.includes(name)) continue;
      if (kind === "Step") contradict(node ?? type, `a step cannot have ${name}: it is a part of the operations that name it`);
      else if (kind === "StepParameter") contradict(node ?? type, `a parameter of a step cannot have ${name}: it comes from the input of an operation, and that says it`);
      else if (name === "@answer") contradict(node ?? type, "@answer belongs on a parameter of a step");
      else if (name === "@headers") contradict(node ?? type, "@headers belongs on a parameter of an operation");
      else if (name === "@every") contradict(node ?? type, "@every belongs on a step, next to @step");
      else if (type.kind === "Scalar") refuse(node ?? type, `put ${name} on the fields that have this type`);
      else refuse(node ?? type, LATER.includes(name) ? `${name} is planned, and not there yet` : `the framework cannot do ${name}`);
    }
  };

  const isFailure = (type) =>
    type.kind === "Model" && isTemplateInstance(type) && type.name === "Failure" && type.namespace?.name === "Runik";

  const isId = (type) => type.kind === "Scalar" && type.name === "Id" && type.namespace?.name === "Runik";

  const isPassword = (type) => type.kind === "Scalar" && type.name === "Password" && type.namespace?.name === "Runik";

  const isFile = (type) => type.kind === "Model" && type.name === "File" && type.namespace?.name === "Http" && type.namespace.namespace?.name === "TypeSpec";

  const isHeaderList = (type) => type.kind === "Model" && isArrayModelType(type) && type.indexer.value.name === "Header" && type.indexer.value.namespace?.name === "Runik";

  // A stream is a list with another name. To the handler each piece of it is a list, or bytes.
  const isStream = (type) => type.kind === "Model" && type.name === "Stream" && type.namespace?.name === "Runik";
  const pieceOf = (type) => isBytes(type.indexer.value) ? type.indexer.value : type.sourceModel;

  // The models that this one has its properties from, with `&`, `...` or `is`, and those that they have theirs from. What is
  // made of a token or a file in this way is neither, and TypeSpec keeps nothing of it but the properties.
  const madeOf = (type) => (type.kind === "Model" ? type.sourceModels : []).flatMap(({ model }) => [model, ...madeOf(model)]);

  // The type of the ids of a table, when this is the field `id` of its rows, or a copy that `...` made of it.
  const idOf = (property) => {
    for (let at = property; at; at = at.sourceProperty) {
      if (at.name === "id" && at.model && (tableNames.has(at.model) || dataNames.has(at.model)) && models.has(at.model)) return `${models.get(at.model)}_Id`;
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
        if (isPassword(type)) return "runik.Password"; // where one may be is looked at below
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
        if (isStream(type)) {
          contradict(target, "a Stream is a whole body or a whole answer, and nothing to keep: write it behind @body, or as what the operation answers");
          return "int";
        }
        if (isHeaderList(type) && wantHeaders.has(target)) return "[]runik.Header";
        if (isArrayModelType(type)) return `[]${odinType(type.indexer.value, target)}`;
        if (isRecordModelType(type)) {
          refuse(target, "the framework has no maps: use a list of models that have a name and a value");
          return "int";
        }
        if (isFile(type)) {
          if (type.templateMapper?.args.some((arg, i) => getTypeName(arg.type ?? arg) !== ["string", "bytes"][i])) refuse(target, "the framework takes any File: look at its content_type in the handler");
          return "runik.File";
        }
        if (models.has(type)) {
          if (isMoreThanBody(type)) contradict(target, `${type.name} has a status or headers, so it is a whole answer, and nothing to keep`);
          return models.get(type);
        }
        if (holdsCaller.has(type)) {
          contradict(target, `a token is a whole answer, and nothing to keep: write ${holdsCaller.get(type).name} for what is in it`);
          return "int";
        }
        if (failures.has(type) || isFailure(type)) {
          contradict(target, "a failure is something to return, not something to keep");
          return "int";
        }
        if (hears.has(type)) {
          contradict(target, "a Live is a whole answer, and nothing to keep");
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
      case "Intrinsic":
        // Any JSON at all, which the handler takes apart with a switch.
        if (type.name === "unknown") return "runik.Json";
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

  const readField = (property, { wire = property.name, isInput = false, kind = property.kind } = {}) => {
    checkDecorators(property, kind);
    let name = snake(property.name);
    if (KEYWORDS.has(name) || TYPES.has(name)) name += "_";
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
      isOneValue: ["Scalar", "Enum", "ModelProperty"].includes(property.type.kind) && !isBytes(property.type),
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

  // TypeSpec has things in the order in which it came by them, and what the @useAuth of the namespace names comes
  // before the rest. Here they are as they stand in the contract: the ids of the first table begin with 1 in a story.
  const files = [...program.sourceFiles.keys()];
  const place = (type) => {
    const { file, pos } = getSourceLocation(type);
    return [files.indexOf(file.path), pos];
  };
  const asWritten = (types) => [...types]
    .map((type) => ({ type, at: place(type) }))
    .sort((a, b) => a.at[0] - b.at[0] || a.at[1] - b.at[1])
    .map(({ type }) => type);

  // Names first, because models refer to each other in any order.
  const bodies = new Set(operations.map(({ parameters }) => parameters.body?.type).map((type) => type !== undefined && isStream(type) ? type.indexer.value : type));
  const scalars = new Map();
  const enums = new Map();
  const models = new Map();
  const failures = new Map();
  const namespaces = [];
  const visit = (space) => {
    namespaces.push(space);
    checkDecorators(space);
    for (const type of asWritten(space.enums.values())) enums.set(type, claim(typeName(type.name), type));
    for (const type of asWritten(space.models.values())) {
      if (isTemplateDeclaration(type)) continue;
      if (type.sourceModel && isFailure(type.sourceModel)) failures.set(type, claim(typeName(type.name), type));
      else models.set(type, claim(typeName(type.name), type));
      if ((tableNames.has(type) || dataNames.has(type)) && models.has(type)) claim(`${models.get(type)}_Id`, type);
    }
    for (const type of space.unions.values()) refuse(type, "the framework has no unions: use an enum for a choice of words");
    for (const type of asWritten(space.scalars.values())) scalars.set(type, claim(typeName(type.name), type));
    for (const type of space.interfaces.values()) if (!isTemplateDeclaration(type)) checkDecorators(type);
    for (const child of space.namespaces.values()) visit(child);
  };
  visit(namespace);

  const parts = new Map(); // an answer with a status or headers, and what it is made of
  const contract = { package: snake(namespace.name), namespace, token: undefined, scalars: [], enums: [], models: [], failures: [], tables: [], steps: [], lookUp: undefined, operations: [] };

  // A type of its own for a number or a text, so that a price is not a count.
  for (const [type, name] of scalars) {
    checkDecorators(type);
    const base = type.baseScalar;
    if (!base) refuse(type, `say what ${type.name} is made of, as in: scalar Money extends int64`);
    else if (isId(base)) contradict(type, "every table has a type for its ids already, as in Note.id");
    else if (isPassword(base)) contradict(type, "a Password is always a Password");
    else if (base.name === "utcDateTime") refuse(type, "a time is always a utcDateTime");
    else if (base.name === "bytes") refuse(type, "bytes are always bytes");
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

  // What is made of a model with a status or headers depends on whether some operation answers with it.
  const variantsOf = (type) => type.kind === "Union" && type.name === undefined ? [...type.variants.values()].flatMap((variant) => variantsOf(variant.type)) : [type];
  const answered = new Set(operations.flatMap(({ operation }) => variantsOf(operation.returnType)));
  for (const [type, name] of models) {
    if (isMoreThanBody(type)) {
      checkDecorators(type);
      if (type.baseModel) refuse(type, `the framework has no inheritance: write \`...${type.baseModel.name}\` to take over its parts`);
      if (!answered.has(type)) continue; // its parts are taken over with `...`
      const { fields } = readParts(type);
      if (fields !== undefined) contract.models.push({ name, inDocument: getTypeName(type, { namespaceFilter: (space) => space !== namespace }), docs: docs(type), fields });
      continue;
    }
    checkDecorators(type);
    if (type.baseModel) refuse(type, `the framework has no inheritance: write \`...${type.baseModel.name}\` to take over its fields`);
    if (type.indexer) refuse(type, "the framework has no maps: use a list of models that have a name and a value");
    for (const property of type.properties.values()) {
      if (holds(property.type, (inner) => inner === type)) refuse(property, `${type.name} cannot be inside of itself: give a list of them, each with the id of the one above it, or use unknown`);
    }
    contract.models.push({ name, inDocument: getTypeName(type, { namespaceFilter: (space) => space !== namespace }), docs: docs(type), fields: readFields(type) });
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

  const token = readToken();
  for (const target of [...namespaces, ...namespaces.flatMap((space) => [...space.interfaces.values()]), ...operations.map((http) => http.operation)]) {
    checkAuthentication(target);
  }

  // A model of @data is a table to an operation, and one that no database has.
  const tables = new Map();
  const inFiles = new Set(dataNames.keys());
  for (const type of inFiles) {
    if (tableNames.has(type)) contradict(type, "rows stand either in a table or in a file of data, not in both");
  }
  for (const [type, table] of [...tableNames, ...dataNames]) {
    if (!models.has(type)) {
      refuse(type, "a table belongs in the namespace of the service");
      continue;
    }
    // These are fields of the caps of an operation, next to its tables.
    if (!isPlain(table) || KEYWORDS.has(table) || OF_CAPS.includes(table)) refuse(type, `${table} cannot be the name of a table`);
    if ([...tables.values()].includes(table)) contradict(type, `two models are stored in the table ${table}`);
    const id = type.properties.get("id");
    if (!id || id.optional || !isId(id.type)) {
      contradict(id ?? type, `the rows of ${table} need a field \`id: Id\``);
    }
    for (const property of type.properties.values()) {
      if (holds(property.type, isUnknown)) refuse(property, "a table cannot hold unknown yet: give the field a type");
      if (holds(property.type, isFile)) refuse(property, "a table keeps no File: give it a field with bytes for the contents, and one each for the type and the name");
      else if (!isBytes(property.type) && holds(property.type, isBytes)) refuse(property, "a table keeps bytes in a field of their own: a list or a model inside of it is JSON");
    }
    tables.set(type, table);
  }
  // The hash of a password has one place, and that is its table.
  for (const type of models.keys()) {
    for (const property of type.properties.values()) {
      const target = property.sourceProperty ? type : property; // a field that ... took over stands somewhere else
      if (isPassword(property.type)) {
        if (!tables.has(type) || inFiles.has(type)) contradict(target, `a Password stays in its table, and ${type.name} is none`);
        else if (uniques.has(property) || indexes.has(property)) contradict(target, "nobody looks for a row by the hash of its password");
        else if (rules(property) !== "") contradict(target, "say how long a password is where it comes in: a hash has its own length");
      } else if (!property.sourceProperty && isArrayModelType(property.type) && isPassword(property.type.indexer.value)) contradict(target, "a field holds one Password, and no list of them");
    }
  }
  const inOrder = [...models.keys()].filter((type) => tables.has(type));
  contract.tables = inOrder.map((type) => ({ name: tables.get(type), row: models.get(type), data: inFiles.has(type), ...readPromises(type) }));
  const stored = contract.tables.filter((table) => !table.data).length;
  // The emitter knows no database by name: whatever stands here is the folder of an adapter.
  if (database !== undefined) {
    if (!isPlain(database)) contradict(namespace, `${database} cannot be the name of a database: it is the name of a folder below runik`);
    if (stored === 0) contradict(namespace, "nothing is stored, so there is no database to pick: drop @database, or add a @table");
    contract.database = database;
  } else if (stored > 0) {
    contradict(namespace, 'a table needs a database to be in: name one on the namespace, as in @database("postgres")');
  }
  // A model that takes over the fields of a table with `...` gets these words too, without meaning them.
  for (const [word, targets] of [["@unique", uniques.keys()], ["@index", indexes.keys()]]) {
    for (const target of targets) {
      const model = target.kind === "ModelProperty" ? target.model : target;
      if (!tables.has(model) && !target.sourceProperty) contradict(target, `${word} belongs in a model with @table`);
      if (inFiles.has(model) && !target.sourceProperty) contradict(target, `${word} belongs in a model with @table: the rows of @data are found in the order of their ids`);
    }
  }

  // Steps first, because an operation has to fit the ones that run around it.
  const steps = new Map();
  const takenOver = new Map(); // what was said about an interface or an operation, so that it is said once
  for (const http of operations.filter(({ operation }) => stepOps.has(operation))) steps.set(http.operation, readStep(http));
  contract.steps = [...steps.values()];
  const lookUp = readLookUp();
  contract.lookUp = lookUp;
  const callable = operations.filter(({ operation }) => !stepOps.has(operation));
  const heard = new Map(); // a model that is told, and the operation at whose address it is heard
  for (const http of callable) contract.operations.push(readOperation(http));
  for (const [op, told] of tells) {
    for (const model of told) if (models.has(model) && !heard.has(model)) contradict(op, `nobody can hear ${model.name}: no operation answers with a Live that has it`);
  }
  // An address has one GET, and the request for a WebSocket is one.
  const isGet = ({ verb, operation }) => verb === "get" || messages.has(operation);
  const anyNames = (path) => path.replace(/\{[^}]*\}/g, "{}");
  for (const http of callable.filter(({ operation }) => messages.has(operation))) {
    const other = callable.find((other) => other !== http && isGet(other) && anyNames(other.path) === anyNames(http.path));
    if (other !== undefined) contradict(http.operation, `a WebSocket begins with a GET, and ${other.operation.name} answers that at this address`);
  }
  return contract;

  // Whether a type is one that `isWanted` knows, or has one inside, in a list or a model.
  function holds(type, isWanted, seen = new Set()) {
    if (isWanted(type)) return true;
    if (type.kind !== "Model" || seen.has(type)) return false;
    seen.add(type);
    if (isArrayModelType(type)) return holds(type.indexer.value, isWanted, seen);
    return [...type.properties.values()].some((property) => holds(property.type, isWanted, seen));
  }

  // Whether a model says more than what is in the body: a status, a header, or which part of it is the body.
  function isMoreThanBody(type) {
    return type.kind === "Model" && !isArrayModelType(type) && [...type.properties.values()].some((property) =>
      isStatusCode(program, property) || isHeader(program, property) || isBody(program, property) || isBodyRoot(program, property));
  }

  // The name of a header as it stands in the input and in what a handler returns.
  function headerName(property) {
    const name = getHeaderFieldName(program, property);
    if (!/^[A-Za-z0-9][A-Za-z0-9_-]*$/.test(name)) contradict(property, `${name} cannot be the name of a header: use letters, digits and -`);
    return name.toLowerCase();
  }

  function isOneValue(property) {
    return ["Scalar", "Enum", "ModelProperty"].includes(property.type.kind) && !isBytes(property.type);
  }

  // A header that a request brings, as a field of the input.
  function readHeader(property, kind) {
    const wire = headerName(property);
    const reason = wire.startsWith("sec-websocket-") ? OF_CONNECTION : wire !== "authorization" || tokens.size > 0 ? NOT_READ[wire] : undefined;
    if (reason !== undefined) {
      contradict(property, `the header ${wire} ${reason}`);
      return { name: snake(property.name), wire, type: "string", rule: "", docs: [], isOneValue: true, from: "header" };
    }
    if (!isOneValue(property)) refuse(property, "a header is one number, text, bool, enum or time");
    return { ...readField(property, { wire, isInput: true, kind }), from: "header" };
  }

  // Takes an answer with a status or headers apart. What never changes stays in the contract, and the handler returns the
  // rest: only the body when that is all, and otherwise a struct with these fields.
  function readParts(type) {
    if (parts.has(type)) return parts.get(type);
    const found = { status: undefined, says: [], content: undefined, body: undefined, fields: undefined, streamsOut: undefined };
    parts.set(type, found);
    const own = [...type.properties.values()];
    const inBody = own.filter((property) => !isStatusCode(program, property) && !isHeader(program, property));
    const whole = inBody.find((property) => isBody(program, property) || isBodyRoot(program, property));
    const fields = [];
    let hasHeaders = false;
    for (const property of own) {
      const target = property.sourceProperty === undefined || type.name === "" ? property : type; // what ... took over stands somewhere else
      if (isStatusCode(program, property)) {
        checkDecorators(property, "AnswerPart");
        found.status = readStatus(property);
      } else if (isHeader(program, property)) {
        const wire = headerName(property);
        const constant = ["String", "Number", "Boolean"].includes(property.type.kind) ? String(property.type.value) : undefined;
        if (NOT_WRITTEN.includes(wire) || wire.startsWith("access-control-")) contradict(target, `the framework writes the header ${wire} itself`);
        else if (wire === "content-type") {
          checkDecorators(property, "AnswerPart");
          if (constant === undefined) contradict(target, 'say in the contract of what type it is, as in @header contentType: "text/csv"');
          else found.content = readContent(target, constant);
        } else if (constant !== undefined) {
          checkDecorators(property, "AnswerPart");
          if (!/^[!-~]([ -~]*[!-~])?$/.test(constant)) contradict(target, `${JSON.stringify(constant)} cannot stand in a header`);
          if (property.optional) contradict(target, `the header ${wire} is always the same, so it is always there`);
          if (wire === "etag" && !/^(W\/)?"[!#-~]*"$/.test(constant)) contradict(target, "an ETag is a text in quotes");
          if (found.says.some(([other]) => other === wire)) contradict(target, `the answer has the header ${wire} twice`);
          found.says.push([wire, constant]);
        } else {
          hasHeaders = true;
          keepHash(property.type, target);
          // The way to another site has to be in the contract, or a handler could send somebody there by mistake.
          const isAnywhere = wire === "location" && property.type.kind === "Scalar" && property.type.name === "url" && property.type.namespace?.name === "TypeSpec";
          if (!isAnywhere && !isOneValue(property)) refuse(target, "a header is one number, text, bool, enum or time");
          const field = isAnywhere ? { ...readField({ ...property, type: program.checker.getStdType("string") }, { wire, kind: "AnswerPart" }), to: "anywhere" } : readField(property, { wire, kind: "AnswerPart" });
          if (wire === "etag" && !["string", "Maybe(string)"].includes(field.type)) contradict(target, "an ETag is a text in quotes");
          if (wire === "last-modified" && !["runik.Time", "Maybe(runik.Time)"].includes(field.type)) contradict(target, "the header last-modified is a utcDateTime");
          fields.push({ ...field, from: "header" });
        }
      } else if (property === whole) {
        if (property.optional) refuse(target, "a body is always there");
        if (!isFile(property.type) && holds(property.type, isFile)) refuse(target, "a File is a whole answer: for a part of one take bytes");
        keepHash(property.type, target);
        if (!isVoidType(property.type)) {
          if (isStream(property.type)) found.streamsOut = property.type.indexer.value;
          const plain = isStream(property.type) ? { ...property, type: pieceOf(property.type) } : property;
          found.body = odinType(plain.type, property);
          fields.push({ ...readField(plain, { kind: "AnswerPart" }), from: "body" });
        }
      } else if (whole !== undefined) contradict(target, `${property.name} is not in the body, which is ${whole.name}, and no header either`);
      else {
        keepHash(property.type, target);
        if (holds(property.type, isFile)) refuse(target, "a File is a whole answer: for a part of one take bytes");
        fields.push(readField(property, { kind: "ModelProperty" }));
      }
    }
    for (const [i, field] of fields.entries()) {
      const other = fields.slice(0, i).find(({ name, wire }) => name === field.name || wire === field.wire);
      if (other !== undefined) contradict(type.name === "" ? own[0] : type, `two parts of the answer are called ${other.wire === field.wire ? field.wire : field.name}`);
    }
    for (const { wire } of fields.filter(({ from, wire }) => from === "header" && found.says.some(([other]) => other === wire))) {
      contradict(type.name === "" ? own[0] : type, `the answer has the header ${wire} twice`);
    }
    const location = own.find((property) => isHeader(program, property) && headerName(property) === "location");
    if (location?.optional && REDIRECTS.includes(found.status)) contradict(location.sourceProperty === undefined || type.name === "" ? location : type, `a ${found.status} sends the client somewhere else, so its location is always there`);
    found.hasBody = whole === undefined ? inBody.length > 0 : found.body !== undefined;
    if (found.status === undefined && !found.hasBody) found.status = 200; // as TypeSpec says for headers alone
    if (hasHeaders || (whole === undefined && inBody.length > 0)) found.fields = fields;
    return found;
  }

  function readStatus(property) {
    const [status, ...others] = getStatusCodes(program, property);
    if (typeof status !== "number" || others.length > 0) contradict(property, "an answer has one status, which stands in the contract");
    else if (status === 304) contradict(property, "the framework answers with a 304 itself, when an answer has an etag or lastModified and the client has it already");
    else if (status === 206) contradict(property, "the framework answers with a 206 itself, when a client asks for a part of a file");
    else if ((status < 200 || status > 299) && !REDIRECTS.includes(status)) contradict(property, `an answer succeeds with 200 to 299, or with ${REDIRECTS.slice(0, -1).join(", ")} or ${REDIRECTS.at(-1)}, and not with ${status}`);
    return status;
  }

  // The type of a text or of bytes that is no JSON. A page of HTML needs every value in it escaped.
  function readContent(target, text) {
    const [type, ...parameters] = text.toLowerCase().split(/ *; */);
    if (!/^[a-z0-9][a-z0-9.+-]*\/[a-z0-9][a-z0-9.+-]*$/.test(type) || parameters.some((parameter) => parameter !== "charset=utf-8")) contradict(target, `${JSON.stringify(text)} is no type of a body, which looks like "text/csv"`);
    else if (type === "text/html" || type === "application/xhtml+xml") contradict(target, 'HTML comes out of a page, where every value is escaped: @page("pages/note.html")');
    return type.startsWith("text/") ? `${type}; charset=utf-8` : type;
  }

  // What the callers of the app have. Everything else only says how that travels.
  function readToken() {
    const [first, ...others] = asWritten(tokens.keys()).filter((type) => models.has(type));
    for (const type of [...tokens.keys()].filter((type) => !models.has(type))) refuse(type, "a token belongs in the namespace of the service");
    if (first === undefined) return undefined;
    for (const type of others) contradict(type, `an app has one kind of token, and that is ${first.name}`);
    const life = tokens.get(first);
    if (!/^[1-9][0-9]{0,4}[dhms]$/.test(life)) contradict(first, `${JSON.stringify(life)} is not how long a token lives, which looks like 30d, 12h, 15m or 90s`);
    for (const property of first.properties.values()) {
      if (!["Scalar", "Enum", "ModelProperty"].includes(property.type.kind) || isBytes(property.type) || isPassword(property.type)) {
        refuse(property, "a field of a token is one number, text, bool, enum, time or id");
      }
      if (TAKEN_CLAIMS.includes(property.name)) contradict(property, `PASETO keeps the names ${TAKEN_CLAIMS.join(", ")} for itself: choose another one for ${property.name}`);
    }
    if (tableNames.has(first) || dataNames.has(first)) contradict(first, "a token is no row of a table: give it a model of its own, with the id of the row in it");
    if (getAuthentication(program, namespace) === undefined) {
      contradict(first, `say who may call, so that nobody forgets it: @useAuth(Cookie<${first.name}>) or @useAuth(Bearer<${first.name}>) on the namespace, and @useAuth(NoAuth) on what is open to everybody`);
    }
    contract.token = { model: models.get(first), life };
    return first;
  }

  // What a @useAuth says has to be something that the framework can look at.
  function checkAuthentication(target) {
    const said = target.decorators?.find(({ definition }) => definition?.name === "@useAuth");
    const authentication = said && getAuthentication(program, target);
    if (!authentication) return;
    const at = said.node ?? target;
    for (const { schemes } of authentication.options) {
      if (schemes.length > 1) refuse(at, "a caller has one token: write Bearer<Session> alone");
      for (const { type, model } of schemes) {
        if (type === "noAuth") {
          if (authentication.options.length > 1) refuse(at, "an operation that works with and without a login is planned, and not there yet");
        } else if (!holdsCaller.has(model)) {
          refuse(at, `the framework cannot do ${model.name}: use Cookie<...> or Bearer<...> with the model that has @token, or NoAuth`);
        } else if (holdsCaller.get(model) !== token) {
          contradict(at, `${holdsCaller.get(model).name} is not what a token holds: put @token("30d") on the model that is`);
        } else if (model.name === "NoCookie") {
          contradict(at, "NoCookie is an answer, and does not say who may call");
        } else if (loginPageOf(model) !== "" && !/^\/[A-Za-z0-9._~/-]*$/.test(loginPageOf(model))) {
          contradict(at, `${JSON.stringify(loginPageOf(model))} is no page of this app, which looks like "/login.html"`);
        }
      }
    }
  }

  // The models of the ways that the token of the caller may come. None when everybody may call.
  function carriersOf(op) {
    const schemes = (getAuthenticationForOperation(program, op)?.options ?? []).flatMap((option) => option.schemes);
    return schemes.map(({ model }) => model).filter((model) => holdsCaller.has(model));
  }

  function readCarriers(op) {
    return [...new Set(carriersOf(op).map((model) => model.name))];
  }

  // The second argument of Cookie: where a browser without a login is sent to. "" when there is none.
  function loginPageOf(model) {
    const [, page] = model.name === "Cookie" ? model.templateMapper.args : [];
    return page?.value ?? page?.type?.value ?? "";
  }

  function isUnknown(type) {
    return type.kind === "Intrinsic" && type.name === "unknown";
  }

  // No operation takes the hash of a password, and none answers with one.
  function keepHash(type, target) {
    if (!holds(type, isPassword)) return;
    const holder = isPassword(type) ? "this" : getTypeName(type, { namespaceFilter: () => false });
    contradict(target, `the hash of a password stays in its table, and ${holder} holds one`);
  }

  function isBytes(type) {
    return type.kind === "Scalar" && type.name === "bytes" && type.namespace?.name === "TypeSpec";
  }

  // What the contract promises about the fields of a table, in the names that the fields have in Odin.
  function readPromises(type) {
    const fields = contract.models.find((model) => model.name === models.get(type)).fields;
    const odinName = (property) => fields[[...type.properties.values()].indexOf(property)].name;
    const found = { indexes: [], uniques: [] };
    const isOneValue = (property) => ["Scalar", "Enum", "ModelProperty"].includes(property.type.kind) && !isBytes(property.type);
    for (const names of indexes.get(type) ?? []) {
      const properties = names.map((name) => type.properties.get(name));
      if (names.length === 0) contradict(type, "@index on a model names the fields that rows are looked for by");
      for (const [i, property] of properties.entries()) {
        if (!property) contradict(type, `@index: ${models.get(type)} has no field ${names[i]}`);
        else if (isBytes(property.type)) contradict(type, `@index: nobody looks for a row by bytes, and ${names[i]} holds some`);
        else if (!isOneValue(property)) contradict(type, `@index: ${names[i]} holds more than one value`);
      }
      if (properties.every((property) => property)) found.indexes.push(properties.map(odinName));
    }
    for (const property of type.properties.values()) {
      if (indexes.has(property)) {
        if (indexes.get(property).some((names) => names.length > 0)) contradict(property, "@index on a field takes nothing: for several fields put it on the model");
        if (!isOneValue(property)) contradict(property, "only one number, text, bool, enum or time can be in an index");
        found.indexes.push([odinName(property)]);
      }
      if (uniques.has(property)) {
        const failure = uniques.get(property);
        if (!isOneValue(property)) contradict(property, "only one number, text, bool, enum or time can be unique");
        if (property.name === "id") contradict(property, "an id is unique already");
        if (failure !== null && !failures.has(failure)) contradict(property, '@unique takes a failure of the service, as in: model NameTaken is Failure<409, "name_taken">');
        else found.uniques.push({ field: odinName(property), failure: failure === null ? undefined : failures.get(failure) });
      }
    }
    return found;
  }

  // The names of an operation in the generated file: its type and its handler.
  function readNames(op) {
    const name = claim(typeName(`${op.interface?.name ?? op.namespace.name}_${op.name}`), op);
    for (const end of ["Caps", "Request", "Error"]) claim(`${name}_${end}`, op);
    return { name, handler: claim(name.toLowerCase(), op) };
  }

  // A step is an operation that no client can call. What it takes comes from the input of whatever it runs for.
  function readStep(http) {
    const op = http.operation;
    checkDecorators(op, "Step");
    const field = snake(op.name);
    if (!isPlain(field) || !/^[A-Za-z][A-Za-z0-9]*$/.test(op.name) || KEYWORDS.has(field) || OF_CAPS.includes(field)) refuse(op, `${op.name} cannot be the name of a step: a handler finds what it gives in caps.${field}`);
    if ([...tables.values()].includes(field)) contradict(op, `the step ${op.name} has the name of a table, and a handler could have both in its caps`);
    if ([...steps.values()].some((step) => step.field === field)) contradict(op, `two steps are called ${op.name}`);
    const input = [...op.parameters.properties.values()].map((property) => {
      if (isHeader(program, property)) return { ...readHeader(property, "StepHeader"), said: getTypeName(property.type) };
      if (property.defaultValue !== undefined) refuse(property, "a parameter of a step has no default: the operation says what is there when a client leaves it out");
      const isAnswer = wantAnswer.has(property);
      keepHash(property.type, property);
      if (isAnswer && property.optional) refuse(property, "the answer is always there");
      return { ...readField(property, { isInput: true, kind: "StepParameter" }), from: isAnswer ? "answer" : undefined, said: getTypeName(property.type) };
    });
    const caps = readCaps(op);
    const answers = readAnswers(op, caps);
    if (answers.hears !== undefined) contradict(op, "a step has no address, so nobody can go on listening to it");
    if (answers.status !== undefined || answers.says.length > 0 || answers.answer !== undefined) contradict(op, "a step answers no client, so it has no status and no headers");
    if (answers.gives === "NoCookie") contradict(op, "a step takes no cookie away: that is for the operation");
    else if (answers.gives !== undefined) contradict(op, `a step gives no token to the client: return ${answers.data} itself`);
    return {
      ...readNames(op),
      step: op.name,
      field,
      pattern: `step ${op.name}`,
      path: http.path,
      docs: docs(op),
      caps,
      gifts: [],
      tells: readTells(op, []),
      input,
      waits: false,
      hashes: hashes.has(op),
      every: ages.get(op),
      takes: ages.has(op) ? [] : readCarriers(op), // who is calling is what it finds out
      ...answers,
    };
  }

  // The step that looks up again who is calling. Its input comes from the token, and it returns what a token holds.
  function readLookUp() {
    const [first, ...others] = [...steps.keys()].filter((op) => ages.has(op));
    if (first === undefined) return undefined;
    for (const op of others) contradict(op, `an app looks up in one step who is calling, and that is ${first.name}`);
    const step = steps.get(first);
    if (!/^(0s|[1-9][0-9]{0,4}[dhms])$/.test(step.every)) contradict(first, `${JSON.stringify(step.every)} is not how old a token may get, which looks like 5m, 90s or 0s`);
    if (token === undefined) {
      contradict(first, "@every looks up again who is calling, and no model has @token");
      return step;
    }
    const { model } = contract.token;
    if (step.data !== model) contradict(first, `@every looks up again who is calling, so it returns a ${model}`);
    if (step.caps.some(({ rights }) => rights.some((right) => right !== "Read")) || step.tells.length > 0) contradict(first, "a step with @every only looks, so it may read and nothing else");
    const known = contract.models.find(({ name }) => name === model).fields;
    for (const { wire, type, from, said } of step.input) {
      const field = known.find((field) => field.wire === wire);
      if (from === "answer") contradict(first, "a step with @every runs before there is an answer");
      else if (from === "header") contradict(first, `a step with @every gets its input from the token, and ${wire} is a header`);
      else if (field?.type !== type) contradict(first, `a step with @every gets its input from the token, and ${model} has ${field === undefined ? `no ${wire}` : `another type for ${wire} than ${said}`}`);
    }
    for (const failure of [...step.errors, ...step.taken]) {
      const { status } = contract.failures.find(({ name }) => name === failure);
      if (status !== 401) contradict(first, `a step with @every fails when somebody is logged out, so the status of ${failure} is 401 and not ${status}`);
    }
    return step;
  }

  // Who is calling is looked up before everything else, also where an operation names the step. One that gives a token to
  // somebody who has one does it in any case: otherwise a token could be made fresh for ever.
  function lookUpFirst(op, { before, after }, takes, gives) {
    if (after.includes(lookUp)) contradict(op, `the step ${lookUp.step} looks up who is calling, so it runs before everything else`);
    const isNamed = before.includes(lookUp);
    if (isNamed && takes.length === 0) contradict(op, `the step ${lookUp.step} looks up who is calling, and everybody may call this operation`);
    if (!isNamed && (lookUp === undefined || takes.length === 0 || gives === undefined || gives === "NoCookie")) return before;
    return [lookUp, ...before.filter((step) => step !== lookUp)];
  }

  // Where a word can stand that is about an operation, from the inside to the outside.
  function placesAround(op, namespace = (op.interface ?? op).namespace) {
    const places = [op];
    if (op.interface) places.push(op.interface);
    for (let space = namespace; space !== undefined; space = space.namespace) places.push(space);
    return places;
  }

  // The operations that this one was taken over from, with `interface ... extends` or with `op ... is`.
  function sourcesOf(op, found = new Set()) {
    const isExtended = op.interface !== undefined && op.node?.parent !== op.interface.node; // written in another one
    const extended = isExtended ? op.interface.sourceInterfaces.map((from) => from.operations.get(op.name)) : [];
    for (const source of [...extended, op.sourceOperation]) {
      if (source === undefined || found.has(source)) continue;
      found.add(source);
      sourcesOf(source, found);
    }
    return found;
  }

  // TypeSpec takes over an operation with the words that stand on it, and not with those around it. Only for @useAuth it
  // looks at the namespace that the operation comes from, and not at the one where it stands now. So a door could be
  // open, and nobody would know.
  function checkTakenOver(op, { before, after }) {
    const sources = [...sourcesOf(op)];
    if (sources.length === 0) return;
    const here = placesAround(op);
    const by = op.interface?.sourceInterfaces.length > 0 ? op.interface : op;
    const said = takenOver.get(by) ?? new Set();
    takenOver.set(by, said);
    const contradictOnce = (message) => {
      if (!said.has(message)) contradict(by, message);
      said.add(message);
    };
    const saysWho = (place) => getAuthentication(program, place) !== undefined;
    const who = here.find(saysWho);
    const isSaidHere = who !== undefined && who.kind !== "Namespace";
    let isLost = !isSaidHere && who !== placesAround(op, op.namespace).find(saysWho);
    for (const source of sources) {
      const there = placesAround(source);
      for (const place of there) {
        for (const [word, stands, runs] of [["@before", runBefore, before], ["@after", runAfter, after]]) {
          for (const { step } of stands.get(place) ?? []) {
            if (!runs.includes(steps.get(step))) contradictOnce(`what ${by.name} takes over from ${place.name} comes without the ${word}(${step.name}) that stands there: say it here too`);
          }
        }
      }
      const another = there.find(saysWho);
      if (another !== undefined && !isSaidHere && another !== who) {
        contradictOnce(`what ${by.name} takes over from ${another.name} has a @useAuth of its own there: say here who may call`);
        isLost = false;
      }
    }
    if (isLost) contradictOnce(`what ${by.name} takes over from ${(sources[0].interface ?? sources[0]).name} comes without the @useAuth of ${who.name}: say here who may call`);
  }

  // The steps that run around an operation: those before it from the outside to the inside, and those after it the
  // other way.
  function readSteps(op) {
    const places = placesAround(op);
    const seen = new Set();
    const read = (said, targets) => targets.flatMap((target) => said.get(target) ?? []).filter(({ step, at }) => {
      if (stepOps.has(step) && !steps.has(step)) contradict(at, `the step ${step.name} stands outside of ${namespace.name}, and only what is in there belongs to the app`);
      else if (!steps.has(step)) contradict(at, `${step.name} is no step: put @step on it`);
      else if (seen.has(step)) contradict(op, `the step ${step.name} runs twice here`);
      else return seen.add(step);
      return false;
    }).map(({ step }) => steps.get(step));
    return { before: read(runBefore, places.toReversed()), after: read(runAfter, places) };
  }

  // Whether the steps around an operation can run there.
  function checkSteps(op, verb, { before, after, input, takes, data, body = data, failures: named }) {
    if (waits.has(op) && takes.length > 0 && lookUp?.caps.some((cap) => !cap.data)) contradict(op, `@waits has to come before the first question to the database, and the step ${lookUp.step} may ask it before the handler runs`);
    for (const step of [...before, ...after].filter((step) => step !== lookUp)) {
      const isBefore = before.includes(step);
      for (const { wire, type, from, said } of step.input) {
        const own = input.find((field) => field.wire === wire);
        if (from === "header" && own === undefined) continue; // addHeaders has said why
        if (from === "answer") {
          if (isBefore) contradict(op, `the step ${step.step} wants the answer, and it runs before there is one`);
          else if (type !== body) contradict(op, `the step ${step.step} wants the answer as ${said}, and that is not what it is here`);
        } else if (own?.type !== type) {
          contradict(op, `the step ${step.step} wants ${wire}: ${said}, and ${own === undefined ? "this operation has no such input" : "here it has another type"}`);
        }
      }
      for (const failure of [...step.errors, ...step.taken]) {
        if (!named.includes(failure)) contradict(op, `the step ${step.step} can fail with ${failure}: say so in what the operation answers`);
      }
      if (step.takes.length > 0 && takes.length === 0) contradict(op, `the step ${step.step} looks at who is calling, and everybody may call this operation`);
      const may = step.caps.flatMap(({ rights }) => rights);
      if (verb === "get" && isBefore && may.some((right) => right !== "Read")) contradict(op, `before the handler of a GET nothing may change, and the step ${step.step} may write`);
      if (verb === "get" && !isBefore && may.some((right) => !["Read", "Create"].includes(right))) contradict(op, `after the handler of a GET a step may read and add rows, and the step ${step.step} may do more`);
      if (verb === "get" && step.tells.length > 0) contradict(op, `any page can send a GET, so nothing is told at one, and the step ${step.step} tells something`);
      if (waits.has(op) && isBefore && step.caps.some((cap) => !cap.data)) contradict(op, `@waits has to come before the first question to the database, and the step ${step.step} asks it before the handler runs`);
    }
  }

  function readOperation(http) {
    const op = http.operation;
    checkDecorators(op);
    const verb = messages.has(op) ? "ws" : http.verb;
    const { name, handler } = readNames(op);

    for (const segment of http.path.split("/")) {
      if (/[{}]/.test(segment) && !/^\{[A-Za-z_][A-Za-z0-9_]*\}$/.test(segment)) {
        refuse(op, `${segment}: a parameter takes up a whole part of the path, and its name is letters and digits`);
      }
    }
    const parts = http.path.split("/").slice(1);
    for (const [i, part] of parts.entries()) {
      if (/[{}]/.test(part)) {
        if (parts.indexOf(part) < i) contradict(op, `the path has ${part} twice, and a request gives it one value`);
      } else if (part.startsWith(":")) {
        refuse(op, `${part}: a parameter is written as {${part.slice(1) || "name"}}`);
      } else if (!/^([A-Za-z0-9._~!$&'()*+,;=:@-]|%[0-9A-F]{2})*$/.test(part)) {
        // The path of a request is compared as it comes, and a browser sends such letters as %E0%B8%84.
        refuse(op, `${part}: a path has letters, digits and . _ ~ ! $ & ' ( ) * + , ; = : @ -, and everything else as it is sent: ${encodeURI(part).replace(/[?#]/g, encodeURIComponent)}`);
      }
    }
    if (/\{[+/#.;]/.test(http.uriTemplate)) refuse(op, "a parameter stands for one part of the path and nothing more");
    if (verb === "head") refuse(op, "the framework cannot do HEAD");
    if (http.path.split("{").length - 1 > MOST_PARAMETERS) refuse(op, `a path has at most ${MOST_PARAMETERS} parameters`);

    const caps = readCaps(op, verb);
    const around = readSteps(op);
    checkTakenOver(op, around);
    const { after } = around;
    const answers = readAnswers(op, caps, [...around.before, ...after].filter((step) => step !== lookUp).flatMap((step) => [...step.errors, ...step.taken]));
    const input = readInput(http);
    if (forms.has(op)) checkForm(op, verb, http);
    addHeaders(op, input, [...around.before, ...after]);
    const takes = readCarriers(op);
    const before = lookUpFirst(op, around, takes, answers.gives);
    checkSteps(op, verb, { before, after, input, takes, ...answers });
    const page = pages.get(op);
    if (page !== undefined) {
      if (!/^pages\/[A-Za-z0-9_-]+\.html$/.test(page)) contradict(op, 'a page is a file in the folder pages, as in @page("pages/note.html")');
      if (!contract.models.some((model) => model.name === (answers.body ?? answers.data))) contradict(op, "what goes into a page is a model, so that its values have names");
    }
    checkAnswer(op, verb, takes, page, answers);
    const { streamsOut } = answers;
    const streamsIn = isStream(http.parameters.body?.type ?? {}) ? http.parameters.body.type.indexer.value : undefined;
    const maxSize = readSize(op, verb, streamsIn !== undefined);
    if (streamsIn !== undefined || streamsOut !== undefined) checkStream(op, verb, streamsIn !== undefined, answers);
    if (messages.has(op)) checkMessages(op, answers);
    if (answers.hears !== undefined) checkLive(op, verb, input, answers);
    const gifts = before.filter((step) => step.data !== "" && step !== lookUp).map((step) => ({ name: step.field, type: step.data }));
    const told = readTells(op, gifts);
    if (verb === "get" && told.length > 0) contradict(op, "any page can send a GET, so nothing is told at one");
    return {
      name,
      handler,
      verb: http.verb, // for TypeSpec, which knows no WebSockets
      pattern: `${verb.toUpperCase()} ${http.path.replace(/\{([^}]+)\}/g, ":$1")}`,
      docs: docs(op),
      caps,
      gifts,
      tells: told,
      before,
      after,
      input,
      page,
      waits: waits.has(op),
      form: forms.has(op),
      maxSize,
      hashes: hashes.has(op),
      limit: readLimit(op, input),
      takes,
      login: carriersOf(op).map(loginPageOf).find((page) => page !== ""),
      ...answers,
      hears: models.get(answers.hears),
      streamsIn: streamsIn !== undefined,
      streamsOut: streamsOut !== undefined,
      pieces: streamsIn === undefined && streamsOut === undefined ? undefined : isBytes(streamsIn ?? streamsOut) ? "bytes" : isBare(streamsIn ?? streamsOut) ? "texts" : "lines",
    };
  }

  // A step says itself which headers it reads, and every operation where it runs has them in its input.
  function addHeaders(op, input, steps) {
    for (const step of steps) {
      for (const { said, ...field } of step.input.filter(({ from }) => from === "header")) {
        const own = input.find(({ wire }) => wire === field.wire);
        if (own === undefined && input.some(({ name }) => name === field.name)) contradict(op, `the step ${step.step} reads the header ${field.wire} as ${field.name}, and that is the name of something else here`);
        else if (own === undefined) input.push(field);
        else if (own.from !== "header") contradict(op, `the step ${step.step} reads the header ${field.wire}, and here ${own.name} comes from somewhere else`);
        else if (own.type === field.type && (own.rule !== field.rule || own.fallback !== field.fallback)) contradict(op, `the step ${step.step} reads the header ${field.wire} with another default or other limits`);
      }
    }
  }

  // Whether the status and the headers of an answer go together with the rest of the operation.
  function checkAnswer(op, verb, takes, page, { status, says, content, answer, body, hasBody, streamsOut }) {
    if (status === undefined && says.length === 0 && content === undefined && answer === undefined) return;
    if (messages.has(op)) contradict(op, "a message has an answer, and that has no status and no headers");
    const names = [...says.map(([name]) => name), ...(answer?.fields ?? []).filter(({ from }) => from === "header").map(({ wire }) => wire)];
    if (REDIRECTS.includes(status) && !names.includes("location")) contradict(op, `a ${status} sends the client somewhere else, so it needs a @header location`);
    if (hasBody && (REDIRECTS.includes(status) || status === 204 || status === 205)) contradict(op, `an answer with a ${status} has no body`);
    if (body === "runik.File" && (content !== undefined || names.includes("content-disposition"))) contradict(op, "a File says itself of what type it is, and what it is called");
    else if (page !== undefined && content !== undefined) contradict(op, "a page is always text/html");
    else if (streamsOut === undefined && content !== undefined && !["string", SCALARS.bytes].includes(body) && (content !== "application/json" || goesOutBare(body))) {
      contradict(op, goesOutBare(body) ? `the framework writes this body as text/plain: only a string or bytes can be ${content.split(";")[0]}`
        : `the framework writes this body as JSON: only a string or bytes can be ${content.split(";")[0]}`);
    } else if (streamsOut === undefined && content === "application/json" && ["string", SCALARS.bytes].includes(body)) {
      contradict(op, "nobody looks whether a text or bytes are JSON: answer with a model, a list or unknown");
    }
    // Without a word a cache that many people share may keep what one of them got with a cookie.
    const [, caching] = says.find(([name]) => name === "cache-control") ?? [];
    if (takes.length > 0 && caching !== undefined && !caching.split(",").some((word) => ["private", "no-store"].includes(word.trim().toLowerCase()))) {
      contradict(op, `who is logged in gets an answer of their own, so its Cache-Control says private or no-store, and not ${JSON.stringify(caching)}`);
    }
  }

  // A form of HTML sends one text or one file for each field, and nothing at all for a box that is not ticked.
  function checkForm(op, verb, http) {
    if (messages.has(op)) return contradict(op, "a message is no form, because a script sends it: leave out @form");
    if (BODILESS.includes(verb)) return contradict(op, `a ${verb.toUpperCase()} has no body, and what a form sends with it comes in the query: leave out @form`);
    const isBoolean = (type) => type?.kind === "Scalar" && (type.name === "boolean" && type.namespace?.name === "TypeSpec" || isBoolean(type.baseScalar));
    const check = (property) => {
      const isList = property.type.kind === "Model" && isArrayModelType(property.type);
      const type = isList ? property.type.indexer.value : property.type;
      if (isBytes(type)) refuse(property, "a form has no bytes: take a File");
      else if (!isFile(type) && !["Scalar", "Enum", "ModelProperty"].includes(type.kind)) refuse(property, "a form has no models inside: each field is one value, a File, or a list of these");
      else if (!isList && isBoolean(type) && !property.optional) contradict(property, `a box that is not ticked does not come at all, so say what it is then: ${property.name}?: boolean = false`);
      else if (!isList && isBoolean(type) && property.defaultValue?.value === true) contradict(property, `a box that is not ticked does not come at all, and then ${property.name} would be true: its default is false`);
    };
    // TypeSpec also has the properties of a File among those of the operation.
    for (const { kind, property } of http.parameters.properties.filter(({ property }) => op.parameters.properties.get(property.name) === property)) {
      if (kind === "bodyProperty") check(property);
      else if (kind === "body" || kind === "bodyRoot") {
        if (models.has(property.type)) for (const inner of property.type.properties.values()) check(inner);
        else contradict(property, "a form has fields with names, so the body cannot be one value");
      }
    }
  }

  // How large a body may be. TypeSpec has no numbers with a unit.
  function readSize(op, verb, isStreamed) {
    const said = sizes.get(op);
    if (said === undefined) {
      if (isStreamed) contradict(op, 'a body that comes piece by piece needs a limit, so say how much it may be: @maxSize("1GB")');
      return undefined;
    }
    const [, number, unit] = /^([1-9][0-9]{0,3})(KB|MB|GB)$/.exec(said) ?? [];
    const bytes = Number(number) * 1024 ** (["KB", "MB", "GB"].indexOf(unit) + 1);
    if (number === undefined) contradict(op, `${JSON.stringify(said)} is no size, which looks like 4KB, 20MB or 1GB`);
    else if (messages.has(op)) contradict(op, "a message has 1 MB at most, and no @maxSize");
    else if (BODILESS.includes(verb)) contradict(op, `a ${verb.toUpperCase()} has no body, so it has no @maxSize`);
    else if (!isStreamed && bytes > 10 * 1024 ** 2) contradict(op, `a body that is read at once has 10 MB at most, and not ${said}: take a Stream for more`);
    return { said, bytes };
  }

  // A stream is the body of an ordinary request, or the answer to one.
  function checkStream(op, verb, isIn, { streamsOut, status, says, content, answer, gives, hears: then }) {
    const isOut = streamsOut !== undefined;
    const what = isIn ? "a body that comes piece by piece" : "an answer that goes out piece by piece";
    if (isIn && isOut) return contradict(op, "a request has a stream in or one out, and not both");
    if (messages.has(op)) return contradict(op, "a message is there at once, and so is its answer: leave out the Stream, or @messages");
    if (isIn && forms.has(op)) contradict(op, "a form has fields, and a stream is all of the body: leave out the Stream, or @form");
    if (pages.has(op)) contradict(op, `a page is made of all that goes into it, so it does not go with ${what}`);
    if (then !== undefined) contradict(op, `somebody goes on listening after an answer that is there at once, so a Live does not go with ${what}`);
    if (gives !== undefined) contradict(op, `a token does not go with ${what}`);
    if (!isOut) return;
    if (verb !== "get") contradict(op, `an answer goes out piece by piece only for a GET, which changes nothing, and this is a ${verb.toUpperCase()}`);
    if (status !== undefined && status !== 200) contradict(op, `${what} has the status 200, and not ${status}`);
    const header = answer?.fields.find(({ from }) => from === "header")?.wire ?? says.map(([name]) => name).find((name) => ["etag", "last-modified"].includes(name));
    if (header !== undefined) contradict(op, `${what} has gone before the handler knows all of it, so it has no header like ${header}: only those that are always the same`);
    if (content === "application/json") contradict(op, "a stream is no JSON as a whole: leave out its type, and rows go out as application/jsonl");
    else if (content !== undefined && !isBare(streamsOut)) contradict(op, `each row of this stream is a line of JSON, so its type is application/jsonl, and not ${content.split(";")[0]}`);
  }

  // Whether an answer of this Odin type goes out as a text and not as JSON: one text, number, bool or time.
  function goesOutBare(type) {
    return type !== SCALARS.bytes && Object.values(SCALARS).includes(type) || isId(type) || contract.scalars.some(({ name }) => name === type);
  }

  // Whether a stream is made of texts or bytes, and not of JSON.
  function isBare(type) {
    const isText = (type) => type?.kind === "Scalar" && (type.name === "string" && type.namespace?.name === "TypeSpec" || isText(type.baseScalar));
    return isBytes(type) || isText(type);
  }

  // What an operation cannot have when its turns come from messages.
  function checkMessages(op, { data, gives }) {
    const verb = op.decorators.find(({ definition }) => VERBS.includes(definition?.name));
    if (verb !== undefined) contradict(verb.node ?? op, `the address of an operation with @messages is a WebSocket, and that has no verb: leave out ${verb.definition.name}`);
    if (pages.has(op)) contradict(op, "a message has an answer, and no page");
    if (waits.has(op)) contradict(op, "an operation with @messages cannot have @waits");
    if (gives !== undefined) contradict(op, "a message has an answer, and that cannot be a token: somebody logs in with a request");
    if (data === "runik.File") contradict(op, "the answer to a message says no type, so it is no File: answer with bytes");
    const answer = contract.models.find((model) => model.name === data);
    if (answer?.fields.some(({ wire }) => wire === "error")) contradict(op, `by the field error a client knows that a message has failed, and ${data} has one too`);
  }

  // What somebody can go on listening to is the answer of a GET, and who hears what is told stands in its path.
  function checkLive(op, verb, input, { hears: then, data }) {
    if (messages.has(op)) contradict(op, "every message has an answer of its own, so nothing comes behind one: leave out the Live, or @messages");
    else if (verb !== "get") contradict(op, `somebody goes on listening after a GET, and this is a ${verb.toUpperCase()}`);
    if (pages.has(op)) contradict(op, "somebody goes on listening to JSON, and not to a page");
    if (waits.has(op)) contradict(op, "an operation that somebody goes on listening to cannot have @waits");
    if (input.some(({ from }) => from === "headers")) contradict(op, "whoever goes on listening is looked at again when their request is long over: take the headers that you need by their names, and not @headers");
    if (data === SCALARS.bytes || data === "runik.File") contradict(op, `the first message is a text, so it cannot be ${data === "runik.File" ? "a File" : "bytes"}`);
    if (then === null) return; // it was refused already
    const { name, fields } = contract.models.find((model) => model.name === models.get(then));
    if (heard.has(then)) contradict(op, `${name} is heard at another address already: give this one a model of its own`);
    heard.set(then, op);
    for (const { wire, type } of input.filter(({ isInPath }) => isInPath)) {
      const field = fields.find((field) => field.wire === wire);
      if (field?.type !== type) contradict(op, `who hears a ${name} stands in the path, and ${field === undefined ? `it has no field ${wire}` : `its field ${wire} has another type than there`}`);
    }
  }

  // What an operation or a step may tell, with the names that this has in its caps.
  function readTells(op, gifts) {
    const told = [...new Set(tells.get(op) ?? [])];
    return told.flatMap((model) => {
      if (!models.has(model)) {
        refuse(op, `${model.name} is told, and it is no model of the service`);
        return [];
      }
      if (holds(model, isFile)) contradict(op, `${model.name} is told as a message, which has no place for a File: take bytes`);
      const type = models.get(model);
      const name = snake(type);
      if ([...tables.values(), ...OF_CAPS, ...gifts.map((gift) => gift.name)].includes(name) || KEYWORDS.has(name)) contradict(op, `a handler tells ${type} with caps.${name}, and that is something else already: give the model another name`);
      return [{ name, type }];
    });
  }

  // How often somebody may ask an operation, by a field of what they send.
  function readLimit(op, input) {
    const [limit, ...others] = limits.get(op) ?? [];
    if (limit === undefined) return undefined;
    const { times, window, field } = limit;
    if (others.length > 0) contradict(op, "an operation has one @atMost");
    if (times < 1 || times > 1_000_000) contradict(op, `@atMost lets somebody ask at least once and at most a million times, and not ${times}`);
    if (!/^[1-9][0-9]{0,4}[dhms]$/.test(window)) contradict(op, `${JSON.stringify(window)} is no time for @atMost, which looks like 1m, 90s, 1h or 1d`);
    const counted = input.find(({ wire }) => wire === field);
    if (counted === undefined) contradict(op, `@atMost counts requests with the same ${field}, and this operation has no such input`);
    else if (counted.type.startsWith("Maybe(")) contradict(op, `@atMost counts requests with the same ${field}, and that may be missing`);
    else if (!counted.isOneValue) contradict(op, `@atMost counts requests with the same ${field}, and that holds more than one value`);
    return limit;
  }

  function readCaps(op, verb) {
    const granted = rights.get(op) ?? [];
    for (const { right, model } of granted) {
      if (!tables.has(model)) contradict(op, `@${{ Read: "reads", Create: "creates", Update: "updates", Delete: "deletes" }[right]}(${model.name}): ${model.name} has no @table`);
      if (inFiles.has(model) && right !== "Read") contradict(op, `nobody writes the rows of ${model.name}: they stand in data/${tables.get(model)}.json`);
      if (verb === "get" && right !== "Read") contradict(op, `a GET changes nothing, so it cannot have the right to ${right.toLowerCase()} ${model.name}`);
    }
    return inOrder
      .map((type) => ({
        table: tables.get(type),
        row: models.get(type),
        rights: RIGHTS.filter((right) => granted.some((grant) => grant.model === type && grant.right === right)),
        uniques: contract.tables.find((table) => table.row === models.get(type)).uniques,
        data: inFiles.has(type),
      }))
      .filter(({ rights }) => rights.length > 0);
  }

  // Path, query and body come together in one struct, so each name is used once. A field without a mark comes
  // from the path when the pattern names it, else from the query of a GET or DELETE, and from the JSON object of
  // the body of everything else. A field that comes from the query of a request with a body says so, and so does
  // one that is the whole body. A message is such a body.
  function readInput(http) {
    const isBodiless = BODILESS.includes(http.verb) && !messages.has(http.operation);
    const fields = [];
    const names = new Map();
    const add = (property, wire, parameter = property, from = undefined) => {
      const field = { ...readField(property, { wire, isInput: true, kind: from === "headers" ? "AllHeaders" : undefined }), from };
      if (names.has(field.name) || [...names.values()].includes(field.wire)) contradict(parameter, `two parts of the input are called ${field.name}`);
      names.set(field.name, field.wire);
      fields.push(field);
    };
    const needsScalar = (property) => {
      if (!["Scalar", "Enum", "ModelProperty"].includes(property.type.kind) || isBytes(property.type)) {
        refuse(property, "a part of the URL is one number, text, bool, enum or time");
      }
    };

    for (const property of http.operation.parameters.properties.values()) {
      if (wantHeaders.has(property)) {
        if (!isHeaderList(property.type) || property.optional) contradict(property, `all headers of a request are a list that is always there: @headers ${property.name}: Header[]`);
        else if (fields.some(({ from }) => from === "headers")) contradict(property, "another parameter has all headers already");
        else if (messages.has(http.operation)) contradict(property, "a message has no headers of its own, so it does not go with @headers");
        else add(property, property.name, property, "headers");
        continue;
      }
      keepHash(property.type, property);
      if (messages.has(http.operation) && holds(property.type, isFile)) contradict(property, "a message says no type, so it is no File: take bytes");
      else if (!forms.has(http.operation) && !isFile(property.type) && holds(property.type, isFile)) refuse(property, "a File comes in a form or is the whole body: put @form on the operation, or take bytes");
      const part = http.parameters.properties.find((candidate) => candidate.property === property);
      switch (part?.kind) {
        case "path":
          needsScalar(property);
          if (property.optional) refuse(property, "a part of the path is always there");
          add(property, part.options.name);
          fields.at(-1).isInPath = true;
          break;
        case "query":
          needsScalar(property);
          add(property, part.options.name, property, isBodiless ? undefined : "query");
          break;
        case "header":
        case "contentType": {
          const field = readHeader(property);
          if (names.has(field.name) || [...names.values()].includes(field.wire)) contradict(property, `two parts of the input are called ${field.name}`);
          names.set(field.name, field.wire);
          fields.push(field);
          break;
        }
        case "bodyRoot":
          // Inside of it a header or a part of the query would count as one, and @body reads all of it from the body.
          refuse(property, "the framework cannot do @bodyRoot in a request: write @body, and next to it what comes in a header or the query");
          break;
        case "body":
          if (isBodiless) refuse(property, `a ${http.verb.toUpperCase()} has no body: use @query`);
          if (property.optional) {
            refuse(property, models.has(property.type) ? "a body is always there: make its fields optional instead" : "a body is always there");
          }
          if (models.has(property.type)) {
            for (const inner of property.type.properties.values()) add(inner, inner.name, property);
          } else if (isStream(property.type)) {
            const limits = [getMinItemsAsNumeric, getMaxItemsAsNumeric].some((limit) => limit(program, property) !== undefined);
            if (limits) contradict(property, "how much of a stream may come is a number of bytes: @maxSize on the operation");
            add({ ...property, type: pieceOf(property.type) }, property.name, property, "stream");
          } else {
            // A text, a number, a list: the body is that one value, as TypeSpec sends it.
            if (property.defaultValue !== undefined) refuse(property, "a body is always there, so it has no default");
            add(property, property.name, property, "body");
          }
          break;
        case "bodyProperty":
          if (isFile(property.type) && !forms.has(http.operation) && !messages.has(http.operation)) refuse(property, `a File comes in a form or is the whole body: put @form on the operation, or write @body ${property.name}: File`);
          if (isBodiless) refuse(property, `a ${http.verb.toUpperCase()} has no body: put @query before ${property.name}`);
          add(property, property.name);
          break;
        default:
          refuse(property, `the framework cannot read ${part?.kind ?? "this"} into the input: use the path, the query, a header or the body`);
      }
    }
    return fields;
  }

  // `failures` are all that the contract names. `errors` are those that the handler returns. `taken` are those that the
  // framework finds itself, when a value that has to be unique is there already. The others are of the steps.
  function readAnswers(op, caps, ofSteps = []) {
    const named = [];
    const errors = [];
    const taken = [];
    const answers = [];
    let gives, hearsThen; // the model behind the first message, or null for something that is none
    const uniquesWith = (right) => caps.filter(({ rights }) => rights.includes(right)).flatMap(({ table, uniques }) => uniques.filter(({ failure }) => failure !== undefined).map(({ failure }) => ({ failure, table })));
    const ours = [...uniquesWith("Create"), ...uniquesWith("Update")].map(({ failure }) => failure);
    for (const type of variantsOf(op.returnType)) {
      const lost = madeOf(type).find((model) => holdsCaller.has(model) || hears.has(model) || isStream(model) || isFile(model));
      if (lost !== undefined) {
        contradict(op, holdsCaller.has(lost) ? `${lost.name} goes out alone, with no status, headers or body next to it. A page can send its browser on after that`
          : hears.has(lost) ? "what somebody goes on listening to has no status and no headers of its own"
          : `a ${lost.name} goes out with a status or headers as the @body next to them, as in { @header etag: string; @body ${isFile(lost) ? "file: File" : "rows: Stream<Row>"} }`);
        answers.push(program.checker.voidType);
        continue;
      }
      if (failures.has(type)) {
        const failure = failures.get(type);
        named.push(failure);
        if (ours.includes(failure)) taken.push(failure);
        else if (!ofSteps.includes(failure)) errors.push(failure);
      } else if (isFailure(type)) refuse(op, "give this failure a name, as in: model NotFound is Failure<404, \"not_found\">");
      else if (holdsCaller.has(type)) {
        // The handler returns who somebody is now, and the framework makes the token. Or it returns nothing, and the
        // framework takes the cookie away.
        gives = type.name;
        answers.push(type.name === "NoCookie" ? program.checker.voidType : holdsCaller.get(type));
        if (holdsCaller.get(type) !== token) contradict(op, `${holdsCaller.get(type).name} is not what a token holds: put @token("30d") on the model that is`);
        if (loginPageOf(type) !== "") contradict(op, `an answer sends nobody to ${loginPageOf(type)}: that page stands in the @useAuth of the operations that need a login`);
      } else if (hears.has(type)) {
        hearsThen = models.has(hears.get(type)) ? hears.get(type) : null;
        if (hearsThen === null) refuse(op, `what comes behind the first message is a model of the service, and ${getTypeName(hears.get(type))} is none`);
        else keepHash(hearsThen, op);
        answers.push(type.properties.get("_").type);
      } else answers.push(type);
    }
    for (const { failure, table } of uniquesWith("Create")) {
      if (!taken.includes(failure)) contradict(op, `to add a row to ${table} can fail with ${failure}: say so in what it answers`);
    }
    if (answers.length !== 1) {
      contradict(op, answers.length === 0 ? "say what it answers when it succeeds: a model, a list, or void" : "it answers with one thing when it succeeds");
      return { data: "", says: [], errors, taken, failures: named };
    }
    const [succeeds] = answers;
    if (gives !== undefined && pages.has(op)) contradict(op, "a token goes out alone, and not in a page");
    if (!isFile(succeeds) && !isMoreThanBody(succeeds) && holds(succeeds, isFile)) refuse(op, "a File is a whole answer: for a part of one take bytes");
    if (isMoreThanBody(succeeds)) {
      if (hearsThen !== undefined) contradict(op, "what somebody goes on listening to has no status and no headers of its own");
      const { fields, body, ...rest } = readParts(succeeds);
      // The handler returns the body alone, or a struct that has the name of the model or else of the operation.
      const name = fields === undefined ? body ?? "" : models.get(succeeds) ?? claim(`${typeName(`${op.interface?.name ?? op.namespace.name}_${op.name}`)}_Answer`, op);
      return {
        data: name, ...rest, body: body ?? (fields?.some(({ from }) => from === "header") ? undefined : name),
        answer: fields === undefined ? undefined : { name: models.has(succeeds) ? undefined : name, fields },
        errors, taken, failures: named,
      };
    }
    keepHash(succeeds, op);
    // A text, a number, a bool or a time goes out as text/plain, as TypeSpec says. Everything else is JSON.
    const streamsOut = isStream(succeeds) ? succeeds.indexer.value : undefined;
    return { data: isVoidType(succeeds) ? "" : odinType(isStream(succeeds) ? pieceOf(succeeds) : succeeds, op), says: [], errors, taken, failures: named, gives, hears: hearsThen, streamsOut };
  }
}
