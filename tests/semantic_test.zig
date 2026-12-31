const std = @import("std");
const testing = std.testing;
const es_parser = @import("es_parser");
const Lexer = es_parser.Lexer;
const Parser = es_parser.Parser;
const semantic = es_parser.semantic;
const scope_mod = es_parser.scope;
const symbol_mod = es_parser.symbol;
const ref_mod = es_parser.reference;
const ScopeKind = scope_mod.ScopeKind;
const ScopeId = scope_mod.ScopeId;
const SymbolId = symbol_mod.SymbolId;
const BindingKind = symbol_mod.BindingKind;
const ReferenceKind = ref_mod.ReferenceKind;
const ReferenceId = ref_mod.ReferenceId;

fn analyzeSource(source: []const u8) !semantic.SemanticResult {
    const allocator = testing.allocator;
    var _lr = try Lexer.tokenize(allocator, source);
    defer _lr.deinit(allocator);
    var tokens = _lr.tokens;
    var tree = try Parser.parse(allocator, source, tokens.slice());
    defer tree.deinit(allocator);
    return semantic.SemanticAnalyzer.analyze(allocator, &tree);
}

fn analyzeModuleSource(source: []const u8) !semantic.SemanticResult {
    const allocator = testing.allocator;
    var _lr = try Lexer.tokenizeWithOptions(allocator, source, .js, true);
    defer _lr.deinit(allocator);
    var tokens = _lr.tokens;
    var tree = try Parser.parseWithOptions(allocator, source, tokens.slice(), .{ .is_module = true, .emit_events = true });
    defer tree.deinit(allocator);
    return semantic.SemanticAnalyzer.analyzeModule(allocator, &tree, true);
}

fn analyzeTsSource(source: []const u8) !semantic.SemanticResult {
    const allocator = testing.allocator;
    var _lr = try Lexer.tokenizeWithLanguage(allocator, source, .ts);
    defer _lr.deinit(allocator);
    var tokens = _lr.tokens;
    var tree = try Parser.parseWithOptions(allocator, source, tokens.slice(), .{ .language = .ts, .emit_events = true });
    defer tree.deinit(allocator);
    return semantic.SemanticAnalyzer.analyze(allocator, &tree);
}

fn analyzeTsModuleSource(source: []const u8) !semantic.SemanticResult {
    const allocator = testing.allocator;
    var _lr = try Lexer.tokenizeWithLanguage(allocator, source, .ts);
    defer _lr.deinit(allocator);
    var tokens = _lr.tokens;
    var tree = try Parser.parseWithOptions(allocator, source, tokens.slice(), .{ .language = .ts, .is_module = true, .emit_events = true });
    defer tree.deinit(allocator);
    return semantic.SemanticAnalyzer.analyzeModule(allocator, &tree, true);
}

test "analyze without scope-event emission errors instead of returning empty" {
    const allocator = testing.allocator;
    const source = "let x = 1; x;";
    var _lr = try Lexer.tokenize(allocator, source);
    defer _lr.deinit(allocator);
    var tokens = _lr.tokens;
    // emit_events defaults to false here, so no scope events are produced.
    var tree = try Parser.parseWithOptions(allocator, source, tokens.slice(), .{});
    defer tree.deinit(allocator);
    try testing.expectEqual(@as(usize, 0), tree.scope_events.len);
    try testing.expectError(
        semantic.SemanticAnalyzer.Error.MissingScopeEvents,
        semantic.SemanticAnalyzer.analyze(allocator, &tree),
    );
}

test "deeply nested shadowing scopes do not produce spurious redeclare diagnostics (#18)" {
    const allocator = testing.allocator;
    // Build `depth` nested blocks, each with its own `let x` (legal shadowing).
    // depth > the resolver's old fixed 256 scope-stack cap, but < the parser's
    // max_recursion_depth (400). The pre-fix resolver dropped scope_opens past
    // 256 while still honoring their scope_close, collapsing distinct block
    // scopes into one and reporting the shadowed `let x`s as duplicate bindings.
    const depth = 300;
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(allocator);
    var i: usize = 0;
    while (i < depth) : (i += 1) try buf.appendSlice(allocator, "{ let x = 1; x;");
    i = 0;
    while (i < depth) : (i += 1) try buf.append(allocator, '}');
    const source = buf.items;

    var _lr = try Lexer.tokenize(allocator, source);
    defer _lr.deinit(allocator);
    var tokens = _lr.tokens;
    var tree = try Parser.parse(allocator, source, tokens.slice());
    defer tree.deinit(allocator);

    // Premise: the parser accepts this depth (it is below max_recursion_depth).
    var parse_errors: usize = 0;
    for (tree.errors) |d| {
        if (d.severity == .@"error") parse_errors += 1;
    }
    try testing.expectEqual(@as(usize, 0), parse_errors);

    // diagnose_redeclare runs the CFG build, which assumes zeroed buffers — use
    // the documented zeroing-allocator wrapper.
    var za = semantic.ZeroingAllocator.init(allocator);
    const za_alloc = za.allocator();
    var result = try semantic.SemanticAnalyzer.analyzeWithOptions(za_alloc, &tree, .{
        .is_module = false,
        .diagnose_redeclare = true,
    });
    defer result.deinit(za_alloc);

    // Every `let x` lives in its own block scope, so there are no duplicate
    // bindings: zero error-severity diagnostics.
    var redeclare_errors: usize = 0;
    for (result.diagnostics) |d| {
        if (d.severity == .@"error") redeclare_errors += 1;
    }
    try testing.expectEqual(@as(usize, 0), redeclare_errors);
    // Sanity: every `let x` produced its own symbol.
    try testing.expect(result.symbols.count() >= depth);
}

// Deeply nested control flow (try/catch/finally + loops + switch) whose CFG has
// enough predecessor edges to outgrow the code-path builder's `all_prev_targets`
// pre-size, forcing it to reallocate mid-build. The pre-fix builder handed
// `createSegment` a predecessor slice that *aliased* `all_prev_targets` (via
// flattenUnused's single-unused fast path); the reallocation dangled that alias,
// so the append loop read freed memory — a layout-dependent OOB / heap corruption
// (#17). It surfaced only when the freed buffer changed under the reader: a tight
// or poisoning allocator. This regression therefore needs a safety build (freed
// memory is poisoned) — which the test build is — to bite; under ReleaseFast over
// an arena the stale buffer survives and masks it.
//
// The fixture is a generator-found seed (error-recovered AST is in scope per #17);
// the trigger is edge-density-sensitive, so it is kept byte-exact. The structure-
// aware fuzz target in fuzz_test.zig is the durable, non-fragile guard for the class.
test "deeply nested CFG does not read a dangling predecessor slice (#17)" {
    const source = @embedFile("fixtures/cfg_deep_nesting_17.js");
    const allocator = testing.allocator;

    var _lr = try Lexer.tokenizeWithOptions(allocator, source, .js, false);
    defer _lr.deinit(allocator);
    var tokens = _lr.tokens;
    var tree = try Parser.parseWithOptions(allocator, source, tokens.slice(), .{ .emit_events = true });
    defer tree.deinit(allocator);

    // need_cfg drives the code-path builder where the dangling read lived. Use the
    // documented zeroing-allocator wrapper so any *uninitialized-read* class is
    // satisfied and only the (now-fixed) dangling-alias write could trip.
    var za = semantic.ZeroingAllocator.init(allocator);
    const za_alloc = za.allocator();
    var result = try semantic.SemanticAnalyzer.analyzeWithOptions(za_alloc, &tree, .{
        .need_cfg = true,
        .diagnose_redeclare = true,
        .build_parents = true,
    });
    defer result.deinit(za_alloc);

    // Reaching here without a safety trip is the assertion. Sanity-check that the
    // pipeline actually ran the CFG-bearing analysis rather than bailing early.
    try testing.expect(result.symbols.count() > 0);
}

// 70 levels of nested functions — exceeds the old fn_alive_stack[64] cap.
// Before the fix the 65th scope_open silently dropped its save, misaligning
// all subsequent fn_alive_stack pops.  The stack now grows via sa.realloc so
// no push is ever dropped.  A crash or safety trip is the failure signal.
test "fn_alive_stack grows past 64 with deeply nested functions (#25)" {
    const source = @embedFile("fixtures/deep_fn_nesting_70.js");
    const allocator = testing.allocator;

    var _lr = try Lexer.tokenizeWithOptions(allocator, source, .js, false);
    defer _lr.deinit(allocator);
    var tokens = _lr.tokens;
    var tree = try Parser.parseWithOptions(allocator, source, tokens.slice(), .{ .emit_events = true });
    defer tree.deinit(allocator);

    var result = try semantic.SemanticAnalyzer.analyzeWithOptions(allocator, &tree, .{
        .need_cfg = true,
    });
    defer result.deinit(allocator);

    try testing.expect(result.symbols.count() > 0);
}

// 70 levels of nested if-branches — exceeds the old branch_save/cons[64] cap.
// Before the fix the 65th branch_open silently dropped its save; the pop still
// ran, misaligning all subsequent alive-state restorations.  The stacks now
// grow via sa.realloc so no push is ever dropped.
test "branch_save/cons stacks grow past 64 with deeply nested branches (#25)" {
    const source = @embedFile("fixtures/deep_branch_nesting_70.js");
    const allocator = testing.allocator;

    var _lr = try Lexer.tokenizeWithOptions(allocator, source, .js, false);
    defer _lr.deinit(allocator);
    var tokens = _lr.tokens;
    var tree = try Parser.parseWithOptions(allocator, source, tokens.slice(), .{ .emit_events = true });
    defer tree.deinit(allocator);

    var result = try semantic.SemanticAnalyzer.analyzeWithOptions(allocator, &tree, .{
        .need_cfg = true,
    });
    defer result.deinit(allocator);

    try testing.expect(result.symbols.count() > 0);
}

// ── export type { X } reference emission (#33) ──────────────

test "export type { X } emits type_read reference (#33)" {
    // Before the fix, parseExportNamed always emitted .read regardless of the
    // `export type` prefix.  type_read is required so symbolIsTypeOnly() returns
    // true for consistent-type-imports checking.
    var r = try analyzeTsModuleSource("const Type = 1; export type { Type };");
    defer r.deinit(testing.allocator);

    const sym = findSymbol(&r, "Type") orelse return error.SymbolNotFound;
    const range = r.symbols.getRefRange(sym);
    try testing.expect(!range.isEmpty());
    var found_type_read = false;
    for (r.ref_by_sym[range.start..range.end]) |ref_id| {
        if (r.references.getKind(ref_id) == .type_read) found_type_read = true;
    }
    try testing.expect(found_type_read);
}

test "export { type X } inline modifier emits type_read reference (#33)" {
    var r = try analyzeTsModuleSource("const Type = 1; export { type Type };");
    defer r.deinit(testing.allocator);

    const sym = findSymbol(&r, "Type") orelse return error.SymbolNotFound;
    const range = r.symbols.getRefRange(sym);
    try testing.expect(!range.isEmpty());
    var found_type_read = false;
    for (r.ref_by_sym[range.start..range.end]) |ref_id| {
        if (r.references.getKind(ref_id) == .type_read) found_type_read = true;
    }
    try testing.expect(found_type_read);
}

test "export { X } (non-type) still emits read reference (#33)" {
    var r = try analyzeTsModuleSource("const Type = 1; export { Type };");
    defer r.deinit(testing.allocator);

    const sym = findSymbol(&r, "Type") orelse return error.SymbolNotFound;
    const range = r.symbols.getRefRange(sym);
    try testing.expect(!range.isEmpty());
    var found_read = false;
    for (r.ref_by_sym[range.start..range.end]) |ref_id| {
        if (r.references.getKind(ref_id) == .read) found_read = true;
    }
    try testing.expect(found_read);
}

test "export { type A, B } mixed: A gets type_read, B gets read (#33)" {
    // Catches sticky this_spec_is_type across iterations or off-by-one in
    // the parallel specifier_is_type index.
    var r = try analyzeTsModuleSource("const A = 1; const B = 2; export { type A, B };");
    defer r.deinit(testing.allocator);

    const sym_a = findSymbol(&r, "A") orelse return error.SymbolNotFound;
    const range_a = r.symbols.getRefRange(sym_a);
    try testing.expect(!range_a.isEmpty());
    var a_has_type_read = false;
    for (r.ref_by_sym[range_a.start..range_a.end]) |ref_id| {
        if (r.references.getKind(ref_id) == .type_read) a_has_type_read = true;
    }
    try testing.expect(a_has_type_read);

    const sym_b = findSymbol(&r, "B") orelse return error.SymbolNotFound;
    const range_b = r.symbols.getRefRange(sym_b);
    try testing.expect(!range_b.isEmpty());
    var b_has_read = false;
    for (r.ref_by_sym[range_b.start..range_b.end]) |ref_id| {
        if (r.references.getKind(ref_id) == .read) b_has_read = true;
    }
    try testing.expect(b_has_read);
}

test "export type { X as Y } alias: reference on local name (#33)" {
    // Confirms spec_lhs (local X) is the ref target, not the exported alias Y.
    var r = try analyzeTsModuleSource("const X = 1; export type { X as Y };");
    defer r.deinit(testing.allocator);

    const sym = findSymbol(&r, "X") orelse return error.SymbolNotFound;
    const range = r.symbols.getRefRange(sym);
    try testing.expect(!range.isEmpty());
    var found_type_read = false;
    for (r.ref_by_sym[range.start..range.end]) |ref_id| {
        if (r.references.getKind(ref_id) == .type_read) found_type_read = true;
    }
    try testing.expect(found_type_read);
}

test "export { type X as Y } inline type + alias emits type_read on local (#33)" {
    var r = try analyzeTsModuleSource("const X = 1; export { type X as Y };");
    defer r.deinit(testing.allocator);

    const sym = findSymbol(&r, "X") orelse return error.SymbolNotFound;
    const range = r.symbols.getRefRange(sym);
    try testing.expect(!range.isEmpty());
    var found_type_read = false;
    for (r.ref_by_sym[range.start..range.end]) |ref_id| {
        if (r.references.getKind(ref_id) == .type_read) found_type_read = true;
    }
    try testing.expect(found_type_read);
}

// ── Enum member symbols (#31) ────────────────────────────────

test "enum members are declared as enum_member symbols (#31)" {
    var r = try analyzeTsSource("enum Dir { Up, Down, Left, Right }");
    defer r.deinit(testing.allocator);

    for (&[_][]const u8{ "Up", "Down", "Left", "Right" }) |name| {
        const sym = findSymbol(&r, name) orelse return error.SymbolNotFound;
        try testing.expectEqual(BindingKind.enum_member, r.symbols.getBindingKind(sym));
    }
}

test "enum name is declared as enum_decl in outer scope (#31)" {
    var r = try analyzeTsSource("enum Dir { Up }");
    defer r.deinit(testing.allocator);

    const sym = findSymbol(&r, "Dir") orelse return error.SymbolNotFound;
    try testing.expectEqual(BindingKind.enum_decl, r.symbols.getBindingKind(sym));
}

test "enum member shadows outer variable — both symbols exist (#31)" {
    // Regression for no-shadow: enum member `A` must be a symbol so
    // no-shadow can detect that it shadows the outer `const A`.
    var r = try analyzeTsSource("const A = 2; enum Test { A = 1, B = 2 }");
    defer r.deinit(testing.allocator);

    // Both the outer `A` and the enum member `A` must be in the symbol table.
    var a_count: u32 = 0;
    var i: u32 = 0;
    while (i < r.symbols.count()) : (i += 1) {
        const id = SymbolId.fromInt(i);
        if (std.mem.eql(u8, r.symbols.getName(id), "A")) a_count += 1;
    }
    try testing.expect(a_count >= 2);
}

test "string-keyed enum members are NOT declared as symbols (#31)" {
    // `enum E { "key" = 1 }` — string keys can't shadow identifiers.
    var r = try analyzeTsSource("enum E { \"key\" = 1 }");
    defer r.deinit(testing.allocator);
    try testing.expectEqual(@as(?SymbolId, null), findSymbol(&r, "key"));
}

test "intra-enum cross-reference B = A resolves to enum member A (#31)" {
    // Core ordering guarantee: A is declared before B's initializer is parsed,
    // so the reference in B = A must resolve to the enum-member A symbol.
    var r = try analyzeTsSource("const A = 2; enum E { A = 1, B = A }");
    defer r.deinit(testing.allocator);

    // Find the enum-member A (not the outer const A).
    const enum_a: SymbolId = blk: {
        var i: u32 = 0;
        while (i < r.symbols.count()) : (i += 1) {
            const id = SymbolId.fromInt(i);
            if (std.mem.eql(u8, r.symbols.getName(id), "A") and
                r.symbols.getBindingKind(id) == .enum_member) break :blk id;
        }
        return error.EnumMemberANotFound;
    };
    // The enum member A must have at least one read reference (from B = A).
    const range = r.symbols.getRefRange(enum_a);
    try testing.expect(!range.isEmpty());
    var has_read = false;
    for (r.ref_by_sym[range.start..range.end]) |ref_id| {
        if (r.references.getKind(ref_id) == .read) has_read = true;
    }
    try testing.expect(has_read);
}

test "const enum members are declared as enum_member symbols (#31)" {
    var r = try analyzeTsSource("const enum Dir { Up, Down, Left, Right }");
    defer r.deinit(testing.allocator);

    for (&[_][]const u8{ "Up", "Down", "Left", "Right" }) |name| {
        const sym = findSymbol(&r, name) orelse return error.SymbolNotFound;
        try testing.expectEqual(BindingKind.enum_member, r.symbols.getBindingKind(sym));
    }
}

test "contextual-keyword enum members are declared as symbols (#31)" {
    // `type`, `from`, `as` are valid TS enum member names.
    var r = try analyzeTsSource("enum E { type, from, as }");
    defer r.deinit(testing.allocator);

    for (&[_][]const u8{ "type", "from", "as" }) |name| {
        const sym = findSymbol(&r, name) orelse return error.SymbolNotFound;
        try testing.expectEqual(BindingKind.enum_member, r.symbols.getBindingKind(sym));
    }
}

test "empty enum does not crash and declares enum name (#31)" {
    var r = try analyzeTsSource("enum E {}");
    defer r.deinit(testing.allocator);
    const sym = findSymbol(&r, "E") orelse return error.SymbolNotFound;
    try testing.expectEqual(BindingKind.enum_decl, r.symbols.getBindingKind(sym));
}

// ── JSX factory read reference (#34) ────────────────────────

fn analyzeTsxModuleSource(source: []const u8) !semantic.SemanticResult {
    const allocator = testing.allocator;
    var _lr = try Lexer.tokenizeWithLanguage(allocator, source, .tsx);
    defer _lr.deinit(allocator);
    var tokens = _lr.tokens;
    var tree = try Parser.parseWithOptions(allocator, source, tokens.slice(), .{ .language = .tsx, .is_module = true, .emit_events = true });
    defer tree.deinit(allocator);
    return semantic.SemanticAnalyzer.analyzeModule(allocator, &tree, true);
}

test "intrinsic JSX <div> emits read ref for default React import (#34)" {
    // Classic transform: React.createElement('div',...) — React must be read.
    var r = try analyzeTsxModuleSource(
        \\import React from 'react';
        \\const C: React.FC = () => <div />;
    );
    defer r.deinit(testing.allocator);

    const sym = findSymbol(&r, "React") orelse return error.SymbolNotFound;
    const range = r.symbols.getRefRange(sym);
    try testing.expect(!range.isEmpty());
    var has_read = false;
    for (r.ref_by_sym[range.start..range.end]) |ref_id| {
        if (r.references.getKind(ref_id) == .read) has_read = true;
    }
    try testing.expect(has_read);
}

test "intrinsic JSX emits read ref for namespace React import (#34)" {
    var r = try analyzeTsxModuleSource(
        \\import * as React from 'react';
        \\const C = () => <span />;
    );
    defer r.deinit(testing.allocator);

    const sym = findSymbol(&r, "React") orelse return error.SymbolNotFound;
    const range = r.symbols.getRefRange(sym);
    try testing.expect(!range.isEmpty());
    var has_read = false;
    for (r.ref_by_sym[range.start..range.end]) |ref_id| {
        if (r.references.getKind(ref_id) == .read) has_read = true;
    }
    try testing.expect(has_read);
}

test "@jsx pragma overrides default factory name (#34)" {
    // /* @jsx h */ pragma → factory is `h`, not `React`.
    var r = try analyzeTsxModuleSource(
        \\/* @jsx h */
        \\import h from 'preact';
        \\const C = () => <div />;
    );
    defer r.deinit(testing.allocator);

    const sym = findSymbol(&r, "h") orelse return error.SymbolNotFound;
    const range = r.symbols.getRefRange(sym);
    try testing.expect(!range.isEmpty());
    var has_read = false;
    for (r.ref_by_sym[range.start..range.end]) |ref_id| {
        if (r.references.getKind(ref_id) == .read) has_read = true;
    }
    try testing.expect(has_read);
}

