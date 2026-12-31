# Changelog

All notable changes to this project are documented here. The format is based on
[Keep a Changelog](https://keepachangelog.com/en/1.1.0/), and this project
adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [Unreleased]

### Added

- **`ParseOptions.jsx_pragma` and `jsx_fragment_name` (#88).** The JSX
  factory name is now a parse option (default `"React"`); `null` selects the
  automatic runtime and turns off the synthetic factory read reference. The
  fragment factory can be named separately. In-file `@jsx`, `@jsxFrag` and
  `@jsxRuntime classic|automatic` pragmas (leading comments only) override the
  options. Named imports
  (`import { h } from "preact"`) now match the factory too.

### Changed

- **AST token indexing for TypeScript angle splits (#148).** Use `Ast.tokens`
  with AST token indices. The parser inserts each committed split piece into
  the AST token stream, so indices after the split can differ from the original
  lexer indices. When the AST contains splits, the lexer token buffer is restored
  and the AST owns its expanded token buffer, released by `Ast.deinit`. Other
  ASTs borrow lexer tokens. Keep the lexer result and source alive while using
  the AST to cover both cases.

- **zbc is a lazy, opt-in dependency (#81).** The self-check moved from the
  install step to `zig build zbc -Dzbc`. Other builds, including those of
  dependents, no longer request zbc, and conformance steps no longer run it.
- **Builds on current Zig master.** The bit-packed types (`ScopeFlags`,
  `SymbolFlags`, scope `Event`) come from a `layout` module that `build.zig`
  picks by Zig version, because 0.18 spells them `bitpack struct`. Code that
  compiles `src/root.zig` without `build.zig` has to supply that module. Hash
  maps use the unmanaged `.empty` form.
- **`ts_type_query` documented as never emitted (#110).** A new test checks
  that `typeof a.b<string>` keeps its type arguments under `ts_typeof_type`.

### Fixed

- **Missing and wrong references in the scope data.** Code that finds unused
  or reassigned variables from the references now sees these:
  - `async` used as a plain name, as in `async;`, `async(x)` or `async = 1`,
    is a reference. The `async` of an async arrow function is not.
  - A name in parentheses has the same reference kind as without them:
    `(x) = 1` is a `write`, `(x) += 1`, `(x)++` and `++(x)` are `read_write`,
    and `typeof (x)` is `type_of`. They were all `read`.
  - JSX elements such as `<_Icon />`, `<$ />` and `<É />` read the variable of
    that name. As in TypeScript, only names that start with `a` to `z` or
    contain a hyphen are intrinsic elements, so `<é />` is a reference, and
    `<My-element />` no longer counts as a use of `My`.

- **`return` inside `with` in JavaScript (#138).** In JavaScript, `return`
  inside a `with` statement but outside any function is now an error in scripts
  parsed without `global_return`, and inside a class static block with or
  without it. TypeScript behavior is unchanged.

- **CommonJS `new.target` and object methods in static blocks (#138).**
  Scripts parsed with `global_return` now accept top-level `new.target`, and
  object methods inside a class static block can use `arguments`. Plain
  object methods (with plain or computed keys) no longer inherit `super()`
  from an enclosing constructor.

- **`super()` in nested functions (#138).** Function declarations and
  expressions, object getters and setters, and async and generator object
  methods no longer inherit `super()` from an enclosing constructor, in their
  parameters or bodies. Arrow functions still do. TypeScript behavior is
  unchanged.

- **Regular expression escapes and class ranges with the `u` flag (#142).**
  With the `u` flag, the parser now rejects escapes the grammar does not
  allow, such as `/\-/u` outside a class, `/[\&]/u` and `/[\q{ab}]/u`, and
  class ranges whose code points are out of order, such as `/[b-a]/u`. A
  literal `[` inside a class no longer hides the groups after it, so
  `/[[](a)\1/u` is accepted.

- **Unicode Sets regular expression class strings (#93).** The parser now
  rejects unescaped class syntax characters inside `\q{...}` disjunctions
  with the `v` flag.

- **JavaScript arrow parameter early errors (#93).** Plain and async arrows
  now reject illegal `yield` and `await` expressions throughout parameter
  patterns, including computed keys and nested defaults. Nested functions
  retain their own grammar for `yield` and `await`.

- **TypeScript class expression type parameters (#168).** Class expressions
  now bind their type parameters in the class scope, including references
  in constraints, defaults, and members.

- **TypeScript class method type parameters (#154, #168).** Methods in class
  declarations and class expressions now declare their type parameters in
  their own scope, where they can shadow same-named outer types.

- **TypeScript class member decorators (#149).** Decorators on class members
  and legacy class parameters now parse chained calls, optional chaining,
  non-null assertions, tagged templates, and type arguments. A member
  decorator with bare type arguments followed by a member name on the same
  line, such as `@d<T> x`, now reports a syntax error.

- **TypeScript decorator compatibility.** Uncalled generic decorators can
  precede a generator method on the same line. Nested class expressions use
  their enclosing `await` context for decorators.

- **Nested functions in `using` and `await using` initializers (#164).**
  A nested function in a sloppy script can use an escaped `let` binding in
  these initializers, just as it can in a `let` or `const` initializer.

- **Escaped keywords in import and export names (#163).** JavaScript and
  TypeScript accept names like `d\u0065fault` in named imports, export aliases,
  and re-exports wherever the grammar accepts any identifier name.

- **TypeScript references to `async` (#172).** Direct type references named
  `async` now retain their identifier node and any type arguments, including
  inside nested generics such as `Box<async<string>>`.

- **TypeScript angle-token ranges (#148).** Split angle operators now have
  correct byte offsets and text in nested types, calls and decorators, including
  next to assignment. Failed lookahead, including JSX type-argument parsing,
  restores the original operator token.

- **References find declarations that follow them (#168).** A reference in a
  scope that declares the name later, as in `let x; { x; let x; }`, no longer
  resolves to the outer binding. Parameters and return types still cannot see
  what the function body declares.
- **More TypeScript names are declared or referenced (#168).** `infer R`
  declares a type, visible in the `extends` clause and the true branch of its
  conditional type, and a conditional type with `infer` now adds a block scope;
  `x` in `x is T` and `asserts x` reads the parameter; and a class expression's
  superclass has its AST node.
- **Type and value names resolve in their own namespaces (#150).** A type
  reference no longer resolves to a same-named parameter or variable, and a
  value reference no longer resolves to a type alias, interface or type
  parameter. Classes, enums, namespaces and imports are both. The operand of a
  `typeof` query resolves to a value, including one named like a keyword type
  (`typeof object`), and `export { x }`, `export default x` and `export = x`
  take either. The superclass of a TypeScript class expression is now parsed as
  an expression, as in a class declaration: it is a `read` reference rather than
  a `type_read`, and type syntax such as `extends A[]` is an error. Other
  expressions after `extends` that TypeScript rejects, such as
  `class extends a > b {}` and `class extends a = b {}`, are now accepted too; a
  TypeScript class declaration already accepts them.

- **The JSX factory reference reaches every kind of binding (#77).** `const h`,
  `function h` and parameters now get it, as imports do, and so does the
  `@jsxFrag` / `jsx_fragment_name` binding. The name is resolved from the scope
  of every JSX element and fragment (the fragment factory name from every
  fragment), and each binding found gets one reference. In
  `xs.map(h => <li>{h}</li>); <div/>;` both the parameter `h` and an imported
  `h` are therefore used. An import that is shadowed at all of them gets none.
  The reference's scope is the one that declares the binding.
  `scope_events.EventKind` has a new `jsx_factory` variant, and `Ast` carries the
  factory names.

- **Names spelled with `\u` escapes are compared by value (#76).** `a` and
  `\u0061` are now one name for redeclarations, references, labels, private
  names, export names (including string export names), `__proto__`,
  `constructor`, `prototype`, `eval`, `arguments` and `let`, and duplicate
  export names are reported for `export … from` too. Symbol names hold the
  decoded value; `Ast.nodeName` and `tokenText` still return the source text.
  `Parser.identifierName`, `Parser.tokenNameIs` and `Ast.nodeNameToken` are new
  public functions.

- **TypeScript accepts `await` as a name (#155).** As typescript-estree does,
  TypeScript files accept `await` for variables, parameters, function, class and
  namespace names, import and export bindings, including in modules and async
  functions. At the top level of a script file, in a non-async function, in a
  class field initializer and in a namespace body outside async functions it is
  also an identifier in expressions (`await;`, `await.x`, `await(1)`) unless a
  word or literal follows on the same line. At a module's top level and in async
  functions it stays an operator, and in a class static block it remains an
  error. JavaScript is unchanged.
- **`[...a,]` and `{...a,}` have one list entry.** A comma after a last spread
  no longer adds a `.none` entry to `array_literal` and `object_literal`, so
  `.none` in an array means a hole. Used as a pattern, both still report that
  the rest element must be last, including in arrow parameters such as
  `({ ...a, }) => 1`.
- **Valid code around arrows and class fields was rejected (#152).** In
  TypeScript, `x ? async (b) : (c) => q` reads `async (b)` as a call, and
  `x ? ({ a: 1 }) : b => c` no longer reads the object as parameters. An arrow
  with a return type inside brackets in a conditional branch keeps its type,
  and `async()` is a call expression rather than the identifier `async`. In
  JavaScript and TypeScript, arrows are accepted in statements, computed
  members and templates inside an operand of a binary or unary operator, as in
  `1 + { m() { return a => a } }`. Class fields named like a modifier can have
  `?`, `!` or a type annotation (`async: T`, `accessor?: T`), and `public`,
  `abstract` and the like alone on their line are field names; `abstract` on the
  line above `class` no longer makes the class abstract. Nested
  conditionals with arrows in the false branch no longer take exponential time. `get`, `set`,
  `async` (JavaScript only) or `*` before a class member that has no parameter
  list is now an error, as are an optional `get` or `set` and a `!` on the line
  after a field name.
- **Unterminated strings at the end of the file.** The token of a string
  literal that ends the file with a backslash, as in `"k\`, now has the right
  range: it ends where the source ends.
- **Parameter bindings are the same for every kind of function (#144).**
  `({ a = 1 }) => a`, function expressions and object methods declared no
  binding for `a`. All functions now declare their parameters the way function
  declarations do. This also fixes functions inside a parameter default, whose
  own parameters could be missing and which did not see the parameters of the
  enclosing arrow; array-pattern parameters declared twice; and typed arrows
  after `?` in TypeScript, which declared none. Type parameters of generic
  arrows resolve in annotations, and a `this` parameter of an arrow is no longer
  a symbol.
- **Computed class methods have their own function scope (#144).** Parameters
  of `class A { [k](a) {} }` were declared in the class scope and a `var` in the
  body outside the class, and a `return` or `throw` in the body made the code
  after the class unreachable.
- **What differs from 0.2.15 for consumers of the scope tree (#144).** Scope,
  symbol and reference ids can differ: an arrow's scope now comes before the
  scopes inside its parameters, and computed class methods add a scope.
  References in an arrow's parameter annotations and return type belong to the
  arrow's scope. Duplicate parameters of a computed class method are an error.
  With `diagnose_redeclare`, so is a `let`, `const` or `class` in the body that
  repeats a parameter which had no binding before, or one of a computed class
  method.
- **Rejected TypeScript readings leave no scopes or names behind (#144, #147).**
  In `(a = n < (b, c)) => a`, the parser first reads `<(b, c)` as type
  arguments. When it went back, the scope of that reading stayed open: `b` and
  `c` were declared as parameters, and the rest of the file belonged to that
  scope. The same happened with `f<<T>(a)`, `async<<T>(a)`, and, in code with
  syntax errors, with type arguments of JSX elements and decorators and with
  JSDoc `?Type`. Reading the name of a left-over declaration or reference could
  panic.
- **Rejected TypeScript readings leave no parent links behind (#151).** In
  `ok = n < (b = ({ c }: T) => q)`, the type reference `T` had a property of
  the pattern as its parent instead of the type annotation.
- **Type parameters after a rejected type parameter list (#151).** In
  `q0 < { p: 1 < m }; class C { m<T>(v: T) {} y: T }`, the `T` of the method was
  declared in the class scope, and `y: T` resolved to it. The same happened
  after a syntax error in the type parameters of a function, interface or type
  alias.
- **Computed keys in object literals inside class bodies (#141).**
  `class A { f = { [k]: 1 } }` parses, also in static blocks and computed
  member names. The object literals `{ [k] = 1 }` and, inside a class,
  `{ [k] }` were accepted and are now errors.

- **Function and class names, Unicode regex classes, and private names (#139).**
  Contextual keywords such as `set`, `from` and `async` are accepted as function
  and class names wherever the grammar allows them. `/[-\w]/u` parses. An
  unescaped `]` outside a class is now an error with the `u` or `v` flag, and so
  are invalid `v`-mode ranges and set operands such as `/[a-\w]/v` and
  `/[a-z&&b]/v`. Private names resolve through nested functions in a class.
  Object methods no longer take `yield` and `await` from the outer function:
  `async function f(){({m(){class await{}}})}` parses, and `await x` in that
  method is an error. The heritage of a class expression is strict code.
  Outside TypeScript ambient declarations, `eval` and `arguments` are errors
  as class names, and a function whose body has `"use strict"` may not have a
  strict-mode reserved name. The texts of some diagnostics changed.

- **Top-level `return` in CommonJS (#96).** The existing
  `ParseOptions.global_return` option now allows top-level `return` in script
  mode. It defaults to `false` and has no effect in module mode.
- **Regression test for diagnostics freed on TS speculation rollback (#124).**
  The leak reported against 0.2.14 (`<{id:number;}>(…)` and similar type
  assertions) was fixed in 0.2.15, which calls the existing
  `truncateDiagnostics` when a speculative parse rolls back; a
  `std.testing.allocator` test now guards it.
- **TS `typeof new.target` outside a function is rejected (#120).** A type
  query such as `let x: typeof new.target;` now reports the same diagnostic
  as `new.target` in an expression at that position.
- **Parser context is restored after a failed parameter list (#118).** The
  `new.target`, `async`, generator, constructor and class-field flags set for
  method and function parameters are now restored with `defer`, so error
  recovery no longer hides later diagnostics such as a top-level `new.target`
  or misreads `yield` after `function* f(a b) {}`.
- **Debug builds fit the nesting cap in an 8 MiB stack (#103).** The
  parser's small hot helpers (`advance`, `peek`, `addNode`, `emit*`, …) were
  `inline fn`, which Debug inlines with fresh stack slots per copy, so
  recursive frames reached 15 to 21 KiB (400 levels needed 9 to 13 MiB). They
  are now inlined only in optimized builds, cutting the largest Debug frames
  3 to 4x. As a backstop, Debug `enterRecursion` also refuses with the same
  `maximum nesting depth` diagnostic once a parse has used 6 MiB of stack.
  Optimized builds are unchanged.
- **`new.target` outside functions is reported in TypeScript files and in
  top-level computed class keys (#115).** `class C { [new.target]() {} }` and
  `new.target` at the top level of a .ts file now get the same error as in JS.
- **`debug.dumpAst` output is bounded by the AST size (#100, #110).** Before
  #107 the dumper read `ts_type_reference`'s type-argument offset as a node
  index; in contextualTypingOfTooShortOverloads.ts that offset named the
  enclosing `ts_intersection_type`, so the dump cycled and doubled per level
  up to the depth cap and used tens of GB. The walk is now iterative (heap
  stack, no recursion) and expands each node once, printing a repeat as
  `<repeated node N>`, so output stays linear in the node count and deep
  trees no longer need 256 stack frames.
- **`debug.dumpAst` no longer panics on valid trees (#104).** The dumper
  decoded each tag's children by hand and read extra_data offsets (for
  example the type arguments of `Foo<A>`) as node indices, indexing past
  the node array once extra_data outgrew it. It now walks children through
  `parent_builder.forEachChild`, the single tag table, so it also prints
  children it used to skip (type annotations, type parameters, return
  types). Every parser test input is now also dumped.
- **`infer U extends X` children now get parents (#108).** `ts_infer_type`
  listed no children in `parent_builder`, so the inferred name and its
  `extends` constraint had no parent index and were missing from
  `dumpAst`. The tag-coverage test now asserts the exact set of tags the
  parser never emits.
- **Parser test follow-ups (#110).** The tag-coverage test fails on a sample
  that has a diagnostic, and on mismatch prints tags newly missing and newly
  emitted. New tests cover `infer U` with no `extends` and the backtracked
  `(infer U extends X ? A : B)` case, where the constraint stays empty.

## [0.2.15] - 2026-12-12

### Security

- **Deeply chained expressions and type operators no longer overflow the
  stack.** Right-recursive paths skipped the nesting-depth guard: `a=a=…`
  (and `||=`, `&&=`, `??=`), `a?b:a?b:…`, `a**a**…`, `a=>a=>…`,
  `yield yield …`, nested call arguments, spreads and computed members, and
  the TypeScript type operators `keyof`, `readonly`, `unique` and
  `infer … extends`. Inputs of roughly 20–300 KB crashed the host process
  with SIGSEGV. The guard now sits on `parseExpressionPrec`, which parses every
  expression operand, and on `parsePrimaryType`, which parses every
  type-operator operand. Inputs that reach the cap get the usual
  `maximum nesting depth (400) exceeded` diagnostic.
  - The cap stays at 400. `parsePrimaryExpression` no longer counts a level of
    its own, because every path into it already passes through a guarded
    function. Parenthesised, array and object nesting keep the same capacity
    as before. Across ~177k surveyed files (conformance suites and large
    node_modules trees) the deepest real-world nesting is 146. The worst-case
    stack at the cap is ~13 MiB in Debug and ~4 MiB in ReleaseSafe/ReleaseFast.
    That fits Zig's default 16 MiB stacks in every mode, and an 8 MiB host
    thread in optimized builds.
  - Backtracking a speculative parse now frees the diagnostics it discards.
    `restoreSpeculative` and five inline backtrack sites truncated the list
    without freeing the messages, which leaked whenever a speculation had
    emitted one. The depth guard firing inside `infer X extends …` is one way
    to reach that.
- **Arrow parameter defaults no longer crash, hang or misread the AST.** The
  walks that look for `yield` / `await` in arrow parameter defaults
  (`containsNodeTag`, `containsAwaitIdentifier`) treated `lhs` / `rhs` as node
  indices for every node tag. For arrays, objects, calls, conditionals,
  classes and other tags those fields index `extra_data`, so the walk read
  unrelated nodes or memory. Inputs of a few dozen bytes triggered it:
  - **Endless recursion (stack overflow):**
    `function t(){} var f = ({ [t()]: x } = {}) => {};` as a module, or
    `function* g() { (a = class { [yield]() {} }) => {}; }` in any mode.
  - **Out-of-bounds read:** `async (a = class{[x](){}}) => {};` read through
    a wild index (Bus error).
  - **CPU hang:** `async (a = 0, b = class{[x](){}}) => {};` ran for minutes.
  - **Wrongly rejected valid code:** for example
    `` async function f() { await y; var g = (a = `${b}`) => {}; } `` was
    rejected with "Arrow function parameters cannot contain await
    expressions".
  - Both walks are now iterative. They take each tag's children from
    `parent_builder.forEachChild`, and a visit budget of the node count bounds
    them even on a malformed tree. `forEachChild` is the per-tag child layout
    that `setChildParents` used, extracted so the two can't drift apart. The
    switch is exhaustive, and `buildParentsOnly` output and speed are
    unchanged.
  - Following the real children also fixes a missed early error:
    `function* g() { (a = b ? yield : c) => {}; }` is now rejected. A class
    in a default contributes only its heritage and computed keys, per the
    ClassTail `Contains` rules.
- **Long parameter lists and TypeScript `<` speculation parse in linear
  time.** Duplicate-parameter checks for arrows, strict functions, methods
  and non-simple parameter lists compared every pair of names. They now use
  a hash set above 16 names, with the same verdicts. A failed type-argument
  list or generic-arrow attempt is memoized by `<` offset and parser
  context, and the generic-arrow attempt undoes `>>` splits on backtrack.
  Before, 32k chained `a < a < … b` took ~2.1 s, a 32k-parameter arrow ~4.6 s,
  and nested `<A>(a = <A>(a = …))` was exponential (187 bytes took 8.4 s).
  The splits fix also corrects `<A>(a = f<B<C>>(x))`, which read the inner
  call as `f < B<C>(x)`.
- **Nested `infer X extends …` no longer takes exponential time.** A
  rejected `infer` constraint was parsed again as a conditional type's
  `extends` clause, which reached every nested level twice or more: 391
  bytes of `type T = {a: infer b extends {a: infer b extends …` took 64 s,
  and `a<infer b extends …`, `(`, `[` and the valid
  `A extends (infer b extends … ? 1 : 2) ? …` doubled per level. Rejected
  constraints and conditional `extends` clauses are now memoized by token
  and parser context. Inside such an attempt, a type literal or the members
  after a mapped type's `[K in T]: V` stop at the first member that fails
  instead of reading the rest of the input as members, and token splits
  (`>>` read as `>` `>`) are undone when the attempt is rejected. Left in
  place, a split turned the memos off for every earlier token, so
  `{a: infer b extends G<…>>` still doubled per level. 16k levels of each
  shape parse in under 50 ms (ReleaseFast). Valid input parses as before,
  except that `A extends (infer X extends G<G<B>> ? 1 : 2) ? 1 : 2`, which
  re-read a stray split `>`, now parses without errors as tsc does. A
  memoized rejection reused with more nesting budget than it failed with
  reports `maximum nesting depth (400) exceeded`.
- **TypeScript `<` speculation near the nesting cap no longer misparses.**
  - A failed generic-arrow head was reused at any nesting budget, so after
    about 197–198, 297–298 or 397–398 chained `a <`,
    `<T,>(p = <T,>(p = 1) => p) => p` was rejected and
    `(a = <T>(p: T) => 1)` became the type assertion `<T>((p: T) => 1)`.
    A failure that ran into the cap is now reused only at a similar budget,
    as for type arguments.
  - After a long `a < a < …` chain, `f<B<…>>(y)` or `f<[[…]]>(y)` with 100+
    levels of nesting could parse as `(a < … < f)<B<…>>(y)` or as plain
    comparisons, without an error: at 136 of 840 lengths swept (100 and
    130 levels, 1–420 `a <`). Two causes:
    - An operator loop retried type arguments that its inner loop had just
      failed at the cap, with one more level to spare. A failure that did
      not depend on the budget is now reused; one that did is retried, and
      if the retry parses, `maximum nesting depth (400) exceeded` is
      reported.
    - Outside any speculation, a failure recorded deeper in the chain with
      a smaller budget was reused. It is now reused there only if an error
      has already been reported or no later `>` could close the list
      (counted from the angle brackets, once per parse). Otherwise the
      attempt runs again, up to 64 times per parse; past that the parser
      reports the nesting-depth error. A 32k-long chain still parses in
      under 20 ms with or without a trailing `>`.
    All sampled inputs (k around 100/200/300 and the endpoints) now parse as
    calls or report the nesting-depth error.
- **Nested v-flag regex classes and long dotted JSX names no longer overflow
  the stack.**
  - `validateRegexVFlagClass` recursed once per nested `[` with no limit, so
    `/[[[…a…]]]/v` crashed (~20k levels in Debug, ~200k in release). It now
    counts against the nesting cap and reports
    `maximum nesting depth (400) exceeded`.
  - The JSX closing-tag compare (`jsxNameEql`) recursed once per dot of a
    member name, so `<a.a.…a></a.a.…a>` crashed at ~50k dots in Debug. It now
    walks the left-deep chain in a loop. Mismatched names such as
    `<a.b.c></a.b.d>` are still rejected.
- `parent_builder`'s extra-data reads (behind `forEachChild` and
  `buildParentsOnly`) are bounds-checked. Fields past the end of `extra_data`
  read as "no child", instead of reading out of bounds in unsafe builds.
- A failed speculative parse no longer leaks entries on the shared scratch
  stack. `parseFormalParameters_inner` had no `errdefer` pop, so when
  `parseTsTypeAssertion` backtracked from a generic-arrow attempt, the
  leftover entries became bogus statements: valid TypeScript such as
  `x=<A>(a=b+c+d,1)` parsed as three root statements. Every scratch save that lacked one now has an `errdefer` pop, and
  statement-list recovery resets the scratch stack after a failed statement.
- `debug.dumpAst` stops at `max_dump_depth` (256) levels and prints a marker.
  Left-assoc chains like `a+a+…` build trees as deep as the chain is long, and
  the recursive dump overflowed on them.

### Changed

- **Builds on Zig 0.17.0.** `minimum_zig_version` is now `0.17.0` (was
  `0.17.0-dev.607`), and CI is pinned to it.
  - `std.ArrayList` gained a `pointer_stability` field, so lists that were
    built as `.{ .items = &.{}, .capacity = 0 }` are now initialized with
    `.empty`.
  - `std.ArrayListUnmanaged` is replaced by `std.ArrayList`, the same type
    under its current name. 0.18-dev removes the old alias.
  - The zbc self-check hangs off `b.getInstallStep()` rather than
    `b.default_step`. The default step is the install step on 0.17, and 0.18-dev
    removes the `default_step` field.
  - A `catch x + 1` fallback in the regex back-reference check now has explicit
    parentheses. The behaviour is unchanged; 0.18-dev rejects the unparenthesized
    form.
  - The zbc dependency moves to v0.1.4, its Zig 0.17 release. v0.1.3 does not
    compile on 0.17.0.

### Tests

- Conformance runners now find files on Linux. Zig 0.17 opened their
  directories non-iterable, so on `ubuntu-latest` every runner found 0 files
  and passed. Directory read errors are now fatal, and a runner fails when it
  finds fewer files than `--min-files` (default 1).
- Regression tests for 20,000-deep `c ? 1 : c ? 1 : …` chains (#101): they
  report the nesting-depth error instead of overflowing the stack, and a
  390-level chain parses without errors.

## [0.2.14] - 2026-06-26

Written after the fact from the git history between v0.2.13 and v0.2.14.
Numbers are the issues each change fixes; PR numbers are given where the
change landed through a pull request.

### Security

- **Use-after-free in CFG construction (#17, PR #26, commit 24ba156).**
  After the CFG's pool was reallocated, the builder kept a pointer into the freed
  buffer, so crafted input could cause a use-after-free read and an
  out-of-bounds write.

### Added

- `Language.js_ts` mode for JS files with TypeScript annotations (#32, PR #46).
- One `jsx_text` token per JSX text child in `.jsx` (#61, PR #69) and in
  `.tsx` (#70, PR #71).

### Fixed

- Parser: grow the label, import-attribute and export-scope tracking buffers
  (#19).
- Lexer: grow the template brace-depth buffer instead of desyncing past 16
  levels (#19, PR #27).
- Semantic: scope, function and branch stacks past depth 256 (scopes, #18, PR #24)
  or 64 (functions and branches, #25) dropped pushes while still popping.
  The pops were guarded, so there was no out-of-bounds access; the result was
  silent analysis errors, such as spurious redeclaration diagnostics.
- CFG: catch and post-labeled-break segments were wrongly unreachable (#57,
  PR #67).
- `export type { X }` local specifiers emit a `type_read` reference (#33).
- JSX emits a read reference for the factory with intrinsic elements (#34,
  PR #39), fragments (#40, PR #42), and component and member-expression
  elements (#41, PR #43).
- Enum members are declared as symbols in a `ts_enum` scope (#31, PR #44).
- Interface, call-signature and constructor-type parameters are declared as
  symbols (#30, PR #45).
- `class_expr_name` participates in TDZ (#47, PR #50).
- A namespace body opens a `ts_namespace` scope, not a block (#52, PR #54).
- A parameter type annotation resolves in the enclosing scope (#53, PR #55).
- Arrow parameter defaults resolve in the parameter scope (#56, PR #58).
- A concise arrow with a typed return opens a scope and declares its
  parameters (#60, PR #63).
- A parenthesized type parses as an arrow return type (#62, PR #65).
- An import-equals declaration declares an `import_binding` symbol (#64,
  PR #66).
- `let` followed by a binding list on the next line is one declaration
  (#59, PR #68).

### Removed

- The dead, unwired streaming and parallel-resolver subsystem (#20), and
  zero-caller functions and orphaned constants (#22).

### Other

- Fixed 19 stale or incorrect comments (#21).
- A test pins `namespace_decl` symbol emission (#48, PR #51).

## [0.2.13]

A correctness release for TypeScript catch clauses: a typed catch binding now
keeps its annotation instead of silently dropping it.

### Fixed

- **Typed catch bindings retain their type annotation.** The catch-clause type
  annotation (`catch (e: any)` / `catch (e: unknown)`) was parsed and then
  discarded, so a typed catch variable was structurally indistinguishable from
  an untyped one and downstream consumers (e.g. a type checker) could not
  recover the annotation. The parsed type is now wrapped in a
  `ts_type_annotation` node and attached to the catch-binding identifier's `rhs`
  slot — the same mechanism used for variable and parameter bindings — and the
  identifier's span is extended through the annotation. The existing TS1196
  any/unknown validity diagnostic is unchanged. ([#16](https://github.com/ericsssan/es-parser/issues/16))

## [0.2.12]

A correctness release for TypeScript regex and tuple types: invalid regex
literals no longer vanish from the AST, and labeled tuple members keep their
names.

### Added

- **Named tuple members are preserved.** A labeled tuple element
  (`[a: number, b?: string]`) was detected but its label token was skipped and
  never stored, so `[a: number, b: string]` and `[number, string]` produced
  identical ASTs. A new `ts_named_tuple_member` node (main_token = label,
  lhs = element type, rhs = optional flag) now retains the label for both the
  plain and the spread (`[...rest: T[]]`) forms, surfaced as `TSNamedTupleMember`
  in the ESTree layout and parented correctly. Element names are display-only in
  TS, so this purely preserves information the grammar already parsed.
  ([#15](https://github.com/ericsssan/es-parser/issues/15))

### Fixed

- **Invalid regex bodies recover to a `regex_literal` node.** A RegExp with an
  invalid inner pattern (bad unicode property name, quantifier without an atom,
  invalid class escape, …) made the parser's body validators throw, triggering
  recovery that collapsed the literal into an `error_node` — leaving downstream
  type consumers with no typed node at that position. These patterns are genuine
  syntax errors (V8 and tsc reject them too), but — like tsc — the diagnostic is
  now emitted while the `regex_literal` node survives (typing as `RegExp`)
  instead of being discarded. The lexer was never at fault; the fix is purely in
  parser error recovery. ([#14](https://github.com/ericsssan/es-parser/issues/14))

## [0.2.11]

A bug-fix release: generic arrow functions no longer lose their type
parameters.

### Fixed

- **`ArrowData` stores type parameters.** Generic arrow functions such as
  `<T, U>(x) => ...` parsed their type-parameter list but never recorded it on
  the node, leaving the `ts_type_parameter` nodes orphaned (no parent) and
  recoverable only via a fragile backward-scan heuristic that broke on nested
  generics like `(arg: T) => U`. `ArrowData` now carries
  `type_params`/`type_params_end` (mirroring `FnData`), populated for both the
  `<T>(...) =>` and `async <T>(...) =>` paths, and `parent_builder` links the
  type-param subtree so the nodes are correctly parented.
  ([#13](https://github.com/ericsssan/es-parser/issues/13))

## [0.2.10]

A bug-fix release: generic constructor types no longer lose their type
parameters.

### Fixed

- **`parseConstructorType` preserves type parameters.** Generic constructor
  types such as `new <T>(x: T) => T[]` parsed their type-parameter list but
  discarded the result, leaving `FnData.type_params`/`type_params_end` at their
  `0,0` default so consumers saw a non-generic constructor type. The
  `parseTypeParameterList` result is now captured and stored on the
  `ts_constructor_type` node, matching the function-type path.
  ([#12](https://github.com/ericsssan/es-parser/issues/12))

## [0.2.9]

A tooling release: zbc static analysis integrated into the default build step.

### Changed

- **zbc static analysis wired into `zig build`.** Running `zig build` now
  builds and runs the [zbc](https://github.com/ericsssan/zbc) analyzer over
  `src/` as part of the default step. The dependency is declared as a URL
  package (zbc v0.1.3) so it is fetched and compiled automatically with no
  manual setup required. `zig build test` is unaffected.

## [0.2.8]

A hardening release: two sites flagged by static analysis.

### Fixed

- **`code_path.zig`: assert inline-buffer invariant.** `setLastEntry` documented
  `sl_count > 0` as a caller guarantee but had no machine-checkable guard; added
  `std.debug.assert(self.sl_count > 0)` so violations surface in Debug builds.
- **`unicode_id.zig`: overflow-safe binary-search midpoint.** `rangeContains` used
  `(lo + hi) / 2`; changed to `lo + (hi - lo) / 2` to avoid theoretical unsigned
  wraparound on large inputs.

## [0.2.7]

A bug-fix release: correct AST representation of sequence expressions with
missing operands, and two README inaccuracies.

### Fixed

- **Sequence expressions with missing operands now carry `.none` placeholders
  in the AST.** Previously `(A, )`, `(, B)`, and `(, )` produced incorrect
  nodes — a trailing comma returned a `grouping_expr` containing only the
  left operand, and a leading comma would fail to parse the first element at
  all. Both cases now produce a `sequence_expr` whose element list contains
  `NodeIndex.none` for each missing operand, matching the structure needed by
  type inference (`(A, )` → `any`; `(, B)` → type of `B`; `(, )` → `any`).
  The arrow-parameter validation loop is also guarded against `.none` entries
  that can appear during error recovery.

### Changed

- **README: corrected two inaccuracies.** The conformance section described
  `conformance-parser-tests` as a "bundled submodule" with "no submodule
  needed" — all four suites are external git submodules; the real distinction
  is that `test262-parser-tests` is wired into the default `zig build test`
  step and its submodule is part of the package distribution. Also fixed the
  `emit_events` code comment: "required for semantic analysis" implied the
  parser needs events to produce a valid AST; the corrected comment reads
  "required to call semantic analyzer later".

## [0.2.6]

A maintenance release: internal dead-code cleanup in the parser. No behavior
change; the only removed public symbols were unreachable extraction leftovers
with no supported usage.

### Changed

- **Internal parser cleanup: removed dead code and corrected a stale header.**
  The `Lex/Var redeclaration conflict helpers` were ported to the semantic
  analyzer (`event_resolver.checkRedeclarations`), but the parser's section
  header still claimed that role. Retitled it to reflect that the remaining
  helpers are scope-free syntactic statement validators, and deleted the dead
  `isIterationOrLabeledIteration` function — its `continue label` validation is
  now done at parse time via the label stack. No behavior change.
- **Removed further dead code from the parser.** An exhaustive audit of
  `parser.zig` found seven unused internal items, now deleted: the
  `tsParamIsOptional` function; two vestigial struct fields (`module_decl_names`,
  `at_module_top`) from an unimplemented export-validation feature (the field was
  never populated or read); and four unreferenced private aliases (`Severity`,
  `ScopeEventKind`, `isIdentChar`, `isNumericChar`). Also corrected a stale
  `Fused-lexing token source` doc comment left orphaned after fusion was removed.
  No behavior change.

### Removed

- **Two unreachable `pub` Parser methods.** `convertRefToDeclare` and
  `parseIdentifierRef` were extraction leftovers carried over from the original
  Ez linter with no remaining callers. `parseIdentifierRef` was a stale duplicate
  of the live `parseIdentifierRef` in `expressions.zig`; the arrow ref→declare
  path that `convertRefToDeclare` once served is handled by
  `cancelReferenceForNode` + `emitDeclaresFromPatternImpl`. Both required mid-parse
  internal `Parser` state
  and were never part of the documented API (`Parser.parse` / `parseWithOptions`),
  so removing them affects no supported usage.

## [0.2.5]

A robustness and performance release. No public API changes.

### Fixed

- **Out-of-bounds node access during semantic analysis of error-recovered input.**
  On malformed input the parser can emit a scope event whose node index points
  one past the end of the node array (a node the error recovery unwound before
  creating). The `declare` / `reference` / `label` handlers in the event resolver
  now bound-check the node index before dereferencing it — mirroring the existing
  loop-event guard. This was a silent out-of-bounds read in `ReleaseFast` (a
  bounds panic in `ReleaseSafe`); valid input is unaffected, since every real
  event's node index is in range. Found by mutation fuzzing under a poison
  allocator (≈180k mutated inputs); a minimal repro is covered by a regression test.
- **Type-parameter symbol emission flag is now exception-safe on error paths.** A
  parse error inside a type-parameter list could leave the internal
  `emit_fn_type_params` flag stuck on and emit spurious `type_param` symbols
  downstream; it is now restored via `defer`/`errdefer`.

### Performance

- **Lexer token-append loop caches its SoA column base pointers.** The token
  buffer's column pointers were recomputed on every append; hoisting them (and
  widening the initial token-buffer presize) cuts per-token work. Lexing is
  ~1–6% faster — largest on dense/minified input — with byte-identical output.

## [0.2.4]

A TypeScript scope-analysis release. No public API changes.

### Added

- **Type-parameter names emitted as scope symbols in four more contexts.**
  Previously only function declarations bound their type parameters as
  `type_param` symbols. Type parameters now also appear as scope variables for:
  - **Class declarations** (`class Foo<T>`), bound in the class scope.
  - **Generic function types** (`<T>(x: T) => T`), bound in the function type's
    scope alongside its parameters (the scope is opened before the type
    parameter list so `T` and the params share one scope).
  - **Interface call and construct signatures** (`interface I { <T>(x: T): T }`).
  - **Interface method signatures** (`interface I { m<T>(x: T): T }`).

  This lets typescript-eslint rules such as `no-unnecessary-type-parameters`
  and `no-shadow` resolve type-parameter names via `getScope().set.get(name)`.

## [0.2.3]

A TypeScript error-recovery and correctness release. No public API changes.

### Fixed

- **TS error-recovery: compound assignment to object/array literal** (`({} *= {})`).
  Previously produced an `error_node`; now emits a diagnostic and recovers in
  TypeScript mode. Hard error preserved in JavaScript mode.
- **TS error-recovery: shorthand property initializer in non-destructuring context**
  (`const x = { y = 1 }`). Previously produced an `error_node`; now emits a
  diagnostic and recovers in TypeScript mode. Hard error preserved in JavaScript mode.
- **TS index signature without value type** (`{ [key: string]; }`). Now emits a
  diagnostic instead of a hard parse error, preserving the `TSIndexSignature` node.
- **TS empty index signature** (`{ []; }`). Now routed to error-recovery path,
  producing a `TSIndexSignature` node with a diagnostic instead of an `error_node`.
- **Ambient module declaration without body or semicolon** (`declare module '*.svg'`).
  The no-semicolon, no-braces form common in `.d.ts` wildcard modules is now accepted.
- **Regex v-flag `\q{...}` with nested `\u{...}` escapes**
  (e.g. `/[\q{\u{1f476}\u{1f3fb}}]/v`). The inner `}` from `\u{...}` no longer
  prematurely terminates the `\q{...}` skip, fixing a spurious class-syntax error.

## [0.2.2]

A performance, correctness, and semantic-analysis release.

### Fixed

- **`new Foo<T>(args)` parsed incorrectly.** TypeScript instantiation expressions
  inside `new` were not consuming the type arguments before checking for an argument
  list, producing `CallExpression(NewExpression(TSInstantiationExpression), args)`
  instead of `NewExpression(TSInstantiationExpression, args)`.
- **Memory leaks on error paths.** Two `toOwnedSlice` struct-literal sites in
  `scalar_lexer.zig` and `event_resolver.zig` leaked their already-allocated slices
  when a subsequent allocation failed. Fixed by binding each slice before constructing
  the return value with `errdefer`.
- **Event-resolver streaming spin-wait hang** on parse-error files.

### Performance

- **`nearestVarScope` / `outerVarScope` are now O(1).** Each scope pre-computes its
  nearest enclosing var-scope at creation time, replacing two depth-first while-loop
  traversals with single array reads.
- **`hoist_map` initial capacity doubled** (`est_syms / 4` → `/ 2`), covering the
  common case without an extra grow+rehash. Measured +3% on the scope-analysis pass
  over large TypeScript files.

### Changed

- **Lean parser port (increment 1).** Block-scope lexical-vs-var and duplicate
  function-declaration redeclaration checks moved from the parser to the semantic
  analyzer, measured at ~9% win on modern JS. The `diagnose_redeclare` option now
  covers import bindings, catch parameters, and catch-scope function declarations.
- **Parent map built in semantic, not parse.** Removes the byte-span-AST overhead
  from the parse phase; parents are derived on demand by the semantic pass.
- **Async-arrow parameters now have their own scope.** Fixes missing declares for
  async arrow functions.

## [0.2.1]

A robustness, tooling, and newer-Zig-compatibility release. No public API
changes (`Ast` gains an additive `is_ts` field).

### Fixed

- **Parser memory-exhaustion on malformed input (DoS-class).** The class-body
  loop for class *declarations* recovered from a parse error without forcing
  token progress, so input where recovery consumed nothing — e.g. a git conflict
  marker (`<<<<<<<`) after a valid member — spun, appending error nodes until
  OutOfMemory. A 97-byte file could exhaust the parser. It now guarantees
  one-token progress, matching the class-expression loop.
- **Newer Zig support.** Abstracted the `@typeInfo(T).@"struct"/.@"enum".fields`
  API change (split into `field_names`/`field_types`/`field_values`) behind a
  small compat shim, so the codebase builds across `0.17.0-dev.305` through
  `dev.657`. Also restored the `@hasField` guard around `b.args` in `build.zig`.

### Changed

- **`diagnose_redeclare` is now JavaScript-only.** It models a JS duplicate-
  binding early error; TypeScript declaration merging (function overloads,
  namespace/interface/class merges) makes the rule inapplicable, so it is skipped
  for TS. (Default-off, so most consumers are unaffected.) TypeScript function
  overloads are no longer flagged as redeclarations.
- **Conformance tooling.** Each `conformance-*` build step now runs a correct
  default fixture path with no arguments (the current Zig build system drops
  trailing `--` args). `conformance-semantic` is a CI **crash gate**: it runs the
  full parse + scope/symbol/reference/CFG/redeclare pipeline over the ~19k-file
  TypeScript corpus and fails the build if any file crashes the pipeline.
- CI is pinned to the declared `minimum_zig_version` (`dev.607`); the Nightly
  workflow tracks `master` as an early-warning canary.

## [0.2.0]

Headline: the tokenizer is rewritten as a single-pass scalar lexer, and
`line_starts` is now built lazily (a breaking API change).

### Performance

- **New single-pass scalar lexer, replacing the two-phase bitmap lexer.** The
  old lexer built character-class bitmaps in one pass and tokenized in a second;
  the new one tokenizes in a single pass with a SIMD ASCII-identifier fast path
  (16-byte vector scan) and the Unicode/escape-correctness machinery moved off
  the hot path. It is a drop-in producing the same token stream and is now the
  default and sole tokenizer — substantially faster, most of all on
  declaration-heavy TypeScript (`.d.ts`). The legacy bitmap lexer is removed.

### Breaking

- **`line_starts` is no longer produced by the lexer.** It is now built lazily
  by the location layer, since it is only ever needed to map a byte offset to a
  line/column for diagnostics — a file that reports no diagnostics never builds
  it. Migration:
  - `lexer_helpers.TokenizeResult` no longer has a `line_starts` field, and
    `TokenizeOptions` no longer has the `line_starts` sink. Code that read
    `result.line_starts` should construct a `span.LineIndex` from the source
    instead and call `.locate(offset)` (or `.ensure()` for the raw `[]const u32`):

    ```zig
    var idx = span.LineIndex.init(allocator, source);
    defer idx.deinit();
    const loc = idx.locate(span_start); // Location{ line, column, ... }
    ```

  - `computeLineStarts` moved from `scalar_lexer` to `span`
    (`span.computeLineStarts(allocator, source)`).
  - `lexer_helpers.blockCommentEnd` dropped its `ls`/`la` parameters; it now
    takes `(src, open)` and reports only `has_nl` (used for the token
    `has_newline_before` flag).

  The diagnostic formatters in `diagnostic.zig` still accept a `line_starts`
  slice, so callers building one via `span.LineIndex` are unaffected there.

### Changed

- Rich-fields tokenization (`tokenizeScalarFull`) is faster now that it no longer
  records line starts: it produces tokens and comment trivia only. The
  parse-only path was already line-starts-free and is unchanged.

### Added

- **Duplicate lexical binding early-errors** (opt-in
  `SemanticAnalyzer.Options.diagnose_redeclare`, default off): within a scope a
  `let`/`const`/`class` — and a module top-level `function` — may not coexist
  with another binding of the same name. `var` and Script-level functions remain
  redeclarable; Annex B B.3.3 functions are exempt.

### Fixed

- Flag-less regex `\u{…}` (e.g. `/\u{41}/`) now parses in JavaScript under Annex
  B (identity escape + quantifier); TypeScript still reports TS1538.
- Annex B B.3.3: a sloppy function in an `if`/label body no longer falsely
  conflicts with an outer lexical binding.
- A statement-level decorator on a non-class declaration is now rejected in
  TypeScript (TS1146).
- tc39/test262 is fully conformant on both must-parse and must-reject; Babel and
  TypeScript parser-conformance suites improved.

### Notes

- The token stream (tags, offsets, lengths, `has_newline_before`,
  `has_unicode_escape`) is byte-for-byte identical to 0.1.x across the
  conformance corpus; parser and semantic-analysis behavior is unchanged. Line
  starts produced by `span.computeLineStarts` match the previous values except
  for a single malformed-input edge case where the new (single-source-scan)
  result is the more correct one.
