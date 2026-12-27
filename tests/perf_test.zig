//! Parse-time regression tests: inputs whose parse cost used to grow
//! quadratically or exponentially with their size. Each test builds one such
//! input and checks two things: the parse gives the expected result, and it
//! finishes within a time budget. The budget leaves about 10x headroom over
//! the fixed parser's slowest input, in Debug and in ReleaseFast (measured
//! on an Apple M-series laptop), so a slow or busy machine still passes.
//! The inputs are sized so the old code took at least 7x the budget
//! (1.9–8.4 s in ReleaseFast for the quadratic ones; the exponential ones
//! would not finish).

const std = @import("std");
const testing = std.testing;
const es_parser = @import("es_parser");
const Lexer = es_parser.Lexer;
const Parser = es_parser.Parser;
const ast = es_parser.ast;
const Language = es_parser.token.Language;

const is_debug = @import("builtin").mode == .debug;

/// Upper bound on wall-clock time for one parse (lex + parse) below. The
/// slowest input here takes about 25 ms in ReleaseFast and 200 ms in Debug.
const budget_ms: i64 = if (is_debug) 2000 else 250;

const Built = struct {
    buf: std.ArrayList(u8) = .empty,

    fn add(self: *Built, s: []const u8) !void {
        try self.buf.appendSlice(testing.allocator, s);
    }

    fn print(self: *Built, comptime fmt: []const u8, args: anytype) !void {
        try self.buf.print(testing.allocator, fmt, args);
    }

    fn repeat(self: *Built, s: []const u8, n: usize) !void {
        for (0..n) |_| try self.add(s);
    }

    fn deinit(self: *Built) void {
        self.buf.deinit(testing.allocator);
    }
};

/// `prefix` + `(a0, a1, …, a<n-1>` + `suffix`, with `extra` appended to the
/// list before `suffix` when given.
fn buildParamList(b: *Built, prefix: []const u8, n: usize, extra: []const u8, suffix: []const u8) !void {
    try b.add(prefix);
    for (0..n) |i| {
        if (i > 0) try b.add(",");
        try b.print("a{d}", .{i});
    }
    try b.add(extra);
    try b.add(suffix);
}

const Timed = struct {
    tree: ast.Ast,
    ms: i64,
    gpa: std.mem.Allocator,

    fn deinit(self: *Timed) void {
        self.tree.deinit(self.gpa);
    }
};

fn parseTimed(source: []const u8, language: Language) !Timed {
    return parseTimedWith(testing.allocator, source, language, false);
}

fn parseTimedWith(gpa: std.mem.Allocator, source: []const u8, language: Language, is_module: bool) !Timed {
    const io = testing.io;
    const t0 = std.Io.Clock.awake.now(io);
    var lr = try Lexer.tokenizeWithOptions(gpa, source, language, is_module);
    defer lr.deinit(gpa);
    const tree = try Parser.parseWithOptions(gpa, source, lr.tokens.slice(), .{ .language = language, .is_module = is_module });
    const ms: i64 = @intCast(@divTrunc(t0.durationTo(std.Io.Clock.awake.now(io)).toNanoseconds(), std.time.ns_per_ms));
    return .{ .tree = tree, .ms = ms, .gpa = gpa };
}

fn expectWithinBudget(t: *const Timed) !void {
    if (t.ms > budget_ms) {
        std.debug.print("parse took {d} ms, budget {d} ms\n", .{ t.ms, budget_ms });
        return error.TestExpectedWithinBudget;
    }
}

fn hasErrorContaining(tree: *const ast.Ast, needle: []const u8) bool {
    for (tree.errors) |e| {
        if (std.mem.indexOf(u8, e.message, needle) != null) return true;
    }
    return false;
}

fn countTag(tree: *const ast.Ast, tag: ast.Node.Tag) usize {
    var n: usize = 0;
    for (tree.nodes.items(.tag)) |t| {
        if (t == tag) n += 1;
    }
    return n;
}

// ── Duplicate parameter checks ──────────────────────────────────────