test "import type * as React does NOT set factory node — no spurious read ref (#34)" {
    // `import type * as React` is type-erased. Using it as factory would be
    // a runtime error, so it gets no factory reference.
    var r = try analyzeTsxModuleSource(
        \\import type * as React from 'react';
        \\const C: React.FC = () => <div />;
    );
    defer r.deinit(testing.allocator);

    const sym = findSymbol(&r, "React") orelse return error.SymbolNotFound;
    const range = r.symbols.getRefRange(sym);
    for (r.ref_by_sym[range.start..range.end]) |ref_id| {
        try testing.expect(r.references.getKind(ref_id) != .read);
    }
}

test "@jsx React.createElement dotted pragma extracts root identifier (#34)" {
    var r = try analyzeTsxModuleSource(
        \\/* @jsx React.createElement */
        \\import React from 'react';
        \\const C = () => <div />;
    );
    defer r.deinit(testing.allocator);

    const sym = findSymbol(&r, "React") orelse return error.SymbolNotFound;
    const range = r.symbols.getRefRange(sym);
    try testing.expect(!range.isEmpty());
    var has_read = false;
    for (r.ref_by_sym[range.start..range.end]) |ref_id| {
        if (r.references.getKind(ref_id) == .read) has_read = true;
    }
    try testing.expect(has_read);
}

test "combined import React + named specifiers records factory node (#34)" {
    var r = try analyzeTsxModuleSource(
        \\import React, { useState } from 'react';
        \\const C = () => <div />;
    );
    defer r.deinit(testing.allocator);

    const sym = findSymbol(&r, "React") orelse return error.SymbolNotFound;
    const range = r.symbols.getRefRange(sym);
    try testing.expect(!range.isEmpty());
    var has_read = false;
    for (r.ref_by_sym[range.start..range.end]) |ref_id| {
        if (r.references.getKind(ref_id) == .read) has_read = true;
    }
    try testing.expect(has_read);
}

test "fragment-only JSX emits read ref for factory (#40)" {
    // Classic transform: <>{children}</> → React.createElement(React.Fragment, null, children).
    // Factory must have a read ref even when no intrinsic or component element is present.
    var r = try analyzeTsxModuleSource(
        \\import React from 'react';
        \\const W: React.FC<{children: React.ReactNode}> = ({children}) => <>{children}</>;
    );
    defer r.deinit(testing.allocator);

    const sym = findSymbol(&r, "React") orelse return error.SymbolNotFound;
    const range = r.symbols.getRefRange(sym);
    try testing.expect(!range.isEmpty());
    var has_read = false;
    for (r.ref_by_sym[range.start..range.end]) |ref_id| {
        if (r.references.getKind(ref_id) == .read) has_read = true;
    }
    try testing.expect(has_read);
}

test "nested fragment emits read ref for factory (#40)" {
    var r = try analyzeTsxModuleSource(
        \\import React from 'react';
        \\const C = () => <><div /><span /></>;
    );
    defer r.deinit(testing.allocator);

    const sym = findSymbol(&r, "React") orelse return error.SymbolNotFound;
    const range = r.symbols.getRefRange(sym);
    try testing.expect(!range.isEmpty());
    var has_read = false;
    for (r.ref_by_sym[range.start..range.end]) |ref_id| {
        if (r.references.getKind(ref_id) == .read) has_read = true;
    }
    try testing.expect(has_read);
}

// ── JSX factory ref for component-only files (#41) ──────────

test "component-only JSX emits read ref for factory (#41)" {
    // Classic transform: React.createElement(Foo, …) — factory must be read even
    // when no intrinsic element is present in the file.
    var r = try analyzeTsxModuleSource(
        \\import React from 'react';
        \\function Foo() { return null; }
        \\const C: React.FC = () => <Foo />;
    );
    defer r.deinit(testing.allocator);

    const sym = findSymbol(&r, "React") orelse return error.SymbolNotFound;
    const range = r.symbols.getRefRange(sym);
    try testing.expect(!range.isEmpty());
    var has_read = false;
    for (r.ref_by_sym[range.start..range.end]) |ref_id| {
        if (r.references.getKind(ref_id) == .read) has_read = true;
    }
    try testing.expect(has_read);
}

test "member-expression JSX <foo.Bar /> emits read ref for factory (#41)" {
    var r = try analyzeTsxModuleSource(
        \\import React from 'react';
        \\const ui = { Button: () => null };
        \\const C = () => <ui.Button />;
    );
    defer r.deinit(testing.allocator);

    const sym = findSymbol(&r, "React") orelse return error.SymbolNotFound;
    const range = r.symbols.getRefRange(sym);
    try testing.expect(!range.isEmpty());
    var has_read = false;
    for (r.ref_by_sym[range.start..range.end]) |ref_id| {
        if (r.references.getKind(ref_id) == .read) has_read = true;
    }
    try testing.expect(has_read);
}

test "component JSX <Foo> still emits read ref (not affected by #34)" {
    var r = try analyzeTsxModuleSource(
        \\import React from 'react';
        \\function Foo() { return <div />; }
        \\const C = () => <Foo />;
    );
    defer r.deinit(testing.allocator);

    const sym = findSymbol(&r, "Foo") orelse return error.SymbolNotFound;
    const range = r.symbols.getRefRange(sym);
    try testing.expect(!range.isEmpty());
    var has_read = false;
    for (r.ref_by_sym[range.start..range.end]) |ref_id| {
        if (r.references.getKind(ref_id) == .read) has_read = true;
    }
    try testing.expect(has_read);
}

// ── Structural test helpers ─────────────────────────────────
//
// Unlike count-based smoke checks (`symbols.count() > 0`), these assert the
// actual shape of the semantic graph: which symbol exists, its binding kind,
// the scope kind it lives in, and how many references resolve to it.

/// Find the first symbol with the given name. Returns its SymbolId or null.
fn findSymbol(result: *const semantic.SemanticResult, name: []const u8) ?SymbolId {
    var i: u32 = 0;
    while (i < result.symbols.count()) : (i += 1) {
        const id = SymbolId.fromInt(i);
        if (std.mem.eql(u8, result.symbols.getName(id), name)) return id;
    }
    return null;
}

/// Find a symbol by name AND binding kind (disambiguates same-named bindings,
/// e.g. an outer import vs. an inner parameter of the same name).
fn findSymbolByKind(result: *const semantic.SemanticResult, name: []const u8, binding: BindingKind) ?SymbolId {
    var i: u32 = 0;
    while (i < result.symbols.count()) : (i += 1) {
        const id = SymbolId.fromInt(i);
        if (result.symbols.getBindingKind(id) == binding and
            std.mem.eql(u8, result.symbols.getName(id), name)) return id;
    }
    return null;
}

test "parameter type annotation resolves in the enclosing scope, not the param scope (#53)" {
    // A parameter is not in scope for its OWN type annotation, so `foo` in
    // `foo: foo.Foo` must resolve to the outer namespace import (a type_read),
    // leaving the same-named parameter unused. The first six cases are genuine
    // regression guards (pre-fix the parameter captured the reference); the arrow
    // and function-type paths already resolved correctly and are pinned here as
    // invariants so a future change can't regress them.
    const cases = [_][]const u8{
        "import * as foo from 'foo';\nclass A { constructor(foo: foo.Foo) {} }", // class constructor
        "import * as foo from 'foo';\nfunction g(foo: foo.Foo) {}", // function declaration
        "import * as foo from 'foo';\nclass A { m(foo: foo.Foo) {} }", // method
        "import * as foo from 'foo';\nfunction g(...foo: foo.Foo[]) {}", // rest parameter
        "import * as foo from 'foo';\nclass A { set p(foo: foo.Foo) {} }", // setter
        "import * as foo from 'foo';\nclass A { constructor(private foo: foo.Foo) {} }", // parameter property
        "import * as foo from 'foo';\nconst f = (foo: foo.Foo) => {};", // arrow (already correct — invariant)
        "import * as foo from 'foo';\nlet h: (foo: foo.Foo) => void;", // function type (already correct — invariant)
    };
    for (cases) |src| {
        var r = try analyzeTsModuleSource(src);
        defer r.deinit(testing.allocator);
        const import_sym = findSymbolByKind(&r, "foo", .import_binding) orelse return error.ImportNotFound;
        // Every one of these contexts emits a `foo` parameter symbol, so assert its
        // absence of references unconditionally (a future path that stops emitting it
        // should fail loudly here, not silently skip the check).
        const param_sym = findSymbolByKind(&r, "foo", .parameter) orelse return error.ParamNotFound;
        // The type reference in `foo.Foo` resolves to the import...
        try testing.expect(r.symbols.getRefRange(import_sym).len() >= 1);
        // ...and the same-named parameter is left with zero references.
        try testing.expectEqual(@as(u32, 0), r.symbols.getRefRange(param_sym).len());
    }
}

test "param annotation resolves outward while the body resolves to the param (#53)" {
    // Strongest single-source guard: the SAME name `foo` must resolve to the import
    // in the annotation `foo.Foo` but to the parameter in the body `foo;`.
    var r = try analyzeTsModuleSource(
        \\import * as foo from 'foo';
        \\function f(foo: foo.Foo) { foo; }
    );
    defer r.deinit(testing.allocator);
    const import_sym = findSymbolByKind(&r, "foo", .import_binding) orelse return error.ImportNotFound;
    const param_sym = findSymbolByKind(&r, "foo", .parameter) orelse return error.ParamNotFound;
    try testing.expectEqual(@as(u32, 1), r.symbols.getRefRange(import_sym).len()); // the `foo.Foo` annotation
    try testing.expectEqual(@as(u32, 1), r.symbols.getRefRange(param_sym).len()); // the body `foo;`
}

test "parameter default value still resolves in the parameter scope (#53)" {
    // The declare moves after the TYPE annotation but stays before the DEFAULT, so
    // a default initializer still sees the (now-declared) parameters.
    {
        // Sibling reference: `b = a` reads the parameter `a`.
        var r = try analyzeTsModuleSource("function g(a: number, b = a) { b; }");
        defer r.deinit(testing.allocator);
        const param_a = findSymbolByKind(&r, "a", .parameter) orelse return error.ParamNotFound;
        try testing.expect(r.symbols.getRefRange(param_a).len() >= 1);
    }
    {
        // Self reference: `x = x` reads the parameter `x` (TDZ at runtime, but it
        // resolves to the param, not an outer binding).
        var r = try analyzeTsModuleSource("let x = 0;\nfunction g(x = x) { return x; }");
        defer r.deinit(testing.allocator);
        const param_x = findSymbolByKind(&r, "x", .parameter) orelse return error.ParamNotFound;
        // 2 reads: the default `x` and the `return x`.
        try testing.expectEqual(@as(u32, 2), r.symbols.getRefRange(param_x).len());
    }
    {
        // The needle this fix threads: the SAME name `foo` appears in the annotation
        // (resolves to the import) AND the default (resolves to the param), proving
        // the declare sits exactly between them.
        var r = try analyzeTsModuleSource(
            \\import * as foo from 'foo';
            \\function g(foo: foo.Foo = foo.bar) {}
        );
        defer r.deinit(testing.allocator);
        const import_sym = findSymbolByKind(&r, "foo", .import_binding) orelse return error.ImportNotFound;
        const param_sym = findSymbolByKind(&r, "foo", .parameter) orelse return error.ParamNotFound;
        try testing.expectEqual(@as(u32, 1), r.symbols.getRefRange(import_sym).len()); // annotation `foo.Foo`
        try testing.expectEqual(@as(u32, 1), r.symbols.getRefRange(param_sym).len()); // default `foo.bar`
    }
}

test "arrow parameter default initializer resolves to a sibling parameter (#56)" {
    // A parameter default is evaluated in the parameter scope, so `b = a` reads the
    // parameter `a`. Arrow params are parsed via the cover grammar before the arrow
    // scope exists, so the default's reference is re-homed into the arrow scope.
    const cases = [_][]const u8{
        "const f = (a, b = a) => b;", // plain arrow
        "const f = (a: number, b = a) => b;", // typed (non-generic) arrow
        "const f = async (a, b = a) => b;", // async arrow
        "const f = <T>(a: T, b = a) => b;", // generic arrow
        "const f = ({a} = {}, b = a) => b;", // destructured sibling
    };
    for (cases) |src| {
        var r = try analyzeTsModuleSource(src);
        defer r.deinit(testing.allocator);
        const a = findSymbolByKind(&r, "a", .parameter) orelse return error.ParamNotFound;
        // Exactly one read — the `a` in `b = a` (not double-emitted by the re-home).
        try testing.expectEqual(@as(u32, 1), r.symbols.getRefRange(a).len());
    }
}

test "arrow default and body both reference the same parameter (#56)" {
    // The re-homed default ref is additive, not a replacement: `a` is read by both
    // the default `b = a` and the body `a + b`, on the single param symbol.
    var r = try analyzeTsModuleSource("const f = (a, b = a) => a + b;");
    defer r.deinit(testing.allocator);
    const a = findSymbolByKind(&r, "a", .parameter) orelse return error.ParamNotFound;
    try testing.expectEqual(@as(u32, 2), r.symbols.getRefRange(a).len());
}

test "a write inside an arrow default re-homes to the parameter and marks it written (#56)" {
    // The re-home must preserve the reference KIND: `(a = 1)` writes the parameter.
    var r = try analyzeTsModuleSource("const f = (a, b = (a = 1)) => b;");
    defer r.deinit(testing.allocator);
    const a = findSymbolByKind(&r, "a", .parameter) orelse return error.ParamNotFound;
    try testing.expectEqual(@as(u32, 1), r.symbols.getRefRange(a).len());
    try testing.expect(r.symbols.getFlags(a).is_written);
}

test "arrow parameter self-default resolves to the parameter, not an outer binding (#56)" {
    // `(x = x) => x`: BOTH the default `x` and the body `x` read the PARAMETER x
    // (TDZ at runtime), not the outer `let x`.
    var r = try analyzeTsModuleSource("let x = 0;\nconst f = (x = x) => x;");
    defer r.deinit(testing.allocator);
    const param_x = findSymbolByKind(&r, "x", .parameter) orelse return error.ParamNotFound;
    try testing.expectEqual(@as(u32, 2), r.symbols.getRefRange(param_x).len());
}

test "arrow annotation stays outer while the default is re-homed to the param (#56)" {
    // Combined guard with #53: in `(foo: foo.Foo = foo.bar) => {}` the SAME name
    // `foo` resolves to the import in the annotation `foo.Foo` but to the parameter
    // in the default `foo.bar`.
    var r = try analyzeTsModuleSource(
        \\import * as foo from 'foo';
        \\const f = (foo: foo.Foo = foo.bar) => {};
    );
    defer r.deinit(testing.allocator);
    const import_sym = findSymbolByKind(&r, "foo", .import_binding) orelse return error.ImportNotFound;
    const param_sym = findSymbolByKind(&r, "foo", .parameter) orelse return error.ParamNotFound;
    try testing.expectEqual(@as(u32, 1), r.symbols.getRefRange(import_sym).len()); // annotation foo.Foo
    try testing.expectEqual(@as(u32, 1), r.symbols.getRefRange(param_sym).len()); // default foo.bar
}

test "reference nested in an arrow default keeps resolving to the outer binding (#56)" {
    // Safety: a reference inside a default's OWN nested function/arrow belongs to
    // that inner scope and must NOT be re-homed — `c` inside `() => c` still
    // resolves to the outer `let c` (depth tracking skips nested scopes).
    var r = try analyzeTsModuleSource("let c = 0;\nconst f = (b = () => c) => b;");
    defer r.deinit(testing.allocator);
    // The nested `c` must NOT be re-homed: no phantom `c` parameter is created...
    try testing.expectEqual(@as(?SymbolId, null), findSymbolByKind(&r, "c", .parameter));
    // ...and it still resolves to the outer `let c`.
    const outer_c = findSymbolByKind(&r, "c", .let) orelse return error.OuterNotFound;
    try testing.expect(r.symbols.getRefRange(outer_c).len() >= 1);
}

/// Analyze `source` as a `js_ts` module (JS file with TypeScript annotations).
fn analyzeJsTsModuleSource(source: []const u8) !semantic.SemanticResult {
    const allocator = testing.allocator;
    var _lr = try Lexer.tokenizeWithLanguage(allocator, source, .js_ts);
    defer _lr.deinit(allocator);
    var tokens = _lr.tokens;
    var tree = try Parser.parseWithOptions(allocator, source, tokens.slice(), .{ .language = .js_ts, .is_module = true, .emit_events = true });
    defer tree.deinit(allocator);
    return semantic.SemanticAnalyzer.analyzeModule(allocator, &tree, true);
}

test "typed-return concise arrow opens a scope and declares its parameters (#60)" {
    // `(params): T => body` (untyped params + explicit return type) must open an
    // arrow scope and declare its parameters — previously it declared none.
    var r = try analyzeTsModuleSource("const f = (a, b): number => a + b;");
    defer r.deinit(testing.allocator);
    try expectSymbol(&r, "a", .parameter, .arrow_function);
    try expectSymbol(&r, "b", .parameter, .arrow_function);
    // The body `a + b` resolves to the params (one read each).
    const a = findSymbolByKind(&r, "a", .parameter) orelse return error.ParamNotFound;
    const b = findSymbolByKind(&r, "b", .parameter) orelse return error.ParamNotFound;
    try testing.expectEqual(@as(u32, 1), r.symbols.getRefRange(a).len());
    try testing.expectEqual(@as(u32, 1), r.symbols.getRefRange(b).len());
}

test "typed-return concise arrow default resolves to the parameter (#60/#56)" {
    // The param scope + default re-homing both apply on this path too.
    var r = try analyzeTsModuleSource("const g = (a, b = a): string => b;");
    defer r.deinit(testing.allocator);
    const a = findSymbolByKind(&r, "a", .parameter) orelse return error.ParamNotFound;
    const b = findSymbolByKind(&r, "b", .parameter) orelse return error.ParamNotFound;
    try testing.expectEqual(@as(u32, 1), r.symbols.getRefRange(a).len()); // default `b = a`
    try testing.expectEqual(@as(u32, 1), r.symbols.getRefRange(b).len()); // body `b`
}

test "typed-return concise arrow declares params in js_ts mode too (#60)" {
    var r = try analyzeJsTsModuleSource("const f = (a, b): number => a + b;");
    defer r.deinit(testing.allocator);
    try expectSymbol(&r, "a", .parameter, .arrow_function);
    try expectSymbol(&r, "b", .parameter, .arrow_function);
    // The body parses inside the new scope in js_ts mode too.
    const a = findSymbolByKind(&r, "a", .parameter) orelse return error.ParamNotFound;
    try testing.expectEqual(@as(u32, 1), r.symbols.getRefRange(a).len());
}

test "typed-return concise arrow declares unused params independent of use (#60)" {
    // Declaration must happen even when the param is never referenced — guards
    // against a regression that only created the symbol lazily on a reference.
    var r = try analyzeTsModuleSource("const f = (a, b): number => 0;");
    defer r.deinit(testing.allocator);
    try expectSymbol(&r, "a", .parameter, .arrow_function);
    try expectSymbol(&r, "b", .parameter, .arrow_function);
    const a = findSymbolByKind(&r, "a", .parameter) orelse return error.ParamNotFound;
    try testing.expectEqual(@as(u32, 0), r.symbols.getRefRange(a).len());
}

test "typed-return concise arrow declares rest and destructured params (#60)" {
    {
        // Rest param.
        var r = try analyzeTsModuleSource("const f = (a, ...r): number => r.length;");
        defer r.deinit(testing.allocator);
        try expectSymbol(&r, "a", .parameter, .arrow_function);
        const rest = findSymbolByKind(&r, "r", .parameter) orelse return error.ParamNotFound;
        try testing.expectEqual(@as(u32, 1), r.symbols.getRefRange(rest).len());
    }
    {
        // Destructured param.
        var r = try analyzeTsModuleSource("const f = ({x}): number => x;");
        defer r.deinit(testing.allocator);
        const x = findSymbolByKind(&r, "x", .parameter) orelse return error.ParamNotFound;
        try testing.expectEqual(ScopeKind.arrow_function, r.scopes.kind(r.symbols.getScope(x)));
        try testing.expectEqual(@as(u32, 1), r.symbols.getRefRange(x).len());
    }
}

test "typed-return concise arrow with a type-predicate return declares its param (#60)" {
    // `a is string` is a TYPE position; the param is still declared, no crash.
    var r = try analyzeTsModuleSource("const f = (a): a is string => true;");
    defer r.deinit(testing.allocator);
    try expectSymbol(&r, "a", .parameter, .arrow_function);
}

test "typed-return arrow in a conditional consequent still parses cleanly (#60)" {
    // Regression pin for the `cond ? (a): T => body : alt` ambiguity the fix gates
    // on (`!saved_cc`): this case intentionally keeps its prior no-scope behavior,
    // but must still analyze without diagnostics.
    var r = try analyzeTsModuleSource("const cc = c ? (a): number => a : 0;");
    defer r.deinit(testing.allocator);
    try testing.expectEqual(@as(usize, 0), r.diagnostics.len);
}

