# es-parser

A fast JavaScript / TypeScript / JSX parser written in Zig.

Recursive-descent parser with a `MultiArrayList`-backed AST, a single-pass
scalar lexer (SIMD ASCII-identifier fast path), an event-driven semantic layer
(scope tree, symbol table, reference resolution), and a four-tier diagnostic
system (error / warning / info / hint). Extracted from the Ez linter.

## Conformance

| Suite | Result |
|-------|--------|
| [tc39/test262-parser-tests](https://github.com/tc39/test262-parser-tests) | must-parse 3,966 / 3,966 · must-reject 1,389 / 1,389 |
| TypeScript compiler tests (`tests/cases`) | 19,119 / 19,138 |
| Babel parser fixtures — valid | 1,928 / 1,928 |
| Babel parser fixtures — invalid (correctly rejected) | 1,548 / 1,548 |

The remaining TypeScript failures require cross-file type analysis or
transpile-level error recovery, which a single-file parser does not perform.

Babel numbers are over the supported-feature subset: ~1,740 of the 5,216 parser
fixtures are skipped — Flow type syntax, the pipeline operator, and assorted
Stage-x proposals (record/tuple, module blocks, do-expressions, …) — none of
which es-parser targets. TypeScript-specific fixtures are skipped here too;
they run under the TypeScript suite instead.

## Features

- **Languages**: JS, TS, JSX, TSX, `.d.ts` (also `.mjs`, `.cjs`, `.mts`, `.cts`)
- **ES2025**: async/await, generators, optional chaining, nullish coalescing, import attributes, `using` declarations, decorators (standard syntax)
- **Single-pass lexer**: SIMD-accelerated scalar tokenization
- **Scope analysis**: lexical scopes, symbol table, reference resolution
- **CFG**: control-flow graph for reachability analysis
- **Diagnostics**: four severity tiers (error / warning / info / hint)
- **Error recovery**: produces a usable AST even from broken input

## Requirements

Zig `0.17.0`. Zig master (0.18-dev) also builds; `build.zig` picks the
`bitpack struct` spelling of the bit-packed types for it. On master,
`zig build zbc -Dzbc` does not run, because zbc 0.1.4 does not build there.
Delete any unpacked copy of zbc in `zig-pkg/` before building with master (see
[Building and testing](#building-and-testing)).

## Limits

Nesting deeper than 400 levels (statements, expressions, types, JSX) is
rejected with a `maximum nesting depth` diagnostic instead of overflowing the
stack. At that cap optimized builds use about 4 MiB of stack; Debug builds
need about 8 MiB and stop early once a parse has used 6 MiB.

## Usage

Add es-parser to your `build.zig.zon` with `zig fetch`, which records the URL and
hash for you:

```sh
# Pin to a release tag (recommended):
zig fetch --save https://github.com/ericsssan/es-parser/archive/refs/tags/v0.2.15.tar.gz

# …or track the main branch:
zig fetch --save git+https://github.com/ericsssan/es-parser
```

This writes a `.es_parser` dependency (URL + hash) into your `build.zig.zon`.

Then in `build.zig` — the dependency is named `es_parser` and exposes a module
called `es-parser`:

```zig
const es_parser = b.dependency("es_parser", .{ .target = target, .optimize = optimize });
my_module.addImport("es_parser", es_parser.module("es-parser"));
```

### Parsing

Parsing is a two-step pipeline: tokenize, then parse the token slice.

```zig
const es = @import("es_parser");

// Lex
var lr = try es.Lexer.tokenize(allocator, source);
defer lr.deinit(allocator);

// Parse — emit_events = true is set automatically by Parser.parse(),
// enabling the fast-path semantic analyzer.
var tree = try es.Parser.parse(allocator, source, lr.tokens.slice());
defer tree.deinit(allocator);

// tree.nodes  — MultiArrayList of AST nodes
// tree.errors — []const Diagnostic; each carries a .severity field
//               (.@"error" / .warning / .info / .hint)
for (tree.errors) |d| {
    if (d.severity == .@"error") std.debug.print("error: {s}\n", .{d.message});
}
```

For TypeScript / JSX or module mode:

```zig
var lr = try es.Lexer.tokenizeWithLanguage(allocator, source, .ts);
defer lr.deinit(allocator);

var tree = try es.Parser.parseWithOptions(allocator, source, lr.tokens.slice(), .{
    .language = .ts,          // .js, .jsx, .ts, .tsx, or .dts
    .is_module = true,        // enable import/export + strict-mode semantics
    .emit_events = true,      // required to call semantic analyzer later
});
defer tree.deinit(allocator);
```

For Node.js CommonJS sources, pass `.{ .global_return = true }` to
`Parser.parseWithOptions` to allow top-level `return` and `new.target`. The
option also adds a function scope around the program, inside the global scope.
It defaults to `false` and applies only in script mode (`.is_module = false`).

JSX files (`.jsx`, `.tsx`) under the classic runtime call a factory for every
element, so semantic analysis adds a synthetic read reference to the binding
named by the factory. This keeps `import React from "react"` from looking
unused or type-only. Two options control it:

- `jsx_pragma: ?[]const u8 = "React"`: the factory root identifier, such as
  `"h"` for Preact. Set it to `null` for the automatic runtime (React 17+),
  where no synthetic reference is added.
- `jsx_fragment_name: ?[]const u8 = null`: the fragment factory root for
  `<>…</>`, such as `"Fragment"`. When null, fragments use `jsx_pragma`.

Pragmas override these options, as in Babel and TypeScript:
`@jsx h`, `@jsxFrag Fragment`, and `@jsxRuntime automatic` (same as
`jsx_pragma = null`) or `@jsxRuntime classic` (uses `jsx_pragma`, or `"React"`
if that is null).

The factory name is looked up from the scope of the first JSX element or
fragment, and the fragment factory name from the first fragment, as
`@typescript-eslint/scope-manager` does, so any binding can match: an import, a
`const`, a function or a parameter. A binding declared after the JSX matches too,
though a parameter default does not see declarations in the function body. There
is one reference per file for each factory. If nothing binds the name there, the
next element or fragment is tried; if none does, no reference is added. Type
declarations, `import type` and inline `type` specifiers never match, except
`import type h = require("x")`, which gets the reference. For an enum the
referenced node is the enum declaration; otherwise it is the binding identifier.
Details:

- Pragmas are read only from block comments in the file's leading comments,
  before the first token. Text in strings, templates or later comments is
  ignored, and so are pragmas in `//` line comments. A leading UTF-8 BOM is
  skipped.
- The first occurrence of each pragma wins.
- `@jsx` takes priority over `@jsxRuntime automatic` (Babel reports an error
  for that combination; this parser uses the `@jsx` factory).
- Under the automatic runtime, or with `jsx_pragma = null`, the fragment name
  (`jsx_fragment_name` or `@jsxFrag`) is ignored.

### Semantic analysis

```zig
// analyze() always uses module mode (strict, import/export allowed).
// For script mode use analyzeModule(allocator, &tree, false).
var sem = try es.semantic.SemanticAnalyzer.analyze(allocator, &tree);
defer sem.deinit(allocator);

// sem.scopes      — scope tree (ScopeTree)
// sem.symbols     — symbol table (SymbolTable)
// sem.references  — reference list (ReferenceTable)
// sem.diagnostics — semantic diagnostics. Duplicate lexical-binding early
//                   errors are opt-in: analyzeWithOptions(allocator, &tree,
//                   .{ .is_module = true, .diagnose_redeclare = true }).
```

## Building and testing

```sh
zig build test    # unit + lexer + parser + semantic tests + tc39/test262-parser-tests
zig build zbc -Dzbc    # static analysis of src/ with zbc (Zig 0.17)
```

[zbc](https://github.com/ericsssan/zbc) is a lazy dependency that only the
`zbc` step uses. It is requested only with `-Dzbc`, so other builds of es-parser
or of packages that depend on it do not run it. On Zig 0.17, however:

- Once zbc is in the global cache, any build, including a dependent's, unpacks
  it into `zig-pkg/`.
- `zig build --system <dir>` needs zbc to be present in `<dir>`, even without
  `-Dzbc`.

zbc 0.1.4 does not build on Zig master, and master reads a copy in `zig-pkg/`
even without `-Dzbc`. Delete `zig-pkg/` before using master, however the copy
got there.

### Conformance suites

Each step runs a built-in default fixture path, so no arguments are needed.
`conformance-parser-tests` is included in the default `zig build test` step
(its submodule is part of the package distribution). The remaining steps are
standalone — all four suites are external git submodules, so initialize the
corresponding one first, then run the step:

```sh
# Included in the default test step
zig build conformance-parser-tests

# Full tc39/test262
git submodule update --init tests/conformance/test262
zig build conformance-test262

# Babel parser fixtures
git submodule update --init tests/conformance/babel
zig build conformance-babel

# TypeScript compiler tests (also drives conformance-semantic below)
git submodule update --init tests/conformance/typescript
zig build conformance-typescript

# Semantic-analysis robustness sweep: runs the full parse + scope/symbol/
# reference pipeline over the ~19k-file TypeScript corpus to catch analyzer
# crashes. Reports structural tallies (scopes/symbols/refs/diagnostics) — it is
# a robustness sweep, not a correctness gate. Needs the typescript submodule.
zig build conformance-semantic
```

Run a custom corpus or a subset with `-Dfixture=<dir>` on a standalone
conformance step:

```sh
zig build conformance-typescript -Dfixture=tests/conformance/typescript/tests/cases/conformance
```

Supply a directory path relative to the repository root or an absolute path.
The Test262 runner also accepts a file list when invoked directly. The TypeScript
parser runner expects a `tests/cases` path component so it can find the sibling
`tests/baselines/reference` directory, which must be nonempty. It uses a 16 MiB
read limit and fails with the file path and cause if an input cannot be read.
Each default corpus run checks its suite-specific minimum input count. A custom
run requires at least one input.
`zig build test` always uses the bundled parser-tests corpus and its minimum
count.

The Babel runner limits fixture source reads to 16 MiB and exits with the fixture
path and cause if a read fails. Optional local and inherited `options.json` files
have a 64 KiB limit per file. Missing files are allowed. Any other read error
causes the runner to exit with the options file path and cause.

## Support

If you find es-parser useful, please consider:

- **Starring the repo** — it helps others discover the project and motivates continued development
- **Sponsoring** — if this parser saves you time or powers your tooling, a donation helps me maintain and improve it full time: [GitHub Sponsors](https://github.com/sponsors/ericsssan)

Your support means a lot and directly enables better conformance, performance, and new features. Thank you!

## License

MIT