test "perf: arrow function with 32k parameters" {
    var b: Built = .{};
    defer b.deinit();
    try buildParamList(&b, "x = (", 32_000, "", ") => 1;");
    var t = try parseTimed(b.buf.items, .js);
    defer t.deinit();
    try testing.expectEqual(@as(usize, 0), t.tree.errors.len);
    try expectWithinBudget(&t);
}

test "perf: arrow function with 32k parameters and a rest parameter" {
    var b: Built = .{};
    defer b.deinit();
    try buildParamList(&b, "x = (", 32_000, ", ...r", ") => 1;");
    var t = try parseTimed(b.buf.items, .js);
    defer t.deinit();
    try testing.expectEqual(@as(usize, 0), t.tree.errors.len);
    try expectWithinBudget(&t);
}

test "perf: arrow function with 32k parameters, last one a duplicate" {
    var b: Built = .{};
    defer b.deinit();
    try buildParamList(&b, "x = (", 32_000, ", a0", ") => 1;");
    var t = try parseTimed(b.buf.items, .js);
    defer t.deinit();
    try testing.expect(hasErrorContaining(&t.tree, "Duplicate parameter name"));
    try expectWithinBudget(&t);
}

test "perf: strict-mode function with 100k parameters" {
    var b: Built = .{};
    defer b.deinit();
    try buildParamList(&b, "\"use strict\"; function f(", 100_000, "", ") {}");
    var t = try parseTimed(b.buf.items, .js);
    defer t.deinit();
    try testing.expectEqual(@as(usize, 0), t.tree.errors.len);
    try expectWithinBudget(&t);
}

test "perf: class method with 100k parameters, last two duplicates" {
    // The pairwise check finds a duplicate of a0 at once, so repeat the last
    // name instead: it is only reached after comparing every earlier pair.
    var b: Built = .{};
    defer b.deinit();
    try buildParamList(&b, "class C { m(", 100_000, ", a99999", ") {} }");
    var t = try parseTimed(b.buf.items, .js);
    defer t.deinit();
    try testing.expect(hasErrorContaining(&t.tree, "Duplicate parameter name"));
    try expectWithinBudget(&t);
}

// ── TypeScript `<` speculation ──────────────────────────────────────

test "perf: TS comparison chain a < a < … with 32k operators" {
    // With and without a `>` at the end: a `>` after the chain could close a
    // type-argument list, so the parser cannot settle every `<` from the
    // angle-bracket count alone (`Parser.angleListCanClose`).
    for ([_][]const u8{ "b;", "b > c;" }) |tail| {
        var b: Built = .{};
        defer b.deinit();
        try b.add("x = ");
        try b.repeat("a < ", 32_000);
        try b.add(tail);
        for ([_]Language{ .ts, .tsx }) |lang| {
            var t = try parseTimed(b.buf.items, lang);
            defer t.deinit();
            try testing.expectEqual(@as(usize, 0), t.tree.errors.len);
            try testing.expectEqual(@as(usize, 32_000), countTag(&t.tree, .less_than));
            try expectWithinBudget(&t);
        }
    }
}

test "perf: TS nested type assertions <A>(a = <A>(…)) 26 deep" {
    var b: Built = .{};
    defer b.deinit();
    try b.add("x = ");
    try b.repeat("<A>(a = ", 26);
    try b.add("a");
    try b.repeat(")", 26);
    try b.add(";");
    var t = try parseTimed(b.buf.items, .ts);
    defer t.deinit();
    try testing.expectEqual(@as(usize, 0), t.tree.errors.len);
    try testing.expectEqual(@as(usize, 26), countTag(&t.tree, .ts_type_assertion));
    try expectWithinBudget(&t);
}