test "global_return allows return in a function inside a static block (#138)" {
    const source = "class A { static { (function () { return; }); } }";
    var lr = try Lexer.tokenize(testing.allocator, source);
    defer lr.deinit(testing.allocator);
    var tree = try Parser.parseWithOptions(testing.allocator, source, lr.tokens.slice(), .{ .global_return = true, .emit_events = true });
    defer tree.deinit(testing.allocator);
    try testing.expectEqual(@as(usize, 0), tree.errors.len);
    var r = try semantic.SemanticAnalyzer.analyzeModule(testing.allocator, &tree, false);
    defer r.deinit(testing.allocator);

    // global, the CommonJS wrapper, class, static block, function, its body.
    const kinds = [_]ScopeKind{ .global, .function, .class, .static_block, .function, .block };
    try testing.expectEqual(@as(u32, kinds.len), r.scopes.len());
    for (kinds, 0..) |kind, id| {
        const scope = ScopeId.fromInt(@intCast(id));
        try testing.expectEqual(kind, r.scopes.kind(scope));
        if (id > 0) try testing.expectEqual(ScopeId.fromInt(@intCast(id - 1)), r.scopes.parent(scope));
    }
}

/// Count scopes of a given kind in the tree.
fn countScopesOfKind(result: *const semantic.SemanticResult, want: ScopeKind) u32 {
    var n: u32 = 0;
    var i: u32 = 0;
    while (i < result.scopes.len()) : (i += 1) {
        if (result.scopes.kind(ScopeId.fromInt(i)) == want) n += 1;
    }
    return n;
}

/// Assert a symbol named `name` exists, with the given binding kind, declared in
/// a scope of `scope_kind`.
fn expectSymbol(
    result: *const semantic.SemanticResult,
    name: []const u8,
    binding: BindingKind,
    scope_kind: ScopeKind,
) !void {
    const id = findSymbol(result, name) orelse {
        std.debug.print("expected symbol '{s}' not found\n", .{name});
        return error.SymbolNotFound;
    };
    try testing.expectEqual(binding, result.symbols.getBindingKind(id));
    const sid = result.symbols.getScope(id);
    try testing.expectEqual(scope_kind, result.scopes.kind(sid));
}

// ── Scope structure ─────────────────────────────────────────

test "empty program: single global scope, no symbols" {
    var r = try analyzeSource("");
    defer r.deinit(testing.allocator);
    try testing.expectEqual(@as(u32, 1), r.scopes.len());
    try testing.expectEqual(ScopeKind.global, r.scopes.kind(ScopeId.fromInt(0)));
    try testing.expectEqual(@as(u32, 0), r.symbols.count());
}

test "function declaration creates a function scope under global" {
    var r = try analyzeSource("function foo() {}");
    defer r.deinit(testing.allocator);
    // Exactly one function scope, parented to the global scope.
    try testing.expectEqual(@as(u32, 1), countScopesOfKind(&r, .function));
    var fn_scope: ?ScopeId = null;
    var i: u32 = 0;
    while (i < r.scopes.len()) : (i += 1) {
        const id = ScopeId.fromInt(i);
        if (r.scopes.kind(id) == .function) fn_scope = id;
    }
    const fs = fn_scope.?;
    try testing.expectEqual(ScopeKind.global, r.scopes.kind(r.scopes.parent(fs)));
    // `foo` is a function_decl bound in the global scope, not the function scope.
    try expectSymbol(&r, "foo", .function_decl, .global);
}

test "block scope holds let, not the enclosing scope" {
    var r = try analyzeSource("{ let x = 1; }");
    defer r.deinit(testing.allocator);
    try testing.expectEqual(@as(u32, 1), countScopesOfKind(&r, .block));
    try expectSymbol(&r, "x", .let, .block);
}

test "module source produces a module scope" {
    var r = try analyzeModuleSource("export const y = 1;");
    defer r.deinit(testing.allocator);
    // A module source has a module scope nested under the global wrapper scope.
    // (Top-level module bindings attach to the global wrapper, eslint-scope style,
    // so we assert the const binding exists rather than pinning its exact scope.)
    try testing.expectEqual(@as(u32, 1), countScopesOfKind(&r, .module));
    const y = findSymbol(&r, "y") orelse return error.SymbolNotFound;
    try testing.expectEqual(BindingKind.@"const", r.symbols.getBindingKind(y));
}

// ── Binding kinds ───────────────────────────────────────────

test "var/let/const get distinct binding kinds" {
    var r = try analyzeSource("var a = 1; let b = 2; const c = 3;");
    defer r.deinit(testing.allocator);
    try expectSymbol(&r, "a", .@"var", .global);
    try expectSymbol(&r, "b", .let, .global);
    try expectSymbol(&r, "c", .@"const", .global);
}

test "class declaration binding kind" {
    var r = try analyzeSource("class C {}");
    defer r.deinit(testing.allocator);
    try expectSymbol(&r, "C", .class_decl, .global);
}

test "namespace declaration emits namespace_decl symbol in enclosing scope (TS)" {
    {
        var r = try analyzeTsSource("namespace Foo {}");
        defer r.deinit(testing.allocator);
        try expectSymbol(&r, "Foo", .namespace_decl, .global);
    }
    {
        var r = try analyzeTsSource("module Foo {}");
        defer r.deinit(testing.allocator);
        try expectSymbol(&r, "Foo", .namespace_decl, .global);
    }
    // Dotted: only the root segment is declared; B and C are property names.
    {
        var r = try analyzeTsSource("namespace A.B.C {}");
        defer r.deinit(testing.allocator);
        try expectSymbol(&r, "A", .namespace_decl, .global);
        try testing.expectEqual(@as(?SymbolId, null), findSymbol(&r, "B"));
        try testing.expectEqual(@as(?SymbolId, null), findSymbol(&r, "C"));
    }
    // String-literal ambient modules do NOT get a namespace_decl symbol.
    // tokenText includes the quote chars, so check both the bare name and the
    // quoted form to be sure nothing slipped through.
    {
        var r = try analyzeTsSource("declare module 'foo' {}");
        defer r.deinit(testing.allocator);
        try testing.expectEqual(@as(?SymbolId, null), findSymbol(&r, "foo"));
        try testing.expectEqual(@as(?SymbolId, null), findSymbol(&r, "'foo'"));
    }
}

test "namespace body opens a ts_namespace scope, not a plain block (#52)" {
    // `namespace`, `module`, and ambient string `module "x"` bodies all open a
    // ts_namespace scope (a var-scope) rather than the plain `.block` that
    // parseBlockStatement would otherwise emit.
    const cases = [_][]const u8{
        "namespace N { }",
        "module N { }",
        "declare module 'foo' { }",
    };
    for (cases) |src| {
        var r = try analyzeTsSource(src);
        defer r.deinit(testing.allocator);
        try testing.expectEqual(@as(u32, 1), countScopesOfKind(&r, .ts_namespace));
        try testing.expectEqual(@as(u32, 0), countScopesOfKind(&r, .block));
    }
}

test "ts_namespace scope is a var-scope flagged as a namespace body (#52)" {
    var r = try analyzeTsSource("namespace N { var x = 1; }");
    defer r.deinit(testing.allocator);
    // Locate the ts_namespace scope and assert its flags were wired up.
    var ns: ?ScopeId = null;
    var i: u32 = 0;
    while (i < r.scopes.len()) : (i += 1) {
        const id = ScopeId.fromInt(i);
        if (r.scopes.kind(id) == .ts_namespace) ns = id;
    }
    const nsid = ns orelse return error.NamespaceScopeNotFound;
    const flags = r.scopes.getFlags(nsid);
    try testing.expect(flags.is_var_scope);
    try testing.expect(flags.is_namespace_body);
}

test "var stops at the namespace boundary instead of hoisting out (#52)" {
    // TS compiles a namespace to an IIFE, so a `var` inside it is namespace-local
    // — it must NOT hoist to the enclosing global scope.
    {
        // var declared directly in the namespace body.
        var r = try analyzeTsSource("namespace N { var x = 1; }");
        defer r.deinit(testing.allocator);
        try expectSymbol(&r, "x", .@"var", .ts_namespace);
    }
    {
        // var declared in a nested block still hoists only as far as the namespace.
        var r = try analyzeTsSource("namespace N { { var y = 1; } }");
        defer r.deinit(testing.allocator);
        try expectSymbol(&r, "y", .@"var", .ts_namespace);
    }
}

test "forward var-ref inside a namespace resolves to the namespace-scoped var (#52)" {
    // A read that appears BEFORE the `var` declaration is left unresolved on the
    // main pass and patched up by the retry walk (which uses the precomputed
    // var_scope field). This exercises a different code path than the in-order
    // case and confirms both paths agree on the ts_namespace scope.
    var r = try analyzeTsSource("namespace N { x; var x = 1; }");
    defer r.deinit(testing.allocator);
    const x = findSymbol(&r, "x") orelse return error.SymbolNotFound;
    // The `var x` is namespace-scoped...
    try testing.expectEqual(ScopeKind.ts_namespace, r.scopes.kind(r.symbols.getScope(x)));
    // ...and the forward `x;` reference resolved to it.
    try testing.expect(r.symbols.getRefRange(x).len() >= 1);
}

test "module / ambient-module bodies also trap var (#52)" {
    // The `module N` keyword path and the ambient string `module "x"` path both go
    // through parseNamespaceOrModule, so their `var`s are namespace-scoped too.
    {
        var r = try analyzeTsSource("module N { var z = 1; }");
        defer r.deinit(testing.allocator);
        try expectSymbol(&r, "z", .@"var", .ts_namespace);
    }
    {
        var r = try analyzeTsSource("declare module 'foo' { var w = 1; }");
        defer r.deinit(testing.allocator);
        try expectSymbol(&r, "w", .@"var", .ts_namespace);
    }
}

test "let/const in a namespace bind to the ts_namespace scope (#52)" {
    // Guards against a regression that reverts the body to `.block` (where let/const
    // would still bind, but the scope kind would be wrong) or mis-hoists them.
    var r = try analyzeTsSource("namespace N { let q = 1; const c = 2; }");
    defer r.deinit(testing.allocator);
    try expectSymbol(&r, "q", .let, .ts_namespace);
    try expectSymbol(&r, "c", .@"const", .ts_namespace);
}

test "top-level var is not trapped by the namespace change (#52)" {
    // Negative control: the new var-scope must not over-reach. A `var` at module
    // top level still belongs to the global scope.
    var r = try analyzeTsSource("var top = 1;");
    defer r.deinit(testing.allocator);
    try expectSymbol(&r, "top", .@"var", .global);
}

test "named class expression: name bound inside class scope" {
    var r = try analyzeSource("(class Foo {})");
    defer r.deinit(testing.allocator);
    // Foo is a class_expr_name declared in the class's own scope.
    try expectSymbol(&r, "Foo", .class_expr_name, .class);
}

test "named class expression: name has TDZ" {
    var r = try analyzeSource("(class Foo {})");
    defer r.deinit(testing.allocator);
    const sym = findSymbol(&r, "Foo") orelse return error.SymbolNotFound;
    try testing.expect(r.symbols.isInTDZ(sym));
}

test "named class expression: name not visible in outer scope" {
    // The class-expr name lives only in the class scope, not in the enclosing scope.
    // There is exactly one class scope and one global scope.
    var r = try analyzeSource("(class Bar {})");
    defer r.deinit(testing.allocator);
    const sym = findSymbol(&r, "Bar") orelse return error.SymbolNotFound;
    const sym_scope = r.symbols.getScope(sym);
    try testing.expectEqual(ScopeKind.class, r.scopes.kind(sym_scope));
    // The parent of the class scope is global — Bar must NOT be in global scope.
    const parent = r.scopes.parent(sym_scope);
    try testing.expectEqual(ScopeKind.global, r.scopes.kind(parent));
}

test "anonymous class expression: no name symbol emitted" {
    var r = try analyzeSource("(class {})");
    defer r.deinit(testing.allocator);
    // No class_expr_name symbol when the class expression is anonymous.
    try testing.expectEqual(@as(?SymbolId, null), findSymbol(&r, ""));
    try testing.expectEqual(@as(u32, 0), r.symbols.count());
}

test "named class expression: name is immutable (CreateImmutableBinding)" {
    // ES §15.7.2.7 step 7.b: class expression name uses CreateImmutableBinding.
    var r = try analyzeSource("(class Foo {})");
    defer r.deinit(testing.allocator);
    const sym = findSymbol(&r, "Foo") orelse return error.SymbolNotFound;
    try testing.expect(r.symbols.isImmutable(sym));
}

test "named class expression: self-reference in extends is in class scope" {
    // (class C extends C {}) — the inner C reference resolves to the class_expr_name
    // binding declared inside the class scope, not to any outer binding.
    var r = try analyzeSource("(class C extends C {})");
    defer r.deinit(testing.allocator);
    try expectSymbol(&r, "C", .class_expr_name, .class);
}

test "type parameters are emitted as scope symbols (TS)" {
    // Class type parameter → bound in the class scope.
    {
        var r = try analyzeTsSource("class Foo<T> { m(x: T): T { return x; } }");
        defer r.deinit(testing.allocator);
        try expectSymbol(&r, "T", .type_param, .class);
    }
    // Generic function type → T shares the function type's scope with the params.
    {
        var r = try analyzeTsSource("type F = <T>(x: T) => T;");
        defer r.deinit(testing.allocator);
        try expectSymbol(&r, "T", .type_param, .function);
    }
    // Interface call signature → bound in the enclosing (here global) scope.
    {
        var r = try analyzeTsSource("interface I { <T>(x: T): T; }");
        defer r.deinit(testing.allocator);
        try expectSymbol(&r, "T", .type_param, .global);
    }
    // Interface method signature → bound in the enclosing (here global) scope.
    {
        var r = try analyzeTsSource("interface I { m<T>(x: T): T; }");
        defer r.deinit(testing.allocator);
        try expectSymbol(&r, "T", .type_param, .global);
    }
    // Baseline: function declaration type parameter → function scope.
    {
        var r = try analyzeTsSource("function f<T>(x: T): T { return x; }");
        defer r.deinit(testing.allocator);
        try expectSymbol(&r, "T", .type_param, .function);
    }
}

test "function parameters are parameter bindings in the function scope" {
    var r = try analyzeSource("function f(p, q) { return p; }");
    defer r.deinit(testing.allocator);
    try expectSymbol(&r, "p", .parameter, .function);
    try expectSymbol(&r, "q", .parameter, .function);
}

test "catch parameter is bound in the catch scope" {
    var r = try analyzeSource("try { } catch (e) { e; }");
    defer r.deinit(testing.allocator);
    try testing.expectEqual(@as(u32, 1), countScopesOfKind(&r, .catch_clause));
    try expectSymbol(&r, "e", .catch_param, .catch_clause);
}

// ── References ──────────────────────────────────────────────

test "reference resolves to its declaration" {
    var r = try analyzeSource("let x = 1; x; x;");
    defer r.deinit(testing.allocator);
    const x = findSymbol(&r, "x") orelse return error.SymbolNotFound;
    // Two read references to x (the declaration initializer is not a reference).
    const range = r.symbols.getRefRange(x);
    try testing.expect(range.len() >= 2);
    // Every reference in the range resolves to x.
    for (r.ref_by_sym[range.start..range.end]) |ref_id| {
        try testing.expectEqual(x, r.references.getSymbol(ref_id));
    }
}

test "write reference is recorded for assignment" {
    var r = try analyzeSource("let x; x = 1;");
    defer r.deinit(testing.allocator);
    const x = findSymbol(&r, "x") orelse return error.SymbolNotFound;
    const range = r.symbols.getRefRange(x);
    var saw_write = false;
    for (r.ref_by_sym[range.start..range.end]) |ref_id| {
        if (r.references.getKind(ref_id).isWrite()) saw_write = true;
    }
    try testing.expect(saw_write);
}

// ── Scoping rules ───────────────────────────────────────────

test "var hoists to the function scope, not the inner block" {
    var r = try analyzeSource(
        \\function foo() {
        \\    { var x = 1; }
        \\    return x;
        \\}
    );
    defer r.deinit(testing.allocator);
    // `x` is a var; despite being written inside a block, it hoists to the
    // enclosing function scope.
    try expectSymbol(&r, "x", .@"var", .function);
    try testing.expectEqual(@as(usize, 0), r.diagnostics.len);
}

test "nested functions: inner symbol lives in inner scope" {
    var r = try analyzeSource(
        \\function outer() {
        \\    let a = 1;
        \\    function inner() { return a; }
        \\}
    );
    defer r.deinit(testing.allocator);
    // Two function scopes (outer, inner).
    try testing.expectEqual(@as(u32, 2), countScopesOfKind(&r, .function));
    // `a` is a let declared in the function body block — `let` binds to the
    // immediately enclosing block (the function body `{ ... }`), not the
    // function scope itself (only `var` and params hoist to the function scope).
    try expectSymbol(&r, "a", .let, .block);
    // `inner` is a function_decl declared inside outer's body block.
    try expectSymbol(&r, "inner", .function_decl, .block);
    // `outer` is a function_decl at the top level.
    try expectSymbol(&r, "outer", .function_decl, .global);
}

test "for-loop let is scoped to the loop block" {
    var r = try analyzeSource("for (let i = 0; i < 10; i++) { i; }");
    defer r.deinit(testing.allocator);
    const i_sym = findSymbol(&r, "i") orelse return error.SymbolNotFound;
    try testing.expectEqual(BindingKind.let, r.symbols.getBindingKind(i_sym));
    // The for-loop's `let` lives in a block scope, not the global scope.
    try testing.expect(r.scopes.kind(r.symbols.getScope(i_sym)) != .global);
}

// ── Fixtures: build without crashing and produce a non-trivial graph ──

test "analyze scoping fixture produces scopes and symbols" {
    const source = @embedFile("fixtures/semantic/scoping.js");
    var r = try analyzeSource(source);
    defer r.deinit(testing.allocator);
    try testing.expect(r.scopes.len() > 1);
    try testing.expect(r.symbols.count() > 0);
}

test "analyze hoisting fixture produces scopes and symbols" {
    const source = @embedFile("fixtures/semantic/hoisting.js");
    var r = try analyzeSource(source);
    defer r.deinit(testing.allocator);
    try testing.expect(r.scopes.len() > 1);
    try testing.expect(r.symbols.count() > 0);
}

test "analyze closures fixture produces scopes and symbols" {
    const source = @embedFile("fixtures/semantic/closures.js");
    var r = try analyzeSource(source);
    defer r.deinit(testing.allocator);
    try testing.expect(r.scopes.len() > 1);
    try testing.expect(r.symbols.count() > 0);
}

// ── Duplicate-binding early errors (opt-in diagnose_redeclare) ──────────────

/// Parse `source` (module or script) and return the number of redeclaration
/// diagnostics produced with `diagnose_redeclare` enabled.
fn redeclareDiagCount(source: []const u8, is_module: bool) !usize {
    const allocator = testing.allocator;
    var _lr = try Lexer.tokenizeWithOptions(allocator, source, .js, is_module);
    defer _lr.deinit(allocator);
    var tokens = _lr.tokens;
    var tree = try Parser.parseWithOptions(allocator, source, tokens.slice(), .{ .is_module = is_module, .emit_events = true });
    defer tree.deinit(allocator);
    // Skip cases the parser already rejects (e.g. `let x; let x;`): the early
    // error we test for is the semantic one, isolated from parser diagnostics.
    var r = try semantic.SemanticAnalyzer.analyzeWithOptions(allocator, &tree, .{ .is_module = is_module, .diagnose_redeclare = true });
    defer r.deinit(allocator);
    return r.diagnostics.len;
}

/// Same as `redeclareDiagCount` but parses as TypeScript (module mode).
fn redeclareDiagCountTs(source: []const u8) !usize {
    const allocator = testing.allocator;
    var _lr = try Lexer.tokenizeWithLanguage(allocator, source, .ts);
    defer _lr.deinit(allocator);
    var tokens = _lr.tokens;
    var tree = try Parser.parseWithOptions(allocator, source, tokens.slice(), .{ .language = .ts, .is_module = true, .emit_events = true });
    defer tree.deinit(allocator);
    var r = try semantic.SemanticAnalyzer.analyzeWithOptions(allocator, &tree, .{ .is_module = true, .diagnose_redeclare = true });
    defer r.deinit(allocator);
    return r.diagnostics.len;
}

test "redeclare: the duplicate-binding check is JavaScript-only" {
    // `diagnose_redeclare` models a JS early error. TypeScript has declaration
    // merging (function overloads, namespace/interface/class merges), so the JS
    // rule does not apply and is skipped for TS — no redeclaration diagnostics,
    // even for what looks like a duplicate in JS terms.
    try testing.expectEqual(@as(usize, 0), try redeclareDiagCountTs(
        "function f(x: number): void;\nfunction f(x: string): void;\nfunction f(x: any): void {}\nexport { f };\n",
    ));
    try testing.expectEqual(@as(usize, 0), try redeclareDiagCountTs("class C {}\nclass C {}\nexport { C };\n"));
    // The JS path still flags genuine duplicate lexical bindings.
    try testing.expect(try redeclareDiagCount("class D {}\nclass D {}\n", false) >= 1);
}

test "redeclare: lexical duplicate bindings are flagged" {
    // class + class, class + var, class + let — all duplicate lexical bindings.
    try testing.expect(try redeclareDiagCount("class A {}\nclass A {}\n", false) >= 1);
    try testing.expect(try redeclareDiagCount("class C {}\nvar C;\n", false) >= 1);
    try testing.expect(try redeclareDiagCount("class C {}\nlet C = 1;\n", false) >= 1);
}

