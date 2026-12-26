// The OpenAPI document comes from TypeSpec's own emitter. What the framework adds to every contract is
// added here: a request that does not fit is answered with 400 before the handler runs, one that needs a login and has
// none with 401, one that a page of another site sends with 403, and one too many with 429.

import { getOpenAPI3 } from "@typespec/openapi3";
import { isId } from "./names.js";

const failure = (code, description) => ({
  type: "object",
  description,
  required: ["error", "message"],
  properties: { error: { type: "string", enum: [code] }, message: { type: "string" } },
  additionalProperties: false,
});
const OURS = {
  400: ["Invalid", failure("invalid", "The request does not fit the contract.")],
  401: ["Unauthenticated", failure("unauthenticated", "There is no login, or it is over.")],
  403: ["CrossSite", failure("cross_site", "A page of another site sent the request.")],
  426: ["UpgradeRequired", failure("upgrade_required", "The address is a WebSocket, and the request does not ask for one.")],
  429: ["TooMany", failure("too_many", "Too many requests like this one came in a short time.")],
};

// JSON Schema only takes `format` for a remark, so the limits of a number are written out. Those of an
// int64 are not: many JSON parsers cannot even read them.
const LIMITS = {
  int8: [-128, 127],
  int16: [-32768, 32767],
  int32: [-2147483648, 2147483647],
  uint8: [0, 255],
  uint16: [0, 65535],
  uint32: [0, 4294967295],
  float: [-3.4028234663852886e38, 3.4028234663852886e38],
};

function addLimits(schema) {
  if (schema === null || typeof schema !== "object") return;
  if ((schema.type === "integer" || schema.type === "number") && LIMITS[schema.format]) {
    const [least, most] = LIMITS[schema.format];
    schema.minimum = Math.max(least, schema.minimum ?? least);
    schema.maximum = Math.min(most, schema.maximum ?? most);
  }
  for (const part of Object.values(schema)) addLimits(part);
}

// In JSON the bytes of a file are base64, and in a form they are as they are.
const FILE = {
  type: "object",
  description: "A file, with its bytes as base64.",
  required: ["contents"],
  properties: { contentType: { type: "string" }, filename: { type: "string" }, contents: { type: "string", contentEncoding: "base64" } },
};

