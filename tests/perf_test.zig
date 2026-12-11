//! Parse-time regression tests: inputs whose parse cost used to grow
//! quadratically or exponentially with their size. Each test builds one such
//! input and checks two things: the parse gives the expected result, and it
//! finishes within a time budget. The budget leaves at least 12x headroom
//! over the fixed parser's time on these inputs, so a slow or busy machine
//! still passes. The inputs are sized so the old code took at least 7x the
//! budget (1.9–8.4 s in ReleaseFast).

const std = @import("std");
const testing = std.testing;
const es_parser = @import("es_parser");
const Lexer = es_parser.Lexer;
const Parser = es_parser.Parser;
const ast = es_parser.ast;
const Language = es_parser.token.Language;

/// Upper bound on wall-clock time for one parse (lex + parse) below. The
/// slowest input here takes about 20 ms in ReleaseFast and 150 ms in Debug.
const budget_ms: i64 = if (@import("builtin").mode == .debug) 2000 else 250;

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
    var b: Built = .{};
    defer b.deinit();
    try b.add("x = ");
    try b.repeat("a < ", 32_000);
    try b.add("b;");
    for ([_]Language{ .ts, .tsx }) |lang| {
        var t = try parseTimed(b.buf.items, lang);
        defer t.deinit();
        try testing.expectEqual(@as(usize, 0), t.tree.errors.len);
        try testing.expectEqual(@as(usize, 32_000), countTag(&t.tree, .less_than));
        try expectWithinBudget(&t);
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