test "redeclare: top-level function duplicate is module-only" {
    // Two top-level functions: legal in a Script (var-like), an error in a Module.
    try testing.expectEqual(@as(usize, 0), try redeclareDiagCount("function x() {}\nfunction x() {}\n", false));
    try testing.expect(try redeclareDiagCount("function x() {}\nfunction x() {}\n", true) >= 1);
}

test "redeclare: legal redeclarations are not flagged" {
    // var + var, var + function, function + function (script) are all allowed.
    try testing.expectEqual(@as(usize, 0), try redeclareDiagCount("var a;\nvar a;\n", false));
    try testing.expectEqual(@as(usize, 0), try redeclareDiagCount("var b;\nfunction b() {}\n", false));
    // Annex B: a sloppy function nested in `if` does not conflict with an outer let.
    try testing.expectEqual(@as(usize, 0), try redeclareDiagCount("let f = 1;\nif (false) function _f() {} else function f() {}\n", false));
}

test "regression: analyze does not index past the node array on error-recovered TSX" {
    // Malformed TSX that the parser error-recovers into a tree whose scope-event
    // stream references a node index one past the end of the node array (an event
    // for a node the recovery never created). event_resolver's declare/reference/
    // label handlers must skip such events rather than indexing ast.nodes out of
    // bounds (previously: a silent OOB read in ReleaseFast, a bounds panic in
    // ReleaseSafe — "index 7, len 7"). Reaching the end without a panic is the
    // assertion; the linter runs semantic analysis even when tree.errors.len > 0.
    const allocator = testing.allocator;
    const source = "(functi<{ () {\n    f'nction a() {\n        var b = 1;\n        return `;\n    }\n<())";
    var _lr = try Lexer.tokenizeWithLanguage(allocator, source, .tsx);
    defer _lr.deinit(allocator);
    var tree = try Parser.parseWithLanguage(allocator, source, _lr.tokens.slice(), .tsx, false);
    defer tree.deinit(allocator);
    var sem = try semantic.SemanticAnalyzer.analyzeWithOptions(allocator, &tree, .{
        .need_cfg = true,
        .build_ref_ranges = true,
        .build_parents = true,
        .diagnose_redeclare = true,
    });
    defer sem.deinit(allocator);
}

// ── Issue #30: interface/call-signature parameters bound as symbols ──────────

test "interface method signature params are declared as parameter symbols (#30)" {
    var r = try analyzeTsSource("const arg = 0; interface I { m(arg: string): void; }");
    defer r.deinit(testing.allocator);
    // There must be TWO symbols named `arg`: one `let`-like const and one parameter.
    var param_found = false;
    var i: u32 = 0;
    while (i < r.symbols.count()) : (i += 1) {
        const id = SymbolId.fromInt(i);
        if (std.mem.eql(u8, r.symbols.getName(id), "arg") and
            r.symbols.getBindingKind(id) == .parameter)
        {
            param_found = true;
            try testing.expectEqual(ScopeKind.function, r.scopes.kind(r.symbols.getScope(id)));
        }
    }
    try testing.expect(param_found);
}

test "interface call signature params are declared as parameter symbols (#30)" {
    var r = try analyzeTsSource("const x = 0; interface Fn { (x: string): void; }");
    defer r.deinit(testing.allocator);
    var param_found = false;
    var i: u32 = 0;
    while (i < r.symbols.count()) : (i += 1) {
        const id = SymbolId.fromInt(i);
        if (std.mem.eql(u8, r.symbols.getName(id), "x") and
            r.symbols.getBindingKind(id) == .parameter)
        {
            param_found = true;
            try testing.expectEqual(ScopeKind.function, r.scopes.kind(r.symbols.getScope(id)));
        }
    }
    try testing.expect(param_found);
}

test "interface construct signature params are declared as parameter symbols (#30)" {
    var r = try analyzeTsSource("const n = 0; interface Ctor { new(n: number): object; }");
    defer r.deinit(testing.allocator);
    var param_found = false;
    var i: u32 = 0;
    while (i < r.symbols.count()) : (i += 1) {
        const id = SymbolId.fromInt(i);
        if (std.mem.eql(u8, r.symbols.getName(id), "n") and
            r.symbols.getBindingKind(id) == .parameter)
        {
            param_found = true;
            try testing.expectEqual(ScopeKind.function, r.scopes.kind(r.symbols.getScope(id)));
        }
    }
    try testing.expect(param_found);
}

test "constructor type params are declared as parameter symbols (#30)" {
    var r = try analyzeTsSource("const arg = 0; type Bar = new (arg: number) => object;");
    defer r.deinit(testing.allocator);
    var param_found = false;
    var i: u32 = 0;
    while (i < r.symbols.count()) : (i += 1) {
        const id = SymbolId.fromInt(i);
        if (std.mem.eql(u8, r.symbols.getName(id), "arg") and
            r.symbols.getBindingKind(id) == .parameter)
        {
            param_found = true;
            try testing.expectEqual(ScopeKind.function, r.scopes.kind(r.symbols.getScope(id)));
        }
    }
    try testing.expect(param_found);
}

test "function type params already declared as parameter symbols — no regression (#30)" {
    // TSFunctionType was already wired; verify it still works after the changes.
    var r = try analyzeTsSource("type Fn = (arg: string) => void;");
    defer r.deinit(testing.allocator);
    try expectSymbol(&r, "arg", .parameter, .function);
}

test "interface method signature rest param is declared as parameter symbol (#30)" {
    var r = try analyzeTsSource("interface I { m(...args: string[]): void; }");
    defer r.deinit(testing.allocator);
    try expectSymbol(&r, "args", .parameter, .function);
}

test "multiple interface method params all declared (#30)" {
    var r = try analyzeTsSource("interface I { add(a: number, b: number): number; }");
    defer r.deinit(testing.allocator);
    try expectSymbol(&r, "a", .parameter, .function);
    try expectSymbol(&r, "b", .parameter, .function);
}

test "this pseudo-parameter is NOT declared as a symbol (#30)" {
    // `this: void` is a type-only annotation, not a real parameter.
    var r = try analyzeTsSource("interface I { m(this: void, x: number): void; }");
    defer r.deinit(testing.allocator);
    try testing.expectEqual(@as(?SymbolId, null), findSymbol(&r, "this"));
    try expectSymbol(&r, "x", .parameter, .function);
}

test "optional param in interface method is declared as symbol (#30)" {
    // `arg?:` — optional marker does not change the node tag.
    var r = try analyzeTsSource("interface I { m(arg?: string): void; }");
    defer r.deinit(testing.allocator);
    try expectSymbol(&r, "arg", .parameter, .function);
}

test "generic method type-param lands in interface scope, value param in function scope (#30)" {
    // Type params are intentionally emitted into the enclosing interface scope
    // (for no-unnecessary-type-parameters); value params go in the function scope.
    var r = try analyzeTsSource("interface I { m<T>(arg: T): T; }");
    defer r.deinit(testing.allocator);
    try expectSymbol(&r, "arg", .parameter, .function);
    // T must exist as a type_param symbol (in the enclosing interface block scope).
    const t_sym = findSymbol(&r, "T") orelse return error.TypeParamNotFound;
    try testing.expectEqual(BindingKind.type_param, r.symbols.getBindingKind(t_sym));
}

test "overloaded interface method creates independent scopes per overload (#30)" {
    var r = try analyzeTsSource("interface I { m(a: number): void; m(a: string): void; }");
    defer r.deinit(testing.allocator);
    // Two parameter symbols named `a`, each in their own function scope.
    var count: u32 = 0;
    var i: u32 = 0;
    while (i < r.symbols.count()) : (i += 1) {
        const id = SymbolId.fromInt(i);
        if (std.mem.eql(u8, r.symbols.getName(id), "a") and
            r.symbols.getBindingKind(id) == .parameter) count += 1;
    }
    try testing.expectEqual(@as(u32, 2), count);
}

test "conditional with a paren-expression alternate leaks no phantom scope (#62)" {
    // Speculatively parsing the consequent's typed-arrow return type tries the
    // alternate `(b = 1)` as a function type, emitting scope/declare events; the
    // backtrack must discard them so no phantom function scope or duplicate `b`
    // parameter leaks into the graph.
    var r = try analyzeTsSource("function f(b){ return c ? (b) : (b = 1) && b; }");
    defer r.deinit(testing.allocator);
    // Exactly one function scope (f); the discarded speculation adds none.
    try testing.expectEqual(@as(u32, 1), countScopesOfKind(&r, .function));
    try testing.expectEqual(@as(u32, 0), countScopesOfKind(&r, .arrow_function));
    // Only the real `b` parameter — no phantom duplicate.
    var b_params: u32 = 0;
    var i: u32 = 0;
    while (i < r.symbols.count()) : (i += 1) {
        const id = SymbolId.fromInt(i);
        if (r.symbols.getBindingKind(id) == .parameter and
            std.mem.eql(u8, r.symbols.getName(id), "b")) b_params += 1;
    }
    try testing.expectEqual(@as(u32, 1), b_params);
}

test "import-equals declares an import_binding that references resolve to (#64)" {
    // `import X = require(...)` and `import X = Y.Z` must declare the local `X`,
    // like `import * as X` and default imports — previously no symbol was created.
    {
        var r = try analyzeTsModuleSource("import mod = require(\"./m\");\nmod;");
        defer r.deinit(testing.allocator);
        const sym = findSymbolByKind(&r, "mod", .import_binding) orelse return error.ImportNotFound;
        try testing.expect(r.symbols.getRefRange(sym).len() >= 1); // the `mod;` usage
    }
    {
        var r = try analyzeTsModuleSource("import X = Y.Z;\nX;");
        defer r.deinit(testing.allocator);
        const sym = findSymbolByKind(&r, "X", .import_binding) orelse return error.ImportNotFound;
        try testing.expect(r.symbols.getRefRange(sym).len() >= 1);
    }
}

test "import-equals binding does not collide with a same-named reference (#64)" {
    // `import C = N.C; class D extends C {}` — the `extends C` resolves to the
    // import binding (the collision case from the issue), not a name-only fallback.
    var r = try analyzeTsModuleSource("import C = N.C;\nclass D extends C {}");
    defer r.deinit(testing.allocator);
    const imp = findSymbolByKind(&r, "C", .import_binding) orelse return error.ImportNotFound;
    try testing.expect(r.symbols.getRefRange(imp).len() >= 1); // `extends C`
}

/// Reachability (1/0) of the segment containing the first reference named `name`,
/// read from the serialized CFG `seg_reachable` table the JS runner consumes.
/// 99 = not found / no CFG. Used to pin `no-unreachable` behaviour (#57).
fn cfgSegReachable(src: []const u8, name: []const u8) !u8 {
    const allocator = testing.allocator;
    var _lr = try Lexer.tokenizeWithOptions(allocator, src, .js, false);
    defer _lr.deinit(allocator);
    var tree = try Parser.parseWithOptions(allocator, src, _lr.tokens.slice(), .{ .emit_events = true });
    defer tree.deinit(allocator);
    var za = semantic.ZeroingAllocator.init(allocator);
    const za_alloc = za.allocator();
    var r = try semantic.SemanticAnalyzer.analyzeWithOptions(za_alloc, &tree, .{ .need_cfg = true });
    defer r.deinit(za_alloc);
    const cpr = r.code_path_result orelse return 99;
    var ri: u32 = 0;
    while (ri < r.references.count()) : (ri += 1) {
        const node = r.references.getNode(ReferenceId.fromInt(ri));
        if (std.mem.eql(u8, tree.nodeName(node), name)) {
            const seg = r.references.list.items(.seg_id)[ri];
            if (seg < cpr.seg_reachable.len) return cpr.seg_reachable[seg];
        }
    }
    return 99;
}

test "catch block is reachable when the try body has a throwable expression (#57)" {
    // The try body can throw before its `return`, so the catch is reachable. The
    // throwable expression is a call / yield / member write respectively.
    try testing.expectEqual(@as(u8, 1), try cfgSegReachable("function f(){ try { bar(); return; } catch (err) { return err; } }", "err"));
    try testing.expectEqual(@as(u8, 1), try cfgSegReachable("function* f(){ try { yield 1; return; } catch (err) { return err; } }", "err"));
    try testing.expectEqual(@as(u8, 1), try cfgSegReachable("function f(){ try { a.b.c = 1; return; } catch (err) { return err; } }", "err"));
    // Member READ and `new` are throwable too (distinct node tags from the call/write above).
    try testing.expectEqual(@as(u8, 1), try cfgSegReachable("function f(){ try { a.b.c; return; } catch (err) { return err; } }", "err"));
    try testing.expectEqual(@as(u8, 1), try cfgSegReachable("function f(){ try { new Foo(); return; } catch (err) { return err; } }", "err"));
}

test "catch stays unreachable when the try body cannot throw (#57)" {
    // No throwable expression + the try body always exits → catch is dead (ESLint).
    try testing.expectEqual(@as(u8, 0), try cfgSegReachable("function f(){ try { return; } catch (err) { return err; } }", "err"));
    // A throwable inside a NESTED function does not make the outer catch reachable.
    try testing.expectEqual(@as(u8, 0), try cfgSegReachable("function f(){ try { (function(){ q(); }); return; } catch (err) { return err; } }", "err"));
}

test "break to a labeled block makes the following statement reachable (#57)" {
    // `break A` transfers to AFTER the labeled statement, so `foo()` is reachable.
    try testing.expectEqual(@as(u8, 1), try cfgSegReachable("A: { break A; } foo();", "foo"));
    // The break is the ONLY way to reach foo (the fall-through returns), so the
    // post-label segment is reachable solely via the break edge — discriminates the fix.
    try testing.expectEqual(@as(u8, 1), try cfgSegReachable("function f(){ A: { if (x) break A; return; } foo(); }", "foo"));
    // Break to an OUTER label, from a nested block, and to an INNER label.
    try testing.expectEqual(@as(u8, 1), try cfgSegReachable("A: B: { break A; } foo();", "foo"));
    try testing.expectEqual(@as(u8, 1), try cfgSegReachable("A: { { break A; } } foo();", "foo"));
    try testing.expectEqual(@as(u8, 1), try cfgSegReachable("A: B: { break B; } foo();", "foo"));
    // Labeled loops (the pre-existing path) still work.
    try testing.expectEqual(@as(u8, 1), try cfgSegReachable("A: for(;;) { break A; } q();", "q"));
    // No break, body always returns → the following statement is unreachable.
    try testing.expectEqual(@as(u8, 0), try cfgSegReachable("function f(){ A: { return; } baz(); }", "baz"));
}

test "for await loop gets a CFG loop context like for-of (#112)" {
    // The parser emits LoopKind.for_of for `for await`, so the resolver
    // takes the loop target from the binding just as for `for of`.
    try testing.expectEqual(@as(u8, 1), try cfgSegReachable("async function f(){ for await (const x of xs) { body(x); } after(); }", "body"));
    try testing.expectEqual(@as(u8, 1), try cfgSegReachable("async function f(){ for await (const x of xs) { body(x); } after(); }", "after"));
    try testing.expectEqual(@as(u8, 1), try cfgSegReachable("async function f(){ for await (const x of xs) { continue; } after(); }", "after"));
    try testing.expectEqual(@as(u8, 0), try cfgSegReachable("async function f(){ for await (const x of xs) { break; dead(); } }", "dead"));
}

test "let with binding on next line declares a let binding, not a global (#59)" {
    // `let\n x = 1` must declare `x` as a `let` (previously ASI made it `let;` plus
    // an assignment to an undeclared global `x`).
    var r = try analyzeSource("let\n    x = 1;\n    x;");
    defer r.deinit(testing.allocator);
    try expectSymbol(&r, "x", .let, .global);
    const x = findSymbol(&r, "x") orelse return error.SymbolNotFound;
    // 2 refs: the declarator init write and the `x;` read — both resolve to the binding.
    try testing.expectEqual(@as(u32, 2), r.symbols.getRefRange(x).len());
    // The array-destructuring form (the new `[`-branch) binds its names too.
    var r2 = try analyzeSource("let\n    [a] = b;\n    a;");
    defer r2.deinit(testing.allocator);
    try expectSymbol(&r2, "a", .let, .global);
}

// ── ParseOptions.jsx_pragma / jsx_fragment_name (#88) ──

fn analyzeTsxWithJsx(source: []const u8, pragma: ?[]const u8, frag: ?[]const u8) !semantic.SemanticResult {
    const allocator = testing.allocator;
    var _lr = try Lexer.tokenizeWithLanguage(allocator, source, .tsx);
    defer _lr.deinit(allocator);
    var tokens = _lr.tokens;
    var tree = try Parser.parseWithOptions(allocator, source, tokens.slice(), .{
        .language = .tsx,
        .is_module = true,
        .emit_events = true,
        .jsx_pragma = pragma,
        .jsx_fragment_name = frag,
    });
    defer tree.deinit(allocator);
    return semantic.SemanticAnalyzer.analyzeModule(allocator, &tree, true);
}

fn symHasRead(r: *semantic.SemanticResult, name: []const u8) !bool {
    const sym = findSymbol(r, name) orelse return error.SymbolNotFound;
    const range = r.symbols.getRefRange(sym);
    for (r.ref_by_sym[range.start..range.end]) |ref_id| {
        if (r.references.getKind(ref_id) == .read) return true;
    }
    return false;
}

test "jsx_pragma default references React (#88)" {
    var r = try analyzeTsxWithJsx("import React from 'react';\nconst C = () => <div />;", "React", null);
    defer r.deinit(testing.allocator);
    try testing.expect(try symHasRead(&r, "React"));
}

test "jsx_pragma \"h\" references a named import h (#88)" {
    var r = try analyzeTsxWithJsx("import { h } from 'preact';\nconst C = () => <div />;", "h", null);
    defer r.deinit(testing.allocator);
    try testing.expect(try symHasRead(&r, "h"));
}

test "jsx_pragma \"h\" ignores import type { h } (#88)" {
    var r = try analyzeTsxWithJsx("import { type h } from 'preact';\nconst C = () => <div />;", "h", null);
    defer r.deinit(testing.allocator);
    try testing.expect(!try symHasRead(&r, "h"));
}

test "jsx_pragma null (automatic runtime) leaves React unreferenced (#88)" {
    var r = try analyzeTsxWithJsx("import React from 'react';\nconst C = () => <><div /></>;", null, null);
    defer r.deinit(testing.allocator);
    try testing.expect(!try symHasRead(&r, "React"));
}

test "@jsx pragma overrides jsx_pragma option, including null (#88)" {
    var r = try analyzeTsxWithJsx("/* @jsx h */\nimport { h } from 'preact';\nimport React from 'react';\nconst C = () => <div />;", null, null);
    defer r.deinit(testing.allocator);
    try testing.expect(try symHasRead(&r, "h"));
    try testing.expect(!try symHasRead(&r, "React"));
}

test "@jsxRuntime automatic disables, classic restores (#88)" {
    {
        var r = try analyzeTsxWithJsx("/* @jsxRuntime automatic */\nimport React from 'react';\nconst C = () => <div />;", "React", null);
        defer r.deinit(testing.allocator);
        try testing.expect(!try symHasRead(&r, "React"));
    }
    {
        var r = try analyzeTsxWithJsx("/* @jsxRuntime classic */\nimport { h } from 'preact';\nconst C = () => <div />;", "h", null);
        defer r.deinit(testing.allocator);
        try testing.expect(try symHasRead(&r, "h"));
    }
}

test "pragmas after a leading UTF-8 BOM are read (#127)" {
    {
        var r = try analyzeTsxWithJsx("\xEF\xBB\xBF/* @jsx h */\nimport { h } from 'preact';\nimport React from 'react';\nconst C = () => <div />;", "React", null);
        defer r.deinit(testing.allocator);
        try testing.expect(try symHasRead(&r, "h"));
        try testing.expect(!try symHasRead(&r, "React"));
    }
    {
        var r = try analyzeTsxWithJsx("\xEF\xBB\xBF#!/usr/bin/env node\n/* @jsxRuntime automatic */\nimport React from 'react';\nconst C = () => <div />;", "React", null);
        defer r.deinit(testing.allocator);
        try testing.expect(!try symHasRead(&r, "React"));
    }
}

test "pragmas are read only from leading comments, not literals (#88)" {
    const srcs = [_][]const u8{
        "import React from 'react';\nconst s = \"/* @jsxRuntime automatic */\";\nconst C = () => <div />;",
        "import React from 'react';\nconst s = `/* @jsx h */`;\nconst C = () => <div />;",
        "import React from 'react';\nconst C = () => <div />;\n/* @jsxRuntime automatic */",
    };
    for (srcs) |src| {
        var r = try analyzeTsxWithJsx(src, "React", null);
        defer r.deinit(testing.allocator);
        try testing.expect(try symHasRead(&r, "React"));
    }
    // Leading line comments and blank lines before the pragma are skipped.
    var r = try analyzeTsxWithJsx("// header\n\n/* @jsxRuntime automatic */\nimport React from 'react';\nconst C = () => <div />;", "React", null);
    defer r.deinit(testing.allocator);
    try testing.expect(!try symHasRead(&r, "React"));
}