// What a form sends has the same fields as the JSON, but a list that is empty does not come at all. Only
// `multipart/form-data` has room for a file.
function describeForm(document, content, input) {
  const { schema } = content["application/json"];
  const json = schema.$ref === undefined ? schema : document.components.schemas[schema.$ref.split("/").at(-1)];
  const files = input.filter(({ type }) => type.includes("runik.File"));
  const holdsList = (type) => /^(Maybe\()?\[\]/.test(type);
  const isList = (name) => holdsList(input.find(({ wire }) => wire === name).type);
  const required = json.required?.filter((name) => !isList(name)) ?? [];
  const form = { ...json, properties: { ...json.properties }, required: required.length > 0 ? required : undefined };
  for (const { wire, type } of files) {
    const as = (file) => holdsList(type) ? { ...json.properties[wire], items: file } : file;
    form.properties[wire] = as({ contentMediaType: "application/octet-stream" });
    json.properties[wire] = as(FILE);
  }
  const same = files.length === 0 && required.length === (json.required ?? []).length;
  if (files.length === 0) content["application/x-www-form-urlencoded"] = { schema: same ? schema : form };
  content["multipart/form-data"] = { schema: same ? schema : form };
}

// What goes over the wire of a stream is a line for each of its elements, or bytes. OpenAPI 3.1 has no word for lines, so the
// schema of JSON is that of one of them. TypeSpec makes a map out of a list that has another name.
function describeStream(content, pieces) {
  const [[said, { schema }]] = Object.entries(content);
  const element = schema.items ?? schema.additionalProperties;
  const is = said === "application/json" ? { lines: "application/jsonl", texts: "text/plain", bytes: "application/octet-stream" }[pieces] : said;
  delete content[said];
  content[is] = { schema: pieces === "lines" ? element : pieces === "texts" ? { type: "string" } : { contentMediaType: is } };
}

// The answer that brings a cookie, or takes it away.
const withCookie = (description) => ({
  description: "There is no content to send for this request, but the headers may be useful.",
  headers: { "Set-Cookie": { required: true, description, schema: { type: "string" } } },
});
const COOKIES = {
  Cookie: withCookie("The login of the client, which no script can read."),
  NoCookie: withCookie("It takes the login of the client away."),
};

// OpenAPI knows no WebSockets. So an operation with @messages stands there as the GET that asks for one, and what goes
// over it is in `x-messages`: what a client sends, and what comes back for that.
function asMessages(operation) {
  const { requestBody, responses, ...rest } = operation;
  const answers = Object.values(responses).map(({ content }) => content).filter((content) => content !== undefined);
  const [bare] = answers.filter((content) => content["application/json"] === undefined);
  const schemas = answers.flatMap((content) => content["application/json"]?.schema ?? []);
  const json = { "application/json": { schema: schemas.length > 1 ? { anyOf: schemas } : schemas[0] } };
  return {
    ...rest,
    responses: { 101: { description: "From now on the connection is a WebSocket." } },
    "x-messages": {
      ...(requestBody !== undefined ? { message: requestBody.content } : {}),
      // An answer that is a text or bytes has no place for a failure. That ends the connection.
      ...(bare !== undefined ? { answer: bare } : schemas.length > 0 ? { answer: json } : {}),
    },
  };
}

// No client can call a step, and an answer with a token is not the model that TypeSpec has for one. So the document
// drops what nothing in it names any more.
function dropUnused(document) {
  const { schemas = {}, ...components } = document.components ?? {};
  const used = new Set();
  const look = (part) => {
    if (part === null || typeof part !== "object") return;
    const name = typeof part.$ref === "string" ? part.$ref.replace(/^#\/components\/schemas\//, "") : undefined;
    if (name !== undefined && !used.has(name)) {
      used.add(name);
      look(schemas[name]);
    }
    for (const inner of Object.values(part)) look(inner);
  };
  look({ ...document, components });
  for (const name of Object.keys(schemas)) if (!used.has(name)) delete schemas[name];
}

export async function writeOpenApi(program, contract) {
  const isLive = contract.operations.some(({ hears }) => hears !== undefined);
  const [{ document, diagnostics }] = await getOpenAPI3(program, {
    "openapi-versions": ["3.1.0"],
    "omit-unreachable-types": !isLive, // what comes behind a first message is in no answer. The rest is dropped below
    "seal-object-schemas": true,
  });
  program.reportDiagnostics(diagnostics);
  addLimits(document);

  // HTTP/1.1 does not tell a body that is empty from one that is not there, and an empty text or empty bytes
  // are a value. So such a body may be left out.
  const canBeEmpty = (type) => type === "string" || type === "runik.Bytes" || contract.scalars.some((scalar) => scalar.name === type && canBeEmpty(scalar.type));

  // An operation can have a failure of its own with the same status.
  const used = {};
  const alsoAnswers = (responses, status, ...others) => {
    const [ourName, schema] = OURS[status];
    const name = document.components?.schemas?.[ourName] === undefined ? ourName : `Runik.${ourName}`; // the contract has its own
    const ours = { $ref: `#/components/schemas/${name}` };
    const own = responses[status]?.content["application/json"].schema;
    const all = [ours, ...others, own].filter((one) => one !== undefined);
    responses[status] = {
      description: responses[status]?.description ?? schema.description,
      content: { "application/json": { schema: all.length > 1 ? { anyOf: all } : ours } },
    };
    used[name] = schema;
  };
  // And so has the step that looks up who is calling.
  const loggedOut = contract.lookUp && Object.values(document.paths[contract.lookUp.path])[0].responses["401"]?.content["application/json"].schema;

  const hasCookies = contract.operations.some(({ takes, gives }) => takes.includes("Cookie") || gives === "Cookie");
  // The headers that a step reads are sent with the operations where it runs.
  // One that comes out of a model with a name stands somewhere else in the document.
  const itself = (parameter) => parameter.$ref === undefined ? parameter : document.components.parameters[parameter.$ref.split("/").at(-1)];
  const headersOf = new Map();
  for (const step of contract.steps) {
    const { parameters = [] } = Object.values(document.paths[step.path])[0];
    headersOf.set(step, parameters.filter((parameter) => itself(parameter).in === "header"));
    delete document.paths[step.path];
  }

  for (const { pattern, verb: written, data, input, form, streamsIn, streamsOut, pieces, maxSize, before, after, answer, status = 200, page, takes, login, gives, hears, limit } of contract.operations) {
    const [verb, path] = pattern.split(" ");
    const place = document.paths[path.replace(/:([^/]+)/g, "{$1}")];
    const operation = place[written];
    const { responses } = operation;
    for (const parameter of [...before, ...after].flatMap((step) => headersOf.get(step))) {
      const { parameters } = operation;
      const isThere = ({ in: place, name }) => place === "header" && name.toLowerCase() === itself(parameter).name.toLowerCase();
      if (!parameters.some((other) => isThere(itself(other)))) parameters.push(parameter);
    }
    if (verb === "WS") {
      if (input.length > 0) alsoAnswers(responses, 400);
      if (limit !== undefined) alsoAnswers(responses, 429);
      delete place[written];
      place.get = asMessages(operation);
      for (const status of [400, ...(takes.length > 0 ? [401] : []), 403, 426]) alsoAnswers(place.get.responses, status);
      continue;
    }
    if (input.some(({ from, type }) => from === "body" && canBeEmpty(type))) operation.requestBody.required = false;
    if (form && operation.requestBody) describeForm(document, operation.requestBody.content, input); // one with a button alone has no body
    if (streamsIn) {
      describeStream(operation.requestBody.content, pieces);
      operation.requestBody.required = false;
    }
    if (streamsOut) describeStream(responses[status].content, pieces);
    if (maxSize !== undefined) {
      const tooLarge = `The body has more than ${maxSize.said}.`;
      responses["413"] = responses["413"] === undefined ? { description: tooLarge } : { ...responses["413"], description: `${responses["413"].description} Or: ${tooLarge}` };
    }
    // To TypeSpec the id of a row is a model of its own. It goes out like any other number.
    if (isId(data) && page === undefined && responses[status]?.content?.["application/json"] !== undefined) {
      responses[status].content = { "text/plain": responses[status].content["application/json"] };
    }
    // The client gets the page, and not the model that went into it.
    if (page !== undefined) responses[status].content = { "text/html": { schema: { type: "string" } } };
    if (verb === "GET" && status === 200 && answer?.fields.some(({ from, wire }) => from === "header" && ["etag", "last-modified"].includes(wire))) {
      responses["304"] = { description: "The client has this answer already." };
    }
    // And the token, and not the model that TypeSpec has for one.
    if (gives === "Bearer") responses["200"].content = { "text/plain": { schema: { type: "string" } } };
    if (COOKIES[gives] !== undefined) {
      delete responses["200"];
      responses["204"] = COOKIES[gives];
    }
    if (input.length > 0 || hears !== undefined) alsoAnswers(responses, 400);
    // A browser that wants a page is sent to the one for the login.
    const isSent = page !== undefined && login !== undefined;
    if (isSent) {
      responses["303"] = {
        description: "There is no login, or it is over.",
        headers: { Location: { required: true, description: "The page for the login.", schema: { type: "string" } } },
      };
    }
    if (takes.includes("Bearer") || (takes.length > 0 && !isSent)) alsoAnswers(responses, 401, loggedOut);
    if (hasCookies && verb !== "GET") alsoAnswers(responses, 403);
    if (hears !== undefined) {
      // The same request can ask for a WebSocket. Then the answer is its first message.
      responses["101"] = { description: "From now on the connection is a WebSocket, and the answer of a 200 is its first message." };
      responses["200"].description = "The request has succeeded."; // and not what a Live is in a contract
      alsoAnswers(responses, 403);
      operation["x-live"] = { "application/json": { schema: { $ref: `#/components/schemas/${contract.models.find(({ name }) => name === hears).inDocument}` } } };
    }
    if (limit !== undefined) {
      alsoAnswers(responses, 429);
      responses["429"].headers = { "Retry-After": { required: true, description: "In so many seconds one more may come.", schema: { type: "integer", minimum: 1 } } };
    }
  }
  if (Object.keys(used).length > 0) {
    document.components ??= {};
    document.components.schemas = { ...document.components.schemas, ...used };
  }
  if (isLive || contract.steps.length > 0 || contract.operations.some(({ gives }) => gives !== undefined)) dropUnused(document);
  return `${JSON.stringify(document, null, 2)}\n`;
}