test "perf: TS nested type assertions with generic calls inside, 22 deep" {
    // Each level's failed generic-arrow attempt parses `f<B<C>>(x)` and
    // splits its `>>`. The attempt must undo that split when it backtracks.
    // Otherwise the memo cannot be used and the work doubles per level.
    var b: Built = .{};
    defer b.deinit();
    try b.add("x = ");
    try b.repeat("<A>(a = f<B<C>>(x) + ", 22);
    try b.add("a");
    try b.repeat(")", 22);
    try b.add(";");
    var t = try parseTimed(b.buf.items, .ts);
    defer t.deinit();
    try testing.expectEqual(@as(usize, 0), t.tree.errors.len);
    try testing.expectEqual(@as(usize, 22), countTag(&t.tree, .ts_type_assertion));
    try expectWithinBudget(&t);
}

test "perf: TS nested type assertions with a comparison inside, 24 deep" {
    // Each level's `b <` is tried as type arguments; the attempt parses every
    // deeper level (as a function type's parameter defaults) before failing,
    // and the comparison then parses them again.
    var b: Built = .{};
    defer b.deinit();
    try b.add("x = ");
    try b.repeat("<A>(a = b < ", 24);
    try b.add("a");
    try b.repeat(")", 24);
    try b.add(";");
    var t = try parseTimed(b.buf.items, .ts);
    defer t.deinit();
    try testing.expectEqual(@as(usize, 0), t.tree.errors.len);
    try testing.expectEqual(@as(usize, 24), countTag(&t.tree, .ts_type_assertion));
    try testing.expectEqual(@as(usize, 24), countTag(&t.tree, .less_than));
    try expectWithinBudget(&t);
}

test "perf: TS a<b extends a<b extends … with 32k repeats (module)" {
    // Inside a conditional type's `extends` clause the parser sets the
    // flags `infer` reads. A type-argument list that fails there must still
    // count as failed when the same `<` is tried in expression position, or
    // every `<` re-parses up to the nesting cap. Each repeat is three syntax
    // errors (`extends` is not an expression operator). The parse uses an
    // arena: the testing allocator's per-allocation bookkeeping on ~10^5
    // diagnostic messages would otherwise dominate the Debug timing.
    var b: Built = .{};
    defer b.deinit();
    try b.add("x = ");
    try b.repeat("a<b extends ", 32_000);
    try b.add("c;");
    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena.deinit();
    var t = try parseTimedWith(arena.allocator(), b.buf.items, .ts, true);
    defer t.deinit();
    try testing.expectEqual(@as(usize, 3 * 32_000), t.tree.errors.len);
    try testing.expectEqual(@as(usize, 32_000), countTag(&t.tree, .less_than));
    try expectWithinBudget(&t);
}

// ── TypeScript `infer X extends …` ──────────────────────────────────

/// `prefix` + `unit` repeated `n` times + `c` + `closer` repeated `n / 2`
/// times + `;`, parsed with an arena (these inputs produce one or more
/// diagnostics per repeat; see the `a<b extends` test above).
const InferShape = struct {
    name: []const u8,
    prefix: []const u8,
    unit: []const u8,
    closer: []const u8 = "",
};

const infer_shapes = [_]InferShape{
    // Every level's `extends` is tried as a constraint, then as a conditional
    // type, and the type literal's error recovery then reads the rest of the
    // input as more members. It grew about 3x per level.
    .{ .name = "type literal", .prefix = "type T = ", .unit = "{a: infer b extends " },
    // Type arguments in expression position, about 2x per level.
    .{ .name = "expression type arguments", .prefix = "x = ", .unit = "a<infer b extends " },
    .{ .name = "type arguments", .prefix = "type T = ", .unit = "a<infer b extends " },
    .{ .name = "parenthesized type", .prefix = "type T = ", .unit = "(infer b extends " },
    .{ .name = "tuple", .prefix = "type T = ", .unit = "[infer b extends " },
    // The members after a mapped type's `[K in X]: V` used to recover past a
    // failed member and read the rest of the input (3.7 s at 2048 levels).
    .{ .name = "mapped type", .prefix = "type T = ", .unit = "{[K in X]: infer b extends " },
    // A rejected attempt split the `>>` and left it split, which turned the
    // failure memos off for every earlier token: 2x per level, 15 s at 26.
    .{ .name = "type arguments closed by >>", .prefix = "type T = ", .unit = "{a: infer b extends G<", .closer = ">>" },
};