test "jsx_fragment_name references the fragment import only for fragments (#88)" {
    {
        var r = try analyzeTsxWithJsx("import { h, Fragment } from 'preact';\nconst C = () => <><div /></>;", "h", "Fragment");
        defer r.deinit(testing.allocator);
        try testing.expect(try symHasRead(&r, "h"));
        try testing.expect(try symHasRead(&r, "Fragment"));
    }
    {
        var r = try analyzeTsxWithJsx("import { h, Fragment } from 'preact';\nconst C = () => <div />;", "h", "Fragment");
        defer r.deinit(testing.allocator);
        try testing.expect(!try symHasRead(&r, "Fragment"));
    }
    {
        var r = try analyzeTsxWithJsx("/* @jsx h @jsxFrag Frag */\nimport { h, Frag } from 'preact';\nconst C = () => <></>;", "React", null);
        defer r.deinit(testing.allocator);
        try testing.expect(try symHasRead(&r, "Frag"));
    }
}

// ── JSX factory resolved by name (#77) ──────────────────────

/// Check the read count of every symbol named `name`, in declaration order.
/// Unresolved references to `name` fail the check: the implicit factory
/// reference is only added for a binding.
fn expectJsxReads(source: []const u8, name: []const u8, expected: []const usize) !void {
    var r = try analyzeTsxModuleSource(source);
    defer r.deinit(testing.allocator);

    var found: usize = 0;
    for (r.symbols.list.items(.name), 0..) |symbol_name, i| {
        if (!std.mem.eql(u8, symbol_name, name)) continue;
        const range = r.symbols.getRefRange(SymbolId.fromInt(@intCast(i)));
        var reads: usize = 0;
        for (r.ref_by_sym[range.start..range.end]) |ref_id| {
            if (r.references.getKind(ref_id) == .read) reads += 1;
        }
        errdefer std.debug.print("symbol {d} of '{s}' in: {s}\n", .{ found, name, source });
        try testing.expect(found < expected.len);
        try testing.expectEqual(expected[found], reads);
        found += 1;
    }
    try testing.expectEqual(expected.len, found);
}

test "JSX factory reference reaches any binding of the name (#77)" {
    try expectJsxReads("/** @jsx h */ import { h } from \"preact\"; export const A = <div/>;", "h", &.{1});
    const fragment = "/** @jsx h */ /** @jsxFrag Fragment */ import { h, Fragment } from \"preact\"; export const A = <></>;";
    try expectJsxReads(fragment, "h", &.{1});
    try expectJsxReads(fragment, "Fragment", &.{1});
    try expectJsxReads("/** @jsx h */ const h = make(); export const A = <div/>;", "h", &.{1});
    try expectJsxReads("import React from \"react\"; export const A = <div/>;", "React", &.{1});

    try expectJsxReads("/** @jsx h */ function h() {} export const A = <div/>;", "h", &.{1});
    try expectJsxReads("/** @jsx h */ export const A = () => <div/>; const h = make();", "h", &.{1});
    try expectJsxReads("/** @jsx h */ function f(h) { return <a/>; }", "h", &.{1});
    try expectJsxReads("/** @jsx h */ const x = function h() { return <a/>; };", "h", &.{1});
    try expectJsxReads("/** @jsx h */ import { h } from 'p'; <a:b/>;", "h", &.{1});
}

test "JSX factory reference follows scope from the JSX (#77)" {
    // Each binding that is the factory of some element gets one reference.
    try expectJsxReads("/** @jsx h */ import { h } from 'p'; function f() { const h = 1; return <div/>; } <p/>;", "h", &.{ 1, 1 });
    try expectJsxReads("/** @jsx h */ import { h } from 'p'; function f() { return <div/>; } function g() { const h = 2; return <p/>; }", "h", &.{ 1, 1 });
    // A binding that is not visible from any JSX is not the factory.
    try expectJsxReads("/** @jsx h */ function f() { const h = 1; } <div/>;", "h", &.{0});
    // An element where nothing is bound adds no reference.
    try expectJsxReads("/** @jsx h */ <div/>; function f() { const h = 1; return <p/>; }", "h", &.{1});
    // A type declaration does not shadow the value.
    try expectJsxReads("/** @jsx h */ const h = 1; function f() { interface h {} return <div/>; }", "h", &.{ 1, 0 });
    try expectJsxReads("/** @jsx h */ type h = 1; <div/>;", "h", &.{0});
    try expectJsxReads("/** @jsx h */ import type h from 'p'; <div/>;", "h", &.{0});
    try expectJsxReads("/** @jsx h */ import type * as h from 'p'; <div/>;", "h", &.{0});
    // The fragment factory is looked up separately, from the fragments only.
    const src = "/** @jsx h */ /** @jsxFrag F */ import { h, F } from 'p'; <div/>; function g(F) { return <></>; }";
    try expectJsxReads(src, "h", &.{1});
    try expectJsxReads(src, "F", &.{ 0, 1 });
    try expectJsxReads("/** @jsx h */ /** @jsxFrag h */ import { h } from 'p'; <></>;", "h", &.{2});
}

test "JSX factory in a parameter default does not see the function body (#77)" {
    const imported = "/** @jsx h */ import { h } from 'p'; ";
    const sources = [_][]const u8{
        "function f(a = <a/>) { var h }",
        "function f(a = <a/>) { let h }",
        "function f(a = <a/>) { function h() {} }",
        "const f = (a = <a/>) => { var h };",
        "const f = async (a = <a/>) => { var h };",
        "const f = ({ a = <a/> }) => { var h };",
        "function f({ a } = <a/>) { var h }",
        "function f([a = <a/>]) { var h }",
        "const o = { m(a = <a/>) { var h } };",
        "class C { m(a = <a/>) { var h } }",
        "function f(a = () => <a/>) { var h }",
        "const f = (a = () => <a/>) => { var h };",
        "const f = (a = (b = <a/>) => 1) => { var h };",
        "function f(a = <></>) { var h }",
    };
    for (sources) |source| {
        var buf: [256]u8 = undefined;
        try expectJsxReads(try std.fmt.bufPrint(&buf, "{s}{s}", .{ imported, source }), "h", &.{ 1, 0 });
    }

    // Parameters, the function's own name and the default's own scopes are visible.
    try expectJsxReads(imported ++ "function f(h, a = <a/>) {}", "h", &.{ 0, 1 });
    try expectJsxReads(imported ++ "const f = (h, a = <a/>) => 1;", "h", &.{ 0, 1 });
    try expectJsxReads(imported ++ "const x = function h(a = <a/>) { var h };", "h", &.{ 0, 1, 0 });
    try expectJsxReads(imported ++ "function f(a = () => { var h; return <a/>; }) { var h }", "h", &.{ 0, 1, 0 });
    // The body still sees its own declarations.
    try expectJsxReads(imported ++ "function f(a = 1) { <a/>; var h }", "h", &.{ 0, 1 });
    try expectJsxReads(imported ++ "const f = (a = 1) => { <a/>; var h };", "h", &.{ 0, 1 });
    try expectJsxReads(imported ++ "function f(a = <a/>) { var h; return <p/>; }", "h", &.{ 1, 1 });
}

test "each binding used as the JSX factory gets one reference" {
    // An element under a shadowing binding comes before the import's.
    try expectJsxReads("/** @jsx h */ import h from './h'; xs.map(h => <li>{h}</li>); export const box = () => <div/>;", "h", &.{ 1, 2 });
    try expectJsxReads("/** @jsx h */ import * as h from './h'; xs.map(h => <li>{h}</li>); export const box = () => <div/>;", "h", &.{ 1, 2 });
    try expectJsxReads("import React from 'react'; function A(React) { return <a/> } function B() { return <b/> }", "React", &.{ 1, 1 });
    try expectJsxReads("import React from 'react'; function A(React) { return <></> } function B() { return <></> }", "React", &.{ 1, 1 });
    // The fragment factory, named separately.
    const frag = "/** @jsx h */ /** @jsxFrag F */ import { h, F } from './h'; ";
    try expectJsxReads(frag ++ "function A(F) { return <></> } function B() { return <></> }", "F", &.{ 1, 1 });
    try expectJsxReads(frag ++ "function A(F) { return <></> } function B() { return <></> }", "h", &.{1});
    try expectJsxReads(frag ++ "function A(F) { return <></> } function B() { return <b/> }", "F", &.{ 0, 1 });

    // More elements do not add references.
    try expectJsxReads("import React from 'react'; const a = <><a/><b/></>; { <c/>; { <d/>; } } function f() { return <e/>; } <g/>;", "React", &.{1});
    try expectJsxReads("import React from 'react'; function f(React) { <a/>; { <b/>; } return () => <c/>; } <d/>; function g() { <e/>; } <i/>;", "React", &.{ 1, 1 });
    // An import that every element shadows is unused.
    try expectJsxReads("import React from 'react'; function A(React) { return <a/> }", "React", &.{ 0, 1 });
    // A type-only import gets none, and other bindings still do.
    try expectJsxReads("/** @jsx h */ import type h from 'p'; <a/>; function f(h) { return <b/>; }", "h", &.{ 0, 1 });

    // Parameter defaults and bodies of one function are looked up separately.
    const imported = "/** @jsx h */ import { h } from 'p'; ";
    try expectJsxReads(imported ++ "const x = function h(a = <a/>) { var h; <b/>; }; <c/>;", "h", &.{ 1, 1, 1 });
    try expectJsxReads(imported ++ "function f(a = <a/>, b = () => <b/>) { var h; { <c/>; } } <d/>;", "h", &.{ 1, 1 });
    // Both find the parameter, which still gets one reference.
    try expectJsxReads("/** @jsx h */ import { h } from 'p'; function f(h, a = <a/>) { <b/>; }", "h", &.{ 0, 1 });
}

test "a JSX factory reference has the scope of its binding" {
    var r = try analyzeTsxModuleSource("import React from 'react'; function A(React) { return <a/> } function B() { return <b/> }");
    defer r.deinit(testing.allocator);
    var found: usize = 0;
    for (r.symbols.list.items(.name), 0..) |name, i| {
        if (!std.mem.eql(u8, name, "React")) continue;
        const sym = SymbolId.fromInt(@intCast(i));
        const range = r.symbols.getRefRange(sym);
        try testing.expectEqual(1, range.len());
        const ref_id = r.ref_by_sym[range.start];
        try testing.expectEqual(r.symbols.getScope(sym), r.references.getScope(ref_id));
        try testing.expectEqual(r.symbols.list.items(.decl_node)[i], r.references.list.items(.node_id)[ref_id.toInt()]);
        found += 1;
    }
    try testing.expectEqual(2, found);
}

test "JSX factory reference to an enum is on its declaration (#77)" {
    var r = try analyzeTsxModuleSource("/** @jsx h */ enum h {} <a/>;");
    defer r.deinit(testing.allocator);
    const sym = findSymbolByKind(&r, "h", .enum_decl) orelse return error.EnumNotFound;
    try testing.expectEqual(1, r.symbols.getRefRange(sym).len());
    const ref_id = r.ref_by_sym[r.symbols.getRefRange(sym).start];
    try testing.expectEqual(r.symbols.list.items(.decl_node)[sym.toInt()], r.references.list.items(.node_id)[ref_id.toInt()]);
}

test "import type equals gets the JSX factory reference (#77)" {
    try expectJsxReads("/** @jsx h */ import type h = require('p'); <a/>;", "h", &.{1});
}

test "no JSX, no factory reference (#77)" {
    try expectJsxReads("/** @jsx h */ /** @jsxFrag F */ import { h } from 'p'; export const A = 1;", "h", &.{0});
    try expectJsxReads("import React from 'react'; export const a = 1 < 2;", "React", &.{0});
    try expectJsxReads("/** @jsx h */ /** @jsxFrag F */ import { h, F } from 'p'; <div/>;", "F", &.{0});
}

test "unbound JSX factory adds no reference (#77)" {
    var r = try analyzeTsxModuleSource("export const A = <><div/></>;");
    defer r.deinit(testing.allocator);
    try testing.expectEqual(0, r.references.list.len - 1); // the write of `A`
}

// ── Parameter bindings do not depend on the function's syntax (#144) ────────

const Language = es_parser.token.Language;

/// A function around the parameter list `(…)`: `before ( … ) mid E after`.
/// `mid` has the same width in every form, so that offsets are comparable.
const FnForm = struct {
    before: []const u8,
    mid: []const u8 = "    { return ",
    after: []const u8 = " }",
    /// The form takes exactly one, non-rest parameter.
    single: bool = false,
    ts_only: bool = false,
    /// TypeScript return types are allowed.
    returns: bool = true,
};

const fn_decl_form: FnForm = .{ .before = "function m" };
const arrow_mid = " => { return ";
const concise_mid = " =>          ";
const fn_forms = [_]FnForm{
    .{ .before = "async function m" },
    .{ .before = "function* m" },
    .{ .before = "async function* m" },
    .{ .before = "export default function " },
    .{ .before = "z = function ", .after = " };" },
    .{ .before = "z = function m", .after = " };" },
    .{ .before = "z = function* ", .after = " };" },
    .{ .before = "z = async function ", .after = " };" },
    .{ .before = "z = async function* ", .after = " };" },
    .{ .before = "z = ", .mid = arrow_mid, .after = " };" },
    .{ .before = "z = ", .mid = concise_mid, .after = ";" },
    .{ .before = "z = async ", .mid = arrow_mid, .after = " };" },
    .{ .before = "z = async ", .mid = concise_mid, .after = ";" },
    .{ .before = "g(1, ", .mid = concise_mid, .after = ");" },
    .{ .before = "z = z ? ", .mid = concise_mid, .after = " : 0;" },
    .{ .before = "z = z ? ", .mid = arrow_mid, .after = " } : 0;" },
    .{ .before = "z = z ? 0 : ", .mid = concise_mid, .after = ";" },
    .{ .before = "z = { m", .after = " } };" },
    .{ .before = "z = { async m", .after = " } };" },
    .{ .before = "z = { *m", .after = " } };" },
    .{ .before = "z = { async *m", .after = " } };" },
    .{ .before = "z = { [k]", .after = " } };" },
    .{ .before = "z = { async [k]", .after = " } };" },
    .{ .before = "z = { set m", .after = " } };", .single = true, .returns = false },
    .{ .before = "z = { set [k]", .after = " } };", .single = true, .returns = false },
    .{ .before = "class A { m", .after = " } }" },
    .{ .before = "class A { static m", .after = " } }" },
    .{ .before = "class A { #m", .after = " } }" },
    .{ .before = "class A { async m", .after = " } }" },
    .{ .before = "class A { *m", .after = " } }" },
    .{ .before = "class A { async *m", .after = " } }" },
    .{ .before = "class A { [k]", .after = " } }" },
    .{ .before = "class A { static async *[k]", .after = " } }" },
    .{ .before = "class A { set m", .after = " } }", .single = true, .returns = false },
    .{ .before = "class A { set [k]", .after = " } }", .single = true, .returns = false },
    .{ .before = "class A { constructor", .after = " } }", .returns = false },
    .{ .before = "class A { f = ", .mid = concise_mid, .after = " }" },
    .{ .before = "z = class { m", .after = " } };" },
    .{ .before = "z = class { constructor", .after = " } };", .returns = false },
};

const ParamCase = struct {
    params: []const u8,
    /// Expression in the function body.
    body: []const u8 = "[a, b]",
    returns: []const u8 = "",
    single: bool = false,
    ts_only: bool = false,
    /// Facts of the function declaration, one per line; offsets count from `(`.
    want: ?[]const u8 = null,
};

const param_cases = [_]ParamCase{
    .{ .params = "{ a = 1 }", .body = "a", .single = true, .want =
    \\3 decl a parameter fn read
    \\24 a read fn -> 3
    \\
    },
    .{ .params = "{ a }", .body = "a", .single = true },
    .{ .params = "{ a = 1 } = {}", .body = "a" },
    .{ .params = "{ a = 1, b = a }", .single = true, .want =
    \\3 decl a parameter fn read
    \\10 decl b parameter fn read
    \\14 a read fn -> 3
    \\32 a read fn -> 3
    \\35 b read fn -> 10
    \\
    },
    .{ .params = "{ a: { b = 1 } }", .body = "b", .single = true },
    .{ .params = "{ x: { y: { a = 1 } = {} } = {} }", .body = "a", .single = true },
    .{ .params = "{ x: a = 1, y: b = a }", .single = true },
    .{ .params = "{ [k]: a = 1 }", .body = "a", .single = true },
    .{ .params = "{ [k]: { a = k } }", .body = "a", .single = true },
    .{ .params = "{ 'x': a = 1, 0: b }", .single = true },
    .{ .params = "[a]", .body = "a", .single = true },
    .{ .params = "[a = 1, , b]", .single = true },
    .{ .params = "[{ a = 1 }, [b = a]]", .single = true },
    .{ .params = "[{ a = 1 } = {}, ...[b]]", .single = true },
    .{ .params = "{ a = 1, ...b }", .single = true },
    .{ .params = "[a, ...b]", .single = true },
    .{ .params = "...a", .body = "a" },
    .{ .params = "...[a, { b = 1 }]" },
    .{ .params = "...{ a = 1 }", .body = "a" },
    .{ .params = "a, b" },
    .{ .params = "a, { b = a }" },
    .{ .params = "{ a = 1 }, b = a" },
    .{ .params = "a = b, b" },
    .{ .params = "a, b = (a = 1)", .want =
    \\1 decl a parameter fn read written
    \\4 decl b parameter fn read
    \\9 a write fn -> 1
    \\30 a read fn -> 1
    \\33 b read fn -> 4
    \\
    },
    .{ .params = "{ a = 1, b = { a } = {} }", .single = true },
    .{ .params = "{ a = 1, b = { a = 2 } = {} }", .single = true },
    // Defaults that contain functions.
    .{ .params = "a, b = () => a", .want =
    \\1 decl a parameter fn read
    \\4 decl b parameter fn read
    \\14 a read fn/arrow_function@8 -> 1
    \\30 a read fn -> 1
    \\33 b read fn -> 4
    \\
    },
    .{ .params = "a = () => b, b" },
    .{ .params = "{ a = () => b, b }", .single = true },
    .{ .params = "{ a = function (v) { return v; } }", .body = "a", .single = true },
    .{ .params = "{ a = ({ v = 1 }) => v, b = a }", .single = true },
    .{ .params = "{ x: a = function ({ v = 1 }) { return v + a; } }", .body = "a", .single = true },
    .{ .params = "{ [function (v) { return v; }]: a }", .body = "a", .single = true },
    .{ .params = "a, b = { m({ v = a }) { return v; } }" },
    .{ .params = "a, b = class { m(v = a) { let w = v; } }" },
    .{ .params = "a = k && k.v, b = k ? a : k" },
    // TypeScript.
    .{ .params = "a: number, b?: string", .ts_only = true },
    .{ .params = "a?, b?", .ts_only = true },
    .{ .params = "{ a = 1 }: { a?: number }", .body = "a", .single = true, .ts_only = true },
    .{ .params = "{ a = 1, b = a }: T", .single = true, .ts_only = true },
    .{ .params = "[a = 1, b]: T", .single = true, .ts_only = true },
    .{ .params = "...a: T[]", .body = "a", .ts_only = true },
    .{ .params = "a: number = b, b: number", .ts_only = true },
    .{ .params = "a = b, b: typeof a", .ts_only = true },
    // An annotation sees the outer binding of its own parameter's name.
    .{ .params = "a: typeof a = a", .body = "a", .ts_only = true, .want =
    \\1 decl a parameter fn read
    \\11 a type_read fn -> outer
    \\15 a read fn -> 1
    \\30 a read fn -> 1
    \\
    },
    .{ .params = "a = () => b, b: (v: T) => void", .ts_only = true },
    .{ .params = "a: T = function (v) { return v; }, b = (v: T) => v", .ts_only = true },
    .{ .params = "{ x: a = function (v) { return v; } }: T", .body = "a", .single = true, .ts_only = true },
    .{ .params = "this: T, a", .body = "a", .ts_only = true },
    .{ .params = "this: T, { a = 1 }: T", .body = "a", .ts_only = true },
    .{ .params = "{ a = 1 }", .body = "a", .returns = ": T", .ts_only = true },
    .{ .params = "a, b = () => a", .returns = ": T", .ts_only = true },
    .{ .params = "a: T, { b = a }: T", .returns = ": typeof a", .ts_only = true },
    .{ .params = "", .body = "k", .returns = ": T", .ts_only = true },
};

const param_test_prefix = "let a = 0, b = 0, k = 0, v = 0, z = 0; ";

fn writeScopePath(out: *std.Io.Writer, r: *const semantic.SemanticResult, tree: *const es_parser.ast.Ast, id: ScopeId, open: u32) !void {
    const kind = r.scopes.kind(id);
    const start = tree.nodeSpan(r.scopes.nodeId(id)).start;
    const is_fn = kind == .function or kind == .arrow_function;
    if (is_fn and start <= open) return out.writeAll("fn");
    const parent = r.scopes.parent(id);
    if (!parent.isValid()) return out.writeAll("OUTSIDE");
    try writeScopePath(out, r, tree, parent, open);
    // The function's own body block is not comparable with a concise body.
    if (kind == .block) return;
    try out.print("/{t}", .{kind});
    if (start > open) try out.print("@{d}", .{start - open});
}

