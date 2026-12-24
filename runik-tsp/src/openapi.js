// The OpenAPI document comes from TypeSpec's own emitter. What the framework adds to every contract is
// added here: a request that does not fit is answered with 400 before the handler runs.

import { getOpenAPI3 } from "@typespec/openapi3";

const INVALID = {
  type: "object",
  description: "The request does not fit the contract.",
  required: ["error", "message"],
  properties: { error: { type: "string", enum: ["invalid"] }, message: { type: "string" } },
  additionalProperties: false,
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

export async function writeOpenApi(program, contract) {
  const [{ document, diagnostics }] = await getOpenAPI3(program, {
    "openapi-versions": ["3.1.0"],
    "omit-unreachable-types": true,
    "seal-object-schemas": true,
  });
  program.reportDiagnostics(diagnostics);
  addLimits(document);

  // HTTP/1.1 does not tell a body that is empty from one that is not there, and an empty text or empty bytes
  // are a value. So such a body may be left out.
  const canBeEmpty = (type) => type === "string" || type === "runik.Bytes" || contract.scalars.some((scalar) => scalar.name === type && canBeEmpty(scalar.type));

  let isUsed = false;
  for (const { pattern, input, page } of contract.operations) {
    const [verb, path] = pattern.split(" ");
    const operation = document.paths[path.replace(/:([^/]+)/g, "{$1}")][verb.toLowerCase()];
    const { responses } = operation;
    if (input.some(({ from, type }) => from === "body" && canBeEmpty(type))) operation.requestBody.required = false;
    // The client gets the page, and not the model that went into it.
    if (page !== undefined) responses["200"].content = { "text/html": { schema: { type: "string" } } };
    if (input.length === 0) continue;
    const invalid = { $ref: "#/components/schemas/Invalid" };
    const own = responses["400"]?.content["application/json"].schema;
    responses["400"] = {
      description: responses["400"]?.description ?? INVALID.description,
      content: { "application/json": { schema: own ? { anyOf: [invalid, own] } : invalid } },
    };
    isUsed = true;
  }
  if (isUsed) {
    document.components ??= {};
    document.components.schemas = { ...document.components.schemas, Invalid: INVALID };
  }
  return `${JSON.stringify(document, null, 2)}\n`;
}
