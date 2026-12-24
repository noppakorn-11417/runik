# What of Odin is used, and what is not

This belongs to [ADR 5](0005-a-handler-is-ordinary-odin.md). It goes through the 36 topics of `examples/demo/demo.odin` of the pinned Odin, and through the packages of `core` and `base` that a web server could use. Everything that is called "the same" was run in a trial, natively and in the sandbox, with the same answer.

## The 36 topics of the demo

"Before" means the framework and the handlers at commit `c9b2bcd`. What belongs to round 2 of ADR 5 or to another task says so. The rest is built.

| Topic | Before | With ADR 5 |
|---|---|---|
| The basics | everywhere | |
| Control flow | `if`, `for` and `switch` in handlers, `defer` and `when` in the framework | `defer` in handlers. `when` stays out of them: it would make the program and the sandbox differ |
| Named results | framework | in every handler that uses `or_return` |
| Any number of parameters | framework | `query(..., values...)` of ADR 6 |
| Overloading | `find` is two procedures with one name | `read` and `exists` as well |
| Structs | everywhere | |
| Unions | the failures of an operation | a `switch` over them has to name all of them |
| `using` | no | no: a reader does not see where a name comes from |
| Context | memory of a request | the logger and the random numbers of a request, set by the framework (round 2) |
| Type parameters | the rights and failures of an operation | |
| Threads | HTTP server, stories | not in handlers: one request is one thread |
| Arrays as vectors | no | no work for it in a web server so far |
| `map` | framework | in handlers for looking things up, inside one procedure, and not for walking through |
| Implicit selectors | `{.Read}`, `.newest` | |
| `#partial switch` | framework | forbidden in handlers, so that a new state cannot be forgotten |
| `cstring` | the library of Postgres | |
| `bit_set` | the rights of an operation | in handlers. As flags in a contract it is not planned yet |
| Deferred procedures | no | no: a call that nobody sees is more to read |
| Reflection | JSON, checking the input | |
| Quaternions | no | no |
| `#unroll` | no | no loop found that is worth it |
| `where` clauses | a right that is missing does not compile | a table without an `id` does not compile, instead of failing when the app starts |
| Foreign code | the only way out of the sandbox, wasmtime, Postgres | |
| Arrays that name their fields | framework | tables over an enum of the contract: a missing value does not compile |
| `@(deprecated)` | no | for a word that is replaced, during one version |
| Walking with several results | framework | |
| `#soa` | no | allowed in handlers, no use yet. In the framework it depends on task 4.10 |
| Constants from literals | everywhere | |
| `Maybe` | everything that may be missing | |
| A context of one's own | framework | |
| `or_else` | everywhere | |
| `or_return` | framework | in every handler that can fail |
| `or_break`, `or_continue` | tools | |
| Numbers of any size | no | no: money fits in an `i64` of cents, and Postgres does the rest |
| `matrix` | no | no: one result is `-0` natively and `0` in the sandbox |
| `bit_field` | no | allowed in handlers, no use yet |

26 of the 36 were used before, and 12 of those could be seen in a handler.

## Packages

131 small handlers called one or more procedures of a package each. 125 of them build for the sandbox, and 115 give the same answer there.

### The same in both, and useful

| Packages | For |
|---|---|
| `strings`, `bytes`, `strconv`, `slice`, `unicode/utf8`, `fmt`, `math` | used today |
| `unicode`, `slice/heap` | searching text, the first ten of many |
| `math/rand` | chance, through the framework |
| `log` | through the framework |
| `encoding/base64`, `encoding/hex`, `encoding/csv`, `encoding/uuid` | exports, keys, ids for others |
| `hash` | ETags. Used in the framework |
| `crypto/sha2`, `crypto/hmac`, `crypto/argon2id`, `crypto/chacha20poly1305`, `crypto/ed25519`, `crypto/blake2b` | tokens and passwords, tasks 2.3, 2.7 and 2.9 |
| `diff` | the review page, task 4.5. `./check` calls the program `diff` today |
| `reflect`, `mem`, `encoding/json` (its tokenizer), `time/datetime`, `container/queue`, `compress/gzip` | inside the framework |

### The same in both, and no use found yet

`sort`, `strconv/decimal`, `unicode/utf16`, `math/bits`, `math/big`, `math/cmplx`, `math/fixed`, `math/linalg`, `math/ease`, `math/noise`, `container/priority_queue`, `small_array`, `bit_array`, `avl`, `rbtree`, `lru`, `intrusive/list`, `topological_sort`, `handle_map`, `xar`, `encoding/base32`, `cbor`, `ini`, `varint`, `endian`, `entity`, `pem`, `asn1`, `hash/xxhash`, the other packages of `crypto`, `compress/zlib`, `lz4`, `xz`, `bzip2`, `shoco`, `image/png`, `qoi`, `bmp`, `text/regex`, `text/match`, `text/table`, `path/slashpath`, `io`, `bufio`, `archive/tar`, `archive/zip`, `relative`.

### Not the same in the sandbox

| What | In the sandbox | So |
|---|---|---|
| `time.now` | 1970, without a word | handlers have `caps.now` |
| `os.get_env` and the rest of `os` | nothing, without a word | not in `vocabulary.txt` |
| `time/timezone` | every zone is UTC, without a word | not in `vocabulary.txt`. A zone can be read from a file inside the program |
| `math/rand` without a seed, `crypto.rand_bytes` | stops the request | the framework gives the seed, from the machine. Secrets are task 2.7 |
| Walking through a `map` | another order. It also changes between two native runs | forbidden |
| `matrix` | `0` instead of `-0` | forbidden |
| `crypto/mldsa` | its key does not fit on the stack | not needed |
| `encoding/xml`, `text/scanner`, `text/i18n`, `odin/tokenizer`, `flags`, `thread` | do not build | not needed in handlers |

### Only for the framework and its tools

`http/server`, `nbio`, `net`, `os`, `path/filepath`, `dynlib`, `sys/*`, `thread`, `sync`, `terminal`, `testing`, `odin/ast` and `odin/parser` (the lint), `prof/spall` (task 4.10), `simd` (task 4.10), `crypto/tls` (task 2.5).