/// Describe the bindings and references of one function in source order.
fn paramFacts(form: FnForm, case: ParamCase, language: Language) ![]u8 {
    const allocator = testing.allocator;
    const head = try std.mem.concat(allocator, u8, &.{ param_test_prefix, form.before });
    defer allocator.free(head);
    const source = try std.mem.concat(allocator, u8, &.{ head, "(", case.params, ")", case.returns, form.mid, case.body, form.after });
    defer allocator.free(source);
    errdefer std.debug.print("{t}: {s}\n", .{ language, source });
    const open: u32 = @intCast(head.len);
    const end: u32 = @intCast(source.len - form.after.len);

    var lr = try Lexer.tokenizeWithLanguage(allocator, source, language);
    defer lr.deinit(allocator);
    const is_module = std.mem.startsWith(u8, form.before, "export");
    var tree = try Parser.parseWithOptions(allocator, source, lr.tokens.slice(), .{
        .language = language,
        .is_module = is_module,
        .emit_events = true,
    });
    defer tree.deinit(allocator);
    for (tree.errors) |d| {
        std.debug.print("unexpected diagnostic: {s}\n", .{d.message});
        return error.UnexpectedDiagnostic;
    }
    var r = try semantic.SemanticAnalyzer.analyzeModule(allocator, &tree, is_module);
    defer r.deinit(allocator);

    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    var pos = open;
    while (pos < end) : (pos += 1) {
        var s: u32 = 0;
        while (s < r.symbols.count()) : (s += 1) {
            const id = SymbolId.fromInt(s);
            if (tree.nodeSpan(r.symbols.getDeclNode(id)).start != pos) continue;
            try out.writer.print("{d} decl {s} {t} ", .{ pos - open, r.symbols.getName(id), r.symbols.getBindingKind(id) });
            try writeScopePath(&out.writer, &r, &tree, r.symbols.getScope(id), open);
            const flags = r.symbols.getFlags(id);
            if (flags.is_read) try out.writer.writeAll(" read");
            if (flags.is_written) try out.writer.writeAll(" written");
            try out.writer.writeAll("\n");
        }
        var i: u32 = 0;
        while (i < r.references.count()) : (i += 1) {
            const id = ReferenceId.fromInt(i);
            const node = r.references.getNode(id);
            if (tree.nodeSpan(node).start != pos) continue;
            try out.writer.print("{d} {s} {t} ", .{ pos - open, tree.nodeName(node), r.references.getKind(id) });
            try writeScopePath(&out.writer, &r, &tree, r.references.getScope(id), open);
            if (r.references.isResolved(id)) {
                const decl = tree.nodeSpan(r.symbols.getDeclNode(r.references.getSymbol(id))).start;
                if (decl > open) try out.writer.print(" -> {d}\n", .{decl - open}) else try out.writer.writeAll(" -> outer\n");
            } else try out.writer.writeAll(" -> unresolved\n");
        }
    }
    return out.toOwnedSlice();
}

test "parameter bindings match those of a function declaration (#144)" {
    var failures: usize = 0;
    for ([_]Language{ .js, .jsx, .ts, .tsx }) |language| {
        const is_ts = language == .ts or language == .tsx;
        for (param_cases) |case| {
            if (case.ts_only and !is_ts) continue;
            const expected = try paramFacts(fn_decl_form, case, language);
            defer testing.allocator.free(expected);
            if (case.want) |want| try testing.expectEqualStrings(want, expected);
            for (fn_forms) |form| {
                if (form.single and (!case.single or case.returns.len != 0)) continue;
                if (!form.returns and case.returns.len != 0) continue;
                const actual = paramFacts(form, case, language) catch |err| {
                    std.debug.print("  {t}\n", .{err});
                    failures += 1;
                    continue;
                };
                defer testing.allocator.free(actual);
                if (std.mem.eql(u8, expected, actual)) continue;
                failures += 1;
                std.debug.print("{t}: {s}({s}){s}\n--- function declaration\n{s}--- this form\n{s}", .{ language, form.before, case.params, case.returns, expected, actual });
            }
        }
    }
    try testing.expectEqual(@as(usize, 0), failures);
}

test "a destructuring assignment writes a reference and declares nothing (#144)" {
    for ([_]Language{ .js, .jsx, .ts, .tsx }) |language| {
        for ([_][]const u8{
            "let a; ({ a = 1 } = x);",
            "let a; [{ a = 1 }] = x;",
            "let a; ({ x: { a = 1 } = {} } = x);",
            "let a; for ({ a = 1 } of x);",
            "let a; z(({ a = 1 } = x));",
            "let a; (v, { a = 1 } = x);",
        }) |source| {
            errdefer std.debug.print("{t}: {s}\n", .{ language, source });
            var lr = try Lexer.tokenizeWithLanguage(testing.allocator, source, language);
            defer lr.deinit(testing.allocator);
            var tree = try Parser.parseWithOptions(testing.allocator, source, lr.tokens.slice(), .{ .language = language, .emit_events = true });
            defer tree.deinit(testing.allocator);
            try testing.expectEqual(@as(usize, 0), tree.errors.len);
            var r = try semantic.SemanticAnalyzer.analyze(testing.allocator, &tree);
            defer r.deinit(testing.allocator);
            try testing.expectEqual(@as(u32, 1), r.symbols.count());
            const a = findSymbolByKind(&r, "a", .let) orelse return error.SymbolNotFound;
            try testing.expectEqual(@as(u32, 1), r.symbols.getRefRange(a).len());
            try testing.expect(r.symbols.getFlags(a).is_written);
        }
    }
}

test "a rejected arrow reading declares no parameters (#144)" {
    // The `: b => a` after the parentheses is read as a return type first.
    var r = try analyzeTsSource("let a, b, c; c ? (a) : b => a;");
    defer r.deinit(testing.allocator);
    const a = findSymbolByKind(&r, "a", .let) orelse return error.SymbolNotFound;
    try testing.expectEqual(@as(u32, 2), r.symbols.getRefRange(a).len());
    try testing.expectEqual(@as(u32, 1), countScopesOfKind(&r, .arrow_function));
    try testing.expectEqual(@as(?SymbolId, null), findSymbolByKind(&r, "a", .parameter));
    // `async<T>(a)` is a call: neither `T` nor `a` is declared.
    var call = try analyzeTsSource("async<T>(a);");
    defer call.deinit(testing.allocator);
    try testing.expectEqual(@as(u32, 0), call.symbols.count());
}

test "type parameters of generic arrows resolve like those of functions (#144)" {
    for ([_][]const u8{
        "function f<T, U extends T>(a: T, { b = a }: U): T { return b; }",
        "const f = <T, U extends T>(a: T, { b = a }: U): T => { return b; };",
        "const f = async <T, U extends T>(a: T, { b = a }: U): T => { return b; };",
    }) |source| {
        errdefer std.debug.print("{s}\n", .{source});
        var r = try analyzeTsSource(source);
        defer r.deinit(testing.allocator);
        try testing.expectEqual(@as(u32, 0), r.references.unresolvedCount());
        const t = findSymbolByKind(&r, "T", .type_param) orelse return error.SymbolNotFound;
        try testing.expectEqual(@as(u32, 3), r.symbols.getRefRange(t).len());
        try testing.expect(findSymbolByKind(&r, "b", .parameter) != null);
    }
}

/// Parser errors plus redeclaration diagnostics.
fn earlyErrorCount(source: []const u8) !usize {
    var lr = try Lexer.tokenizeWithLanguage(testing.allocator, source, .js);
    defer lr.deinit(testing.allocator);
    var tree = try Parser.parseWithOptions(testing.allocator, source, lr.tokens.slice(), .{ .emit_events = true });
    defer tree.deinit(testing.allocator);
    return tree.errors.len + try redeclareDiagCount(source, false);
}

test "parameter early errors apply to every function form (#144)" {
    for ([_]FnForm{fn_decl_form} ++ fn_forms) |form| {
        if (std.mem.startsWith(u8, form.before, "export")) continue; // module only
        const concise = std.mem.eql(u8, form.mid, concise_mid);
        for ([_]struct { params: []const u8, body: []const u8, valid: bool, single: bool = false }{
            .{ .params = "{ a = 1, x: a }", .body = "", .valid = false, .single = true },
            .{ .params = "{ a = 1 }, a", .body = "", .valid = false },
            .{ .params = "[a, { a = 1 }]", .body = "", .valid = false, .single = true },
            .{ .params = "{ a = 1 }, ...a", .body = "", .valid = false },
            .{ .params = "{ a = 1 }, { x: [b] }", .body = "", .valid = true },
            .{ .params = "{ a = 1 }", .body = "let a;", .valid = false, .single = true },
            .{ .params = "{ a = 1 }", .body = "const a = 1;", .valid = false, .single = true },
            .{ .params = "{ a = 1 }", .body = "class a {}", .valid = false, .single = true },
            .{ .params = "{ x: { a = 1 } }", .body = "let a;", .valid = false, .single = true },
            .{ .params = "{ a = 1 }", .body = "var a;", .valid = true, .single = true },
            .{ .params = "{ a = 1 }", .body = "{ let a; }", .valid = true, .single = true },
            .{ .params = "{ a = 1 }", .body = "let b;", .valid = true, .single = true },
        }) |case| {
            if (form.single and !case.single) continue;
            if (concise and case.body.len != 0) continue;
            const body = if (concise) "0" else case.body;
            const mid = if (concise) form.mid else if (std.mem.eql(u8, form.mid, arrow_mid)) " => { " else " { ";
            const source = try std.mem.concat(testing.allocator, u8, &.{ form.before, "(", case.params, ")", mid, body, form.after });
            defer testing.allocator.free(source);
            errdefer std.debug.print("{s}\n", .{source});
            try testing.expectEqual(case.valid, try earlyErrorCount(source) == 0);
        }
    }
}

test "a computed class method is a function of its own (#144)" {
    const source = "function f() { class A { [k](a) { var x; return; } } g(); }";
    var lr = try Lexer.tokenizeWithLanguage(testing.allocator, source, .js);
    defer lr.deinit(testing.allocator);
    var tree = try Parser.parseWithOptions(testing.allocator, source, lr.tokens.slice(), .{ .emit_events = true });
    defer tree.deinit(testing.allocator);
    var r = try semantic.SemanticAnalyzer.analyze(testing.allocator, &tree);
    defer r.deinit(testing.allocator);
    const a = findSymbolByKind(&r, "a", .parameter) orelse return error.SymbolNotFound;
    const x = findSymbolByKind(&r, "x", .@"var") orelse return error.SymbolNotFound;
    try testing.expectEqual(r.symbols.getScope(a), r.symbols.getScope(x));
    try testing.expectEqual(es_parser.scope.ScopeKind.class, r.scopes.kind(r.scopes.parent(r.symbols.getScope(a))));
    // The method's `return` does not end `f`.
    for (0..r.references.count()) |i| {
        const node = r.references.getNode(ReferenceId.fromInt(@intCast(i)));
        if (std.mem.eql(u8, tree.nodeName(node), "g")) return testing.expect(r.node_reachable[node.toInt()] != 0);
    }
    return error.ReferenceNotFound;
}

// ── Rejected readings leave no scope events behind (#144, #147) ─────────────

/// A TypeScript source with its tree and semantic result.
const Analyzed = struct {
    /// The tree borrows its tokens.
    lexed: Lexer.TokenizeResult,
    tree: es_parser.ast.Ast,
    r: semantic.SemanticResult,

    fn init(source: []const u8, language: Language) !Analyzed {
        const allocator = testing.allocator;
        var lr = try Lexer.tokenizeWithLanguage(allocator, source, language);
        errdefer lr.deinit(allocator);
        var tree = try Parser.parseWithOptions(allocator, source, lr.tokens.slice(), .{ .language = language, .emit_events = true });
        errdefer tree.deinit(allocator);
        return .{ .r = try semantic.SemanticAnalyzer.analyze(allocator, &tree), .tree = tree, .lexed = lr };
    }

    fn deinit(self: *Analyzed) void {
        self.r.deinit(testing.allocator);
        self.tree.deinit(testing.allocator);
        self.lexed.deinit(testing.allocator);
    }

    /// Scopes still open at the end of the file.
    fn openScopes(self: *const Analyzed) i64 {
        var depth: i64 = 0;
        for (self.tree.scope_events) |ev| switch (ev.kind) {
            .scope_open => depth += 1,
            .scope_close => depth -= 1,
            else => {},
        };
        return depth;
    }

    fn countTag(self: *const Analyzed, tag: es_parser.ast.Node.Tag) usize {
        return std.mem.count(es_parser.ast.Node.Tag, self.tree.nodes.items(.tag), &.{tag});
    }

    /// Read the name and span behind every symbol, reference and scope.
    fn readAll(self: *const Analyzed) !void {
        for (0..self.r.symbols.count()) |i| {
            const node = self.r.symbols.getDeclNode(SymbolId.fromInt(@intCast(i)));
            try testing.expect(node.toInt() < self.tree.nodes.len);
            std.mem.doNotOptimizeAway(self.tree.nodeName(node).len + self.tree.nodeSpan(node).end);
        }
        for (0..self.r.references.count()) |i| {
            const node = self.r.references.getNode(ReferenceId.fromInt(@intCast(i)));
            try testing.expect(node.toInt() < self.tree.nodes.len);
            std.mem.doNotOptimizeAway(self.tree.nodeName(node).len + self.tree.nodeSpan(node).end);
        }
        for (0..self.r.scopes.len()) |i| {
            std.mem.doNotOptimizeAway(self.tree.nodeSpan(self.r.scopes.nodeId(ScopeId.fromInt(@intCast(i)))).end);
        }
    }
};

test "a rejected type argument reading leaves no scope or declaration (#144)" {
    // `n < (b, c)` starts like the type arguments `n<(b, c) => T>`.
    var failures: usize = 0;
    for ([_][]const u8{ "(b, c)", "(b ? 1 : 2)", "(b = 1)" }) |operand| {
        for ([_][2][]const u8{
            .{ "const f = (a = n < ", ") => a;" },
            .{ "const f = async (a = n < ", ") => a;" },
            .{ "const f = ({ a = n < ", " }) => a;" },
            .{ "function f(a = n < ", ") { return a; }" },
            .{ "const f = function (a = n < ", ") { return a; };" },
            .{ "class A { m(a = n < ", ") { return a; } }" },
            .{ "const f = (a) => a; n < ", ";" },
            .{ "if (n < ", ") { let a; }" },
            .{ "for (let a = 0; n < ", "; a++) { a; }" },
            .{ "while (n < ", ") { let a; }" },
        }) |form| {
            const source = try std.mem.concat(testing.allocator, u8, &.{ "let n = 1; ", form[0], operand, form[1], " a;" });
            defer testing.allocator.free(source);
            var t = try Analyzed.init(source, .ts);
            defer t.deinit();
            try testing.expectEqual(@as(usize, 0), t.tree.errors.len);
            // The last `a` is outside the function or block that declares `a`.
            var last: ReferenceId = undefined;
            var last_start: u32 = 0;
            for (0..t.r.references.count()) |i| {
                const id = ReferenceId.fromInt(@intCast(i));
                const start = t.tree.nodeSpan(t.r.references.getNode(id)).start;
                if (start > last_start) {
                    last = id;
                    last_start = start;
                }
            }
            try testing.expectEqual(source.len - 2, last_start);
            if (t.openScopes() == 0 and findSymbol(&t.r, "b") == null and findSymbol(&t.r, "c") == null and
                t.r.references.getScope(last).toInt() == 0 and !t.r.references.isResolved(last)) continue;
            failures += 1;
            std.debug.print("{d} open scopes: {s}\n", .{ t.openScopes(), source });
        }
    }
    try testing.expectEqual(@as(usize, 0), failures);
}

test "an async call keeps the type parameters declared in its arguments (#144)" {
    for ([_][]const u8{
        "async<number>(d as { m<T>(c: T): T });",
        "async<number>(d as { <T>(c: T): T });",
        "async<number>(d as { new <T>(c: T): T });",
        "async<number>(d as <T>(c: T) => T);",
        "async<number, string>(d as (e: <T>(c: T) => T) => void);",
        "async<number>(0, d as { m<T>(c: T): T });",
    }) |source| {
        errdefer std.debug.print("{s}\n", .{source});
        var t = try Analyzed.init(source, .ts);
        defer t.deinit();
        try testing.expectEqual(@as(usize, 0), t.tree.errors.len);
        const type_param = findSymbolByKind(&t.r, "T", .type_param) orelse return error.SymbolNotFound;
        try testing.expectEqual(@as(u32, 2), t.r.symbols.getRefRange(type_param).len());
        try testing.expectEqual(@as(?SymbolId, null), findSymbol(&t.r, "number"));
        try testing.expectEqual(@as(?SymbolId, null), findSymbol(&t.r, "string"));
        try testing.expectEqual(@as(i64, 0), t.openScopes());
    }
}

test "`<<` that is not a generic function type stays a shift (#147)" {
    for ([_][]const u8{ "f<<T>(a); let q = 1; q;", "async<<T>(a); let q = 1; q;" }) |source| {
        errdefer std.debug.print("{s}\n", .{source});
        var t = try Analyzed.init(source, .ts);
        defer t.deinit();
        try testing.expectEqual(@as(usize, 0), t.tree.errors.len);
        try testing.expectEqual(@as(usize, 0), t.countTag(.ts_instantiation_expr));
        // `(f << T) > (a)`
        const compare: u32 = @intCast(std.mem.indexOfScalar(es_parser.ast.Node.Tag, t.tree.nodes.items(.tag), .greater_than) orelse return error.NodeNotFound);
        const operands = t.tree.nodeData(.fromInt(compare));
        try testing.expectEqual(es_parser.ast.Node.Tag.shift_left, t.tree.nodeTag(operands.lhs));
        try testing.expectEqual(es_parser.ast.Node.Tag.grouping_expr, t.tree.nodeTag(operands.rhs));
        try testing.expectEqual(@as(u32, 1), t.r.scopes.len());
        try testing.expectEqual(@as(u32, 1), t.r.symbols.count());
        try testing.expectEqual(@as(i64, 0), t.openScopes());
    }
    var call = try Analyzed.init("f<<T>(a: T) => T>(b); let q = 1;", .ts);
    defer call.deinit();
    try testing.expectEqual(@as(usize, 0), call.tree.errors.len);
    try testing.expectEqual(@as(usize, 1), call.countTag(.ts_instantiation_expr));
    try testing.expectEqual(@as(usize, 1), call.countTag(.call_expr));
    try testing.expectEqual(@as(usize, 0), call.countTag(.shift_left));
    try expectSymbol(&call.r, "q", .let, .global);
    try testing.expectEqual(@as(i64, 0), call.openScopes());
}

test "rejected type readings elsewhere leave no scope or declaration (#144)" {
    for ([_]struct { source: []const u8, language: Language = .ts }{
        .{ .source = "let a = <Foo<(b: c) => d ; e />; let q;", .language = .tsx }, // JSX type arguments
        .{ .source = "class A { @g<(b, c)>() m() {} } let q;" }, // decorator type arguments
        .{ .source = "let x: ?(b: c, ; let q;" }, // JSDoc `?Type`
    }) |case| {
        errdefer std.debug.print("{s}\n", .{case.source});
        var t = try Analyzed.init(case.source, case.language);
        defer t.deinit();
        try testing.expect(t.tree.errors.len != 0);
        try testing.expectEqual(@as(i64, 0), t.openScopes());
        try testing.expectEqual(@as(u32, 0), countScopesOfKind(&t.r, .function));
        try testing.expectEqual(@as(?SymbolId, null), findSymbolByKind(&t.r, "b", .parameter));
        try expectSymbol(&t.r, "q", .let, .global);
        try t.readAll();
    }
}

test "declarations of a tree with syntax errors can be read (#144)" {
    for ([_][]const u8{
        "let n = 1; const f = (a = n < (b, c)) => a; a;",
        "async<number>(d as { <T>(c: T): T; new <U>(c: U): U }, e as <V>(x: <W>(y: W) => V) => V);",
        "class A { @g<(b: number, c) => void>() m(a) {} }",
        "let a = <Foo<(b: c) => d> x={(e) => e} />;",
        "let x: ?(a: B) => C;",
        "f<<T>(a); async<<T>(a);",
    }) |source| {
        var lr = try Lexer.tokenizeWithLanguage(testing.allocator, source, .ts);
        defer lr.deinit(testing.allocator);
        const starts = lr.tokens.items(.start);
        const lens = lr.tokens.items(.len);
        for (starts, lens) |start, len| {
            // Cut the source at each token, or replace the token.
            for ([_]?[]const u8{ null, "", "<", "{", "(", "=>" }) |replacement| {
                const tail = if (replacement == null) "" else source[start + len ..];
                const broken = try std.mem.concat(testing.allocator, u8, &.{ source[0..start], " ", replacement orelse "", " ", tail });
                defer testing.allocator.free(broken);
                for ([_]Language{ .ts, .tsx }) |language| {
                    errdefer std.debug.print("{t}: {s}\n", .{ language, broken });
                    var t = try Analyzed.init(broken, language);
                    defer t.deinit();
                    try t.readAll();
                }
            }
        }
    }
}

