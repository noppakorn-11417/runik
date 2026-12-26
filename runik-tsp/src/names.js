// Names of TypeSpec in the style of Odin: NotFound is Not_Found, postCode is post_code.

const words = (name) =>
  name
    .replace(/([a-z0-9])([A-Z])/g, "$1_$2")
    .replace(/([A-Z])([A-Z][a-z])/g, "$1_$2")
    .split("_")
    .filter((word) => word !== "");

export const snake = (name) => words(name).join("_").toLowerCase();

export const typeName = (name) =>
  words(name)
    .map((word) => word[0].toUpperCase() + word.slice(1))
    .join("_");

export const isPlain = (name) => /^[a-z][a-z0-9_]*$/.test(name);

// Whether an Odin type is the id of a row. []Note_Id is a list of them.
export const isId = (type) => /^\w+_Id$/.test(type);

// Words of the language, which cannot name anything.
export const KEYWORDS = new Set(
  `import foreign package typeid when where if else for switch in not_in do case break continue fallthrough
   defer return proc struct union enum bit_set bit_field map dynamic auto_cast cast transmute distinct using
   context or_else or_return or_break or_continue asm matrix nil true false`.split(/\s+/),
);

// What a generated file calls by its name. A field called string, in a struct with another one that is a string, does not compile.
export const TYPES = new Set("string bool i8 i16 i32 i64 u8 u16 u32 f32 f64 runik".split(" "));