/// Nesting depth for the `infer` shapes: the old parse grew exponentially, and
/// a version that is only quadratic once the nesting cap is reached still
/// takes several seconds at this depth. Smaller in Debug, where 32k levels
/// of the type-literal shape take ~600 ms.
const infer_levels: usize = if (is_debug) 8_000 else 16_000;

test "perf: TS infer b extends … nested 8k/16k deep, each shape" {
    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena.deinit();
    for (infer_shapes) |shape| {
        _ = arena.reset(.retain_capacity);
        var b: Built = .{};
        defer b.deinit();
        try b.add(shape.prefix);
        try b.repeat(shape.unit, infer_levels);
        try b.add("c");
        try b.repeat(shape.closer, infer_levels / 2);
        try b.add(";");
        var t = try parseTimedWith(arena.allocator(), b.buf.items, .ts, false);
        defer t.deinit();
        if (t.tree.errors.len == 0 or t.ms > budget_ms) {
            std.debug.print("shape {s}: {d} errors, {d} ms\n", .{ shape.name, t.tree.errors.len, t.ms });
        }
        try testing.expect(t.tree.errors.len > 0);
        try expectWithinBudget(&t);
    }
}

test "perf: TS valid infer b extends G<…> nested 130 deep" {
    // A rejected attempt splits the closing `>>`; it must undo the split, or
    // the failure memos are off for every token before it (this hung).
    var b: Built = .{};
    defer b.deinit();
    try b.add("type T = A extends ");
    try b.repeat("G<infer b extends ", 130);
    try b.add("c");
    try b.repeat(">", 130);
    try b.add(" ? 1 : 2;");
    var t = try parseTimed(b.buf.items, .ts);
    defer t.deinit();
    try testing.expectEqual(@as(usize, 0), t.tree.errors.len);
    try testing.expectEqual(@as(usize, 130), countTag(&t.tree, .ts_infer_type));
    try testing.expectEqual(@as(usize, 130), countConstrainedInfers(&t.tree));
    try expectWithinBudget(&t);
}

test "perf: TS valid infer b extends (… ? 1 : 2) nested 90 deep" {
    // Each `infer b extends X` is followed by `?`, so its constraint is
    // rejected and `extends X ? 1 : 2` re-read as a conditional type. The
    // work doubled per level (30 levels took ~100 ms, 90 would take years).
    var b: Built = .{};
    defer b.deinit();
    try b.add("type T = A extends ");
    try b.repeat("(infer b extends ", 90);
    try b.add("c");
    try b.repeat(" ? 1 : 2)", 90);
    try b.add(" ? 1 : 2;");
    var t = try parseTimed(b.buf.items, .ts);
    defer t.deinit();
    try testing.expectEqual(@as(usize, 0), t.tree.errors.len);
    try testing.expectEqual(@as(usize, 90), countTag(&t.tree, .ts_infer_type));
    try testing.expectEqual(@as(usize, 91), countTag(&t.tree, .ts_conditional_type));
    try expectWithinBudget(&t);
}

/// Number of `ts_infer_type` nodes that kept an `extends` constraint.
fn countConstrainedInfers(tree: *const ast.Ast) usize {
    var n: usize = 0;
    for (tree.nodes.items(.tag), tree.nodes.items(.data)) |tag, d| {
        if (tag == .ts_infer_type and d.rhs != .none) n += 1;
    }
    return n;
}