/// Every recorded parent link of `tree` must join a live annotation to its pattern.
fn expectParentLinks(tree: *const es_parser.ast.Ast) !void {
    const links = tree.parent_fixups;
    const tags = tree.nodes.items(.tag);
    var i: usize = 0;
    while (i < links.len) : (i += 2) {
        try testing.expect(links[i] < tags.len and links[i + 1] < tags.len);
        if (tags[links[i + 1]] == .import_decl) continue; // `import a = require("b")`
        try testing.expectEqual(es_parser.ast.Node.Tag.ts_type_annotation, tags[links[i]]);
        try testing.expect(tags[links[i + 1]] == .object_pattern or tags[links[i + 1]] == .array_pattern);
    }
}

test "every node has the same parent as in a parse that does not go back (#151)" {
    // Each pair has the same nodes; only the first source is read twice.
    for ([_]struct { source: []const u8, direct: []const u8, language: Language = .ts }{
        // `<(b = …)` as type arguments
        .{ .source = "ok = n < (b = ({ c }: T) => q);", .direct = "ok = n > (b = ({ c }: T) => q);" },
        .{ .source = "ok = n < (b = ([c]: T) => q);", .direct = "ok = n > (b = ([c]: T) => q);" },
        .{ .source = "ok = n < (b = ({ c }: T, [d]: U) => ({ e }: V) => q);", .direct = "ok = n > (b = ({ c }: T, [d]: U) => ({ e }: V) => q);" },
        .{ .source = "for (; n < (b = ({ c }: T) => q); ) ({ d }: U) => q;", .direct = "for (; n > (b = ({ c }: T) => q); ) ({ d }: U) => q;" },
        // A link before the rejected reading stays.
        .{ .source = "({ a }: S) => n < (b = ({ c }: T) => q);", .direct = "({ a }: S) => n > (b = ({ c }: T) => q);" },
        .{ .source = "f = ({ a }: S, n = m < (b = ({ c }: T) => q)) => a;", .direct = "f = ({ a }: S, n = m > (b = ({ c }: T) => q)) => a;" },
        // `(a): b => …` as an arrow with a return type
        .{ .source = "ok ? (a) : b => ({ c }: T) => q;", .direct = "ok ? [a] : b => ({ c }: T) => q;" },
        .{ .source = "ok ? (a) : ({ b }: T) => ({ c }: U) => q;", .direct = "ok ? [a] : ({ b }: T) => ({ c }: U) => q;" },
        .{ .source = "ok = n < (b = ({ c }: T) => q);", .direct = "ok = n > (b = ({ c }: T) => q);", .language = .tsx },
    }) |case| {
        errdefer std.debug.print("{s}\n", .{case.source});
        var t = try Analyzed.init(case.source, case.language);
        defer t.deinit();
        var direct = try Analyzed.init(case.direct, case.language);
        defer direct.deinit();
        try testing.expectEqual(@as(usize, 0), t.tree.errors.len);
        try testing.expectEqual(@as(usize, 0), direct.tree.errors.len);
        try testing.expectEqualSlices(u32, direct.tree.nodes.items(.main_token), t.tree.nodes.items(.main_token));
        const parents = try es_parser.parent_builder.buildParentsOnly(&t.tree, testing.allocator);
        defer testing.allocator.free(parents);
        const expected = try es_parser.parent_builder.buildParentsOnly(&direct.tree, testing.allocator);
        defer testing.allocator.free(expected);
        try testing.expectEqualSlices(u32, expected, parents);
        try testing.expectEqualSlices(u32, direct.tree.parent_fixups, t.tree.parent_fixups);
        try expectParentLinks(&t.tree);
    }
}

test "every place that goes back drops the parent links of its nodes (#151)" {
    // The rejected reading has the arrow `({ c }: X) => q` in a parameter
    // default, which records a parent link.
    for ([_]struct { source: []const u8, language: Language = .ts }{
        .{ .source = "x = async<T = (b = ({ c }: X) => q) => V>; [a, b, c, d, e];" }, // async arrow
        .{ .source = "x = (a): ((b = ({ c }: X) => q) => V) ; [a, b, c, d, e];" }, // return type
        .{ .source = "x = ok ? (a) : (b = ({ c }: X) => q) => V; [a, b, c, d, e];" }, // arrow in `?:`
        .{ .source = "x = <T extends (b = ({ c }: X) => q) => V>a; [a, b, c, d, e];" }, // constraint
        .{ .source = "x = <T = (b = ({ c }: X) => q) => V>a; [a, b, c, d, e];" }, // generic arrow
        .{ .source = "n < ((b = ({ c }: X) => q) => V) - 1; [a, b, c, d, e];" }, // type arguments, no `>`
        .{ .source = "n < ((b = ({ c }: X) => q) => V)> 1; [a, b, c, d, e];" }, // type arguments, then an operand
        .{ .source = "x = <Foo<((b = ({ c }: X) => q) => V) ; e />; [a, b, c, d, e];", .language = .tsx }, // JSX
        .{ .source = "class A { @g<((b = ({ c }: X) => q) => V) ; >() m() {} } [a, b, c, d, e];" }, // decorator
        .{ .source = "let x: ?((b = ({ c }: X) => q) => V, ; [a, b, c, d, e];" }, // JSDoc `?Type`
    }) |case| {
        errdefer std.debug.print("{s}\n", .{case.source});
        var t = try Analyzed.init(case.source, case.language);
        defer t.deinit();
        try expectParentLinks(&t.tree);
        try t.readAll();
    }
}

test "a rejected type parameter list does not make later ones declare names (#151)" {
    // Object methods parse type parameters without opting into declarations.
    const suffix = " const obj = { m<T>(v: T) {} }; let y: T; type T = 1;";
    for ([_]struct { head: []const u8, valid: bool = false }{
        .{ .head = "q0 < { p: 1 < m };", .valid = true }, // call signature
        .{ .head = "q0 < { m < 1 };" }, // method signature
        .{ .head = "let x: { m<m 1>(): void };" },
        .{ .head = "let x: { <m 1>(): void };" },
        .{ .head = "let x: { new <m 1>(): void };" },
        .{ .head = "interface I<m 1> {}" },
        .{ .head = "type A<m 1> = 0;" },
        .{ .head = "function f<m 1>() {}" },
        .{ .head = "x = function <m 1>() {};" },
        .{ .head = "x = async function <m 1>() {};" },
    }) |case| {
        const source = try std.mem.concat(testing.allocator, u8, &.{ case.head, suffix });
        defer testing.allocator.free(source);
        errdefer std.debug.print("{s}\n", .{source});
        var t = try Analyzed.init(source, .ts);
        defer t.deinit();
        try testing.expectEqual(case.valid, t.tree.errors.len == 0);
        try testing.expectEqual(@as(?SymbolId, null), findSymbolByKind(&t.r, "T", .type_param));
        const alias = findSymbolByKind(&t.r, "T", .type_decl) orelse return error.SymbolNotFound;
        // `y: T` is the last reference to `T`.
        const at: u32 = @intCast(std.mem.indexOf(u8, source, "y: T").? + 3);
        for (0..t.r.references.count()) |i| {
            const id = ReferenceId.fromInt(@intCast(i));
            if (t.tree.nodeSpan(t.r.references.getNode(id)).start != at) continue;
            try testing.expectEqual(alias, t.r.references.getSymbol(id));
            break;
        } else return error.ReferenceNotFound;
    }
}

// ── Names spelled with escapes (#76) ────────────────────

fn redeclareCount(source: []const u8, is_module: bool) !usize {
    var lr = try Lexer.tokenizeWithOptions(testing.allocator, source, .js, is_module);
    defer lr.deinit(testing.allocator);
    var tree = try Parser.parseWithOptions(testing.allocator, source, lr.tokens.slice(), .{ .is_module = is_module, .emit_events = true });
    defer tree.deinit(testing.allocator);
    var result = try semantic.SemanticAnalyzer.analyzeWithOptions(testing.allocator, &tree, .{
        .diagnose_redeclare = true,
        .is_module = is_module,
    });
    defer result.deinit(testing.allocator);
    return result.diagnostics.len;
}

test "issue #76 escaped names redeclare bindings" {
    for ([_][]const u8{
        \\let a; let \u0061;
        ,
        \\function a() {} let \u0061;
        ,
        \\{ let a; var \u0061; }
        ,
        \\try {} catch (a) { let \u0061; }
        ,
        \\try {} catch ([a, \u0061]) {}
        ,
        \\function f(a) { let \u0061; }
        ,
        \\const { a, b: \u0061 } = 1;
        ,
        \\class a {} class \u0061 {}
        ,
        \\var \u{61}; let a;
        ,
        \\let éa; let é\u0061;
    }) |source| {
        errdefer std.debug.print("{s}\n", .{source});
        try testing.expect(try redeclareCount(source, false) > 0);
    }
    try testing.expect(try redeclareCount(
        \\import { a } from "x"; import { \u0061 } from "y";
    , true) > 0);
    try testing.expectEqual(0, try redeclareCount(
        \\var a; var \u0061; let ab; let a\u0063;
    , false));
}

test "issue #76 escaped declarations and references resolve to one name" {
    // The helpers free the tree before returning, so this also checks that the
    // symbol table owns the names it had to decode.
    for ([_][]const u8{
        \\let a = 1; \u0061;
        ,
        \\let \u0061 = 1; a;
        ,
        \\\u{61}; var \u0061 = 1;
    }) |source| {
        errdefer std.debug.print("{s}\n", .{source});
        var r = try analyzeSource(source);
        defer r.deinit(testing.allocator);
        const id = findSymbol(&r, "a") orelse return error.SymbolNotFound;
        var reads: usize = 0;
        for (0..r.references.count()) |i| {
            const ref = ReferenceId.fromInt(@intCast(i));
            if (r.references.getSymbol(ref) == id and r.references.getKind(ref) == .read) reads += 1;
        }
        try testing.expectEqual(1, reads);
    }
}

// ── Value and type namespaces (#150) ───────────────────────────────────────

/// How many references each of the two same-named bindings receives.
const SpaceCase = struct {
    src: []const u8,
    name: []const u8 = "T",
    first: BindingKind,
    first_refs: u32,
    second: BindingKind,
    second_refs: u32,
};

fn expectSpaceCases(cases: []const SpaceCase) !void {
    for (cases) |c| {
        errdefer std.debug.print("case: {s}\n", .{c.src});
        var r = try analyzeTsModuleSource(c.src);
        defer r.deinit(testing.allocator);
        const first = findSymbolByKind(&r, c.name, c.first) orelse return error.SymbolNotFound;
        const second = findSymbolByKind(&r, c.name, c.second) orelse return error.SymbolNotFound;
        try testing.expectEqual(c.first_refs, r.symbols.getRefRange(first).len());
        try testing.expectEqual(c.second_refs, r.symbols.getRefRange(second).len());
    }
}

test "type references skip value-only bindings (#150)" {
    try expectSpaceCases(&.{
        .{ .src = "type T = 1; function f(T: T) {}", .first = .type_decl, .first_refs = 1, .second = .parameter, .second_refs = 0 },
        .{ .src = "interface T {} const g = (T: T[]) => {};", .first = .interface_decl, .first_refs = 1, .second = .parameter, .second_refs = 0 },
        .{ .src = "type T = 1; { declare const T: any; let a: T; }", .first = .type_decl, .first_refs = 1, .second = .@"const", .second_refs = 0 },
        .{ .src = "type T = 1; function f() { let a: T; var T; }", .first = .type_decl, .first_refs = 1, .second = .@"var", .second_refs = 0 },
        .{ .src = "type T = 1; function f() { let T; return null as any as T; }", .first = .type_decl, .first_refs = 1, .second = .let, .second_refs = 0 },
        .{ .src = "type T = 1; const x = function T() { let a: T; };", .first = .type_decl, .first_refs = 1, .second = .fn_expr_name, .second_refs = 0 },
        .{ .src = "type T = 1; try {} catch (T) { let a: T; }", .first = .type_decl, .first_refs = 1, .second = .catch_param, .second_refs = 0 },
        .{ .src = "function T() {} function f<T>(x: T) {}", .first = .type_param, .first_refs = 1, .second = .function_decl, .second_refs = 0 },
        // The type is declared after the reference.
        .{ .src = "function f(T: T) {} interface T {}", .first = .interface_decl, .first_refs = 1, .second = .parameter, .second_refs = 0 },
        .{ .src = "declare const T: any; function f() { { let a: T; type T = 1; } }", .first = .type_decl, .first_refs = 1, .second = .@"const", .second_refs = 0 },
        // Declarations of one name in one scope.
        .{ .src = "type T = 1; declare const T: any; let a: T;", .first = .type_decl, .first_refs = 1, .second = .@"const", .second_refs = 0 },
        .{ .src = "let a: T; declare const T: any; type T = 1;", .first = .type_decl, .first_refs = 1, .second = .@"const", .second_refs = 0 },
        // `implements`, `extends` and qualified names are type references too.
        .{ .src = "interface T {} function f(T: any) { class C implements T {} }", .first = .interface_decl, .first_refs = 1, .second = .parameter, .second_refs = 0 },
        .{ .src = "interface T {} function f(T: any) { interface J extends T {} }", .first = .interface_decl, .first_refs = 1, .second = .parameter, .second_refs = 0 },
        .{ .src = "namespace T { export type A = 1; } function f(T: T.A) {}", .first = .namespace_decl, .first_refs = 1, .second = .parameter, .second_refs = 0 },
    });
}

test "value references skip type-only bindings (#150)" {
    try expectSpaceCases(&.{
        .{ .src = "declare const T: any; type T = 1; T;", .first = .@"const", .first_refs = 1, .second = .type_decl, .second_refs = 0 },
        .{ .src = "declare const T: any; { interface T {} T; }", .first = .@"const", .first_refs = 1, .second = .interface_decl, .second_refs = 0 },
        .{ .src = "declare const T: any; function f<T>() { T; }", .first = .@"const", .first_refs = 1, .second = .type_param, .second_refs = 0 },
        .{ .src = "let T; { type T = 1; T = 2; }", .first = .let, .first_refs = 1, .second = .type_decl, .second_refs = 0 },
        .{ .src = "function f() { T(); type T = 1; } function T() {}", .first = .function_decl, .first_refs = 1, .second = .type_decl, .second_refs = 0 },
    });
}

test "typeof type queries resolve to values (#150)" {
    try expectSpaceCases(&.{
        .{ .src = "declare const T: any; type T = typeof T;", .first = .@"const", .first_refs = 1, .second = .type_decl, .second_refs = 0 },
        .{ .src = "declare const T: any; { interface T {} let x: typeof T.a; }", .first = .@"const", .first_refs = 1, .second = .interface_decl, .second_refs = 0 },
        .{ .src = "type T = 1; function f(T: number): typeof T { return 0; }", .first = .parameter, .first_refs = 1, .second = .type_decl, .second_refs = 0 },
        .{ .src = "let x: typeof T; declare const T: any; type T = 1;", .first = .@"const", .first_refs = 1, .second = .type_decl, .second_refs = 0 },
        // The type arguments of a query are types.
        .{ .src = "declare function g<U>(): U; type T = 1; function f(T: any) { let x: typeof g<T>; }", .first = .type_decl, .first_refs = 1, .second = .parameter, .second_refs = 0 },
    });
}

test "typeof resolves a value named like a keyword type (#150)" {
    var r = try analyzeTsSource("const object = {}; let a: typeof object; let b: object;");
    defer r.deinit(testing.allocator);
    const sym = findSymbolByKind(&r, "object", .@"const") orelse return error.SymbolNotFound;
    // The declarator's write and the query, but not the `object` keyword type.
    try testing.expectEqual(@as(u32, 2), r.symbols.getRefRange(sym).len());
}

test "export references may name a type or a value (#150)" {
    const exports = [_][]const u8{
        "export { T };", "export default T;", "export = T;", "export type { T };", "export { type T };",
    };
    const bindings = [_]struct { src: []const u8, kind: BindingKind }{
        .{ .src = "type T = 1;", .kind = .type_decl },
        .{ .src = "interface T {}", .kind = .interface_decl },
        .{ .src = "const T = 0;", .kind = .@"const" },
    };
    for (bindings) |b| for (exports) |e| for ([_]bool{ false, true }) |forward| {
        var buf: [64]u8 = undefined;
        const src = try std.fmt.bufPrint(&buf, "{s} {s}", .{ if (forward) e else b.src, if (forward) b.src else e });
        errdefer std.debug.print("case: {s}\n", .{src});
        var r = try analyzeTsModuleSource(src);
        defer r.deinit(testing.allocator);
        const sym = findSymbolByKind(&r, "T", b.kind) orelse return error.SymbolNotFound;
        const writes: u32 = if (b.kind == .@"const") 1 else 0;
        try testing.expectEqual(writes + 1, r.symbols.getRefRange(sym).len());
    };
    // `export type` takes the type when the name is both.
    try expectSpaceCases(&.{
        .{ .src = "type T = 1; const T = 0; export type { T };", .first = .type_decl, .first_refs = 1, .second = .@"const", .second_refs = 1 },
    });
}

test "declarations that are both a type and a value take either reference (#150)" {
    const sources = [_]struct { src: []const u8, kind: BindingKind }{
        .{ .src = "class T {}", .kind = .class_decl },
        .{ .src = "enum T {}", .kind = .enum_decl },
        .{ .src = "namespace T { export const a = 1; }", .kind = .namespace_decl },
        .{ .src = "import { T } from 'm';", .kind = .import_binding },
        .{ .src = "import type { T } from 'm';", .kind = .type_import_binding },
        .{ .src = "import T = require('m');", .kind = .import_binding },
    };
    for (sources) |s| {
        var buf: [96]u8 = undefined;
        const src = try std.fmt.bufPrint(&buf, "{s} let a: T; T;", .{s.src});
        errdefer std.debug.print("case: {s}\n", .{src});
        var r = try analyzeTsModuleSource(src);
        defer r.deinit(testing.allocator);
        const sym = findSymbolByKind(&r, "T", s.kind) orelse return error.SymbolNotFound;
        try testing.expectEqual(@as(u32, 2), r.symbols.getRefRange(sym).len());
    }
}

test "pre-declared globals take type and value references (#150)" {
    const allocator = testing.allocator;
    const source = "function f(Promise: any): Promise<void> {}";
    var _lr = try Lexer.tokenizeWithLanguage(allocator, source, .ts);
    defer _lr.deinit(allocator);
    var tokens = _lr.tokens;
    var tree = try Parser.parseWithOptions(allocator, source, tokens.slice(), .{ .language = .ts, .emit_events = true });
    defer tree.deinit(allocator);
    var r = try semantic.SemanticAnalyzer.analyzeWithGlobals(allocator, &tree, "Promise");
    defer r.deinit(allocator);
    const global = findSymbolByKind(&r, "Promise", .implicit_global) orelse return error.SymbolNotFound;
    const param = findSymbolByKind(&r, "Promise", .parameter) orelse return error.SymbolNotFound;
    try testing.expectEqual(@as(u32, 1), r.symbols.getRefRange(global).len());
    try testing.expectEqual(@as(u32, 0), r.symbols.getRefRange(param).len());
}

test "a class expression reads its superclass as a value (#150)" {
    const sources = [_][]const u8{
        "const T = class extends Base {};",
        "const T = class extends Base<number> {};",
        "const T = class extends Base<number> implements I {};",
        "const T = class extends Base.Inner {};",
        "const T = class extends Base() {};",
        "const T = class extends Base[0] {};",
        "const T = class extends Base[\"a\"] {};",
        "const T = class extends [Base][0] {};",
        "const T = class extends Base.a[\"b\"] {};",
    };
    for (sources) |source| {
        var buf: [96]u8 = undefined;
        const src = try std.fmt.bufPrint(&buf, "declare const Base: any; type Base = 1; {s}", .{source});
        errdefer std.debug.print("case: {s}\n", .{src});
        var r = try analyzeTsSource(src);
        defer r.deinit(testing.allocator);
        const value = findSymbolByKind(&r, "Base", .@"const") orelse return error.SymbolNotFound;
        const range = r.symbols.getRefRange(value);
        try testing.expectEqual(@as(u32, 1), range.len());
        try testing.expectEqual(ReferenceKind.read, r.references.getKind(r.ref_by_sym[range.start]));
    }
}

test "a forward export takes the first of two declarations in a scope (#150)" {
    try expectSpaceCases(&.{
        .{ .src = "export = T; declare function T(): void; declare namespace T {}", .first = .function_decl, .first_refs = 1, .second = .namespace_decl, .second_refs = 0 },
        .{ .src = "declare function T(): void; declare namespace T {} export = T;", .first = .function_decl, .first_refs = 0, .second = .namespace_decl, .second_refs = 1 },
    });
}

// ── Late declarations, `infer`, type predicates (#168) ─────────────────────

/// Checks that the first use of `name`, not counting a declaration's own write,
/// resolves to the declaration that starts at the last occurrence of `decl`.
fn expectFirstUseTo(src: []const u8, name: []const u8, decl: []const u8) !void {
    errdefer std.debug.print("case: {s}\n", .{src});
    var r = try analyzeTsModuleSource(src);
    defer r.deinit(testing.allocator);
    const want = std.mem.lastIndexOf(u8, src, decl).? + std.mem.indexOf(u8, decl, name).?;

    var lr = try Lexer.tokenizeWithLanguage(testing.allocator, src, .ts);
    defer lr.deinit(testing.allocator);
    var tree = try Parser.parseWithOptions(testing.allocator, src, lr.tokens.slice(), .{ .language = .ts, .is_module = true, .emit_events = true });
    defer tree.deinit(testing.allocator);

    var first: ?SymbolId = null;
    var first_at: usize = src.len;
    uses: for (0..r.references.count()) |i| {
        const ref = ReferenceId.fromInt(@intCast(i));
        const found = tree.nodeName(r.references.getNode(ref));
        if (!std.mem.eql(u8, found, name)) continue;
        for (0..r.symbols.count()) |d| {
            const declared = tree.nodeName(r.symbols.getDeclNode(SymbolId.fromInt(@intCast(d))));
            if (declared.ptr == found.ptr) continue :uses;
        }
        const at = @intFromPtr(found.ptr) - @intFromPtr(src.ptr);
        if (at < first_at) {
            first_at = at;
            first = r.references.getSymbol(ref);
        }
    }
    const symbol = first orelse return error.ReferenceNotFound;
    try testing.expect(symbol != .none);
    const declared = tree.nodeName(r.symbols.getDeclNode(symbol));
    try testing.expectEqual(want, @intFromPtr(declared.ptr) - @intFromPtr(src.ptr));
}

test "a reference finds an inner declaration that follows it (#168)" {
    const cases = [_]struct { []const u8, []const u8, []const u8 }{
        .{ "type T = 1; { let a: T; type T = 2; }", "T", "type T" },
        .{ "type T = 1; function f() { let a: T; interface T {} }", "T", "interface T" },
        .{ "class T {} { let a: T; type T = 1; }", "T", "type T" },
        .{ "const a = 1; function f() { a; let a = 2; }", "a", "let a" },
        .{ "const a = 1; function f() { return () => a; const a = 2; }", "a", "const a" },
        .{ "function h() {} function g() { h(); function h() {} }", "h", "function h" },
        .{ "let a; { a = 1; let a; }", "a", "let a" },
        .{ "let y = 1; function f() { if (y) { y; } var y; }", "y", "var y" },
        // The outer scope declares the name later too.
        .{ "{ { a; } let a; } let a;", "a", "let a; }" },
    };
    for (cases) |c| try expectFirstUseTo(c[0], c[1], c[2]);
}

test "class method type parameters shadow outer types (#154)" {
    try expectFirstUseTo("type T = 1; class C { m<T>(v: T) {} }", "T", "<T>");
    try expectFirstUseTo("type T = 1; const C = class { ['m']<T>(v: T) {} };", "T", "<T>");
    try expectFirstUseTo("type T = 1; class C { m<U extends T, T>(): U { throw 0; } }", "T", ", T>");
    try expectFirstUseTo("type T = 1; declare class C { static m<T, U = T>(v: U): U; }", "T", "<T,");
    try expectFirstUseTo("type T = 'm'; const C = class { ['m' as T]<T>(v: T) {} };", "T", "type T");
}

test "class method type parameters are local to each signature and body (#154)" {
    var r = try analyzeTsSource(
        \\type T = string;
        \\class C {
        \\  static m<T>(v: T): T;
        \\  static m<T>(v: T): T { const result: T = v; return result; }
        \\  field!: T;
        \\  other(v: T): T { return v; }
        \\}
        \\type After = T;
    );
    defer r.deinit(testing.allocator);

    const outer = findSymbolByKind(&r, "T", .type_decl).?;
    try testing.expectEqual(@as(u32, 4), r.symbols.getRefRange(outer).len());

    var scopes: [2]ScopeId = undefined;
    var count: usize = 0;
    for (0..r.symbols.count()) |i| {
        const sym = SymbolId.fromInt(@intCast(i));
        if (r.symbols.getBindingKind(sym) != .type_param) continue;
        try testing.expect(count < scopes.len);
        scopes[count] = r.symbols.getScope(sym);
        try testing.expectEqual(ScopeKind.function, r.scopes.kind(scopes[count]));
        try testing.expectEqual(@as(u32, if (count == 0) 2 else 3), r.symbols.getRefRange(sym).len());
        count += 1;
    }
    try testing.expectEqual(scopes.len, count);
    try testing.expect(scopes[0] != scopes[1]);
}

test "a reference keeps an outer binding that is not shadowed for it (#168)" {
    const cases = [_]struct { []const u8, []const u8, []const u8 }{
        // Parameters and return types cannot see the function body.
        .{ "const x = 1; function f(a = x) { var x = 2; }", "x", "const x" },
        .{ "const x = 1; const f = (a = x) => { var x = 2; };", "x", "const x" },
        .{ "const x = 1; const f = async (a = x) => { var x = 2; };", "x", "const x" },
        .{ "const x = 1; class C { m(a = x) { var x = 2; } }", "x", "const x" },
        .{ "const x = 1; const o = { m(a = x) { var x = 2; } };", "x", "const x" },
        .{ "const x = 1; (function (a = x) { var x = 2; });", "x", "const x" },
        .{ "let y = 1; function f(a = () => y) { function y() {} }", "y", "let y" },
        .{ "type T = 1; function f(a: T): T { type T = 2; return a; }", "T", "type T = 1" },
        // A type does not shadow a value, nor a value a type.
        .{ "class T {} { new T(); type T = 1; }", "T", "class T" },
        .{ "class T {} { let a: T; const T = 1; }", "T", "class T" },
        .{ "let y = 1; switch (y) { case 0: let y = 2; }", "y", "let y = 1" },
    };
    for (cases) |c| try expectFirstUseTo(c[0], c[1], c[2]);
    // With nothing outer, a body `var` is still not visible to the head.
    var r = try analyzeTsSource("function f(a = y) { var y = 2; }");
    defer r.deinit(testing.allocator);
    const y = findSymbol(&r, "y").?;
    // Only the declarator's own write.
    try testing.expectEqual(@as(u32, 1), r.symbols.getRefRange(y).len());
    try testing.expect(!r.symbols.getFlags(y).is_read);
}

test "a shadowed binding is not marked read by the inner one's references (#168)" {
    var r = try analyzeTsSource("let a = 1; { a; let a; }");
    defer r.deinit(testing.allocator);
    const outer = findSymbol(&r, "a").?;
    try testing.expect(!r.symbols.getFlags(outer).is_read);
    try testing.expectEqual(@as(u32, 1), r.symbols.getRefRange(outer).len());
}

test "infer declares a type for the true branch (#168)" {
    const cases = [_]struct { []const u8, []const u8, []const u8 }{
        .{ "type A<T> = T extends Array<infer R> ? R : never;", "R", "infer R" },
        .{ "type R = 1; type A<T> = T extends (infer R)[] ? R : never;", "R", "infer R" },
        .{ "type A<T> = T extends [infer R extends string] ? R : never;", "R", "infer R" },
        .{ "type A<T> = T extends ((a: infer P) => void) ? P : never;", "P", "infer P" },
        .{ "type A<T> = T extends { [K in keyof T]: infer V } ? V : never;", "V", "infer V" },
        .{ "type A<T> = T extends [infer R] ? { [K in keyof R]: R } : never;", "R", "infer R" },
        .{ "type F = <T>(x: T) => T extends (infer U)[] ? U : never;", "U", "infer U" },
        // The false branch is outside.
        .{ "type R = 1; type A<T> = T extends (infer R)[] ? never : R;", "R", "type R" },
    };
    for (cases) |c| try expectFirstUseTo(c[0], c[1], c[2]);

    var r = try analyzeTsSource("type A<T> = T extends [infer U, infer U] ? U : never;");
    defer r.deinit(testing.allocator);
    const u = findSymbolByKind(&r, "U", .type_param).?;
    try testing.expectEqual(@as(u32, 1), r.symbols.getRefRange(u).len());
}

test "a type predicate reads the parameter it names (#168)" {
    const sources = [_][]const u8{
        "declare const x: any; function f(x: unknown): x is string { return true; }",
        "declare const x: any; function f(x: unknown): asserts x is string {}",
        "declare const x: any; function f(x: unknown): asserts x {}",
        "declare const x: any; const g = (x: unknown): x is string => true;",
        "declare const x: any; type F = (x: unknown) => x is string;",
        "declare const x: any; interface I { is(x: unknown): x is string }",
        "declare const x: any; type L = { (x: unknown): x is number };",
        "declare const x: any; declare class C { is(x: unknown): x is string }",
        "declare const x: any; const o = { is(x: unknown): x is string { return true } };",
    };
    for (sources) |src| {
        errdefer std.debug.print("case: {s}\n", .{src});
        var r = try analyzeTsSource(src);
        defer r.deinit(testing.allocator);
        const outer = findSymbolByKind(&r, "x", .@"const").?;
        const param = findSymbolByKind(&r, "x", .parameter).?;
        try testing.expectEqual(@as(u32, 0), r.symbols.getRefRange(outer).len());
        try testing.expectEqual(@as(u32, 1), r.symbols.getRefRange(param).len());
        try testing.expect(r.symbols.getFlags(param).is_read);
        // A value reference, so that no consumer looks the name up as a type.
        const ref = r.ref_by_sym[r.symbols.getRefRange(param).start];
        try testing.expectEqual(.read, r.references.getKind(ref));
    }
}

test "signature type parameters do not capture earlier references (#168)" {
    const cases = [_][]const u8{
        "type T = 1; { let a: T; interface I { m<T>(): void } }",
        "type T = 1; { let a: T; interface I { <T>(): void; new <T>(): C } }",
        "type T = 1; { let a: T; type L = { m<T>(): void } }",
    };
    for (cases) |src| try expectFirstUseTo(src, "T", "type T = 1");
    // A declaration of the scope is still found past a signature's parameter.
    try expectFirstUseTo("type T = 1; { let a: T; interface I { m<T>(): void } type T = 2; }", "T", "type T = 2");
    // Nor do they hide one declared further on and further out.
    const later = [_]struct { []const u8, []const u8 }{
        .{ "function f() { interface A { m(x: T): void } interface I { m<T>(): void } } type T = 1;", "type T = 1" },
        .{ "{ interface A { m(x: T): void } interface I { m<T>(): void } } type T = 1;", "type T = 1" },
        .{ "function f() { interface A { m(x: T): void } interface I { m<T>(): void } } enum T { a }", "enum T" },
    };
    for (later) |c| try expectFirstUseTo(c[0], "T", c[1]);
    // A constraint may name a later type parameter of the same signature.
    try expectFirstUseTo("interface I { m<S extends U, U>(): void }", "U", ", U");
}

test "a TypeScript class expression keeps its superclass node (#168)" {
    const allocator = testing.allocator;
    const src = "const C = class extends Base {};";
    var lr = try Lexer.tokenizeWithLanguage(allocator, src, .ts);
    defer lr.deinit(allocator);
    var tree = try Parser.parseWithOptions(allocator, src, lr.tokens.slice(), .{ .language = .ts });
    defer tree.deinit(allocator);
    for (tree.nodes.items(.tag), tree.nodes.items(.data)) |tag, data| {
        if (tag != .class_expr) continue;
        const class = tree.extraData(es_parser.ast.ClassData, @backingInt(data.lhs));
        try testing.expect(class.super_class != .none);
        try testing.expectEqualStrings("Base", tree.nodeName(class.super_class));
        return;
    }
    return error.ClassNotFound;
}

test "an anonymous class expression binds its type parameters (#168)" {
    try expectFirstUseTo("type T = string; const C = class<T> { field!: T; };", "T", "<T>");
    try expectFirstUseTo("type T = string; const C = class<U extends T, T> {};", "T", ", T>");
}

test "a class expression with a missing body restores the surrounding scope (#168)" {
    const allocator = testing.allocator;
    const source = "type T = string; const C = class Inner<T>; type After = T;";
    var lr = try Lexer.tokenizeWithLanguage(allocator, source, .ts);
    defer lr.deinit(allocator);
    var tree = try Parser.parseWithOptions(allocator, source, lr.tokens.slice(), .{
        .language = .ts,
        .emit_events = true,
    });
    defer tree.deinit(allocator);
    try testing.expectEqual(@as(usize, 1), tree.errors.len);
    try testing.expectEqualStrings("expected '{'", tree.errors[0].message);

    var r = try semantic.SemanticAnalyzer.analyze(allocator, &tree);
    defer r.deinit(allocator);
    try expectSymbol(&r, "After", .type_decl, .global);
    const outer = findSymbolByKind(&r, "T", .type_decl).?;
    const refs = r.symbols.getRefRange(outer);
    try testing.expectEqual(@as(u32, 1), refs.len());
    try testing.expectEqual(r.symbols.getScope(outer), r.references.getScope(r.ref_by_sym[refs.start]));
}

test "a named class expression keeps its name and type parameters local (#168)" {
    var r = try analyzeTsModuleSource(
        \\type T = string;
        \\type Inner = number;
        \\const C = class Inner<T, U extends T = T> {
        \\  self!: Inner<T, U>;
        \\  method<V extends T>(value: V): V { return value; }
        \\};
        \\type After = [T, Inner];
    );
    defer r.deinit(testing.allocator);

    const name = findSymbolByKind(&r, "Inner", .class_expr_name).?;
    const class_scope = r.symbols.getScope(name);
    try testing.expectEqual(ScopeKind.class, r.scopes.kind(class_scope));
    try testing.expectEqual(@as(u32, 1), r.symbols.getRefRange(name).len());

    for ([_][]const u8{ "T", "Inner" }) |outer_name| {
        const outer = findSymbolByKind(&r, outer_name, .type_decl).?;
        try testing.expectEqual(@as(u32, 1), r.symbols.getRefRange(outer).len());
    }
    for ([_][]const u8{ "T", "U" }, [_]u32{ 4, 1 }) |param_name, refs| {
        const param = findSymbolByKind(&r, param_name, .type_param) orelse return error.SymbolNotFound;
        try testing.expectEqual(class_scope, r.symbols.getScope(param));
        try testing.expectEqual(refs, r.symbols.getRefRange(param).len());
    }
    const method_param = findSymbolByKind(&r, "V", .type_param).?;
    try testing.expectEqual(ScopeKind.function, r.scopes.kind(r.symbols.getScope(method_param)));
    try testing.expectEqual(@as(u32, 2), r.symbols.getRefRange(method_param).len());
}

// ── References of `async`, parenthesized targets and JSX names ──────────────

/// Check the references of `source`, in order, written as `name:kind`.
fn expectReferences(source: []const u8, language: Language, expected: []const u8) !void {
    var t = try Analyzed.init(source, language);
    defer t.deinit();
    var found: std.ArrayList(u8) = .empty;
    defer found.deinit(testing.allocator);
    for (0..t.r.references.count()) |i| {
        const id = ReferenceId.fromInt(@intCast(i));
        if (i > 0) try found.append(testing.allocator, ' ');
        try found.appendSlice(testing.allocator, t.tree.nodeName(t.r.references.getNode(id)));
        try found.append(testing.allocator, ':');
        try found.appendSlice(testing.allocator, @tagName(t.r.references.getKind(id)));
    }
    errdefer std.debug.print("in {s}: {s}\n", .{ @tagName(language), source });
    try testing.expectEqual(@as(usize, 0), t.tree.errors.len);
    try testing.expectEqualStrings(expected, found.items);
}

test "async as an expression is a reference" {
    for ([_]Language{ .js, .ts }) |language| {
        for ([_][2][]const u8{
            .{ "async;", "async:read" },
            .{ "async + 1;", "async:read" },
            .{ "async\nx;", "async:read x:read" },
            .{ "async\nfunction f() {}", "async:read" },
            .{ "async.x;", "async:read" },
            .{ "async = 1;", "async:write" },
            .{ "async += 1;", "async:read_write" },
            .{ "async++;", "async:read_write" },
            .{ "typeof async;", "async:type_of" },
            .{ "[async] = x;", "async:write x:read" },
            .{ "for (async in x);", "async:write x:read" },
            // The callee comes before its arguments.
            .{ "async();", "async:read" },
            .{ "async(x);", "async:read x:read" },
            .{ "async(x, ...y);", "async:read x:read y:read" },
            .{ "async(async(x));", "async:read async:read x:read" },
            .{ "async(async = 1);", "async:read async:write" },
            .{ "async((x) => x);", "async:read x:read" },
            .{ "x ? async(y) : z;", "x:read async:read y:read z:read" },
            .{ "x ? async : z;", "x:read async:read z:read" },
            .{ "new async(x);", "async:read x:read" },
        }) |case| try expectReferences(case[0], language, case[1]);
    }
    try expectReferences("async as T;", .ts, "async:read T:type_read");
}

test "async before a call resolves to its binding" {
    for ([_][]const u8{
        "function f(async) { { async(async); } }",
        "function f(async) { { async<T>(async); } }",
    }) |source| {
        var t = try Analyzed.init(source, .ts);
        defer t.deinit();
        const param = findSymbolByKind(&t.r, "async", .parameter) orelse return error.SymbolNotFound;
        try testing.expectEqual(@as(u32, 2), t.r.symbols.getRefRange(param).len());
    }
}

test "async in an arrow function head is not a reference" {
    for ([_]Language{ .js, .ts }) |language| {
        for ([_][2][]const u8{
            .{ "async x => x;", "x:read" },
            .{ "async (x) => x;", "x:read" },
            .{ "async () => 1;", "" },
            .{ "async (x = y) => x;", "y:read x:read" },
            .{ "async ({ x }, ...y) => x;", "x:read" },
            .{ "async => 1;", "" },
            .{ "(async) => 1;", "" },
            .{ "(async, x) => x;", "x:read" },
            .{ "(async = x) => 1;", "x:read" },
            .{ "x(async (y) => y);", "x:read y:read" },
            .{ "x ? async (y) => y : z;", "x:read y:read z:read" },
        }) |case| try expectReferences(case[0], language, case[1]);
    }
    for ([_][2][]const u8{
        .{ "async (x: number) => x;", "x:read" },
        .{ "async (x): number => x;", "x:read" },
        .{ "async (x: T = y): Promise<T> => x;", "T:type_read y:read Promise:type_read T:type_read x:read" },
        .{ "async <T>(x: T) => x;", "T:type_read x:read" },
        .{ "async <T>(x) => x;", "x:read" },
        .{ "(async): number => 1;", "" },
    }) |case| try expectReferences(case[0], .ts, case[1]);
}

test "a rejected arrow reading leaves one reference to async" {
    // The `:` belongs to the conditional, not to a return type.
    for ([_][2][]const u8{
        .{ "x ? async (y) : z => z;", "x:read async:read y:read z:read" },
        .{ "x ? (async) : z => z;", "x:read async:read z:read" },
        .{ "x ? async(y) : z;", "x:read async:read y:read z:read" },
        .{ "x ? async(async(y)) : z;", "x:read async:read async:read y:read z:read" },
        .{ "async(x ? y : z);", "async:read x:read y:read z:read" },
        .{ "async({ x: y });", "async:read y:read" },
    }) |case| try expectReferences(case[0], .ts, case[1]);
}

test "a parenthesized target has the kind of the bare name" {
    for ([_]Language{ .js, .ts }) |language| {
        for ([_][2][]const u8{
            .{ "(x) = 1;", "x:write" },
            .{ "((x)) = 1;", "x:write" },
            .{ "(x) = y;", "x:write y:read" },
            .{ "(async) = 1;", "async:write" },
            .{ "(x) += 1;", "x:read_write" },
            .{ "((x)) ??= 1;", "x:read_write" },
            .{ "(x)++;", "x:read_write" },
            .{ "((x))--;", "x:read_write" },
            .{ "++(x);", "x:read_write" },
            .{ "--((x));", "x:read_write" },
            .{ "typeof (x);", "x:type_of" },
            .{ "typeof ((x));", "x:type_of" },
            .{ "[(x)] = y;", "x:write y:read" },
            // Only the name itself is a target.
            .{ "(a.b) = 1;", "a:read" },
            .{ "(a.b) += 1;", "a:read" },
            .{ "(a[b])++;", "a:read b:read" },
            .{ "++(a.b);", "a:read" },
            .{ "typeof (a.b);", "a:read" },
            .{ "typeof (a, b);", "a:read b:read" },
            .{ "-(x);", "x:read" },
            .{ "(x) + 1;", "x:read" },
        }) |case| try expectReferences(case[0], language, case[1]);
    }
}

test "a JSX name is a reference unless it names an intrinsic element" {
    for ([_]Language{ .jsx, .tsx }) |language| {
        for ([_][2][]const u8{
            .{ "<Icon />;", "Icon:read" },
            .{ "<_Icon />;", "_Icon:read" },
            .{ "<$ />;", "$:read" },
            .{ "<$></$>;", "$:read" },
            .{ "<É />;", "É:read" },
            // TypeScript compiles this to `createElement(é)`: only a-z starts an
            // intrinsic name. typescript-eslint counts every lower-case letter
            // as one and has no reference here. The compiled code reads the
            // variable, so it is a reference.
            .{ "<é />;", "é:read" },
            .{ "<a.b />;", "a:read" },
            .{ "<div />;", "" },
            .{ "<my-element />;", "" },
            .{ "<_my-element />;", "" },
            .{ "<My-element />;", "" },
            .{ "<a:b />;", "" },
            .{ "<A:b />;", "" },
        }) |case| try expectReferences(case[0], language, case[1]);
    }
}