test "TS infer constraints parse as before the failure memos" {
    // Expected counts are the parser's output before the `extends` memos
    // (main at f784148): which `infer` keeps its constraint and which
    // `extends` becomes a conditional type.
    const Case = struct { src: []const u8, infer: usize, constrained: usize, cond: usize };
    const cases = [_]Case{
        .{ .src = "type T<X> = X extends [infer H extends string, ...infer R extends unknown[]] ? (H extends `${infer C extends number}` ? C : never) : X extends (infer U extends object ? 1 : 2) ? U : never;", .infer = 4, .constrained = 3, .cond = 4 },
        .{ .src = "type F<T> = T extends (a: infer A extends {x: (p: infer P extends string) => void}) => infer R extends number ? [A, P, R] : never;", .infer = 3, .constrained = 3, .cond = 1 },
        .{ .src = "type T<X> = X extends infer U extends string ? U : never;", .infer = 1, .constrained = 1, .cond = 1 },
        .{ .src = "type T<X> = X extends (infer U extends string ? 1 : 2) ? U : never;", .infer = 1, .constrained = 0, .cond = 2 },
        .{ .src = "type T<X> = X extends { a: infer U extends string } ? U : never;", .infer = 1, .constrained = 1, .cond = 1 },
        // The rejected constraint `G<G<B>>` split its `>>` and left it split,
        // so the conditional type re-read a stray `>` (tsc accepts this).
        .{ .src = "type T = A extends (infer X extends G<G<B>> ? 1 : 2) ? 1 : 2;", .infer = 1, .constrained = 0, .cond = 2 },
    };
    for (cases) |c| {
        var t = try parseTimed(c.src, .ts);
        defer t.deinit();
        errdefer std.debug.print("{s}\n", .{c.src});
        try testing.expectEqual(@as(usize, 0), t.tree.errors.len);
        try testing.expectEqual(c.infer, countTag(&t.tree, .ts_infer_type));
        try testing.expectEqual(c.constrained, countConstrainedInfers(&t.tree));
        try testing.expectEqual(c.cond, countTag(&t.tree, .ts_conditional_type));
    }
    // Nested 20 deep in each kind of enclosing type.
    const Nested = struct { open: []const u8, close: []const u8, constrained: usize, cond: usize };
    const nested = [_]Nested{
        .{ .open = "(", .close = " ? 1 : 2)", .constrained = 0, .cond = 21 },
        .{ .open = "[", .close = "]", .constrained = 20, .cond = 1 },
        .{ .open = "{a: ", .close = "}", .constrained = 20, .cond = 1 },
        .{ .open = "B<", .close = ">", .constrained = 20, .cond = 1 },
    };
    for (nested) |c| {
        var b: Built = .{};
        defer b.deinit();
        try b.add("type T = A extends ");
        for (0..20) |_| {
            try b.add(c.open);
            try b.add("infer b extends ");
        }
        try b.add("c");
        try b.repeat(c.close, 20);
        try b.add(" ? 1 : 2;");
        var t = try parseTimed(b.buf.items, .ts);
        defer t.deinit();
        errdefer std.debug.print("{s}\n", .{b.buf.items});
        try testing.expectEqual(@as(usize, 0), t.tree.errors.len);
        try testing.expectEqual(@as(usize, 20), countTag(&t.tree, .ts_infer_type));
        try testing.expectEqual(c.constrained, countConstrainedInfers(&t.tree));
        try testing.expectEqual(c.cond, countTag(&t.tree, .ts_conditional_type));
    }
}

// ── Memo near the nesting cap ───────────────────────────────────────

test "TS comparison chain ending in a generic call near the nesting cap" {
    // An enclosing speculation that starts at the first `<` reaches
    // `f<B>` only near the nesting cap and fails there. That failure must
    // not stop `f<B>(y)` from parsing as a call once the parser gets to it
    // at the top level. The lengths straddle where the cap falls.
    const lengths = [_]usize{ 198, 199, 200, 397, 398, 399, 400, 596, 597 };
    for ([_][]const u8{ "f<B>(y);", "f<B<C>>(y);" }) |tail| {
        for (lengths) |n| {
            var b: Built = .{};
            defer b.deinit();
            try b.add("x = ");
            try b.repeat("a < ", n);
            try b.add(tail);
            var t = try parseTimed(b.buf.items, .ts);
            defer t.deinit();
            const tags = t.tree.nodes.items(.tag);
            const data = t.tree.nodes.items(.data);
            try testing.expectEqual(@as(usize, 0), t.tree.errors.len);
            try testing.expectEqual(n, countTag(&t.tree, .less_than));
            for (tags, data) |tag, d| {
                // `x = (a < … < f<B>(y))`, not `x = (a < … < f)<B>(y)`.
                if (tag == .assign) try testing.expectEqual(ast.Node.Tag.less_than, tags[@intFromEnum(d.rhs)]);
                if (tag == .ts_instantiation_expr) try testing.expectEqual(ast.Node.Tag.identifier, tags[@intFromEnum(d.lhs)]);
            }
        }
    }
}

test "TS generic arrow after a comparison chain near the nesting cap" {
    // A generic-arrow head that failed deep inside an enclosing attempt (as
    // the nesting cap ran out) must be tried again when the parser reaches
    // it with room to spare. Reusing the failure regardless of budget
    // rejected the first input and read the arrow in the second as a type
    // assertion `<T>((p: T) => 1)` at these lengths.
    const lengths = [_]usize{ 196, 197, 198, 199, 297, 298, 299, 397, 398, 399 };
    for (lengths) |n| {
        {
            var b: Built = .{};
            defer b.deinit();
            try b.add("x = ");
            try b.repeat("a < ", n);
            try b.add("<T,>(p = <T,>(p = 1) => p) => p;");
            var t = try parseTimed(b.buf.items, .ts);
            defer t.deinit();
            errdefer std.debug.print("n = {d}\n", .{n});
            try testing.expectEqual(@as(usize, 0), t.tree.errors.len);
            try testing.expectEqual(n, countTag(&t.tree, .less_than));
            try testing.expectEqual(@as(usize, 2), countTag(&t.tree, .arrow_fn));
        }
        {
            var b: Built = .{};
            defer b.deinit();
            try b.add("x = ");
            try b.repeat("a < ", n);
            try b.add("(a = <T>(p: T) => 1);");
            var t = try parseTimed(b.buf.items, .ts);
            defer t.deinit();
            errdefer std.debug.print("n = {d}\n", .{n});
            try testing.expectEqual(@as(usize, 0), t.tree.errors.len);
            try testing.expectEqual(@as(usize, 1), countTag(&t.tree, .arrow_fn));
            try testing.expectEqual(@as(usize, 0), countTag(&t.tree, .ts_type_assertion));
        }
    }
}

test "TS deeply nested type arguments after a comparison chain never misparse" {
    // `f<B<B<…>>>(y)` or `f<[[…]]>(y)` with 100+ levels needs nearly the
    // whole nesting budget. An operator loop one level down fails the type
    // arguments at the cap (or reuses a failure that did) and the loop
    // enclosing it, with one more level to spare, parses them. That used to
    // build `(a < … < f)<B<…>>(y)` without an error at 100, 200 and 300
    // `a <`, or (once the retry reused the inner failure) read the tuple
    // form as plain comparisons. Either the call parses as the right
    // operand, or the parse reports that it ran into the nesting cap. (On
    // main, 136 of 840 such inputs for k = 1–420 and m = 100, 130 read as
    // comparisons without an error.)
    const tails = [_][2][]const u8{ .{ "<B", ">" }, .{ "[", "]" } };
    for (tails, 0..) |tail, ti| {
        for ([_]usize{ 100, 130 }) |m| {
            for ([_]usize{ 99, 100, 101, 170, 199, 200, 201, 299, 300, 301, 399 }) |n| {
                var b: Built = .{};
                defer b.deinit();
                try b.add("x = ");
                try b.repeat("a < ", n);
                try b.add("f");
                if (ti == 1) try b.add("<");
                try b.repeat(tail[0], m);
                if (ti == 1) try b.add("c");
                try b.repeat(tail[1], m);
                if (ti == 1) try b.add(">");
                try b.add("(y);");
                var t = try parseTimed(b.buf.items, .ts);
                defer t.deinit();
                errdefer std.debug.print("{s} n = {d}, m = {d}\n", .{ tail[0], n, m });
                if (t.tree.errors.len > 0) {
                    try testing.expect(hasErrorContaining(&t.tree, "maximum nesting depth"));
                    continue;
                }
                const tags = t.tree.nodes.items(.tag);
                for (tags, t.tree.nodes.items(.data)) |tag, d| {
                    if (tag == .assign) try testing.expectEqual(ast.Node.Tag.less_than, tags[@intFromEnum(d.rhs)]);
                }
            }
        }
    }
}

// ── Long and short lists agree ──────────────────────────────────────

/// Parse `prefix` + `list` + `suffix` with the list as given, then with 40
/// distinct names in front, which pushes it past the cutoff above which the
/// duplicate check uses a hash set. Both must agree on a duplicate error.
fn expectSameDuplicateVerdict(prefix: []const u8, list: []const u8, suffix: []const u8, language: Language) !void {
    var verdicts: [2]bool = undefined;
    for (0..2) |padded| {
        var b: Built = .{};
        defer b.deinit();
        try b.add(prefix);
        if (padded == 1) {
            for (0..40) |i| try b.print("pad{d}, ", .{i});
        }
        try b.add(list);
        try b.add(suffix);
        var t = try parseTimed(b.buf.items, language);
        defer t.deinit();
        verdicts[padded] = hasErrorContaining(&t.tree, "Duplicate parameter");
    }
    if (verdicts[0] != verdicts[1]) {
        std.debug.print("{s}{s}{s}: short list duplicate={}, long list duplicate={}\n", .{ prefix, list, suffix, verdicts[0], verdicts[1] });
        return error.TestUnexpectedResult;
    }
}

test "duplicate-parameter check: hash-set path matches the pairwise scan" {
    const lists = [_][]const u8{
        "a, b, c",
        "a, b, a",
        "a, b, ...a",
        "a, b, ...c",
        "a = 1, b, a",
        "{a}, b, a",
        "[a], b, b",
        "yield, b, yield",
        "a, b, \\u0061",
        "ab, a, b",
        "a$, a_, a",
        "\u{e9}, \u{e8}",
        "a\u{e9}, a\u{e8}",
        "a, b, c = (a, b) => a",
    };
    const contexts = [_][2][]const u8{
        .{ "x = (", ") => 1;" },
        .{ "\"use strict\"; x = (", ") => 1;" },
        .{ "x = async (", ") => 1;" },
        .{ "function f(", ") {}" },
        .{ "\"use strict\"; function f(", ") {}" },
        .{ "class C { m(", ") {} }" },
        .{ "x = { m(", ") {} };" },
    };
    for (contexts) |ctx| {
        for (lists) |list| {
            try expectSameDuplicateVerdict(ctx[0], list, ctx[1], .js);
        }
    }
}

// ── Conditionals with arrow branches ────────────────────────────────

test "perf: TS conditional chain `c ? (a) : b => …` reads each arrow once" {
    // Each `(a) : b =>` is first tried as an arrow with a return type. Count
    // allocations, of which every such reading makes at least one, so the
    // bound does not depend on the machine. Reading the rest of the chain
    // twice per link would take over a million of them at 20 links.
    for ([_][]const u8{ "c ? (a) : b => ", "c ? async (a) : b => " }) |link| {
        for ([_]usize{ 20, 40 }) |links| {
            var b: Built = .{};
            defer b.deinit();
            try b.repeat(link, links);
            try b.add("d : e;");
            var counting = testing.FailingAllocator.init(testing.allocator, .{});
            var t = try parseTimedWith(counting.allocator(), b.buf.items, .ts, false);
            defer t.deinit();
            try testing.expectEqual(@as(usize, 0), t.tree.errors.len);
            try testing.expectEqual(links, countTag(&t.tree, .conditional));
            // The lower bound fails if readings stop showing up in the count.
            try testing.expect(counting.allocations >= links);
            try testing.expect(counting.allocations <= 10 * links);
        }
    }
}
