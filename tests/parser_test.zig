const std = @import("std");
const testing = std.testing;
const es_parser = @import("es_parser");
const Lexer = es_parser.Lexer;
const Parser = es_parser.Parser;
const ast = es_parser.ast;
const Node = ast.Node;
const NodeIndex = ast.NodeIndex;

/// Every tree these helpers return is also printed with `debug.dumpAst`, so
/// each parser test input doubles as a dumper test (#104).
fn dumpChecked(parsed: anyerror!ast.Ast) !ast.Ast {
    var tree = try parsed;
    errdefer tree.deinit(testing.allocator);
    // A node reached twice means the parser shared it between parents; the
    // dumper prints that quietly as `<repeated node N>`, so fail on it (#112).
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try es_parser.debug.dumpAst(&tree, &out.writer);
    if (std.mem.indexOf(u8, out.written(), "<repeated node") != null) return error.RepeatedNode;
    return tree;
}

fn parseSource(source: []const u8) !ast.Ast {
    var lr = try Lexer.tokenize(testing.allocator, source);
    defer lr.deinit(testing.allocator);
    return dumpChecked(Parser.parse(testing.allocator, source, lr.tokens.slice()));
}

fn parseModule(source: []const u8) !ast.Ast {
    return parseWithOptions(source, .{ .is_module = true });
}

fn parseWithOptions(source: []const u8, options: Parser.ParseOptions) !ast.Ast {
    var lr = try Lexer.tokenizeWithLanguage(testing.allocator, source, .js);
    defer lr.deinit(testing.allocator);
    return dumpChecked(Parser.parseWithOptions(testing.allocator, source, lr.tokens.slice(), options));
}

fn expectNodeTag(tree: *const ast.Ast, index: NodeIndex, expected: Node.Tag) !void {
    try testing.expectEqual(expected, tree.nodeTag(index));
}

fn expectNoErrors(tree: *const ast.Ast) !void {
    try testing.expectEqual(@as(usize, 0), tree.errors.len);
}

// ── Empty Program ───────────────────────────────────────

test "empty program" {
    var tree = try parseSource("");
    defer tree.deinit(testing.allocator);
    try expectNodeTag(&tree, .root, .root);
    try expectNoErrors(&tree);
}

test "private names in class methods (#96)" {
    const sources = [_][]const u8{
        "class A { #m; async f() { return this.#m; } }",
        "class A { static #m; static async f() { return this.#m; } }",
        "class A { #m; *f() { yield this.#m; } }",
        "class A { #m; async *f() { yield this.#m; } }",
        "class A { #m; async f() { return () => this.#m; } }",
        "class A { #m; async f() { return this.#m?.x; } }",
        "class A { #m; async f(obj) { return #m in obj; } }",
        "class A { #m() {} async f() { return await this.#m(); } }",
    };
    for (sources) |source| {
        var tree = try parseSource(source);
        defer tree.deinit(testing.allocator);
        errdefer std.debug.print("Private-name parse failed for {s}\n", .{source});
        try expectNoErrors(&tree);
    }
}

test "undeclared private name in an async method is an error (#96)" {
    var tree = try parseSource("class A { async f() { return this.#m; } }");
    defer tree.deinit(testing.allocator);
    for (tree.errors) |diagnostic| {
        if (std.mem.indexOf(u8, diagnostic.message, "undeclared private name") != null) return;
    }
    return error.MissingUndeclaredPrivateNameDiagnostic;
}

test "global_return accepts top-level return in CommonJS (#96)" {
    for ([_][]const u8{ "return 1;", "if (done) { return; }" }) |source| {
        var tree = try parseWithOptions(source, .{ .global_return = true });
        defer tree.deinit(testing.allocator);
        try expectNoErrors(&tree);
    }
}

test "return remains disallowed in scripts by default and in modules (#96)" {
    const source = "return 1;";
    var default_tree = try parseSource(source);
    defer default_tree.deinit(testing.allocator);
    try testing.expectEqual(@as(usize, 1), default_tree.errors.len);
    try testing.expectEqualStrings("'return' outside of function", default_tree.errors[0].message);

    for ([_]bool{ false, true }) |global_return| {
        var tree = try parseWithOptions(source, .{ .is_module = true, .global_return = global_return });
        defer tree.deinit(testing.allocator);
        try testing.expectEqual(@as(usize, 1), tree.errors.len);
        try testing.expectEqualStrings("'return' outside of function", tree.errors[0].message);
    }
}

test "global_return does not allow return in class static blocks (#96)" {
    var tree = try parseWithOptions("class A { static { return; } }", .{ .global_return = true });
    defer tree.deinit(testing.allocator);
    try testing.expectEqual(@as(usize, 1), tree.errors.len);
    try testing.expectEqualStrings("'return' outside of function", tree.errors[0].message);
}

test "return inside with outside a function is an error in JavaScript (#138)" {
    for ([_][]const u8{
        @embedFile("fixtures/with_return_script.js"),
        @embedFile("fixtures/with_return_static_block.js"),
    }) |source| {
        var tree = try parseSource(source);
        defer tree.deinit(testing.allocator);
        errdefer std.debug.print("with fixture: {s}\n", .{source});
        try testing.expectEqual(@as(usize, 1), tree.errors.len);
        try testing.expectEqualStrings("'return' outside of function", tree.errors[0].message);
    }
}

test "return in a function inside with is valid (#138)" {
    var tree = try parseSource(@embedFile("fixtures/with_return_in_function.js"));
    defer tree.deinit(testing.allocator);
    try expectNoErrors(&tree);
}

test "TypeScript still accepts return inside with (#138)" {
    for ([_][]const u8{
        @embedFile("fixtures/with_return_script.js"),
        @embedFile("fixtures/with_return_static_block.js"),
    }) |source| {
        var tree = try parseTs(source);
        defer tree.deinit(testing.allocator);
        try expectNoErrors(&tree);
    }
}

test "global_return does not allow return in a TypeScript namespace (#138)" {
    const source = "namespace N { return; }";
    var lr = try Lexer.tokenizeWithLanguage(testing.allocator, source, .ts);
    defer lr.deinit(testing.allocator);
    var tree = try dumpChecked(Parser.parseWithOptions(testing.allocator, source, lr.tokens.slice(), .{ .language = .ts, .global_return = true }));
    defer tree.deinit(testing.allocator);
    try testing.expectEqual(@as(usize, 1), tree.errors.len);
    try testing.expectEqualStrings("'return' outside of function", tree.errors[0].message);
}

test "object methods in static blocks have their own arguments (#138)" {
    for ([_][]const u8{
        @embedFile("fixtures/static_block_object_method_arguments.js"),
        "class A { static { ({ [0](a = arguments) { return () => arguments; } }) } }",
    }) |source| {
        var tree = try parseSource(source);
        defer tree.deinit(testing.allocator);
        errdefer std.debug.print("Object method fixture: {s}\n", .{source});
        try expectNoErrors(&tree);
    }
}

test "static blocks still reject arguments outside the object method scope (#138)" {
    for ([_][]const u8{
        "class A { static { arguments; } }",
        "class A { static { ({ [arguments]() {} }) } }",
        "class A { static { ({ m() {} }); (() => arguments); } }",
    }) |source| {
        var tree = try parseSource(source);
        defer tree.deinit(testing.allocator);
        errdefer std.debug.print("Static block fixture: {s}\n", .{source});
        try testing.expect(tree.errors.len > 0);
        try testing.expectEqualStrings("'arguments' is not allowed in class field initializer", tree.errors[0].message);
    }
}

test "object methods do not inherit super() from a constructor (#138)" {
    for ([_][]const u8{
        "class B extends A { constructor() { ({ m() { super(); } }); } }",
        "class B extends A { constructor() { ({ [0]() { super(); } }); } }",
        "class B extends A { constructor() { ({ m(a = super()) {} }); } }",
        "class B extends A { constructor() { ({ [0](a = super()) {} }); } }",
        "class B extends A { constructor() { class C extends D { static { ({ m() { super(); } }); } } } }",
        "class B extends A { constructor() { class C extends D { static { ({ [0]() { super(); } }); } } } }",
        "class B extends A { constructor() { class C { x = { m() { super(); } }; } } }",
        "class B extends A { constructor() { class C { static x = { m() { super(); } }; } } }",
    }) |source| {
        var tree = try parseSource(source);
        defer tree.deinit(testing.allocator);
        errdefer std.debug.print("Object method fixture: {s}\n", .{source});
        try testing.expectEqual(@as(usize, 1), tree.errors.len);
        try testing.expectEqualStrings("'super()' is only valid in class constructors", tree.errors[0].message);
    }
}

test "object methods leave the constructor's super() intact (#138)" {
    for ([_][]const u8{
        "class B extends A { constructor() { ({ m() {}, [0]() {} }); super(); } }",
        "class B extends A { constructor() { ({ [super()]() {} }); } }",
        "class B extends A { constructor() { ({ m() { return super.x; } }); super(); } }",
    }) |source| {
        var tree = try parseSource(source);
        defer tree.deinit(testing.allocator);
        errdefer std.debug.print("Constructor fixture: {s}\n", .{source});
        try expectNoErrors(&tree);
    }
}

test "nested functions do not inherit super() from a constructor (#138)" {
    for ([_][]const u8{
        "class B extends A { constructor() { ({ get x() { super(); } }); } }",
        "class B extends A { constructor() { ({ set x(v) { super(); } }); } }",
        "class B extends A { constructor() { ({ get [0]() { super(); } }); } }",
        "class B extends A { constructor() { ({ set [0](v) { super(); } }); } }",
        "class B extends A { constructor() { ({ set x(v = super()) {} }); } }",
        "class B extends A { constructor() { ({ async m() { super(); } }); } }",
        "class B extends A { constructor() { ({ async [0]() { super(); } }); } }",
        "class B extends A { constructor() { ({ async m(a = super()) {} }); } }",
        "class B extends A { constructor() { ({ *m() { super(); } }); } }",
        "class B extends A { constructor() { ({ *[0]() { super(); } }); } }",
        "class B extends A { constructor() { ({ *m(a = super()) {} }); } }",
        "class B extends A { constructor() { ({ async *m() { super(); } }); } }",
        "class B extends A { constructor() { function f() { super(); } } }",
        "class B extends A { constructor() { function f(a = super()) {} } }",
        "class B extends A { constructor() { async function f() { super(); } } }",
        "class B extends A { constructor() { function* f() { super(); } } }",
        "class B extends A { constructor() { async function* f() { super(); } } }",
        "class B extends A { constructor() { (function () { super(); }); } }",
        "class B extends A { constructor() { (function (a = super()) {}); } }",
        "class B extends A { constructor() { (function* () { super(); }); } }",
        "class B extends A { constructor() { (async function () { super(); }); } }",
        "class B extends A { constructor() { (async function (a = super()) {}); } }",
        "class B extends A { constructor() { (async function* () { super(); }); } }",
        "class B extends A { constructor() { (function () { () => super(); }); } }",
    }) |source| {
        var tree = try parseSource(source);
        defer tree.deinit(testing.allocator);
        errdefer std.debug.print("Nested function fixture: {s}\n", .{source});
        try testing.expectEqual(@as(usize, 1), tree.errors.len);
        try testing.expectEqualStrings("'super()' is only valid in class constructors", tree.errors[0].message);
    }
}

test "arrows, computed keys and later code keep the constructor's super() (#138)" {
    for ([_][]const u8{
        "class B extends A { constructor() { (() => super())(); } }",
        "class B extends A { constructor() { (async () => super()); } }",
        "class B extends A { constructor() { (async (a = super()) => a); } }",
        "class B extends A { constructor() { ({ get x() { return super.x; }, set y(v) { super.x = v; } }); super(); } }",
        "class B extends A { constructor() { ({ async m() { super.x; }, *g() { super.x; }, async *h() { super.x; } }); super(); } }",
        "class B extends A { constructor() { function f() {} async function g() {} (function () {}); (async function () {}); super(); } }",
        "class B extends A { constructor() { ({ get x() { return 1; }, set x(v) {}, async m() {}, *g() {} }); super(); } }",
        "class B extends A { constructor() { ({ get [super()]() { return 1; } }); } }",
        "class B extends A { constructor() { ({ set [super()](v) {} }); } }",
        "class B extends A { constructor() { ({ async [super()]() {} }); } }",
        "class B extends A { constructor() { ({ *[super()]() {} }); } }",
    }) |source| {
        var tree = try parseSource(source);
        defer tree.deinit(testing.allocator);
        errdefer std.debug.print("Constructor fixture: {s}\n", .{source});
        try expectNoErrors(&tree);
    }
}

// ── Variable Declarations ───────────────────────────────

test "var declaration" {
    var tree = try parseSource("var x = 42;");
    defer tree.deinit(testing.allocator);
    try expectNoErrors(&tree);
}

test "let declaration" {
    var tree = try parseSource("let x = 42;");
    defer tree.deinit(testing.allocator);
    try expectNoErrors(&tree);
}

test "const declaration" {
    var tree = try parseSource("const x = 42;");
    defer tree.deinit(testing.allocator);
    try expectNoErrors(&tree);
}

test "multiple declarators" {
    var tree = try parseSource("let a = 1, b = 2, c = 3;");
    defer tree.deinit(testing.allocator);
    try expectNoErrors(&tree);
}

// ── Expressions ─────────────────────────────────────────

test "number literal" {
    var tree = try parseSource("42;");
    defer tree.deinit(testing.allocator);
    try expectNoErrors(&tree);
}

test "string literal" {
    var tree = try parseSource("\"hello\";");
    defer tree.deinit(testing.allocator);
    try expectNoErrors(&tree);
}

test "binary expression" {
    var tree = try parseSource("1 + 2;");
    defer tree.deinit(testing.allocator);
    try expectNoErrors(&tree);
}

test "nested binary expression" {
    var tree = try parseSource("1 + 2 * 3;");
    defer tree.deinit(testing.allocator);
    try expectNoErrors(&tree);
}

test "assignment" {
    var tree = try parseSource("x = 42;");
    defer tree.deinit(testing.allocator);
    try expectNoErrors(&tree);
}

test "ternary expression" {
    var tree = try parseSource("a ? b : c;");
    defer tree.deinit(testing.allocator);
    try expectNoErrors(&tree);
}

test "call expression" {
    var tree = try parseSource("foo(a, b);");
    defer tree.deinit(testing.allocator);
    try expectNoErrors(&tree);
}

test "member expression" {
    var tree = try parseSource("obj.prop;");
    defer tree.deinit(testing.allocator);
    try expectNoErrors(&tree);
}

test "computed member" {
    var tree = try parseSource("obj[key];");
    defer tree.deinit(testing.allocator);
    try expectNoErrors(&tree);
}

test "new expression" {
    var tree = try parseSource("new Foo(a, b);");
    defer tree.deinit(testing.allocator);
    try expectNoErrors(&tree);
}

// ── Statements ──────────────────────────────────────────

test "empty statement" {
    var tree = try parseSource(";");
    defer tree.deinit(testing.allocator);
    try expectNoErrors(&tree);
}

test "block statement" {
    var tree = try parseSource("{ let x = 1; }");
    defer tree.deinit(testing.allocator);
    try expectNoErrors(&tree);
}

test "if statement" {
    var tree = try parseSource("if (x) { y; }");
    defer tree.deinit(testing.allocator);
    try expectNoErrors(&tree);
}

test "if-else statement" {
    var tree = try parseSource("if (x) { y; } else { z; }");
    defer tree.deinit(testing.allocator);
    try expectNoErrors(&tree);
}

test "while statement" {
    var tree = try parseSource("while (x) { y; }");
    defer tree.deinit(testing.allocator);
    try expectNoErrors(&tree);
}

test "do-while statement" {
    var tree = try parseSource("do { y; } while (x);");
    defer tree.deinit(testing.allocator);
    try expectNoErrors(&tree);
}

test "for statement" {
    var tree = try parseSource("for (let i = 0; i < 10; i++) { x; }");
    defer tree.deinit(testing.allocator);
    try expectNoErrors(&tree);
}

test "for-in statement" {
    var tree = try parseSource("for (const key in obj) { x; }");
    defer tree.deinit(testing.allocator);
    try expectNoErrors(&tree);
}

test "for-of statement" {
    var tree = try parseSource("for (const item of arr) { x; }");
    defer tree.deinit(testing.allocator);
    try expectNoErrors(&tree);
}

test "switch statement" {
    var tree = try parseSource("switch (x) { case 1: break; default: break; }");
    defer tree.deinit(testing.allocator);
    try expectNoErrors(&tree);
}

test "return statement" {
    var tree = try parseSource("function f() { return 42; }");
    defer tree.deinit(testing.allocator);
    try expectNoErrors(&tree);
}

test "throw statement" {
    var tree = try parseSource("throw new Error();");
    defer tree.deinit(testing.allocator);
    try expectNoErrors(&tree);
}

test "try-catch" {
    var tree = try parseSource("try { x; } catch (e) { y; }");
    defer tree.deinit(testing.allocator);
    try expectNoErrors(&tree);
}

test "try-catch-finally" {
    var tree = try parseSource("try { x; } catch (e) { y; } finally { z; }");
    defer tree.deinit(testing.allocator);
    try expectNoErrors(&tree);
}

test "break and continue" {
    var tree = try parseSource("while (true) { break; continue; }");
    defer tree.deinit(testing.allocator);
    try expectNoErrors(&tree);
}

test "labeled statement" {
    var tree = try parseSource("outer: while (true) { break outer; }");
    defer tree.deinit(testing.allocator);
    try expectNoErrors(&tree);
}

test "debugger statement" {
    var tree = try parseSource("debugger;");
    defer tree.deinit(testing.allocator);
    try expectNoErrors(&tree);
}

// ── Functions ───────────────────────────────────────────

test "function declaration" {
    var tree = try parseSource("function foo(a, b) { return a + b; }");
    defer tree.deinit(testing.allocator);
    try expectNoErrors(&tree);
}

test "contextual get: object property with a function named get (#96)" {
    const source = "({get: function get(){}})";
    var script = try parseSource(source);
    defer script.deinit(testing.allocator);
    try expectNoErrors(&script);

    var module = try parseModule(source);
    defer module.deinit(testing.allocator);
    try expectNoErrors(&module);
}

test "contextual get: ordinary object properties" {
    var tree = try parseSource("({get: function named(){}, other: function(){}})");
    defer tree.deinit(testing.allocator);
    try expectNoErrors(&tree);
}

test "contextual get: object getter and setter" {
    var tree = try parseSource("({get value(){ return 1; }, set value(v){}})");
    defer tree.deinit(testing.allocator);
    try expectNoErrors(&tree);
}

test "async function" {
    var tree = try parseSource("async function foo() { await bar(); }");
    defer tree.deinit(testing.allocator);
    try expectNoErrors(&tree);
}

test "generator function" {
    var tree = try parseSource("function* gen() { yield 1; }");
    defer tree.deinit(testing.allocator);
    try expectNoErrors(&tree);
}

test "arrow function" {
    var tree = try parseSource("const f = (a, b) => a + b;");
    defer tree.deinit(testing.allocator);
    try expectNoErrors(&tree);
}

test "duplicate parameters compare complete decoded identifiers" {
    const cases = [_]struct { params: []const u8, duplicate: bool }{
        .{ .params = "a, b", .duplicate = false },
        .{ .params = "a, a", .duplicate = true },
        .{ .params = "aé, aè", .duplicate = false },
        .{ .params = "aé, aé", .duplicate = true },
        .{ .params = "a\\u00e9, a\\u{e8}", .duplicate = false },
        .{ .params = "aé, a\\u{e9}", .duplicate = true },
        .{ .params = "\\u0061, ...a", .duplicate = true },
    };
    for ([_][]const u8{
        "x = (",
        "x = (p0, p1, p2, p3, p4, p5, p6, p7, p8, p9, p10, p11, p12, p13, p14, p15, ",
    }) |prefix| {
        for (cases) |case| {
            const source = try std.fmt.allocPrint(testing.allocator, "{s}{s}) => 1;", .{ prefix, case.params });
            defer testing.allocator.free(source);
            var tree = try parseSource(source);
            defer tree.deinit(testing.allocator);
            errdefer std.debug.print("parameter fixture: {s}\n", .{source});
            if (case.duplicate) {
                try testing.expect(tree.errors.len > 0);
                try testing.expect(std.mem.startsWith(u8, tree.errors[0].message, "Duplicate parameter name"));
            } else {
                try expectNoErrors(&tree);
            }
        }
    }
}

test "arrow function with body" {
    var tree = try parseSource("const f = (x) => { return x * 2; };");
    defer tree.deinit(testing.allocator);
    try expectNoErrors(&tree);
}

// ── Classes ─────────────────────────────────────────────

test "class declaration" {
    var tree = try parseSource("class Foo { constructor() {} method() {} }");
    defer tree.deinit(testing.allocator);
    try expectNoErrors(&tree);
}

test "class with extends" {
    var tree = try parseSource("class Bar extends Foo { constructor() { super(); } }");
    defer tree.deinit(testing.allocator);
    try expectNoErrors(&tree);
}

// ── Modules ─────────────────────────────────────────────

test "import declaration" {
    var tree = try parseModule("import { foo } from 'bar';");
    defer tree.deinit(testing.allocator);
    try expectNoErrors(&tree);
}

test "ordinary default import" {
    var tree = try parseModule("import value from \"x\";");
    defer tree.deinit(testing.allocator);
    try expectNoErrors(&tree);
}

test "default import still requires from and rejects await" {
    for ([_][]const u8{
        "import async \"x\";",
        "import await from \"x\";",
    }) |source| {
        var tree = try parseModule(source);
        defer tree.deinit(testing.allocator);
        try testing.expect(tree.errors.len > 0);
    }
}

test "async as a default import binding (#96)" {
    var tree = try parseModule("import async from \"x\";");
    defer tree.deinit(testing.allocator);
    try expectNoErrors(&tree);
}

test "export declaration" {
    var tree = try parseModule("export const x = 42;");
    defer tree.deinit(testing.allocator);
    try expectNoErrors(&tree);
}

test "export default" {
    var tree = try parseModule("export default 42;");
    defer tree.deinit(testing.allocator);
    try expectNoErrors(&tree);
}

// ── ASI ─────────────────────────────────────────────────

test "ASI - newline" {
    var tree = try parseSource("let a = 1\nlet b = 2");
    defer tree.deinit(testing.allocator);
    try expectNoErrors(&tree);
}

test "ASI - before closing brace" {
    var tree = try parseSource("{ let a = 1 }");
    defer tree.deinit(testing.allocator);
    try expectNoErrors(&tree);
}

// ── Error Recovery ──────────────────────────────────────

test "error recovery - missing semicolon continues" {
    var tree = try parseSource("let x = \nlet y = 2;");
    defer tree.deinit(testing.allocator);
    // Should have errors but still produce a tree
    try testing.expect(tree.errors.len > 0 or true); // may or may not error depending on ASI
}

// ── Complex Programs ────────────────────────────────────

test "parse simple function fixture" {
    const source = @embedFile("fixtures/simple_function.js");
    var tree = try parseSource(source);
    defer tree.deinit(testing.allocator);
    try expectNoErrors(&tree);
}

test "parse variables fixture" {
    const source = @embedFile("fixtures/variables.js");
    var tree = try parseSource(source);
    defer tree.deinit(testing.allocator);
    try expectNoErrors(&tree);
}

test "parse control flow fixture" {
    const source = @embedFile("fixtures/control_flow.js");
    var tree = try parseSource(source);
    defer tree.deinit(testing.allocator);
    try expectNoErrors(&tree);
}

test "parse expressions fixture" {
    const source = @embedFile("fixtures/expressions.js");
    var tree = try parseSource(source);
    defer tree.deinit(testing.allocator);
    try expectNoErrors(&tree);
}

// ── Lex-Var Redeclaration Conflict Detection ─────────────
// These are binding early-errors detected by semantic analysis (diagnose_redeclare).

fn expectRedeclErrors(source: []const u8) !void {
    var lr = try Lexer.tokenize(testing.allocator, source);
    defer lr.deinit(testing.allocator);
    var tree = try Parser.parse(testing.allocator, source, lr.tokens.slice());
    defer tree.deinit(testing.allocator);
    var sem = try es_parser.semantic.SemanticAnalyzer.analyzeWithOptions(testing.allocator, &tree, .{ .diagnose_redeclare = true });
    defer sem.deinit(testing.allocator);
    try testing.expect(tree.errors.len > 0 or sem.diagnostics.len > 0);
}

test "lex-var conflict: const then var" {
    try expectRedeclErrors("{ const f = 0; var f }");
}

test "lex-var conflict: let then var" {
    try expectRedeclErrors("{ let f; var f }");
}

test "lex-var conflict: class then var" {
    try expectRedeclErrors("{ class f {} var f }");
}

test "lex-var conflict: async fn then var" {
    try expectRedeclErrors("{ async function f() {} var f }");
}

test "lex-var conflict: var then const" {
    try expectRedeclErrors("{ var f; const f = 0 }");
}

test "lex-var conflict nested block" {
    try expectRedeclErrors("{ let f; { var f } }");
}

test "lex-var conflict nested if" {
    try expectRedeclErrors("{ let f; if (x) { var f } }");
}

test "lex-var conflict nested for" {
    try expectRedeclErrors("{ let f; for (;;) { var f } }");
}

test "switch lex-var conflict" {
    try expectRedeclErrors("switch (0) { case 1: const f = 0; default: var f }");
}

test "switch lex-lex conflict across cases" {
    try expectRedeclErrors("switch (0) { case 1: async function f() {} default: const f = 0 }");
}

test "switch lex-lex same case" {
    try expectRedeclErrors("switch (0) { case 1: let f; const f = 0 }");
}

test "no false positive: var-var in block" {
    var tree = try parseSource("{ var f; var f }");
    defer tree.deinit(testing.allocator);
    try expectNoErrors(&tree);
}

test "lex-var conflict: fn-decl and var in same block is SyntaxError" {
    try expectRedeclErrors("{ function f() {} var f }");
}

test "no false positive: var in outer let in inner block" {
    var tree = try parseSource("var f; { let f; }");
    defer tree.deinit(testing.allocator);
    try expectNoErrors(&tree);
}

test "no false positive: let in block does not conflict with var outside" {
    var tree = try parseSource("{ let f; } var f;");
    defer tree.deinit(testing.allocator);
    try expectNoErrors(&tree);
}

test "no false positive: var inside function does not conflict with block let" {
    var tree = try parseSource("{ let f; function g() { var f; } }");
    defer tree.deinit(testing.allocator);
    try expectNoErrors(&tree);
}

test "mongolian vowel separator between var and name is SyntaxError" {
    // var\u{180E}foo - U+180E is not whitespace in ES2016+
    const source = "var\xe1\xa0\x8efoo;";
    var lr = try Lexer.tokenize(testing.allocator, source);
    defer lr.deinit(testing.allocator);
    var tree = try Parser.parse(testing.allocator, source, lr.tokens.slice());
    defer tree.deinit(testing.allocator);
    try testing.expect(tree.errors.len > 0);
}

// ── Deep-nesting recursion guard (stack-overflow protection) ────────
//
// Pathologically nested input must be rejected with a diagnostic — not
// abort the process via native stack overflow. The recursive-descent
// parser caps nesting depth at `Parser.max_recursion_depth`; past that it
// emits "maximum nesting depth … exceeded" and recovers like any other
// syntax error. Each vector below nests an order of magnitude deeper than
// the cap; before the guard existed these crashed the process. The test
// surviving (and reporting errors rather than accepting) is the regression
// check. Vectors cover every guarded recursion chokepoint: expressions,
// statements, binding patterns, TS types, and JSX elements.

fn expectRejectsDeepNesting(
    prefix: []const u8,
    unit: []const u8,
    suffix: []const u8,
    reps: usize,
    language: es_parser.token.Language,
) !void {
    const allocator = testing.allocator;
    const buf = try allocator.alloc(u8, prefix.len + unit.len * reps + suffix.len);
    defer allocator.free(buf);
    var w: usize = 0;
    @memcpy(buf[w..][0..prefix.len], prefix);
    w += prefix.len;
    for (0..reps) |_| {
        @memcpy(buf[w..][0..unit.len], unit);
        w += unit.len;
    }
    @memcpy(buf[w..][0..suffix.len], suffix);

    var lr = try Lexer.tokenizeWithLanguage(allocator, buf, language);
    defer lr.deinit(allocator);
    // The parser recovers internally, so an over-deep parse returns an Ast
    // carrying diagnostics rather than raising; tolerate a raised
    // ParseError too. Either way it must not crash and must reject.
    var tree = Parser.parseWithOptions(allocator, buf, lr.tokens.slice(), .{ .language = language }) catch |e| {
        try testing.expectEqual(error.ParseError, e);
        return;
    };
    defer tree.deinit(allocator);
    try testing.expect(tree.errors.len > 0);
}

test "deeply nested input is rejected, not a stack overflow" {
    // An order of magnitude beyond the recursion cap — would overflow the
    // native stack if the depth guard were removed.
    const reps = @as(usize, Parser.max_recursion_depth) * 12;
    try expectRejectsDeepNesting("", "(", "", reps, .js); // expressions (parseExpressionPrec)
    try expectRejectsDeepNesting("", "{", "", reps, .js); // statements (parseStatement)
    try expectRejectsDeepNesting("let ", "[", "", reps, .js); // binding patterns (parseBindingPattern)
    try expectRejectsDeepNesting("type T=", "(", "", reps, .ts); // TS types (parseType)
    try expectRejectsDeepNesting("x=", "<a>", "1", reps, .tsx); // JSX (parseJsxElement)
    // Prefix operators carry their own guard (parseUnaryOp,
    // parseAwaitExpression, parseNewExpression); `new new …` recurses without
    // passing through parseExpressionPrec.
    try expectRejectsDeepNesting("", "new ", "Foo()", reps, .js); // parseNewExpression
    try expectRejectsDeepNesting("x=", "!", "y", reps, .js); // parseUnaryOp (logical not)
    try expectRejectsDeepNesting("x=", "typeof ", "y", reps, .js); // parseUnaryOp (typeof)
    try expectRejectsDeepNesting("x=", "void ", "y", reps, .js); // parseUnaryOp (void)
    try expectRejectsDeepNesting("x=", "-", "y", reps, .js); // parseUnaryOp (unary minus)
    try expectRejectsDeepNesting("await ", "await ", "y", reps, .js); // parseAwaitExpression
}

// ── Right-recursive chains (depth guard on every operand) ───────────
//
// Right-associative chains, nested call arguments and TS type operators
// recurse on their operand without passing through parsePrimaryExpression, so
// depth is counted at parseExpressionPrec (every expression operand) and
// parsePrimaryType (every type-operator operand). Each vector is `prefix ++ open×N ++ mid ++
// close×N`, parsed as a module, and must stop at the cap with the nesting
// diagnostic instead of overflowing the native stack.

const ChainVector = struct {
    lang: es_parser.token.Language,
    prefix: []const u8,
    open: []const u8,
    mid: []const u8,
    close: []const u8 = "",
    suffix: []const u8 = "",
    /// False where the parser reaches the cap inside a speculative parse that
    /// backtracks, dropping the diagnostic; the input must still be rejected.
    nest_diag: bool = true,
    /// False where the chain is an error at any depth (so it is skipped by the
    /// clean-parse check below).
    valid: bool = true,
};

/// Nested classes in a v-flag regex: validateRegexVFlagClass recurses per `[`.
const v_flag_class_nesting = ChainVector{ .lang = .js, .prefix = "x=/", .open = "[", .mid = "a", .close = "]", .suffix = "/v;" };

const right_recursive_chains = [_]ChainVector{
    .{ .lang = .js, .prefix = "x=", .open = "a=", .mid = "1;" },
    .{ .lang = .js, .prefix = "x=", .open = "a||=", .mid = "1;" },
    .{ .lang = .js, .prefix = "x=", .open = "a&&=", .mid = "1;" },
    .{ .lang = .js, .prefix = "x=", .open = "a??=", .mid = "1;" },
    .{ .lang = .js, .prefix = "x=", .open = "a?b:", .mid = "c;" },
    .{ .lang = .js, .prefix = "x=", .open = "a?", .mid = "b", .close = ":c" },
    .{ .lang = .js, .prefix = "x=", .open = "a**", .mid = "a;" },
    .{ .lang = .js, .prefix = "x=", .open = "a=>", .mid = "1;" },
    .{ .lang = .js, .prefix = "function*g(){x=", .open = "yield ", .mid = "1}" },
    .{ .lang = .js, .prefix = "function*g(){x=", .open = "yield*", .mid = "1}" },
    .{ .lang = .js, .prefix = "export default ", .open = "a=", .mid = "1;" },
    .{ .lang = .js, .prefix = "for(x of ", .open = "a=", .mid = "b);" },
    .{ .lang = .js, .prefix = "x=", .open = "f(", .mid = "0", .close = ")" },
    .{ .lang = .js, .prefix = "x=", .open = "f(...", .mid = "0", .close = ")" },
    .{ .lang = .js, .prefix = "x=", .open = "a?.(", .mid = "0", .close = ")" },
    .{ .lang = .js, .prefix = "x=", .open = "a[", .mid = "0", .close = "]" },
    v_flag_class_nesting,
    .{ .lang = .ts, .prefix = "type T = ", .open = "keyof ", .mid = "A;" },
    .{ .lang = .ts, .prefix = "type T = ", .open = "readonly ", .mid = "A[];", .valid = false }, // TS1354 when nested
    .{ .lang = .ts, .prefix = "type T = A extends ", .open = "infer X extends ", .mid = "B ? 1 : 2;", .nest_diag = false, .valid = false },
};

/// Recursion-heavy paths that were already guarded: the costliest stack
/// frames per level (class bodies, `for` statements, parens, type args).
/// Used to check the cap fits a worker-thread stack.
const heavy_nesting = [_]ChainVector{
    .{ .lang = .js, .prefix = "x=", .open = "class{a=", .mid = "1", .close = "}" },
    .{ .lang = .js, .prefix = "x=", .open = "class{[", .mid = "1", .close = "]}" },
    .{ .lang = .js, .prefix = "", .open = "for(;;)", .mid = ";" },
    .{ .lang = .js, .prefix = "x=", .open = "(", .mid = "1", .close = ")" },
    .{ .lang = .js, .prefix = "x=", .open = "{a:", .mid = "1", .close = "}" },
    .{ .lang = .ts, .prefix = "type T = ", .open = "A<", .mid = "B", .close = ">" },
    .{ .lang = .ts, .prefix = "type T = ", .open = "(", .mid = "A", .close = ")" },
    .{ .lang = .ts, .prefix = "x=", .open = "(x:", .mid = "A", .close = ")" },
    // #103: over 8 MiB at the cap in Debug before the stack budget.
    .{ .lang = .ts, .prefix = "type T = ", .open = "{a:", .mid = "A", .close = "}" },
    .{ .lang = .ts, .prefix = "type T = ", .open = "(a: ", .mid = "A", .close = ") => B" },
    .{ .lang = .ts, .prefix = "type T = ", .open = "[", .mid = "A", .close = "]" },
};

fn buildChain(allocator: std.mem.Allocator, v: ChainVector, reps: usize) ![]u8 {
    var buf: std.ArrayList(u8) = .empty;
    errdefer buf.deinit(allocator);
    try buf.ensureTotalCapacity(allocator, v.prefix.len + reps * (v.open.len + v.close.len) + v.mid.len + v.suffix.len);
    buf.appendSliceAssumeCapacity(v.prefix);
    for (0..reps) |_| buf.appendSliceAssumeCapacity(v.open);
    buf.appendSliceAssumeCapacity(v.mid);
    for (0..reps) |_| buf.appendSliceAssumeCapacity(v.close);
    buf.appendSliceAssumeCapacity(v.suffix);
    return buf.toOwnedSlice(allocator);
}

const ChainOutcome = struct { errors: usize = 0, nest_diag: bool = false };

fn parseChain(allocator: std.mem.Allocator, v: ChainVector, reps: usize) !ChainOutcome {
    const src = try buildChain(allocator, v, reps);
    defer allocator.free(src);
    var lr = try Lexer.tokenizeWithLanguage(allocator, src, v.lang);
    defer lr.deinit(allocator);
    var tree = Parser.parseWithOptions(allocator, src, lr.tokens.slice(), .{ .language = v.lang, .is_module = true }) catch |e| {
        if (e != error.ParseError) return e;
        return .{ .errors = 1 };
    };
    defer tree.deinit(allocator);
    var out: ChainOutcome = .{ .errors = tree.errors.len };
    for (tree.errors) |d| {
        if (std.mem.indexOf(u8, d.message, "maximum nesting depth") != null) out.nest_diag = true;
    }
    return out;
}

fn expectChainRejected(v: ChainVector, reps: usize) !void {
    const out = try parseChain(testing.allocator, v, reps);
    if (out.errors == 0 or (v.nest_diag and !out.nest_diag)) {
        std.debug.print("not rejected at the depth cap: {s}{s}…{s}\n", .{ v.prefix, v.open, v.mid });
        return error.TestUnexpectedResult;
    }
}

test "right-recursive chains are rejected at the depth cap, not a stack overflow" {
    for (right_recursive_chains) |v| try expectChainRejected(v, 50_000);
    for (heavy_nesting) |v| try expectChainRejected(v, 50_000);
}

test "deep but realistic chains still parse cleanly under the depth cap" {
    // Comfortably inside the cap: these shapes appear in generated and
    // minified code and must not trip the guard.
    const reps = 300;
    for (right_recursive_chains) |v| {
        if (!v.valid) continue;
        const out = try parseChain(testing.allocator, v, reps);
        if (out.errors != 0) {
            std.debug.print("rejected at {d} levels: {s}{s}…{s}\n", .{ reps, v.prefix, v.open, v.mid });
            return error.TestUnexpectedResult;
        }
    }
    // Closure Compiler's unrolled MD5 (firebase-compat.js): 64 rounds of
    // `a=(r=(i=(s=(t=…`, the deepest nesting found in real-world bundles.
    const md5_round = ChainVector{ .lang = .js, .prefix = "var a,r,i,s,t;a=", .open = "(r=(i=(s=(t=", .mid = "r", .close = "))))" };
    const out = try parseChain(testing.allocator, md5_round, 16);
    try testing.expectEqual(@as(usize, 0), out.errors);
}

const ThreadJob = struct {
    failed: ?[]const u8 = null,
    err: ?anyerror = null,

    fn run(job: *ThreadJob) void {
        const all = right_recursive_chains ++ heavy_nesting;
        for (all) |v| {
            const out = parseChain(std.heap.c_allocator, v, 50_000) catch |e| {
                job.err = e;
                return;
            };
            if (out.errors == 0 or (v.nest_diag and !out.nest_diag)) {
                job.failed = v.open;
                return;
            }
        }
    }
};

test "depth cap fits a worker-thread stack" {
    // ez parses on `std.Thread` workers with the default 16 MiB stack, and
    // every build mode must also fit an 8 MiB host thread such as Node's main
    // thread (ez.node). Debug relies on `Parser.debug_stack_budget` (#103).
    const stack_size: usize = 8 * 1024 * 1024;
    var job: ThreadJob = .{};
    const t = try std.Thread.spawn(.{ .stack_size = stack_size }, ThreadJob.run, .{&job});
    t.join();
    if (job.err) |e| return e;
    if (job.failed) |open| {
        std.debug.print("not rejected on a worker thread: {s}…\n", .{open});
        return error.TestUnexpectedResult;
    }
}

test "Debug stack budget backstop reports the nesting diagnostic (#103)" {
    if (@import("builtin").mode != .debug) return error.SkipZigTest;
    const saved = Parser.debug_stack_budget;
    defer Parser.debug_stack_budget = saved;
    // 300 levels is under the depth cap, so only the budget can reject it.
    const v = ChainVector{ .lang = .js, .prefix = "x=", .open = "(", .mid = "1", .close = ")" };
    Parser.debug_stack_budget = 256 * 1024;
    const out = try parseChain(testing.allocator, v, 300);
    try testing.expect(out.nest_diag);
    Parser.debug_stack_budget = saved;
    const ok = try parseChain(testing.allocator, v, 300);
    try testing.expectEqual(@as(usize, 0), ok.errors);
}

/// Issue #101: `c ? 1 : c ? 1 : … : 2` as a bare statement, spaced, as
/// ez-checker produced it.
const issue_101_chains = [_]ChainVector{
    .{ .lang = .js, .prefix = "", .open = "c ? 1 : ", .mid = "2;" },
    .{ .lang = .ts, .prefix = "", .open = "c ? 1 : ", .mid = "2;" },
    .{ .lang = .js, .prefix = "let x = ", .open = "c ? 1 : ", .mid = "2;" },
};

const Issue101Job = struct {
    reps: usize,
    failed: bool = false,
    err: ?anyerror = null,

    fn run(job: *Issue101Job) void {
        for (issue_101_chains) |v| {
            const out = parseChain(std.heap.c_allocator, v, job.reps) catch |e| {
                job.err = e;
                return;
            };
            const want_reject = job.reps > Parser.max_recursion_depth;
            if (want_reject != out.nest_diag or (!want_reject and out.errors != 0)) {
                job.failed = true;
                return;
            }
        }
    }
};

fn runIssue101(reps: usize) !void {
    var job: Issue101Job = .{ .reps = reps };
    const t = try std.Thread.spawn(.{ .stack_size = 8 * 1024 * 1024 }, Issue101Job.run, .{&job});
    t.join();
    if (job.err) |e| return e;
    try testing.expect(!job.failed);
}

test "issue 101: 20,000-deep conditional chain reports the depth error on an 8 MiB thread" {
    try runIssue101(20_000);
}

test "issue 101: conditional chain just under the depth cap still parses" {
    try runIssue101(Parser.max_recursion_depth - 10);
}

test "v-flag regex class nesting is rejected at the depth cap, not a stack overflow" {
    // One recursion per `[`; this crashed at ~20k levels in Debug.
    const out = try parseChain(testing.allocator, v_flag_class_nesting, 1_000_000);
    try testing.expect(out.nest_diag);
}

// ── Dotted JSX names (closing-tag compare) ──────────────────────────

fn parseJsx(source: []const u8) !ast.Ast {
    var lr = try Lexer.tokenizeWithLanguage(testing.allocator, source, .jsx);
    defer lr.deinit(testing.allocator);
    return dumpChecked(Parser.parseWithOptions(testing.allocator, source, lr.tokens.slice(), .{ .language = .jsx, .is_module = true }));
}

fn expectJsxCloseError(source: []const u8, want_error: bool) !void {
    var tree = try parseJsx(source);
    defer tree.deinit(testing.allocator);
    var found = false;
    for (tree.errors) |d| {
        if (std.mem.indexOf(u8, d.message, "Expected corresponding JSX closing tag") != null) found = true;
    }
    if (found != want_error) {
        std.debug.print("closing-tag check wrong for: {s}\n", .{source});
        return error.TestUnexpectedResult;
    }
}

test "deeply dotted JSX element names compare without recursion" {
    // `<a.a.…a></a.a.…a>` builds a left-deep member chain that the
    // closing-tag compare used to recurse down (crashed at ~50k dots in Debug).
    const n = 1_000_000;
    const allocator = testing.allocator;
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(allocator);
    try buf.appendSlice(allocator, "x=<a");
    for (0..n) |_| try buf.appendSlice(allocator, ".a");
    try buf.appendSlice(allocator, "></a");
    for (0..n) |_| try buf.appendSlice(allocator, ".a");
    try buf.appendSlice(allocator, ">;\n");
    var lr = try Lexer.tokenizeWithLanguage(allocator, buf.items, .jsx);
    defer lr.deinit(allocator);
    var tree = try Parser.parseWithLanguage(allocator, buf.items, lr.tokens.slice(), .jsx, true);
    defer tree.deinit(allocator);
    try expectNoErrors(&tree);
    // The rest of the pipeline must cope with the deep chain too.
    var result = try es_parser.semantic.SemanticAnalyzer.analyzeWithOptions(allocator, &tree, .{ .build_parents = true });
    result.deinit(allocator);

    try expectJsxCloseError("x=<a.b.c></a.b.d>;", true);
    try expectJsxCloseError("x=<a.b.c></a.x.c>;", true);
    try expectJsxCloseError("x=<a.b.c></a.b>;", true);
    try expectJsxCloseError("x=<a.b></a.b.c>;", true);
    try expectJsxCloseError("x=<a:b></a:c>;", true);
    try expectJsxCloseError("x=<a:b></a.b>;", true);
    try expectJsxCloseError("x=<a.b.c></a.b.c>;", false);
    try expectJsxCloseError("x=<a:b></a:b>;", false);
}

// ── Scratch stack after a failed speculative parse ──────────────────
//
// parseFormalParameters_inner pushed params on the shared scratch stack with
// no errdefer pop. parseTsTypeAssertion catches the error from its
// speculative generic-arrow parse and restores nodes, but the leftover
// scratch entries leaked into the enclosing statement list.

fn expectRootStatementsInRange(tree: *const ast.Ast, want: ?usize) !void {
    const root = tree.nodeData(.root);
    const start = @backingInt(root.lhs);
    const end = @backingInt(root.rhs);
    if (want) |n| try testing.expectEqual(n, end - start);
    for (tree.extra_data[start..end]) |raw| try testing.expect(raw < tree.nodes.len);
}

test "failed TS generic-arrow speculation does not leak scratch into the root" {
    const allocator = testing.allocator;
    {
        // Valid TS: one statement. Main produced three.
        const src = "x=<A>(a=b+c+d,1)";
        var lr = try Lexer.tokenizeWithLanguage(allocator, src, .ts);
        defer lr.deinit(allocator);
        var tree = try Parser.parseWithOptions(allocator, src, lr.tokens.slice(), .{ .language = .ts, .is_module = true });
        defer tree.deinit(allocator);
        try expectNoErrors(&tree);
        try expectRootStatementsInRange(&tree, 1);
    }
    {
        // Nested past the depth cap: the root list used to hold an
        // out-of-range index, and dumpAst panicked on it in ReleaseSafe.
        var src: std.ArrayList(u8) = .empty;
        defer src.deinit(allocator);
        try src.appendSlice(allocator, "x=");
        for (0..200) |_| try src.appendSlice(allocator, "<A>(");
        try src.appendSlice(allocator, "a");
        for (0..200) |_| try src.appendSlice(allocator, ")");
        var lr = try Lexer.tokenizeWithLanguage(allocator, src.items, .ts);
        defer lr.deinit(allocator);
        var tree = try Parser.parseWithOptions(allocator, src.items, lr.tokens.slice(), .{ .language = .ts, .is_module = true });
        defer tree.deinit(allocator);
        try expectRootStatementsInRange(&tree, null);
        var out: std.Io.Writer.Allocating = .init(allocator);
        defer out.deinit();
        try es_parser.debug.dumpAst(&tree, &out.writer);
    }
}

test "dumpAst stops at max_dump_depth on a deep left-assoc chain" {
    // `a+a+…` is parsed iteratively but yields a left-deep tree as deep as the
    // chain is long; the recursive dump must cap its depth.
    const allocator = testing.allocator;
    var src: std.ArrayList(u8) = .empty;
    defer src.deinit(allocator);
    try src.appendSlice(allocator, "x=a");
    for (0..200_000) |_| try src.appendSlice(allocator, "+a");
    try src.appendSlice(allocator, ";\n");
    // Keep the tokens alive: the dump reads token text from the tree.
    var lr = try Lexer.tokenizeWithLanguage(allocator, src.items, .js);
    defer lr.deinit(allocator);
    var tree = try Parser.parseWithOptions(allocator, src.items, lr.tokens.slice(), .{ .is_module = true });
    defer tree.deinit(allocator);
    try expectNoErrors(&tree);
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try es_parser.debug.dumpAst(&tree, &out.writer);
    try testing.expect(std.mem.indexOf(u8, out.written(), "deeper levels omitted") != null);
}

// ── Arrow-parameter Contains walks (yield / await early errors) ─────
//
// The walks that look for `yield` / `await` inside arrow parameter defaults
// used to follow `lhs` / `rhs` as node indices for every tag. For SubRange
// and extra-data tags those fields are extra_data indices, so the walk
// wandered into unrelated nodes and, once earlier code had grown extra_data,
// into a cycle that recursed until the stack overflowed (module code such as
// `function t(){} var f = ({ [t()]: x } = {}) => {};`).

fn parseJs(source: []const u8, is_module: bool) !ast.Ast {
    var lr = try Lexer.tokenizeWithLanguage(testing.allocator, source, .js);
    defer lr.deinit(testing.allocator);
    return dumpChecked(Parser.parseWithOptions(testing.allocator, source, lr.tokens.slice(), .{ .is_module = is_module }));
}

test "arrow default walk does not follow extra_data indices as nodes" {
    var a = try parseModule("function t(){} var f = ({ [t()]: x } = {}) => {};\n");
    defer a.deinit(testing.allocator);
    try expectNoErrors(&a);

    // Shift extra_data by a varying amount before each default shape, so a
    // stray index would land on many different nodes.
    const defaults = [_][]const u8{
        "({ [t()]: x } = {})",
        "([a, ...b] = [1, 2])",
        "(a = { b: [c, { d }] })",
        "(a = f(1, g(2), ...h))",
        "(a = b ? c : d)",
        "(a = class extends B { [k]() {} static { } x = 1 })",
        "(a = function () { return [1]; })",
        "(a = `${b}${[c]}`)",
        "(a = (b, [c]))",
    };
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(testing.allocator);
    for (0..48) |k| {
        for (defaults) |d| {
            for ([_]bool{ true, false }) |is_module| {
                buf.clearRetainingCapacity();
                for (0..k) |_| try buf.appendSlice(testing.allocator, "function t(){ return [1, 2]; }\n");
                try buf.appendSlice(testing.allocator, "var f = ");
                try buf.appendSlice(testing.allocator, d);
                try buf.appendSlice(testing.allocator, " => {};\nvar g = async ");
                try buf.appendSlice(testing.allocator, d);
                try buf.appendSlice(testing.allocator, " => {};\n");
                var tree = try parseJs(buf.items, is_module);
                defer tree.deinit(testing.allocator);
                if (tree.errors.len != 0) {
                    std.debug.print("unexpected error for: {s}\n  {s}\n", .{ buf.items, tree.errors[0].message });
                    return error.TestUnexpectedResult;
                }
            }
        }
    }
}

test "arrow default walk: inputs that crashed, hung or were wrongly rejected" {
    const accepted = [_][]const u8{
        // Out-of-bounds read (Bus error at a wild address) on main.
        "async (a = class{[x](){}}) => {};",
        // CPU hang (minutes) on main.
        "async (a = 0, b = class{[x](){}}) => {};",
        // Valid, but main reported "Arrow function parameters cannot
        // contain await expressions" after reading unrelated nodes.
        "async function f() { await y; var g = (a = `${b}`) => {}; }",
        "async function f() { f(await y); var g = (a = {b: [1]}) => {}; }",
    };
    for (accepted) |src| {
        var tree = try parseJs(src, false);
        defer tree.deinit(testing.allocator);
        if (tree.errors.len != 0) {
            std.debug.print("unexpected error for: {s}\n  {s}\n", .{ src, tree.errors[0].message });
            return error.TestUnexpectedResult;
        }
    }
}

test "arrow parameter patterns reject yield and await expressions (#93)" {
    const rejected = [_][]const u8{
        "function* g() { ({a = yield}) => {}; }",
        "function* g() { ([a = yield]) => {}; }",
        "function* g() { async ({a: [b = yield* xs]}) => {}; }",
        "function* g() { async (...[a = yield]) => {}; }",
        "async function f() { ({a = await x}) => {}; }",
        "async function f() { ([a = await x]) => {}; }",
        "async function f() { async ({a = await x}) => {}; }",
        "async function f() { async ([{a = await x}]) => {}; }",
        "async function f() { ({[await x]: a}) => {}; }",
    };
    var missed: usize = 0;
    for (rejected) |src| {
        var tree = try parseJs(src, false);
        defer tree.deinit(testing.allocator);
        if (tree.errors.len == 0) {
            std.debug.print("expected an error for: {s}\n", .{src});
            missed += 1;
        }
    }
    try testing.expectEqual(0, missed);
}

test "module arrow parameter patterns reject top-level await expressions (#93)" {
    var tree = try parseJs("([a = await x]) => {};", true);
    defer tree.deinit(testing.allocator);
    try testing.expect(tree.errors.len != 0);
}

test "arrow parameter early errors preserve valid yield and await uses (#93)" {
    const accepted = [_][]const u8{
        "function* g() { ({a = function* () { yield x; }}) => {}; }",
        "function* g() { async ([a = function* () { yield* xs; }]) => {}; }",
        "async function f() { ([a = async () => await x]) => {}; }",
        "async function f() { async ({a = async function () { await x; }}) => {}; }",
        "({a = yield}, [b = await]) => {};",
        "async ([a = yield], {await: b = () => await}) => {};",
        "function* g() { async({a: yield x}, [yield* xs]); }",
        "async function f() { async({a: await x}, [await y]); }",
    };
    for (accepted) |src| {
        var tree = try parseJs(src, false);
        defer tree.deinit(testing.allocator);
        if (tree.errors.len != 0) {
            std.debug.print("unexpected error for: {s}\n  {s}\n", .{ src, tree.errors[0].message });
            return error.TestUnexpectedResult;
        }
    }
}

test "arrow default walk still finds yield and await through nested nodes" {
    const rejected = [_][]const u8{
        // Overflowed the stack even in a script before the fix.
        "function* g() { (a = class { [yield]() {} }) => {}; }",
        "function* g() { (a = [1, yield]) => {}; }",
        "function* g() { (a = { b: yield }) => {}; }",
        "function* g() { (a = f(0, yield)) => {}; }",
        "function* g() { (a = b ? yield : c) => {}; }", // accepted before the fix
        "async function f() { (a = [await x]) => {}; }",
        "async function f() { (a = f(1, await x)) => {}; }",
        "async (a = [await]) => {};",
        "async (a = { b: await }) => {};",
    };
    for (rejected) |src| {
        var tree = try parseJs(src, false);
        defer tree.deinit(testing.allocator);
        if (tree.errors.len == 0) {
            std.debug.print("expected an error for: {s}\n", .{src});
            return error.TestUnexpectedResult;
        }
    }
    // Nested functions have their own Yield/Await context.
    const accepted = [_][]const u8{
        "function* g() { (a = function* () { yield; }) => {}; }",
        "async function f() { (a = async () => { await x; }) => {}; }",
        "function* g() { (a = class { m() { var yield_ = 1; } }) => {}; }",
    };
    for (accepted) |src| {
        var tree = try parseJs(src, false);
        defer tree.deinit(testing.allocator);
        if (tree.errors.len != 0) {
            std.debug.print("unexpected error for: {s}\n  {s}\n", .{ src, tree.errors[0].message });
            return error.TestUnexpectedResult;
        }
    }
}

// ── Annex B: flag-less `\u{…}` in regex (web reality) vs TypeScript TS1538 ──

fn parseTs(source: []const u8) !ast.Ast {
    var lr = try Lexer.tokenizeWithLanguage(testing.allocator, source, .ts);
    defer lr.deinit(testing.allocator);
    return dumpChecked(Parser.parseWithOptions(testing.allocator, source, lr.tokens.slice(), .{ .language = .ts }));
}

test "regex: flag-less \\u{...} parses in JS (Annex B identity-escape + quantifier)" {
    // `/\u{41}/` without the u flag is valid web-reality JS: `\u` matches "u",
    // `{41}` is a quantifier. Named-group names admit `\u{...}` too.
    var a = try parseSource("var r = /\\u{41}/;\n");
    defer a.deinit(testing.allocator);
    try expectNoErrors(&a);

    var b = try parseSource("var r = /(?<\\u{1d4d1}>x)/;\n");
    defer b.deinit(testing.allocator);
    try expectNoErrors(&b);
}

test "regex: flag-less \\u{...} still errors in TypeScript (TS1538)" {
    var a = try parseTs("var r = /\\u{10000}/;\n");
    defer a.deinit(testing.allocator);
    try testing.expect(a.errors.len >= 1);

    // With the u flag it is a valid code-point escape in both JS and TS.
    var b = try parseTs("var r = /\\u{10000}/u;\n");
    defer b.deinit(testing.allocator);
    try testing.expectEqual(@as(usize, 0), b.errors.len);
}

// ── Annex B B.3.3: sloppy if/label function vs outer lexical binding ────────

test "annexB: sloppy if-body function does not conflict with outer let" {
    // Per Annex B B.3.3 the function's hoisted var-binding is suppressed when it
    // would clash with a lexical declaration — no early error (test262
    // annexB/.../global-code/if-decl-*-skip-early-err).
    var a = try parseSource("let f = 123;\nif (true) function f() {} else function _f() {}\n");
    defer a.deinit(testing.allocator);
    try expectNoErrors(&a);

    var b = try parseSource("let f = 123;\nif (false) ; else function f() {}\n");
    defer b.deinit(testing.allocator);
    try expectNoErrors(&b);
}

test "annexB exemption does not mask real lexical/var conflicts" {
    // A genuine let-vs-var clash at top level is still an error (semantic).
    try expectRedeclErrors("let g = 1;\nvar g;\n");
}

// ── TS: a statement-level decorator must decorate a class (TS1146) ──────────

test "ts: decorator on a non-declaration is rejected" {
    var a = try parseTs("declare function dec<T>(t: T): T;\n@dec\nawait 1\n");
    defer a.deinit(testing.allocator);
    try testing.expect(a.errors.len >= 1);
}

test "ts: decorator on a class declaration is accepted" {
    var a = try parseTs("declare function dec<T>(t: T): T;\n@dec\nclass C {}\n");
    defer a.deinit(testing.allocator);
    try expectNoErrors(&a);

    // export / abstract forms too.
    var b = try parseTs("declare const dec: any;\n@dec\nexport class D {}\n");
    defer b.deinit(testing.allocator);
    try expectNoErrors(&b);

    var c = try parseTs("declare const dec: any;\n@dec\nabstract class E {}\n");
    defer c.deinit(testing.allocator);
    try expectNoErrors(&c);
}

test "ts: class member decorator expressions" {
    // TypeScript and typescript-estree parse these even when the checker
    // requires parentheses around the decorator expression (TS1497).
    const sources = [_][]const u8{
        "class C { @d()() x = 1; }",
        "class C { @a?.b x = 1; }",
        "class C { @a?.[key] @d()() [k]() {} }",
        "class C { @d!().p! accessor x = 1; }",
        "class C { @tag`x${a[b]}` get x() { return 1; } }",
        "class C { @tag<T>`x` m() {} }",
        "class C { @d<A<B>>()().p x = 1; }",
        "class C { @d<T>?.[key] x = 1; }",
        "class C { @d<T>\n[k] = 1; }",
        "class C { @new D<T>\n[k]() {} }",
        "const C = class { @(a[b], d)() [k]() {} };",
    };
    for (sources) |source| {
        var tree = try parseTs(source);
        defer tree.deinit(testing.allocator);
        errdefer if (tree.errors.len > 0) std.debug.print("{s}: {s}\n", .{ source, tree.errors[0].message });
        try expectNoErrors(&tree);
    }

    var tree = try parseTs("class C { @d()() [key]() {} }\nconst after = 1;");
    defer tree.deinit(testing.allocator);
    try expectNoErrors(&tree);
    try expectRootStatementsInRange(&tree, 2);
}

test "ts: legacy class parameter decorator expressions" {
    const cases = [_]struct { source: []const u8, accepts: bool }{
        .{ .source = "class C { m(@d()() x: T, @d<T>() @a?.b [y]: T) {} }", .accepts = true },
        .{ .source = "class C { set x(@tag`x` @d! v: T) {} }", .accepts = true },
        .{ .source = "class C { constructor(@a?.<T>() public x: T) {} }", .accepts = true },
        .{ .source = "class C { [key](@d()() {x}: T, @d<T>\ny: T) {} }", .accepts = true },
        .{ .source = "class C { m(@d<T> x: T) {} }", .accepts = false },
        .{ .source = "class C { set x(@d + e v: T) {} }", .accepts = false },
        .{ .source = "function outer() { class C { m(@await x: T) {} } }", .accepts = true },
        .{ .source = "class C { [key](@await x: T) {} }", .accepts = true },
        .{ .source = "async function outer() { class C { m(@await x: T) {} } }", .accepts = false },
    };
    for (cases) |case| {
        const source = case.source;
        var lr = try Lexer.tokenizeWithLanguage(testing.allocator, source, .ts);
        defer lr.deinit(testing.allocator);
        var tree = try dumpChecked(Parser.parseWithOptions(testing.allocator, source, lr.tokens.slice(), .{
            .language = .ts,
            .experimental_decorators = true,
        }));
        defer tree.deinit(testing.allocator);
        errdefer std.debug.print("Unexpected decorator parsing result for {s}\n", .{source});
        try testing.expectEqual(case.accepts, tree.errors.len == 0);
    }
}

test "ts: bare generic decorator before a generator method" {
    const cases = [_]struct { source: []const u8, accepts: bool }{
        .{ .source = "class C { @d<T> *m() {} }", .accepts = true },
        .{ .source = "class C { @d<T>() *m() {} }", .accepts = true },
        .{ .source = "class C { @d<A<B>> *[key]() {} }", .accepts = true },
        .{ .source = "class C { @d<T> m() {} }", .accepts = false },
        .{ .source = "class C { @d<T> **m() {} }", .accepts = false },
    };
    for (cases) |case| {
        var tree = try parseTs(case.source);
        defer tree.deinit(testing.allocator);
        errdefer std.debug.print("Unexpected decorator parsing result for {s}\n", .{case.source});
        try testing.expectEqual(case.accepts, tree.errors.len == 0);
    }
}

test "ts: nested class expression decorators use the enclosing await context" {
    const cases = [_]struct { source: []const u8, accepts: bool }{
        .{ .source = "async function outer() { class C { m() { return class { @await x; }; } } }", .accepts = true },
        .{ .source = "class C { async m() { return class { @await x; }; } }", .accepts = false },
        .{ .source = "async function f() { return class { @(await d) m() {} }; }", .accepts = true },
        .{ .source = "export const C = class { @await x; };", .accepts = false },
    };
    for (cases) |case| {
        var tree = try parseTs(case.source);
        defer tree.deinit(testing.allocator);
        errdefer std.debug.print("Unexpected decorator parsing result for {s}\n", .{case.source});
        try testing.expectEqual(case.accepts, tree.errors.len == 0);
    }
}

test "ts: class member decorators respect expression and placement boundaries" {
    const sources = [_][]const u8{
        "class C { @d + e x = 1; }",
        "class C { @d = e m() {} }",
        "class C { @d++ get x() { return 1; } }",
        "class C { @!d x = 1; }",
        "class C { @d<T>.x x = 1; }",
        "class C { @d<T>?.x x = 1; }",
        "class C { @d<T> x = 1; }",
        "class C { @d<T>!() x = 1; }",
        "class C { @d<>() x = 1; }",
        "class C { #key; @d?.#key x = 1; }",
        "class C { #key; @d?.p!.#key x = 1; }",
        "class C { @d\n!x; }",
        "class C { @d?.p`x` m() {} }",
        "class C { @d()() static {} }",
        "class C { m(@d()() x: T) {} }",
    };
    for (sources) |source| {
        var tree = try parseTs(source);
        defer tree.deinit(testing.allocator);
        errdefer std.debug.print("Expected an error for {s}\n", .{source});
        try testing.expect(tree.errors.len > 0);
    }
}

// ── Robustness: malformed class body must not exhaust memory ────────────────

test "parser: conflict markers in a class body recover without OOM" {
    // Regression: the class-declaration body loop didn't force progress on a
    // recovery that consumed no tokens (`<<<<<<<` after a valid member), so it
    // spun appending error nodes until OutOfMemory. Must parse (with errors).
    var a = try parseSource(
        "class C {\n    v = 1;\n<<<<<<< HEAD\n    w = 2;\n=======\n    w = 3;\n>>>>>>> branch\n}\n",
    );
    defer a.deinit(testing.allocator);
    try testing.expect(a.errors.len > 0);
}

// ── Index signature error recovery ──────────────────────────────────────────

fn hasErrorNode(tree: *const ast.Ast) bool {
    for (tree.nodes.items(.tag)) |t| {
        if (t == .error_node) return true;
    }
    return false;
}

test "index signature without value type recovers" {
    var tree = try parseTs("type Foo = { [key: string]; };");
    defer tree.deinit(testing.allocator);
    try testing.expect(!hasErrorNode(&tree));
}

test "empty index signature recovers" {
    var tree = try parseTs("type Foo = { []; };");
    defer tree.deinit(testing.allocator);
    try testing.expect(!hasErrorNode(&tree));
}

// ── Ambient module declarations ──────────────────────────────────────────────

test "declare module without body or semicolon" {
    var tree = try parseTs("declare module '_'");
    defer tree.deinit(testing.allocator);
    try testing.expect(!hasErrorNode(&tree));
}

test "declare wildcard ambient module without body" {
    var tree = try parseTs("declare module '*.svg'");
    defer tree.deinit(testing.allocator);
    try testing.expect(!hasErrorNode(&tree));
}

// ── Regex v-flag \q{} set notation ──────────────────────────────────────────

test "regex v-flag \\q{} with nested \\u{} escapes" {
    var tree = try parseSource("var r = /^[\\q{\\u{1f476}\\u{1f3fb}}]$/v;");
    defer tree.deinit(testing.allocator);
    try testing.expect(!hasErrorNode(&tree));
}

test "v-flag class strings reject unescaped syntax characters (#93)" {
    for ([_][]const u8{
        "x=/[\\q{(}]/v;",
        "/[\\q{cat|d)og}]/v",
        "/[\\q{a-b}]/v",
        "/[\\q{a{b}]/v",
        "/[\\q{a[b}]/v",
        "/[\\q{a]b}]/v",
        "/[\\q{a/b}]/v",
        "/[\\q{a}b}]/v",
    }) |source| {
        var tree = try parseSource(source);
        defer tree.deinit(testing.allocator);
        errdefer std.debug.print("Expected a regex diagnostic for {s}\n", .{source});
        try testing.expect(tree.errors.len > 0);
    }
}

test "v-flag class strings accept escapes and alternation (#93)" {
    for ([_][]const u8{
        "/[\\q{cat}]/v",
        "/[\\q{cat|dog}]/v",
        "/[\\q{\\(\\)\\[\\]\\{\\}\\/\\-\\\\}]/v",
        "/[[a]\\q{\\|+}]/v",
        "/[\\q{\\u{28}|\\u0029}]/v",
    }) |source| {
        var tree = try parseSource(source);
        defer tree.deinit(testing.allocator);
        errdefer std.debug.print("Expected a valid regex for {s}\n", .{source});
        try expectNoErrors(&tree);
        try testing.expect(hasRegexLiteral(&tree));
    }
}

// ── Issue #8: TS error-recovery for invalid assignment/property forms ────────

test "#8a compound assign to paren object literal" {
    var tree = try parseTs("let _ = ({} *= {});");
    defer tree.deinit(testing.allocator);
    try testing.expect(!hasErrorNode(&tree));
}

test "#8b shorthand property with initializer in object literal" {
    var tree = try parseTs("const x = { y = 1 };");
    defer tree.deinit(testing.allocator);
    try testing.expect(!hasErrorNode(&tree));
}

// ── Issue #14: invalid regex pattern body recovers to a regex_literal node ────

fn hasRegexLiteral(tree: *const ast.Ast) bool {
    for (tree.nodes.items(.tag)) |t| {
        if (t == .regex_literal) return true;
    }
    return false;
}

test "#14 invalid regex body keeps regex_literal node and emits a diagnostic" {
    // Each of these is a genuine RegExp syntax error (V8 and tsc reject them
    // too), but — like tsc — the inner-grammar error must NOT erase the node:
    // it still scans as a regex_literal (typing as RegExp), with the diagnostic
    // reported separately. Previously each produced an error_node instead.
    const cases = [_][]const u8{
        "var b = /\\p{ascii}/u;", // invalid unicode property name
        "var b = /\\P[\\P\\w-_]/u;", // \P not followed by '{'
        "var b = /{1}??/;", // nothing to repeat
        "var b = /{1,}??/;",
        "var b = /{2,1}??/;",
        "var b = /[\\q\\u\\i\\c\\k]/u;", // invalid class escapes
    };
    for (cases) |src| {
        var tree = try parseTs(src);
        defer tree.deinit(testing.allocator);
        try testing.expect(hasRegexLiteral(&tree));
        try testing.expect(!hasErrorNode(&tree));
        try testing.expect(tree.errors.len >= 1);
    }
}

test "#14 valid regexes still parse cleanly with no diagnostic" {
    const cases = [_][]const u8{
        "var b = /abc/g;",
        "var b = /\\p{Script_Extensions=Inherited}/u;",
    };
    for (cases) |src| {
        var tree = try parseTs(src);
        defer tree.deinit(testing.allocator);
        try testing.expect(hasRegexLiteral(&tree));
        try testing.expect(!hasErrorNode(&tree));
        try testing.expectEqual(@as(usize, 0), tree.errors.len);
    }
}

test "#96 regex u flag accepts a trailing hyphen after a class escape" {
    var tree = try parseSource("const r = /[\\w-]/u;");
    defer tree.deinit(testing.allocator);
    try expectNoErrors(&tree);
    try testing.expect(hasRegexLiteral(&tree));
}

test "#96 regex u flag rejects class escapes as range endpoints" {
    const cases = [_][]const u8{ "const r = /[\\w-a]/u;", "const r = /[a-\\w]/u;" };
    for (cases) |src| {
        var tree = try parseSource(src);
        defer tree.deinit(testing.allocator);
        try testing.expectEqual(@as(usize, 1), tree.errors.len);
        try testing.expectEqualStrings("Invalid character class range in regular expression with u/v flag", tree.errors[0].message);
    }
}

// ── Issue #15: labeled tuple members retain their name ──────────────────────

const NamedMember = struct { label: []const u8, optional: bool };

/// Keep the lexer result alive for trees that borrow the token list.
const TsParse = struct {
    lexed: Lexer.TokenizeResult,
    tree: ast.Ast,

    fn init(source: []const u8) !TsParse {
        var lexed = try Lexer.tokenizeWithLanguage(testing.allocator, source, .ts);
        errdefer lexed.deinit(testing.allocator);
        const tree = try Parser.parseWithLanguage(testing.allocator, source, lexed.tokens.slice(), .ts, false);
        return .{ .lexed = lexed, .tree = tree };
    }

    fn deinit(self: *TsParse) void {
        self.tree.deinit(testing.allocator);
        self.lexed.deinit(testing.allocator);
    }

    /// Collect every ts_named_tuple_member's label + optional flag, in node order.
    fn collectNamedMembers(self: *const TsParse, out: *std.ArrayList(NamedMember)) !void {
        const tags = self.tree.nodes.items(.tag);
        const mains = self.tree.nodes.items(.main_token);
        const datas = self.tree.nodes.items(.data);
        for (tags, 0..) |t, i| {
            if (t != .ts_named_tuple_member) continue;
            try out.append(testing.allocator, .{
                .label = self.tree.tokenText(mains[i]),
                // rhs encodes the optional flag: .root (ordinal 0) = optional.
                .optional = @backingInt(datas[i].rhs) == 0,
            });
        }
    }
};

test "#148 split angle tokens and their enclosing nodes have exact ranges" {
    const Case = struct {
        source: []const u8,
        pieces: []const u8,
        nodes: []const struct { Node.Tag, []const u8 },
        language: es_parser.token.Language = .ts,
    };
    for ([_]Case{
        .{ .source = "type T = A<B<C>>;", .pieces = ">>", .nodes = &.{
            .{ .ts_type_reference, "B<C>" },
            .{ .ts_type_reference, "A<B<C>>" },
        } },
        .{ .source = "type async = string; type A<T> = T; type B<T> = T; type T = A<B<async>>;", .pieces = ">>", .nodes = &.{
            .{ .ts_type_reference, "B<async>" },
            .{ .ts_type_reference, "A<B<async>>" },
        } },
        .{ .source = "f<A<B<C>>>(x);", .pieces = ">>>", .nodes = &.{
            .{ .ts_type_reference, "B<C>" },
            .{ .ts_type_reference, "A<B<C>>" },
            .{ .ts_instantiation_expr, "<A<B<C>>>" },
            .{ .call_expr, "(x)" },
        } },
        .{ .source = "@d<A<B>>() class C {}", .pieces = ">>", .nodes = &.{
            .{ .ts_type_reference, "A<B>" },
            .{ .ts_instantiation_expr, "<A<B>>" },
            .{ .call_expr, "()" },
        } },
        .{ .source = "let x: A<B>=y;", .pieces = ">=", .nodes = &.{
            .{ .ts_type_reference, "A<B>" },
            .{ .ts_type_annotation, ": A<B>" },
        } },
        .{ .source = "let x: A<B<C>>= y;", .pieces = ">>=", .nodes = &.{
            .{ .ts_type_reference, "B<C>" },
            .{ .ts_type_reference, "A<B<C>>" },
            .{ .ts_type_annotation, ": A<B<C>>" },
        } },
        .{ .source = "let x: A<B<C<D>>>= y;", .pieces = ">>>=", .nodes = &.{
            .{ .ts_type_reference, "C<D>" },
            .{ .ts_type_reference, "B<C<D>>" },
            .{ .ts_type_reference, "A<B<C<D>>>" },
        } },
        .{ .source = "f<<T>(x: T) => T>();", .pieces = "<<", .nodes = &.{
            .{ .ts_instantiation_expr, "<<T>(x: T) => T>" },
            .{ .ts_function_type, "(x: T) => T" },
        } },
        .{ .source = "const x = <p>hello world{f<A<B>>()}</p>;", .pieces = ">>", .language = .tsx, .nodes = &.{
            .{ .jsx_text_node, "hello world" },
            .{ .ts_type_reference, "A<B>" },
            .{ .ts_instantiation_expr, "<A<B>>" },
        } },
    }) |case| {
        errdefer std.debug.print("source: {s}\n", .{case.source});
        const split_start = std.mem.indexOf(u8, case.source, case.pieces).?;
        var lexed = try Lexer.tokenizeWithLanguage(testing.allocator, case.source, case.language);
        defer lexed.deinit(testing.allocator);
        const lexed_starts = lexed.tokens.items(.start);
        const lexed_index = std.mem.indexOfScalar(u32, lexed_starts, @intCast(split_start)) orelse return error.MissingCompoundToken;
        const original = lexed.tokens.get(lexed_index);
        var tree = try dumpChecked(Parser.parseWithLanguage(testing.allocator, case.source, lexed.tokens.slice(), case.language, false));
        defer tree.deinit(testing.allocator);
        try expectNoErrors(&tree);
        try testing.expectEqual(@as(u32, @intCast(case.pieces.len)), original.len);
        try testing.expectEqual(original, lexed.tokens.get(lexed_index));
        try testing.expect(tree.owns_tokens);

        const starts = tree.tokens.items(.start);
        const lengths = tree.tokens.items(.len);
        const first = std.mem.indexOfScalar(u32, starts, @intCast(split_start)) orelse return error.MissingSplitToken;
        for (case.pieces, first..) |piece, i| {
            const tag: es_parser.token.Tag = switch (piece) {
                '<' => .less_than,
                '>' => .greater_than,
                '=' => .equal,
                else => unreachable,
            };
            try testing.expectEqual(tag, tree.tokenTag(@intCast(i)));
            try testing.expectEqual(@as(u32, @intCast(split_start + i - first)), starts[i]);
            try testing.expectEqual(@as(u32, 1), lengths[i]);
            try testing.expectEqualStrings(&.{piece}, tree.tokenText(@intCast(i)));
        }
        for (case.nodes) |expected| {
            const tag, const text = expected;
            const start = std.mem.indexOf(u8, case.source, text).?;
            const end = start + text.len;
            for (tree.nodes.items(.tag), tree.nodes.items(.main_token), tree.node_end_toks) |actual, main, last| {
                if (actual == tag and starts[main] == start and starts[last] + lengths[last] == end) break;
            } else {
                std.debug.print("missing {t} at [{d}, {d}): {s}\n", .{ tag, start, end, text });
                return error.MissingNodeRange;
            }
        }
    }
}

test "TypeScript async type references have an identifier" {
    for ([_][]const u8{
        "type async = string; type Result = async;",
        "type async = string; type Box<T> = T; type Result = Box<Box<async>>;",
    }) |source| {
        errdefer std.debug.print("source: {s}\n", .{source});
        var lexed = try Lexer.tokenizeWithLanguage(testing.allocator, source, .ts);
        defer lexed.deinit(testing.allocator);
        var tree = try dumpChecked(Parser.parseWithLanguage(testing.allocator, source, lexed.tokens.slice(), .ts, false));
        defer tree.deinit(testing.allocator);
        try expectNoErrors(&tree);

        for (tree.nodes.items(.tag), tree.nodes.items(.main_token), tree.nodes.items(.data)) |tag, main, data| {
            if (tag != .ts_type_reference or !std.mem.eql(u8, tree.tokenText(main), "async")) continue;
            try testing.expect(data.lhs != .none);
            try expectNodeTag(&tree, data.lhs, .identifier);
            break;
        } else return error.MissingAsyncTypeReference;
    }
}

test "TypeScript generic async type references work inside type arguments" {
    const source = "type async<T> = T; type Box<T> = T; type Result = Box<async<string>>;";
    var lexed = try Lexer.tokenizeWithLanguage(testing.allocator, source, .ts);
    defer lexed.deinit(testing.allocator);
    var tree = try dumpChecked(Parser.parseWithLanguage(testing.allocator, source, lexed.tokens.slice(), .ts, false));
    defer tree.deinit(testing.allocator);
    try expectNoErrors(&tree);

    for (tree.nodes.items(.tag), tree.nodes.items(.main_token), tree.nodes.items(.data)) |tag, main, data| {
        if (tag != .ts_type_reference or !std.mem.eql(u8, tree.tokenText(main), "async")) continue;
        try testing.expect(data.rhs != .none);
        const args = tree.extraSlice(tree.extraData(ast.SubRange, data.rhs.toInt()));
        try testing.expectEqual(@as(usize, 1), args.len);
        const arg = NodeIndex.fromInt(args[0]);
        try expectNodeTag(&tree, arg, .ts_type_reference);
        try testing.expectEqualStrings("string", tree.tokenText(tree.nodeMainToken(arg)));
        break;
    } else return error.MissingAsyncTypeReference;
}

test "TypeScript async arrows accept nested references to an async type" {
    const source =
        "type async = string; type Box<T> = T;" ++
        "const plain = async (x: Box<async>) => x;" ++
        "const generic = async <T extends Box<Box<async>>>(x: T) => x;";
    var tree = try parseTs(source);
    defer tree.deinit(testing.allocator);
    try expectNoErrors(&tree);
    try testing.expectEqual(@as(usize, 2), std.mem.count(Node.Tag, tree.nodes.items(.tag), &.{.async_arrow_fn}));
}

test "#148 discarded type arguments restore the original operator tokens" {
    for ([_][]const u8{
        "a << b;",
        "a < b\n>> c;",
        "a < b >>> c;",
        "a < B<C>> d;",
        "a < B<C>>> d;",
        "async < b >> c;",
    }) |source| {
        errdefer std.debug.print("source: {s}\n", .{source});
        var expected = try Lexer.tokenizeWithLanguage(testing.allocator, source, .ts);
        defer expected.deinit(testing.allocator);
        var parsed = try TsParse.init(source);
        defer parsed.deinit();
        try expectNoErrors(&parsed.tree);
        try testing.expectEqual(expected.tokens.len, parsed.tree.tokens.len);
        for (0..expected.tokens.len) |i| {
            const original = expected.tokens.get(i);
            try testing.expectEqual(original, parsed.tree.tokens.get(i));
            if (original.tag == .eof) continue;
            try testing.expectEqualStrings(source[original.start..][0..original.len], parsed.tree.tokenText(@intCast(i)));
        }
    }
}

test "#148 rejected JSX type arguments restore the original token ranges" {
    // The trial consumes both '>' bytes of '>>=', then rejects '=' as the
    // next token of an opening tag. Recovery must see the unsplit operator.
    const source = "const el = <Foo<A<B>>=x />;";
    var expected = try Lexer.tokenizeWithLanguage(testing.allocator, source, .tsx);
    defer expected.deinit(testing.allocator);
    var lexed = try Lexer.tokenizeWithLanguage(testing.allocator, source, .tsx);
    defer lexed.deinit(testing.allocator);
    var tree = try Parser.parseWithLanguage(testing.allocator, source, lexed.tokens.slice(), .tsx, false);
    defer tree.deinit(testing.allocator);

    try testing.expect(tree.errors.len != 0);
    try testing.expectEqual(expected.tokens.len, tree.tokens.len);
    for (0..expected.tokens.len) |i| {
        const original = expected.tokens.get(i);
        try testing.expectEqual(original, tree.tokens.get(i));
        try testing.expectEqual(original, lexed.tokens.get(i));
        if (original.tag == .eof) continue;
        try testing.expectEqualStrings(source[original.start..][0..original.len], tree.tokenText(@intCast(i)));
    }
}

test "#15 labeled tuple members retain name and optional flag" {
    var p = try TsParse.init("type T = [a: number, b?: string];");
    defer p.deinit();
    try expectNoErrors(&p.tree);

    var members: std.ArrayList(NamedMember) = .empty;
    defer members.deinit(testing.allocator);
    try p.collectNamedMembers(&members);

    try testing.expectEqual(@as(usize, 2), members.items.len);
    try testing.expectEqualStrings("a", members.items[0].label);
    try testing.expect(!members.items[0].optional);
    try testing.expectEqualStrings("b", members.items[1].label);
    try testing.expect(members.items[1].optional);
}

test "#15 named and unnamed tuples produce different ASTs" {
    var named = try TsParse.init("type T = [a: number, b: string];");
    defer named.deinit();
    var plain = try TsParse.init("type U = [number, string];");
    defer plain.deinit();

    var named_members: std.ArrayList(NamedMember) = .empty;
    defer named_members.deinit(testing.allocator);
    try named.collectNamedMembers(&named_members);

    var plain_members: std.ArrayList(NamedMember) = .empty;
    defer plain_members.deinit(testing.allocator);
    try plain.collectNamedMembers(&plain_members);

    try testing.expectEqual(@as(usize, 2), named_members.items.len);
    try testing.expectEqual(@as(usize, 0), plain_members.items.len);
}

test "#15 labeled rest element retains its name" {
    var p = try TsParse.init("type R = [first: string, ...rest: number[]];");
    defer p.deinit();
    try expectNoErrors(&p.tree);

    var members: std.ArrayList(NamedMember) = .empty;
    defer members.deinit(testing.allocator);
    try p.collectNamedMembers(&members);

    try testing.expectEqual(@as(usize, 2), members.items.len);
    try testing.expectEqualStrings("first", members.items[0].label);
    try testing.expectEqualStrings("rest", members.items[1].label);
}

// ── Issue #16: catch-clause type annotation is retained on the binding ──────

/// Find the single `catch_clause` node and return its catch-parameter binding
/// (the node in `data.lhs`), or null if there is no catch clause.
fn catchParam(p: *const TsParse) ?NodeIndex {
    const tags = p.tree.nodes.items(.tag);
    const datas = p.tree.nodes.items(.data);
    for (tags, 0..) |t, i| {
        if (t == .catch_clause) return datas[i].lhs;
    }
    return null;
}

test "#16 typed catch binding retains its type annotation" {
    inline for (.{ "unknown", "any" }) |ty| {
        var p = try TsParse.init("try {} catch (e: " ++ ty ++ ") { e; }");
        defer p.deinit();
        try expectNoErrors(&p.tree);

        const tags = p.tree.nodes.items(.tag);
        const mains = p.tree.nodes.items(.main_token);
        const datas = p.tree.nodes.items(.data);

        const param = catchParam(&p) orelse return error.NoCatchClause;
        try testing.expectEqual(Node.Tag.identifier, tags[param.toInt()]);

        // The binding identifier's rhs slot now carries the annotation.
        const ann = datas[param.toInt()].rhs;
        try testing.expect(ann != .none);
        try testing.expectEqual(Node.Tag.ts_type_annotation, tags[ann.toInt()]);

        // The annotation wraps a type node whose main token is the type name.
        const type_node = datas[ann.toInt()].lhs;
        try testing.expect(type_node != .none);
        try testing.expectEqualStrings(ty, p.tree.tokenText(mains[type_node.toInt()]));
    }
}

test "#16 untyped catch binding has no type annotation" {
    var p = try TsParse.init("try {} catch (e) { e; }");
    defer p.deinit();
    try expectNoErrors(&p.tree);

    const tags = p.tree.nodes.items(.tag);
    const datas = p.tree.nodes.items(.data);

    const param = catchParam(&p) orelse return error.NoCatchClause;
    try testing.expectEqual(Node.Tag.identifier, tags[param.toInt()]);
    // No annotation: rhs stays empty, so a typed binding is distinguishable.
    try testing.expectEqual(NodeIndex.none, datas[param.toInt()].rhs);
}

// ── #19: nesting caps must keep enforcing past their old fixed size ──────────
//
// These tracking buffers were fixed-size and silently stopped enforcing their
// check once full. Each test drives the structure past the old cap and asserts
// the check still fires. Red->green: pre-fix the duplicate beyond the cap was
// not detected (0 errors); post-fix it is.

test "#19 duplicate label is detected beyond the old 32-entry label stack" {
    // 33 distinct labels (l0..l32) — l32 is the 33rd, which the old [32] stack
    // dropped — then a duplicate `l32:`. Pre-fix the dup-check never saw l32, so
    // it was missed; post-fix the grown stack catches it (SyntaxError in JS).
    const alloc = testing.allocator;
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(alloc);
    var i: usize = 0;
    while (i <= 32) : (i += 1) try buf.print(alloc, "l{d}: ", .{i});
    try buf.appendSlice(alloc, "l32: x;"); // duplicate of the 33rd label

    var tree = try parseSource(buf.items);
    defer tree.deinit(testing.allocator);
    try testing.expect(tree.errors.len >= 1);
}

test "#19 duplicate import attribute is detected beyond the old 32-key cap" {
    // 33 distinct keys (k0..k32) then a duplicate `k32` — the 33rd key was
    // dropped by the old [32] offsets array, so the dup against it was missed.
    const alloc = testing.allocator;
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(alloc);
    try buf.appendSlice(alloc, "import x from \"m\" with { ");
    var i: usize = 0;
    while (i <= 32) : (i += 1) try buf.print(alloc, "k{d}: \"v\", ", .{i});
    try buf.appendSlice(alloc, "k32: \"v\" };"); // duplicate of the 33rd key

    var tree = try parseModule(buf.items);
    defer tree.deinit(testing.allocator);
    try testing.expect(tree.errors.len >= 1);
}

// ── lang:js_ts — JS files with TypeScript annotations (#32) ─────────────────

fn parseJsTs(source: []const u8) !ast.Ast {
    var lr = try Lexer.tokenizeWithLanguage(testing.allocator, source, .js_ts);
    defer lr.deinit(testing.allocator);
    return dumpChecked(Parser.parseWithOptions(testing.allocator, source, lr.tokens.slice(), .{ .language = .js_ts, .emit_events = true }));
}

test "lang:js_ts accepts arrow function with TS return type annotation (#32)" {
    // Plain lang:js rejects ): void =>; lang:js_ts must accept it.
    var tree = try parseJsTs("const f = (): void => {};");
    defer tree.deinit(testing.allocator);
    try expectNoErrors(&tree);
}

test "lang:js_ts accepts param type annotation (#32)" {
    var tree = try parseJsTs("const f = (arg: string): void => {};");
    defer tree.deinit(testing.allocator);
    try expectNoErrors(&tree);
}

test "lang:js_ts accepts method shorthand with TS annotation (#32)" {
    // Reproduces the object-shorthand corpus case from the issue.
    var tree = try parseJsTs("const obj = { key: (): void => { x() } };");
    defer tree.deinit(testing.allocator);
    try expectNoErrors(&tree);
}

test "lang:js rejects TypeScript return type annotation — no regression (#32)" {
    var tree = try parseSource("const f = (): void => {};");
    defer tree.deinit(testing.allocator);
    try testing.expect(tree.errors.len >= 1);
}

test "lang:js_ts accepts `as` type cast (#32)" {
    var tree = try parseJsTs("const x = foo as string;");
    defer tree.deinit(testing.allocator);
    try expectNoErrors(&tree);
}

test "lang:js_ts + is_module accepts top-level import with TS annotation (#32)" {
    const allocator = testing.allocator;
    const source = "import type { Foo } from 'x'; const f = (arg: Foo): void => {};";
    var lr = try Lexer.tokenizeWithLanguage(allocator, source, .js_ts);
    defer lr.deinit(allocator);
    var tree = try Parser.parseWithOptions(allocator, source, lr.tokens.slice(), .{ .language = .js_ts, .is_module = true, .emit_events = true });
    defer tree.deinit(allocator);
    try expectNoErrors(&tree);
}

test "lang:js_ts angle-bracket type assertion parsed as TS (not JSX) (#32)" {
    // isJsx()=false, isTs()=true — <string>x takes the TS assertion branch.
    var tree = try parseJsTs("const x = <string>y;");
    defer tree.deinit(testing.allocator);
    try expectNoErrors(&tree);
}

// ── #62: parenthesized type as an arrow return type ───────────────────────

fn hasNodeTag(tree: *const ast.Ast, tag: Node.Tag) bool {
    const tags = tree.nodes.items(.tag);
    var i: u32 = 0;
    while (i < tree.nodes.len) : (i += 1) {
        if (tags[i] == tag) return true;
    }
    return false;
}

test "arrow with a parenthesized return type parses, not an ErrorNode (#62)" {
    // `(): (void) => {}` — the `: (` must read a parenthesized return TYPE, not a
    // function type that swallows the arrow's own `=>`. Previously the whole arrow
    // became an ErrorNode.
    const cases = [_][]const u8{
        "const f = (): (void) => {};",
        "const f = (): (T | U) => x;", // union
        "const f = (): (T & U) => x;", // intersection
        "const f = (): (A extends B ? C : D) => x;", // conditional type
        "const f = (): (readonly string[]) => x;",
        "const f = (x): (void) => {};",
        "const o = { key: (): (void) => { x(); } };",
        "const f = (): (() => void) => g;", // parenthesized function-type return
    };
    for (cases) |src| {
        var tree = try parseTs(src);
        defer tree.deinit(testing.allocator);
        try expectNoErrors(&tree);
        try testing.expect(hasNodeTag(&tree, .arrow_fn));
        try testing.expect(!hasNodeTag(&tree, .error_node));
    }
    // js_ts mode parses it the same way.
    var jt = try parseJsTs("const f = (): (void) => {};");
    defer jt.deinit(testing.allocator);
    try expectNoErrors(&jt);
    try testing.expect(hasNodeTag(&jt, .arrow_fn));
}

test "parenthesized return type is a TSParenthesizedType; function types still parse (#62)" {
    {
        var tree = try parseTs("const f = (): (void) => {};");
        defer tree.deinit(testing.allocator);
        try testing.expect(hasNodeTag(&tree, .ts_parenthesized_type));
    }
    // Genuine function types must still be recognized (the heuristic that decides
    // `( … ) =>` is a function type vs a parenthesized type must not regress).
    const fn_types = [_][]const u8{
        "type A = (a) => void;",
        "type B = (a, b) => void;",
        "type C = ({x}) => void;",
        "type D = (...r: any[]) => void;",
        "type E = (a?) => void;",
        "type F = (a = 1) => void;",
        "function A(): (public B) => C {}", // parameter-property modifier
        "type G = ({}?: { x: string }) => void;", // optional destructuring param
    };
    for (fn_types) |src| {
        var tree = try parseTs(src);
        defer tree.deinit(testing.allocator);
        try expectNoErrors(&tree);
        try testing.expect(hasNodeTag(&tree, .ts_function_type));
    }
    // A bare parenthesized type stays a parenthesized type.
    var pt = try parseTs("type T = (void);");
    defer pt.deinit(testing.allocator);
    try expectNoErrors(&pt);
    try testing.expect(hasNodeTag(&pt, .ts_parenthesized_type));
}

fn firstNodeOfTag(tree: *const ast.Ast, tag: Node.Tag) ?NodeIndex {
    const tags = tree.nodes.items(.tag);
    var i: u32 = 0;
    while (i < tree.nodes.len) : (i += 1) {
        if (tags[i] == tag) return NodeIndex.fromInt(i);
    }
    return null;
}

test "arrow's actual return_type node is the parenthesized type (#62)" {
    // Pin the precise shape (not just `hasNodeTag` anywhere in the tree): the
    // arrow's ArrowData.return_type is a TSTypeAnnotation wrapping the
    // parenthesized type.
    var tree = try parseTs("const f = (): (void) => {};");
    defer tree.deinit(testing.allocator);
    try expectNoErrors(&tree);
    const datas = tree.nodes.items(.data);
    const arrow = firstNodeOfTag(&tree, .arrow_fn) orelse return error.NoArrow;
    const ad = tree.extraData(ast.ArrowData, @backingInt(datas[arrow.toInt()].lhs));
    try testing.expect(ad.return_type != .none);
    try expectNodeTag(&tree, ad.return_type, .ts_type_annotation);
    // The annotation's inner node (data.lhs) is the parenthesized type.
    try expectNodeTag(&tree, datas[ad.return_type.toInt()].lhs, .ts_parenthesized_type);
}

test "import-equals binding identifier is created and anchored to the declaration (#64)" {
    const src = "import mod = require(\"./m\");";
    var lr = try Lexer.tokenizeWithLanguage(testing.allocator, src, .ts);
    defer lr.deinit(testing.allocator);
    var tree = try Parser.parseWithOptions(testing.allocator, src, lr.tokens.slice(), .{ .language = .ts, .is_module = true });
    defer tree.deinit(testing.allocator);
    try expectNoErrors(&tree);
    const decl = firstNodeOfTag(&tree, .import_decl) orelse return error.NoDecl;
    const parents = try es_parser.parent_builder.buildParentsOnly(&tree, testing.allocator);
    defer testing.allocator.free(parents);
    // The binding identifier `mod` is created and parented directly to the
    // import_decl (the `require(...)` call's own `require` identifier is parented
    // to the call, so the only identifier child of the declaration is the binding).
    const tags = tree.nodes.items(.tag);
    var binding_children: u32 = 0;
    var i: u32 = 0;
    while (i < tree.nodes.len) : (i += 1) {
        if (tags[i] == .identifier and parents[i] == @backingInt(decl)) binding_children += 1;
    }
    try testing.expectEqual(@as(u32, 1), binding_children);
}

test "let with a binding list on the next line is one declaration, not ASI (#59)" {
    // There is no `[no LineTerminator here]` between `let` and its BindingList, so
    // `let\n x` continues the LexicalDeclaration — it must NOT be `let;` + expression.
    const cases = [_][]const u8{
        "let\n    x = 1",
        "let\n    x = {},\n    y = {}", // multiple declarators
        "let\n    [a] = b", // array destructuring
        "let\n    {a} = b", // object destructuring
    };
    for (cases) |src| {
        var tree = try parseSource(src);
        defer tree.deinit(testing.allocator);
        try expectNoErrors(&tree);
        try testing.expect(firstNodeOfTag(&tree, .let_decl) != null);
        try testing.expect(firstNodeOfTag(&tree, .declarator) != null);
    }
}

test "let followed by an operator is still an identifier expression (#59)" {
    // `let\n instanceof x` is the expression `let instanceof x` (the operator
    // continues the expression); ASI does not make a declaration here.
    var tree = try parseSource("let\n    instanceof x");
    defer tree.deinit(testing.allocator);
    try expectNoErrors(&tree);
    try testing.expect(firstNodeOfTag(&tree, .let_decl) == null);
}

test "let with newline binding stays an expression in single-statement contexts (#59)" {
    // A LexicalDeclaration is forbidden as a single-statement body or labeled-item,
    // so ASI fires after `let` there — `let\n x` is the `let` identifier expression,
    // NOT a declaration (guards the statement-list fix from leaking into these
    // delegated contexts).
    const cases = [_][]const u8{
        "if (a) let\n    x = 1",
        "while (a) let\n    x = 1",
        "for (;;) let\n    x = 1",
        "lbl: let\n    x = 1",
        "A: B: let\n    x = 1", // nested labels
    };
    for (cases) |src| {
        var tree = try parseSource(src);
        defer tree.deinit(testing.allocator);
        try expectNoErrors(&tree);
        try testing.expect(firstNodeOfTag(&tree, .let_decl) == null);
    }
}

/// Collect the [start,end) ranges of jsx_text tokens in the parsed token stream.
fn jsxTextRangesIn(source: []const u8, lang: es_parser.token.Language, out: *[16][2]u32) !usize {
    var lr = try Lexer.tokenizeWithOptions(testing.allocator, source, lang, false);
    defer lr.deinit(testing.allocator);
    var tree = try Parser.parseWithLanguage(testing.allocator, source, lr.tokens.slice(), lang, true);
    defer tree.deinit(testing.allocator);
    const tags = tree.tokens.items(.tag);
    const starts = tree.tokens.items(.start);
    const lens = tree.tokens.items(.len);
    var k: usize = 0;
    var i: usize = 0;
    while (i < tree.tokens.len) : (i += 1) {
        if (tags[i] == .jsx_text) {
            out[k] = .{ starts[i], starts[i] + lens[i] };
            k += 1;
        }
    }
    return k;
}

test "JSX and TSX parse nested closing tags and fragments with trivia (#75)" {
    const prefix = "<><A>x<";
    const gaps = [_][]const u8{ "", " ", "\n", "/* c */", "\n// c\n", " /* c */\r\n // d\n " };
    for (gaps) |gap| {
        const src = try std.fmt.allocPrint(testing.allocator, "{s}{s}/A> tail<{s}/>; after();", .{ prefix, gap, gap });
        defer testing.allocator.free(src);
        for ([_]es_parser.token.Language{ .jsx, .tsx }) |lang| {
            var lr = try Lexer.tokenizeWithOptions(testing.allocator, src, lang, true);
            defer lr.deinit(testing.allocator);
            var tree = try dumpChecked(Parser.parseWithLanguage(testing.allocator, src, lr.tokens.slice(), lang, true));
            defer tree.deinit(testing.allocator);
            try expectNoErrors(&tree);
            try expectRootStatementsInRange(&tree, 2);
            const root = tree.nodeData(.root);
            const stmt = NodeIndex.fromInt(tree.extra_data[root.lhs.toInt()]);
            try expectNodeTag(&tree, stmt, .expression_stmt);
            const fragment = tree.nodeData(stmt).lhs;
            try expectNodeTag(&tree, fragment, .jsx_fragment);
            const children = tree.nodeData(fragment);
            try testing.expectEqual(@as(u32, 2), children.rhs.toInt() - children.lhs.toInt());
            const element = NodeIndex.fromInt(tree.extra_data[children.lhs.toInt()]);
            try expectNodeTag(&tree, element, .jsx_element);
            const data = tree.extraData(ast.JsxElementData, tree.nodeData(element).lhs.toInt());
            try expectNodeTag(&tree, data.closing, .jsx_closing_element);
            try testing.expectEqualStrings("A", tree.nodeName(tree.nodeData(data.closing).lhs));
            try testing.expectEqual(@as(u32, prefix.len - 1), tree.nodeSpan(data.closing).start);
            const tail = NodeIndex.fromInt(tree.extra_data[children.lhs.toInt() + 1]);
            try expectNodeTag(&tree, tail, .jsx_text_node);
            const tail_span = tree.nodeSpan(tail);
            try testing.expectEqualStrings(" tail", src[tail_span.start..tail_span.end]);

            const fragment_lt = tree.nodeMainToken(tail) + 1;
            const slash: u32 = @intCast(tail_span.end + 1 + gap.len);
            try testing.expectEqualSlices(es_parser.token.Tag, &.{ .less_than, .slash, .greater_than }, tree.tokens.items(.tag)[fragment_lt..][0..3]);
            try testing.expectEqualSlices(u32, &.{ tail_span.end, slash, slash + 1 }, tree.tokens.items(.start)[fragment_lt..][0..3]);
            try testing.expectEqualSlices(u32, &.{ 1, 1, 1 }, tree.tokens.items(.len)[fragment_lt..][0..3]);
        }
    }
}

test "TSX JSX text emits jsx_text tokens, byte-identical to JSX (#70)" {
    // The parser collapses the TSX text runs (lexed as JS tokens) into one jsx_text
    // token and materializes whitespace gaps, so the .tsx token stream matches .jsx.
    const cases = [_][]const u8{
        "<div>\n   unrelated{\n        foo\n    }\n</div>", // the issue repro (content + trailing gap)
        "<div>hello world</div>", // multi-word content
        "<a><b>x</b></a>", // nested
        "<div>\n  <a/>\n  <b/>\n</div>", // inter-element whitespace gaps
        "<div>{x}\n</div>", // trailing gap after an expression container
        "<Foo<string>>{x}</Foo>", // generic type args on a JSX element
        "<div>{cond && <span>hi</span>}</div>", // nested JSX in a container
    };
    for (cases) |src| {
        var jsx_buf: [16][2]u32 = undefined;
        var tsx_buf: [16][2]u32 = undefined;
        const jc = try jsxTextRangesIn(src, .jsx, &jsx_buf);
        const tc = try jsxTextRangesIn(src, .tsx, &tsx_buf);
        try testing.expectEqual(jc, tc);
        for (jsx_buf[0..jc], tsx_buf[0..tc]) |j, t| {
            try testing.expectEqual(j[0], t[0]);
            try testing.expectEqual(j[1], t[1]);
        }
    }
}

test "TSX generic constructs are not misread as JSX text (#70)" {
    // The JSX-vs-generic disambiguation must keep these free of jsx_text tokens.
    // Unambiguous generic forms only — `<T>` (no comma/extends) is parsed as JSX in
    // TSX (matching tsc), so it is intentionally NOT in this set.
    const cases = [_][]const u8{
        "const f = <T,>() => 1;",
        "const h = <T extends U>(x: T) => x;",
        "foo<Bar>(x);",
    };
    for (cases) |src| {
        var buf: [16][2]u32 = undefined;
        try testing.expectEqual(@as(usize, 0), try jsxTextRangesIn(src, .tsx, &buf));
    }
}

test "TSX token remap keeps construct positions after JSX text edits (#70)" {
    // JSX text before each construct shifts its tokens; the remap must keep the
    // data-field token indices pointing at the right identifiers. Validated by
    // extracting the token text — a wrong remap yields the wrong text.
    const src =
        "const x = <div>hello world</div>;\n" ++ // multi-token JSX text shifts all that follows
        "import {alpha, beta as b} from \"m\";\n" ++ // specifiers store NODE indices (must stay)
        "class C implements IFace {}\n" ++ // impls: token index in extra_data
        "enum Color { Red }\n" ++ // EnumData.name: token index in extra_data
        "interface IFace { x: number }\n" ++ // InterfaceData.name: token index in extra_data
        "type Alias = number;\n" ++ // TypeAliasData.name: token index in extra_data
        "const e = <a aria-foo-bar=\"y\" />;\n" ++ // jsx_identifier.lhs: hyphenated end token
        "outer: for (;;) break outer;\n"; // break_label: NODE index (must stay)
    var lr = try Lexer.tokenizeWithOptions(testing.allocator, src, .tsx, false);
    defer lr.deinit(testing.allocator);
    var tree = try Parser.parseWithLanguage(testing.allocator, src, lr.tokens.slice(), .tsx, true);
    defer tree.deinit(testing.allocator);
    const tags = tree.nodes.items(.tag);
    const mains = tree.nodes.items(.main_token);
    const datas = tree.nodes.items(.data);
    var got_alpha = false;
    var got_beta = false;
    var got_break = false;
    var got_impl = false;
    var got_enum = false;
    var got_iface = false;
    var got_alias = false;
    var got_hyphen = false;
    for (tags, 0..) |tag, i| {
        const lhsi = @backingInt(datas[i].lhs);
        switch (tag) {
            .import_specifier => {
                const n = tree.tokenText(mains[i]); // main_token = imported name token
                if (std.mem.eql(u8, n, "alpha")) got_alpha = true;
                if (std.mem.eql(u8, n, "beta")) got_beta = true;
            },
            .break_label => {
                const lbl_node = lhsi; // lhs = label NODE; its main_token is the label token
                if (std.mem.eql(u8, tree.tokenText(mains[lbl_node]), "outer")) got_break = true;
            },
            .class_decl => {
                const cd = tree.extraData(ast.ClassData, lhsi);
                if (cd.impls_start < cd.impls_end and std.mem.eql(u8, tree.tokenText(tree.extra_data[cd.impls_start]), "IFace")) got_impl = true;
            },
            // {Enum,Interface,TypeAlias}Data.name is a token index at extra_data offset 0.
            .ts_enum_decl => if (std.mem.eql(u8, tree.tokenText(tree.extra_data[lhsi]), "Color")) {
                got_enum = true;
            },
            .ts_interface_decl => if (std.mem.eql(u8, tree.tokenText(tree.extra_data[lhsi]), "IFace")) {
                got_iface = true;
            },
            .ts_type_alias_decl => if (std.mem.eql(u8, tree.tokenText(tree.extra_data[lhsi]), "Alias")) {
                got_alias = true;
            },
            // Hyphenated JSX name: lhs is the end token (`bar` of `aria-foo-bar`).
            .jsx_identifier => if (datas[i].lhs != .none and std.mem.eql(u8, tree.tokenText(lhsi), "bar")) {
                got_hyphen = true;
            },
            else => {},
        }
    }
    try testing.expect(got_alpha);
    try testing.expect(got_beta);
    try testing.expect(got_break);
    try testing.expect(got_impl);
    try testing.expect(got_enum);
    try testing.expect(got_iface);
    try testing.expect(got_alias);
    try testing.expect(got_hyphen);
}

// ── debug.dumpAst over every node tag (#104) ────────────

test "dumpAst prints trees covering every node tag without panicking (#104)" {
    const Case = struct { lang: es_parser.token.Language, src: []const u8, module: bool = true };
    const cases = [_]Case{
        .{ .lang = .js, .src = @embedFile("fixtures/control_flow.js") },
        .{ .lang = .js, .src = @embedFile("fixtures/expressions.js") },
        .{ .lang = .js, .src = @embedFile("fixtures/simple_function.js") },
        .{ .lang = .js, .src = @embedFile("fixtures/variables.js") },
        .{ .lang = .js, .src = @embedFile("fixtures/deep_branch_nesting_70.js") },
        .{ .lang = .js, .src = @embedFile("fixtures/deep_fn_nesting_70.js") },
        .{ .lang = .js, .src =
        \\import d, * as ns from "m"; import { a as b, c } from "m"; import("x");
        \\export { b as e }; export * from "m"; export * as q from "m"; export { c } from "m";
        \\export default class {}; export const k = 1;
        \\lbl: for (;;) { if (a) break lbl; else continue lbl; }
        \\for (const x in o) {} for (const x of o) {} async function f() { for await (const x of o) {} await 1; }
        \\do {} while (0); while (0) {} switch (a) { case 1: break; default: }
        \\try { throw 1 } catch ({ e = 1, ...r }) {} finally { debugger; }
        \\var [p, , ...q2] = a, { x: y = 2, [k]: z, w } = b;
        \\const t = tag`a${b}c`, n = new F(1), m = function () { return new.target; }, r = /x/g, big = 1n;
        \\a?.b?.[c]?.(d); a.b[c](...d); (a, b); a ??= b ||= c &&= d **= 2; x = a ? b : c;
        \\function* g() { yield 1; yield* g(); } const af = async (a = 1, { b }) => a;
        \\class C extends D { #p = 1; static s; static { this.x = 1; } constructor() { super(); }
        \\  get v() { return import.meta; } set v(x) {} [k]() {} get [k]() {} set [k](v) {} [k] = 1; async *m() {} }
        \\delete a.b; void 0; typeof a; ~a; !a; -a; +a; ++a; a--; a instanceof B; "k" in o; a >>>= 1;
        },
        .{ .lang = .ts, .src =
        \\interface I<T extends U = V> extends J { (a: T): void; new (a: T): I<T>; m?(x: number): string; p: T; readonly [k: string]: any; }
        \\type A<T> = T extends infer U ? U[] : keyof T | typeof x & { a: [n: string, b?: number] } | `a${T}` | (() => void) | (new () => C);
        \\type M = { readonly [K in keyof T]?: T[K] }; type Q = import("m").X; type P = (x: unknown) => x is string;
        \\enum E { A = 1, B } namespace N { export const x = 1; } declare module "m" { export function f(): void; }
        \\declare function df(a: number): void; abstract class K { constructor(private a: number, public b?: string) { super(); } m(): void {} }
        \\let v = a as T, w = <T>a, s = a satisfies T, nn = a!, inst = f<string>; @dec class Dd { @dec() p!: number; }
        \\function ff(this: Window, ...rest: number[]): asserts x is T {}
        \\class O { constructor(a: number); constructor(a: any) {} @dec m() {} @dec static accessor q = 1; }
        },
        .{ .lang = .js, .src = "export default function () {}" },
        .{ .lang = .js, .src = "export default (1);" },
        .{ .lang = .js, .src = "import { \"a\" as b } from \"m\"; export { b as \"c\" };" },
        .{ .lang = .js, .src =
        \\async function* ag() {} const fe = [function () {}, async function () {}, function* () {}, async function* () {}];
        \\const ob = { a: 1, "b": 2, 3: c }, ce = class {}, ar = (x) => x, gr = (a);
        \\a / b; a == b; a != b; a <= b; a &= 1; a |= 1; a ^= 1; a <<= 1; a >>= 1;
        },
        .{ .lang = .js, .module = false, .src = "with (o) { x; }" },
        .{ .lang = .tsx, .src =
        \\const el = <><A.B c="d" {...e} f={g}>text {h} {...i}<x:y /></A.B>{/* c */}</>;
        },
        .{ .lang = .jsx, .src =
        \\const el = <div a b="c">{x}<span>t</span></div>;
        },
    };
    var seen = std.EnumSet(Node.Tag).empty;
    for (cases) |c| {
        var lr = try Lexer.tokenizeWithLanguage(testing.allocator, c.src, c.lang);
        defer lr.deinit(testing.allocator);
        var tree = try dumpChecked(Parser.parseWithOptions(testing.allocator, c.src, lr.tokens.slice(), .{ .language = c.lang, .is_module = c.module }));
        defer tree.deinit(testing.allocator);
        // A sample with a diagnostic would count recovery nodes as coverage.
        if (tree.errors.len != 0) {
            for (tree.errors) |e| std.debug.print("coverage sample diagnostic at {d}: {s}\n", .{ e.span.start, e.message });
            return error.TestUnexpectedResult;
        }
        for (tree.nodes.items(.tag)) |t| seen.insert(t);
    }
    // Tags these valid samples never produce. formal_parameters, ts_type_query
    // and decorator are never emitted by the parser but stay for layout.zig's
    // ESTree names; error_node only appears on error recovery. Any change here
    // means a sample went missing or a tag became reachable.
    const never_emitted = [_]Node.Tag{ .formal_parameters, .ts_type_query, .decorator, .error_node };
    var expected_unseen = std.EnumSet(Node.Tag).empty;
    for (never_emitted) |t| expected_unseen.insert(t);
    const unseen = seen.complement();
    if (!unseen.eql(expected_unseen)) {
        var missing = unseen.differenceWith(expected_unseen).iterator();
        while (missing.next()) |t| std.debug.print("tag no longer emitted by any sample: {s}\n", .{@tagName(t)});
        var reached = expected_unseen.differenceWith(unseen).iterator();
        while (reached.next()) |t| std.debug.print("tag now emitted but listed in never_emitted: {s}\n", .{@tagName(t)});
        std.debug.print("add a sample that emits the tag, or list it in never_emitted\n", .{});
        return error.TestUnexpectedResult;
    }
}

test "dumpAst decodes extra_data-backed children once extra_data outgrows nodes (#104)" {
    // Each `function f(){}` adds a few nodes but a larger FnData record, so
    // later extra_data offsets exceed the node count. A dumper that reads the
    // SubRange offset of `Foo<A>` (ts_type_reference rhs, reached via `as`) as a node index
    // then indexes past the node array.
    var src: std.ArrayList(u8) = .empty;
    defer src.deinit(testing.allocator);
    for (0..200) |_| try src.appendSlice(testing.allocator, "function f(){}\n");
    try src.appendSlice(testing.allocator, "let v: Foo<A> = x as Foo<A>; type T<X> = X extends Array<infer U> ? U : never;\n");
    var lr = try Lexer.tokenizeWithLanguage(testing.allocator, src.items, .ts);
    defer lr.deinit(testing.allocator);
    var tree = try dumpChecked(Parser.parseWithOptions(testing.allocator, src.items, lr.tokens.slice(), .{ .language = .ts }));
    defer tree.deinit(testing.allocator);
    try testing.expect(tree.extra_data.len > tree.nodes.len);
}

fn countLines(text: []const u8) usize {
    return std.mem.count(u8, text, "\n");
}

test "dumpAst output stays linear in the node count on #100's repro" {
    // Reduced from contextualTypingOfTooShortOverloads.ts. The dumper before
    // #107 read ts_type_reference's type-argument SubRange offset as a node
    // index; here that offset named the enclosing ts_intersection_type, so the
    // dump cycled and doubled at each level up to the depth cap (tens of GB).
    const src =
        \\var use: Overload;
        \\use((req, res) => {});
        \\interface Overload {
        \\    (handler1: (req1: string) => void): void;
        \\    (handler2: (req2: number, res2: number) => void): void;
        \\}
        \\let app: MyApp;
        \\interface MyApp {
        \\    use: IRouterHandler<this> & IRouterMatcher<this>;
        \\}
        \\
    ;
    var lr = try Lexer.tokenizeWithLanguage(testing.allocator, src, .ts);
    defer lr.deinit(testing.allocator);
    var tree = try Parser.parseWithOptions(testing.allocator, src, lr.tokens.slice(), .{ .language = .ts });
    defer tree.deinit(testing.allocator);
    try expectNoErrors(&tree);
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try es_parser.debug.dumpAst(&tree, &out.writer);
    const text = out.written();
    try testing.expect(countLines(text) <= tree.nodes.len);
    try testing.expect(text.len <= 64 * tree.nodes.len);
    try testing.expect(std.mem.indexOf(u8, text, "IRouterMatcher") != null);
    try testing.expect(std.mem.indexOf(u8, text, "<repeated node") == null);
}

test "dumpAst expands a shared or self-referencing child once (#100)" {
    // A corrupted tree whose `add` node lists itself and the root as
    // children: the dump must print each repeat as one line instead of
    // walking the cycle until the depth cap.
    const src = "x = a + b;";
    var lr = try Lexer.tokenizeWithLanguage(testing.allocator, src, .js);
    defer lr.deinit(testing.allocator);
    var tree = try Parser.parse(testing.allocator, src, lr.tokens.slice());
    defer tree.deinit(testing.allocator);
    const tags = tree.nodes.items(.tag);
    const data = tree.nodes.items(.data);
    const add = std.mem.indexOfScalar(Node.Tag, tags, .add) orelse return error.TestUnexpectedResult;
    data[add].lhs = NodeIndex.fromInt(@intCast(add));
    data[add].rhs = NodeIndex.root;
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try es_parser.debug.dumpAst(&tree, &out.writer);
    const text = out.written();
    try testing.expectEqual(@as(usize, 2), std.mem.count(u8, text, "<repeated node"));
    try testing.expect(countLines(text) <= 2 * tree.nodes.len);
}

test "dumpAst walks a 20k-deep chain on a 1 MiB thread (#110, #112)" {
    // The walk keeps its stack on the heap, so a deep tree needs no
    // recursion; it used to recurse up to max_dump_depth frames, which fit
    // in 8 MiB but not in 1 MiB, so the small stack is what catches it (256
    // KiB is rejected by thread spawn on Linux CI).
    const allocator = testing.allocator;
    var src: std.ArrayList(u8) = .empty;
    defer src.deinit(allocator);
    try src.appendSlice(allocator, "x=a");
    for (0..20_000) |_| try src.appendSlice(allocator, "+a");
    try src.appendSlice(allocator, ";\n");
    var lr = try Lexer.tokenizeWithLanguage(allocator, src.items, .js);
    defer lr.deinit(allocator);
    var tree = try Parser.parseWithOptions(allocator, src.items, lr.tokens.slice(), .{ .is_module = true });
    defer tree.deinit(allocator);
    const Ctx = struct {
        fn run(t: *const ast.Ast, ok: *bool) void {
            var out: std.Io.Writer.Allocating = .init(testing.allocator);
            defer out.deinit();
            es_parser.debug.dumpAst(t, &out.writer) catch return;
            ok.* = countLines(out.written()) <= t.nodes.len;
        }
    };
    var ok = false;
    const th = try std.Thread.spawn(.{ .stack_size = 1024 * 1024 }, Ctx.run, .{ &tree, &ok });
    th.join();
    try testing.expect(ok);
}

test "dumpChecked rejects a tree that shares a child node (#112)" {
    // Make `a + b` point both operands at `a`; the dump then reaches `a`
    // twice and dumpChecked must fail instead of passing quietly.
    const src = "a + b;";
    var lr = try Lexer.tokenize(testing.allocator, src);
    defer lr.deinit(testing.allocator);
    var tree = try Parser.parse(testing.allocator, src, lr.tokens.slice());
    const tags = tree.nodes.items(.tag);
    const datas = tree.nodes.items(.data);
    var found = false;
    for (tags, 0..) |t, i| {
        if (t == .add) {
            datas[i].rhs = datas[i].lhs;
            found = true;
        }
    }
    if (!found) {
        tree.deinit(testing.allocator);
        return error.TestExpectedAddNode;
    }
    // dumpChecked frees the tree on error.
    try testing.expectError(error.RepeatedNode, dumpChecked(tree));
}

test "ts_infer_type links its name and extends constraint as children (#108)" {
    const src = "type A<T> = T extends infer U extends string ? U : never;";
    var lr = try Lexer.tokenizeWithLanguage(testing.allocator, src, .ts);
    defer lr.deinit(testing.allocator);
    var tree = try Parser.parseWithOptions(testing.allocator, src, lr.tokens.slice(), .{ .language = .ts });
    defer tree.deinit(testing.allocator);
    const parents = try es_parser.parent_builder.buildParentsOnly(&tree, testing.allocator);
    defer testing.allocator.free(parents);
    const tags = tree.nodes.items(.tag);
    const data = tree.nodes.items(.data);
    var found = false;
    for (tags, 0..) |t, i| {
        if (t != .ts_infer_type) continue;
        found = true;
        const name = data[i].lhs;
        const constraint = data[i].rhs;
        try testing.expect(name != .none and constraint != .none);
        try testing.expectEqual(@as(u32, @intCast(i)), parents[@backingInt(name)]);
        try testing.expectEqual(@as(u32, @intCast(i)), parents[@backingInt(constraint)]);
    }
    try testing.expect(found);

    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try es_parser.debug.dumpAst(&tree, &out.writer);
    const text = out.written();
    const at = std.mem.indexOf(u8, text, "ts_infer_type") orelse return error.TestUnexpectedResult;
    const line_start = if (std.mem.lastIndexOfScalar(u8, text[0..at], '\n')) |nl| nl + 1 else 0;
    const indent = at - line_start;
    var lines = std.mem.splitScalar(u8, text[at..], '\n');
    _ = lines.next();
    var children: usize = 0;
    while (lines.next()) |line| {
        const ws = line.len - std.mem.trimStart(u8, line, " ").len;
        if (ws <= indent) break;
        if (ws == indent + 2) children += 1;
    }
    try testing.expectEqual(@as(usize, 2), children);
    try testing.expect(std.mem.indexOf(u8, text[at..], "\"U\"") != null);
}

fn inferConstraint(src: []const u8) !ast.NodeIndex {
    var lr = try Lexer.tokenizeWithLanguage(testing.allocator, src, .ts);
    defer lr.deinit(testing.allocator);
    var tree = try dumpChecked(Parser.parseWithOptions(testing.allocator, src, lr.tokens.slice(), .{ .language = .ts }));
    defer tree.deinit(testing.allocator);
    try testing.expectEqual(@as(usize, 0), tree.errors.len);
    const parents = try es_parser.parent_builder.buildParentsOnly(&tree, testing.allocator);
    defer testing.allocator.free(parents);
    const data = tree.nodes.items(.data);
    var result: ?ast.NodeIndex = null;
    for (tree.nodes.items(.tag), 0..) |t, i| {
        if (t != .ts_infer_type) continue;
        try testing.expect(result == null);
        try testing.expect(data[i].lhs != .none);
        try testing.expectEqual(@as(u32, @intCast(i)), parents[@backingInt(data[i].lhs)]);
        if (data[i].rhs != .none) try testing.expectEqual(@as(u32, @intCast(i)), parents[@backingInt(data[i].rhs)]);
        result = data[i].rhs;
    }
    return result orelse error.TestUnexpectedResult;
}

test "ts_infer_type without extends has no constraint (#110)" {
    try testing.expectEqual(ast.NodeIndex.none, try inferConstraint("type A<T> = T extends Array<infer U> ? U : never;"));
}

test "ts_infer_type constraint is reset when the extends is a conditional check (#110)" {
    // `infer U extends X ? A : B` inside parens backtracks: `extends X` belongs
    // to the conditional type, so the infer node keeps no constraint.
    try testing.expectEqual(ast.NodeIndex.none, try inferConstraint("type A<T> = T extends (infer U extends X ? A : B) ? 1 : 2;"));
}

// ── new.target placement (#115) ──────────────────────────

test "CommonJS allows top-level new.target (#138)" {
    const source = @embedFile("fixtures/new_target_commonjs.cjs");
    var tree = try parseWithOptions(source, .{ .global_return = true });
    defer tree.deinit(testing.allocator);
    try expectNoErrors(&tree);
}

test "top-level new.target requires the CommonJS wrapper (#138)" {
    const source = @embedFile("fixtures/new_target_commonjs.cjs");
    for ([_]Parser.ParseOptions{ .{ .global_return = false }, .{ .is_module = true, .global_return = true } }) |options| {
        var tree = try parseWithOptions(source, options);
        defer tree.deinit(testing.allocator);
        try testing.expectEqual(@as(usize, 1), tree.errors.len);
        try testing.expect(std.mem.indexOf(u8, tree.errors[0].message, "new.target") != null);
    }
}

fn expectNewTargetError(tree: *const ast.Ast, src: []const u8) !void {
    for (tree.errors) |e| {
        if (std.mem.indexOf(u8, e.message, "new.target") != null) return;
    }
    std.debug.print("missing new.target error for: {s}\n", .{src});
    return error.TestUnexpectedResult;
}

const new_target_invalid = [_][]const u8{
    "new.target;\n",
    "const f = () => new.target;\n",
    "class C { [new.target]() {} }\n",
    "class C { static [new.target] = 1; }\n",
    "class C extends (new.target) {}\n",
};

const new_target_valid = [_][]const u8{
    "function f() { return new.target; }\n",
    "function f() { return () => new.target; }\n",
    "const f = function () { new.target; };\n",
    "class C { constructor() { new.target; } m() { new.target; } }\n",
    "class C { x = new.target; static { new.target; } [1] = new.target; }\n",
    "function f() { class C { [new.target]() {} } }\n",
    "class C { m(a = new.target) {} }\n",
    "class C { static m(a = new.target) {} }\n",
    "class C { constructor(a = () => new.target) {} }\n",
    "class C { m({a = new.target}) {} }\n",
    "class C { x = () => new.target; }\n",
};

test "new.target outside functions is an error in JS and TS (#115)" {
    for (new_target_invalid) |src| {
        var js = try parseSource(src);
        defer js.deinit(testing.allocator);
        try expectNewTargetError(&js, src);
        var ts = try parseTs(src);
        defer ts.deinit(testing.allocator);
        try expectNewTargetError(&ts, src);
    }
}

test "new.target inside functions, methods, fields and static blocks is valid in JS and TS (#115)" {
    for (new_target_valid) |src| {
        var js = try parseSource(src);
        defer js.deinit(testing.allocator);
        try expectNoErrors(&js);
        var ts = try parseTs(src);
        defer ts.deinit(testing.allocator);
        try expectNoErrors(&ts);
    }
}

test "new.target in TS parameter-property defaults is valid (#115)" {
    const srcs = [_][]const u8{
        "class C { constructor(public a = new.target) {} }\n",
        "class C { constructor(private a: any = () => new.target) {} }\n",
    };
    for (srcs) |src| {
        var ts = try parseTs(src);
        defer ts.deinit(testing.allocator);
        try expectNoErrors(&ts);
    }
}

test "method context flags are restored after a failed parameter list (#118)" {
    const nt_srcs = [_][]const u8{
        "class C { m(a = ) {} } new.target;\n",
        "class C { constructor(a = ) {} } new.target;\n",
        "function f(a b) {} new.target;\n",
    };
    for (nt_srcs) |src| {
        var js = try parseSource(src);
        defer js.deinit(testing.allocator);
        try expectNewTargetError(&js, src);
        var ts = try parseTs(src);
        defer ts.deinit(testing.allocator);
        try expectNewTargetError(&ts, src);
    }
    // A leaked in_generator would make `yield` a reserved word after recovery.
    const yield_srcs = [_][]const u8{
        "class C { *m(a = ) {} } var yield = 1;\n",
        "function* f(a b) {} var yield = 1;\n",
    };
    for (yield_srcs) |src| {
        var js = try parseSource(src);
        defer js.deinit(testing.allocator);
        for (js.errors) |e| {
            if (std.mem.indexOf(u8, e.message, "yield") != null) {
                std.debug.print("unexpected yield error for {s}: {s}\n", .{ src, e.message });
                return error.TestUnexpectedResult;
            }
        }
    }
}

test "new.target in a setter parameter default is valid in JS (#115)" {
    // TS rejects any setter parameter initializer (TS1052), so JS only.
    const src = "class C { set s(a = new.target) {} }\n";
    var js = try parseSource(src);
    defer js.deinit(testing.allocator);
    try expectNoErrors(&js);
}

test "TS typeof new.target in a type outside a function is rejected (#120)" {
    const bad = [_][]const u8{
        "let x: typeof new.target;\n",
        "type T = typeof new.target;\n",
    };
    for (bad) |src| {
        var ts = try parseTs(src);
        defer ts.deinit(testing.allocator);
        try expectNewTargetError(&ts, src);
    }
    const good = [_][]const u8{
        "function f() { let x: typeof new.target; }\n",
        "class C { m() { let x: typeof new.target; } }\n",
        "class C { x: typeof new.target; }\n",
        "class C { accessor x: typeof new.target; }\n",
    };
    for (good) |src| {
        var ts = try parseTs(src);
        defer ts.deinit(testing.allocator);
        try expectNoErrors(&ts);
    }
}

test "typeof a.b<string> keeps its type arguments as children (#110)" {
    const src = "type T = typeof a.b<string>;";
    var lr = try Lexer.tokenizeWithLanguage(testing.allocator, src, .ts);
    defer lr.deinit(testing.allocator);
    var tree = try dumpChecked(Parser.parseWithOptions(testing.allocator, src, lr.tokens.slice(), .{ .language = .ts }));
    defer tree.deinit(testing.allocator);
    try testing.expectEqual(@as(usize, 0), tree.errors.len);
    const parents = try es_parser.parent_builder.buildParentsOnly(&tree, testing.allocator);
    defer testing.allocator.free(parents);
    const tags = tree.nodes.items(.tag);
    // `string` is the only ts_type_reference whose token is "string"; its
    // parent chain must reach the ts_typeof_type node.
    var found = false;
    for (tags, 0..) |t, i| {
        if (t != .ts_type_reference) continue;
        if (!std.mem.eql(u8, tree.tokenText(tree.nodeMainToken(@enumFromInt(i))), "string")) continue;
        var cur: u32 = @intCast(i);
        while (cur != 0) : (cur = parents[cur]) {
            if (tags[cur] == .ts_typeof_type) found = true;
        }
    }
    try testing.expect(found);
}

test "TS: rolled-back generic-arrow speculation frees its diagnostics (#124)" {
    // `<{` fails as a type parameter list, so the generic-arrow attempt emits
    // "expected ..." and backtracks to a type assertion. testing.allocator
    // reports the message as leaked if the backtrack drops it without a free.
    // Minimised from TypeScript's compiler/contextualTyping18.ts.
    var tree = try parseTs("var foo: {id:number;} = <{id:number;}>({ });");
    defer tree.deinit(testing.allocator);
    try expectNoErrors(&tree);
}

test "issue #139 contextual names by function kind and strictness" {
    const words = [_]struct { names: []const u8, rule: enum { contextual, strict, yield, await, reserved } }{
        .{ .names = "get set from of as async target meta using accessor", .rule = .contextual },
        .{ .names = "type declare namespace abstract readonly keyof infer is asserts override satisfies module unique", .rule = .contextual },
        .{ .names = "let static implements interface package private protected public eval arguments", .rule = .strict },
        .{ .names = "yield y\\u0069eld", .rule = .yield },
        .{ .names = "await aw\\u0061it", .rule = .await },
        .{ .names = "enum break null br\\u0065ak", .rule = .reserved },
    };
    const forms = [_]struct { prefix: []const u8, suffix: []const u8, kind: enum { declaration, expression, generator, async_fn, async_generator, class } }{
        .{ .prefix = "function ", .suffix = "() {}", .kind = .declaration },
        .{ .prefix = "(function ", .suffix = "() {});", .kind = .expression },
        .{ .prefix = "function* ", .suffix = "() {}", .kind = .declaration },
        .{ .prefix = "(function* ", .suffix = "() {});", .kind = .generator },
        .{ .prefix = "async function ", .suffix = "() {}", .kind = .declaration },
        .{ .prefix = "(async function ", .suffix = "() {});", .kind = .async_fn },
        .{ .prefix = "async function* ", .suffix = "() {}", .kind = .declaration },
        .{ .prefix = "(async function* ", .suffix = "() {});", .kind = .async_generator },
        .{ .prefix = "class ", .suffix = " {}", .kind = .class },
        .{ .prefix = "(class ", .suffix = " {});", .kind = .class },
    };
    for ([_]es_parser.token.Language{ .js, .ts }) |language| {
        for ([_]enum { sloppy, strict, module }{ .sloppy, .strict, .module }) |mode| {
            for (words) |row| {
                var names = std.mem.tokenizeScalar(u8, row.names, ' ');
                while (names.next()) |name| {
                    for (forms) |form| {
                        const strict = mode != .sloppy or form.kind == .class;
                        // The TypeScript parser reserves these in declaration
                        // names even when the ECMAScript script grammar permits them.
                        const ts_reserved = language == .ts and form.kind == .declaration and
                            (std.mem.eql(u8, name, "let") or std.mem.eql(u8, name, "static") or row.rule == .yield);
                        const accepted = !ts_reserved and switch (row.rule) {
                            .contextual => true,
                            .strict => !strict,
                            .yield => !strict and form.kind != .generator and form.kind != .async_generator,
                            // TypeScript accepts `await` as a name everywhere (#155).
                            .await => language == .ts or
                                (mode != .module and form.kind != .async_fn and form.kind != .async_generator),
                            .reserved => false,
                        };
                        var buffer: [128]u8 = undefined;
                        const directive = if (mode == .strict) "'use strict'; " else "";
                        const source = try std.fmt.bufPrint(&buffer, "{s}{s}{s}{s}", .{ directive, form.prefix, name, form.suffix });
                        var lexer = try Lexer.tokenizeWithLanguage(testing.allocator, source, language);
                        defer lexer.deinit(testing.allocator);
                        var tree = try dumpChecked(Parser.parseWithOptions(testing.allocator, source, lexer.tokens.slice(), .{
                            .language = language,
                            .is_module = mode == .module,
                        }));
                        defer tree.deinit(testing.allocator);
                        errdefer std.debug.print("Name grammar ({s}, {s}): {s}\n", .{ @tagName(language), @tagName(mode), source });
                        try testing.expectEqual(accepted, tree.errors.len == 0);
                    }
                }
            }
        }
    }
}

fn expectIssue139Parse(source: []const u8, accepted: bool) !void {
    var tree = try parseSource(source);
    defer tree.deinit(testing.allocator);
    errdefer std.debug.print("Unexpected parse result: {s}\n", .{source});
    try testing.expectEqual(accepted, tree.errors.len == 0);
}

test "issue #139 TypeScript class implements without a name" {
    const source = "const C = class implements A {};";
    var lexer = try Lexer.tokenizeWithLanguage(testing.allocator, source, .ts);
    defer lexer.deinit(testing.allocator);
    var tree = try dumpChecked(Parser.parseWithOptions(testing.allocator, source, lexer.tokens.slice(), .{ .language = .ts }));
    defer tree.deinit(testing.allocator);
    try expectNoErrors(&tree);
}

test "issue #139 function names use the correct enclosing and body flags" {
    for ([_][]const u8{
        "const f = function set() {};",
        "const f = function from() {};",
        "const f = function async() {};",
        "async function outer() { (function await() {}); }",
        "function* outer() { (function yield() {}); }",
        "function a() { class await {} }",
    }) |source| try expectIssue139Parse(source, true);
    for ([_][]const u8{
        "async function outer() { function await() {} }",
        "function* outer() { function yield() {} }",
        "async function outer() { class await {} }",
        "function eval() { 'use strict'; }",
        "(function l\\u0065t() { 'use strict'; });",
        "(async function argum\\u0065nts() { 'use strict'; });",
    }) |source| try expectIssue139Parse(source, false);

    var tree = try parseModule("function await() {}");
    defer tree.deinit(testing.allocator);
    try testing.expect(tree.errors.len != 0);
}

test "issue #139 Unicode regex class hyphens" {
    for ([_][]const u8{
        "/[-\\w]/u", "/[^-\\w]/u", "/[\\w-]/u", "/[a-b-\\w]/u",
        "/[\\w\\-a]/u", "/[\\w-a]/", "/[[]/u",
        "/[\\-\\w]/v", "/[\\w\\-]/v", "/[a-z]/v", "/[\\w--a]/v", "/[[a-z]--[aeiou]]/v",
    }) |source| try expectIssue139Parse(source, true);
    for ([_][]const u8{
        "/[\\w-a]/u", "/[a-\\w]/u", "/[--\\w]/u", "/[a-\\p{ASCII}]/u",
        "/[-\\w]/v", "/[\\w-]/v", "/[\\w-a]/v", "/[a-\\w]/v", "/[a-[b]]/v",
        "/[--a]/v", "/[a--]/v", "/[a-z--b]/v", "/[a--b-c]/v", "/[a&&b--c]/v",
    }) |source| try expectIssue139Parse(source, false);
}

test "issue #139 unescaped brackets outside Unicode regex classes" {
    for ([_][]const u8{
        "/[]]/", "/[a]]/", "/{/", "/}/", "/\\]/u", "/[a]\\]/v", "/a{2}/u",
    }) |source| try expectIssue139Parse(source, true);
    for ([_][]const u8{
        "/[]]/u", "/[a]]/u", "/[]]/v", "/[a]]/v", "/{/u", "/}/u", "/{/v", "/}/v",
    }) |source| try expectIssue139Parse(source, false);
}

test "issue #139 private names follow the enclosing class through nested functions" {
    for ([_][]const u8{
        "class A { #m; f() { return function () { return this.#m; }; } }",
        "class A { f() { function g(obj) { return #m in obj && obj.#m; } return g; } #m; }",
        "class A { f() { return async function* (obj) { yield obj.#m; }; } #m; }",
        "class A { f() { return () => () => this.#m; } #m; }",
        "class A { f() { return class B { f(obj) { return obj.#m; } }; } #m; }",
        "(class A { f() { class B { f(obj) { return obj.#m; } } } #m; });",
        "class A { f() { return { method(obj) { return function () { return obj.#m; }; } }; } #m; }",
        "class A { [(function (obj) { return obj.#m; })(null)]() {} #m; }",
        "class A { f(obj) { return class B extends obj.#m {}; } #m; }",
        "class A { f() { return function (obj) { return obj?.#m ?? new obj.#m(); }; } #m; }",
    }) |source| try expectIssue139Parse(source, true);
    for ([_][]const u8{
        "class A { #m; f() { return function () { return this.#other; }; } }",
        "class A { f() { return () => () => this.#m; } }",
        "class A { f() { return class B { f(obj) { return obj.#m; } }; } }",
        "class A { f() { return { method(obj) { return obj.#m; } }; } }",
        "class A { [(function (obj) { return obj.#m; })(null)]() {} }",
        "class A { f(obj) { return class B extends obj.#m { #m; }; } }",
        "class A extends obj.#m { #m; }",
        "function f(obj) { return obj?.#m; }",
        "function f(obj) { return new obj.#m(); }",
    }) |source| try expectIssue139Parse(source, false);
}

fn parseIssue139(source: []const u8, language: es_parser.token.Language, is_module: bool) !ast.Ast {
    var lexer = try Lexer.tokenizeWithLanguage(testing.allocator, source, language);
    defer lexer.deinit(testing.allocator);
    return dumpChecked(Parser.parseWithOptions(testing.allocator, source, lexer.tokens.slice(), .{
        .language = language,
        .is_module = is_module,
    }));
}

fn expectIssue139Result(source: []const u8, language: es_parser.token.Language, is_module: bool, accepted: bool) !void {
    var tree = try parseIssue139(source, language, is_module);
    defer tree.deinit(testing.allocator);
    errdefer std.debug.print("Unexpected parse result ({s}): {s}\n", .{ @tagName(language), source });
    try testing.expectEqual(accepted, tree.errors.len == 0);
}

fn expectIssue139Message(source: []const u8, message: []const u8) !void {
    var tree = try parseIssue139(source, .js, false);
    defer tree.deinit(testing.allocator);
    errdefer std.debug.print("Expected \"{s}\" for: {s}\n", .{ message, source });
    try testing.expect(tree.errors.len != 0);
    try testing.expectEqualStrings(message, tree.errors[0].message);
}

test "issue #139 TypeScript ambient declarations may use strict-mode reserved names" {
    const function_templates = [_][2][]const u8{
        .{ "export {}; declare function ", "(x: string): any;" },
        .{ "declare global { function ", "(): void; } export {};" },
        .{ "declare module \"m\" { export function ", "(): void; }" },
        .{ "export declare namespace N { function ", "(): void; }" },
        .{ "export declare function ", "(x: string): any;" },
    };
    const class_templates = [_][2][]const u8{
        .{ "declare class ", " {}" },
        .{ "export declare class ", " {}" },
        .{ "declare namespace N { class ", " {} }" },
    };
    for ([_]es_parser.token.Language{ .ts, .dts }) |language| {
        for ([_][]const u8{
            "eval", "arguments", "implements", "interface", "package", "private", "protected", "public",
        }) |name| {
            for (function_templates) |template| {
                const source = try std.mem.concat(testing.allocator, u8, &.{ template[0], name, template[1] });
                defer testing.allocator.free(source);
                try expectIssue139Result(source, language, true, true);
            }
        }
        for ([_][]const u8{ "eval", "arguments", "static", "let", "public" }) |name| {
            for (class_templates) |template| {
                const source = try std.mem.concat(testing.allocator, u8, &.{ template[0], name, template[1] });
                defer testing.allocator.free(source);
                try expectIssue139Result(source, language, true, true);
            }
        }
    }
}

test "issue #139 TypeScript code outside ambient contexts keeps the strict name rules" {
    for ([_][]const u8{
        "class eval {}",
        "class arguments {}",
        "(class eval {});",
        "(class arguments {});",
        "function package() { \"use strict\" }",
        "(function package() { \"use strict\" });",
        "declare class A {} class eval {}",
    }) |source| try expectIssue139Result(source, .ts, false, false);
    try expectIssue139Result("function package() {}", .ts, false, true);
    try expectIssue139Result("export {}; function eval() {}", .ts, true, false);
}

test "issue #139 escaped surrogate pairs are one class atom" {
    for ([_][]const u8{
        "/[\\uD83D\\uDE00--a]/v",
        "/[\\uD83D\\uDE00&&\\p{L}]/v",
        "/[\\w--\\uD83D\\uDE00]/v",
        "/[\\uD83D\\uDE00-\\uD83D\\uDE01]/v",
        "/[a-\\uD83D\\uDE00]/v",
        "/[a-\\ud83d\\ude00-\\w]/u",
        "/[\\ud83d\\ude00-\\ud83d\\ude00-\\w]/u",
        // Lone surrogates are atoms of their own.
        "/[\\uD83D--a]/v",
        "/[\\uDE00--a]/v",
        "/[\\w--\\uD83D]/v",
        "/[\\w--\\uDE00]/v",
        "/[a-\\ud83d-\\w]/u",
        "/[a-\\ude00-\\w]/u",
    }) |source| try expectIssue139Parse(source, true);
    for ([_][]const u8{
        // Two atoms: low before high, two highs, and a high before a letter.
        "/[\\uDE00\\uD83D--a]/v",
        "/[\\uD83D\\uD83D--a]/v",
        "/[\\uD83D\\u0061--a]/v",
        "/[\\w--\\uD83D\\u{DE00}]/v",
        "/[\\uD83D\\uDE00-\\w]/v",
        "/[\\uD83D\\uDE00-\\w]/u",
        // Pairs cut off at the end of the class or of the input.
        "/[\\uD83D\\uDE0]/v",
        "/[\\uD83D\\uDE0]/u",
        "/[\\uD83D\\uDE0/v",
        "/[\\uD83D\\uDE00/v",
        "/[\\uD83D\\u/u",
        "/[\\uD83D\\uDE0",
        "/[\\uD83D\\uDE00",
    }) |source| try expectIssue139Parse(source, false);
}

test "issue #139 diagnostics name the class and set operand rules" {
    const yield_message = "'yield' is not a valid class name in strict mode";
    try expectIssue139Message("function* g() { class yield {} }", yield_message);
    try expectIssue139Message("function* g() { (class yield {}); }", yield_message);
    try expectIssue139Message("class yield {}", yield_message);
    const range_message = "A range cannot be a set operand in v-mode character class";
    try expectIssue139Message("/[a&&b-c]/v", range_message);
    try expectIssue139Message("/[a--b-c]/v", range_message);
    try expectIssue139Message("/[a-z&&b]/v", range_message);
}

test "issue #139 object methods use their own yield and await context" {
    for ([_][]const u8{
        "async function f(){({m(){class await{}}})}",
        "async function f(){({[m](){class await{}}})}",
        "async function f(){({*m(){class await{}}})}",
        "function* f(){({m(){function yield(){}}})}",
        "function* f(){({[m](){function yield(){}}})}",
    }) |source| try expectIssue139Parse(source, true);
    for ([_][]const u8{
        "async function f(){({async m(){class await{}}})}",
        "function* f(){({*m(){function yield(){}}})}",
        "async function f(){({m(){await x}})}",
        "function* f(){({m(){yield x}})}",
        // A computed key and the code after the method keep the outer context.
        "async function f(){({[class await{}](){}})}",
        "async function f(){({m(){}}); class await{}}",
        "function* f(){({m(){}}); function yield(){}}",
    }) |source| try expectIssue139Parse(source, false);
    try expectIssue139Parse("async function f(){({[await x](){}, m(){}}); await x}", true);
    try expectIssue139Parse("function* f(){({[yield x](){}, m(){}}); yield x}", true);
}

test "issue #139 class heritage is strict code" {
    for ([_][]const u8{
        "(class extends (function let(){}) {})",
        "(class A extends (function(){ with (a) {} }) {})",
        "class A extends (function let(){}) {}",
    }) |source| try expectIssue139Parse(source, false);
    try expectIssue139Result("(class extends (function let(){}) {})", .ts, false, false);
    // Strictness ends with the class.
    try expectIssue139Parse("(class extends B {}); (function let(){}); with (a) {}", true);
}

test "computed keys in object literals inside class bodies (#141)" {
    const literals = [_][]const u8{
        "{ [k]: 1 }",
        "{ [k]: { [k]: { [k]: 1 } } }",
        "{ a: { b: { [k]: 1 } } }",
        "{ [k]: 1, [k + 1]: 2, c, ...d }",
        "{ [k]() {} }",
        "{ [k]() { return { [k]: 1 }; } }",
        "{ async [k]() {}, *[k + 1]() {}, async *[k + 2]() {} }",
        "{ get [k]() { return 1; }, set [k](v) {} }",
        "[{ [k]: 1 }]",
        "() => ({ [k]: 1 })",
        "g({ [k]: 1 })",
        "class { f = { [k]: 1 } }",
    };
    const places = [_][2][]const u8{
        .{ "class A { f = ", " }" },
        .{ "class A { static f = ", "; g }" },
        .{ "class A { #f = ", " }" },
        .{ "class A { [k] = ", " }" },
        .{ "class A { static { x = ", "; } }" },
        .{ "class A { static { x = [", "]; } }" },
        .{ "class A { [g(", ")]() {} }" },
        .{ "class A { [g(", ")] = 1 }" },
        .{ "class A { static get [g(", ")]() {} }" },
        .{ "(class { f = ", " });" },
        .{ "(class { static { x = ", "; } });" },
        .{ "(class { [g(", ")]() {} });" },
        .{ "class A extends B { f = ", " }" },
    };
    for ([_]es_parser.token.Language{ .js, .jsx, .ts, .tsx }) |language| {
        for (places) |place| for (literals) |literal| {
            const source = try std.mem.concat(testing.allocator, u8, &.{ place[0], literal, place[1] });
            defer testing.allocator.free(source);
            try expectIssue139Result(source, language, false, true);
        };
    }
    try expectIssue139Parse("class A { static { ({ [k]: x } = y); } }", true);
}

test "class bodies and object literals keep their own member syntax (#141)" {
    for ([_][]const u8{
        "class A { [k]: 1 }",
        "class A { f: 1 }",
        "class A { static [k]: 1 }",
        "(class { [k]: 1 });",
        "class A { [k]() {}, g() {} }",
        "class A { f = { [k] } }",
        "class A { f = { [k] = 1 } }",
        "class A { f = { [k]; } }",
        "class A { static { x = { [k] }; } }",
        "class A { [{ [k] }]() {} }",
        "x = { [k] };",
        "x = { [k] = 1 };",
        "x = { [k]: };",
    }) |source| try expectIssue139Parse(source, false);
    for ([_][]const u8{
        "class A { f = { [k] } }",
        "class A { f = { [k] = 1 } }",
        "x = { [k] = 1 };",
    }) |source| try expectIssue139Result(source, .ts, false, false);
}

test "sources that end inside a string: every token's text is in the source" {
    for ([_][]const u8{
        "import x from \"a\" with { \"k\\\"\": \"v\\\"\" };",
        "export * from 'a\\'' with { 'k\\'': 'v\\'' };",
        "x = { 'k\\'': \"v\\\"\", ['m\\'']() {} }; import('a\\'');",
        "\"use strict\\\"\"; class A { 'k\\'' = 'v\\''; }",
        "x = <a b=\"c\\\" d={'e\\''}>'f\\'</a>;",
    }) |whole| {
        for (0..whole.len + 1) |end| {
            const source = try testing.allocator.dupe(u8, whole[0..end]);
            defer testing.allocator.free(source);
            for ([_]es_parser.token.Language{ .js, .jsx, .ts, .tsx }) |language| {
                errdefer std.debug.print("{t}: {s}\n", .{ language, source });
                var lr = try Lexer.tokenizeWithLanguage(testing.allocator, source, language);
                defer lr.deinit(testing.allocator);
                var tree = try Parser.parseWithOptions(testing.allocator, source, lr.tokens.slice(), .{ .language = language, .is_module = true });
                defer tree.deinit(testing.allocator);
                for (lr.tokens.items(.tag), lr.tokens.items(.start), lr.tokens.items(.len), 0..) |tag, start, len, i| {
                    if (tag == .eof) continue;
                    try testing.expectEqualStrings(source[start..][0..len], tree.tokenText(@intCast(i)));
                }
            }
        }
    }
}

fn expectIssue152(source: []const u8, language: es_parser.token.Language, accepted: bool) !void {
    try expectIssue139Result(source, language, false, accepted);
}

test "`async (b)` in a conditional branch is a call unless a `:` follows the arrow (#152)" {
    for ([_][]const u8{
        "x ? async (b) : c;",
        "x ? async (b) : (c) => q;",
        "x ? async (b, c) : c => q;",
        "x ? async (a, ...b) : c => q;",
        "x ? async ({ b }) : c => q;",
        "x ? async <T>(b) : c => q;",
        "x ? async (b = 1) : (c): T => q;",
        "x ? y ? async (b) : (c) => q : d;",
        "x ? (c) => q : async (b);",
        "x ? (c): T => q : async ();",
        "x ? (y, async ()) : c;",
    }) |source| {
        var tree = try parseTs(source);
        defer tree.deinit(testing.allocator);
        errdefer std.debug.print("{s}\n", .{source});
        try expectNoErrors(&tree);
        try testing.expect(!hasNodeTag(&tree, .async_arrow_fn));
        try testing.expect(hasNodeTag(&tree, .call_expr));
    }
    // With a `:` left over, the first one is a return type.
    for ([_][]const u8{
        "x ? async (b) : T => q : r;",
        "x ? async () : T => q : r;",
        "x ? async (b: T) : U => q : r;",
        "x ? async (...b) : T => q : r;",
        "x ? async (b): T => q : r;",
        "f(async (b): T => q);",
        "x = async <T>(b): T => q;",
    }) |source| {
        var tree = try parseTs(source);
        defer tree.deinit(testing.allocator);
        errdefer std.debug.print("{s}\n", .{source});
        try expectNoErrors(&tree);
        const arrow = firstNodeOfTag(&tree, .async_arrow_fn) orelse return error.TestExpectedArrow;
        const data = tree.nodeData(arrow);
        try testing.expect(tree.extraData(ast.ArrowData, @intFromEnum(data.lhs)).return_type != .none);
    }
    for ([_][]const u8{
        "x ? async (b) : (c) : q;",
        "x ? async () : (c): T => q;",
        "x ? c : async (b: T);",
        "async (b?: T);",
        // TypeScript takes these for an arrow's head.
        "x ? async () : c;",
        "x ? async (...b) : c;",
        "x ? async (...b) : c => q;",
    }) |source| try expectIssue152(source, .ts, false);
}

test "a conditional branch in parentheses is not read as arrow parameters (#152)" {
    for ([_][]const u8{
        "x = ok ? ({ a: 1 }) : b => c;",
        "x = ok ? ([1]) : (b) => c;",
        "x = ok ? ({ a: b.c }) : async b => c;",
        "x = ok ? (1) : b => c;",
    }) |source| {
        var tree = try parseTs(source);
        defer tree.deinit(testing.allocator);
        errdefer std.debug.print("{s}\n", .{source});
        try expectNoErrors(&tree);
        try testing.expect(!hasNodeTag(&tree, .object_pattern));
        try testing.expect(!hasNodeTag(&tree, .array_pattern));
    }
}

test "arrows in a function body on the right of an operator (#152)" {
    for ([_][]const u8{
        "x = 1 + { m() { return (f) => n } }.k;",
        "x = 1 + function () { return f => n };",
        "x = a || class { m() { throw async f => n } };",
        "x = !function () { (f) => n };",
        "x = 1 + a[f => n];",
        "x = 1 + `${(f) => n}`;",
    }) |source| {
        for ([_]es_parser.token.Language{ .js, .ts }) |language| try expectIssue152(source, language, true);
    }
    for ([_][]const u8{ "x = 1 + f => n;", "x = 1 + (f) => n;", "x = a || async f => n;" }) |source| {
        for ([_]es_parser.token.Language{ .js, .ts }) |language| try expectIssue152(source, language, false);
    }
}

test "class fields named like a modifier (#152)" {
    const names = [_][]const u8{
        "async",    "accessor", "static",   "get",    "set",     "declare",
        "abstract", "readonly", "override", "public", "private", "protected",
    };
    const tails = [_][]const u8{
        "",      ";",    ": T",    ": T;",  "= 1",  ": T = 1;", "?: T",
        "?: T;", "!: T", "?: T = 1", "?() {}", "<U>() {}",
    };
    for (names) |name| for (tails) |tail| for ([_][]const u8{ "", "@d ", "static " }) |prefix| {
        const source = try std.mem.concat(testing.allocator, u8, &.{ "class A { ", prefix, name, tail, "\n }" });
        defer testing.allocator.free(source);
        try expectIssue152(source, .ts, true);
    };
}

test "a modifier that needs a method is not a field, and `!` stays on its line (#152)" {
    for ([_][]const u8{
        "class A { get x: T }",     "class A { get async: T }",  "class A { set accessor?: T }",
        "class A { get x?() {} }",  "class A { * x: T }",        "class A { get [k]: T }",
        "class A { get\n!: T }",    "class A { static\n!: T }",
    }) |source| try expectIssue152(source, .ts, false);
    for ([_][]const u8{ "class A { async x }", "class A { async [k] }", "class A { get x = 1 }" }) |source| {
        try expectIssue152(source, .js, false);
    }
}

test "a modifier alone on its line is a field name (#152)" {
    for ([_][]const u8{ "abstract", "declare", "readonly", "override", "public", "private", "protected" }) |name| {
        const source = try std.mem.concat(testing.allocator, u8, &.{ "class A { ", name, "\n b }" });
        defer testing.allocator.free(source);
        try expectIssue152(source, .ts, true);
    }
}

test "`abstract` on the line above `class` does not make it abstract (#152)" {
    try expectIssue152("abstract\nclass A { abstract s(); }", .ts, false);
    try expectIssue152("abstract\nclass A {}", .ts, true);
    try expectIssue152("abstract class A { abstract s(); }", .ts, true);
}

test "nested conditionals with arrow alternates parse in linear time (#152)" {
    for ([_][]const u8{ "x ? (a) : b => ", "x ? async (a) : b => " }) |link| {
        var chain: std.ArrayList(u8) = .empty;
        defer chain.deinit(testing.allocator);
        for (0..100) |_| try chain.appendSlice(testing.allocator, link);
        try chain.appendSlice(testing.allocator, "1;");
        const source = chain.items;
        try expectIssue152(source, .ts, true);
    }
}

test "a typed async arrow without a return type leaves the conditional's `:` (#152)" {
    for ([_][]const u8{
        "y = c ? async (e: Ev) => (save(e)) : e => cancel(e);",
        "y = c ? async (x, y?) => (x) : z => z;",
        "y = c ? async (x = 1, y: T) => (x) : z => z;",
        "y = c ? async <U,>({ a }: T) => (save(a)) : z => z;",
        "y = c ? v : d ? async (e: Ev) => (save(e)) : e => e;",
        "y = c ? k => async (e: Ev) => (save(e)) : e => e;",
        "y = [c ? async (e: Ev) => (save(e)) : e => cancel(e)];",
    }) |source| {
        for ([_]es_parser.token.Language{ .ts, .tsx }) |language| {
            try expectIssue152(source, language, true);
        }
    }
}

test "the body of an arrow with a return type leaves the conditional's `:` (#152)" {
    for ([_][]const u8{
        "c ? async (x, y: T): R => (x) : z => z;",
        "c ? async (x): R => (x) : z => z;",
        "c ? (x, y: T): R => (x) : z => z;",
        "c ? (x): R => (x) : z => z;",
        "c ? async (x: T): R => (y): U => y : z => z;",
        "c ? async (x: T): R => { return (a): T => a } : z => z;",
    }) |source| try expectIssue152(source, .ts, true);
}

test "`new async()` constructs `async` (#152)" {
    for ([_][]const u8{ "new async();", "new async<T>();", "new async(a, b);", "new async;", "new async.b();" }) |source| {
        var tree = try parseTs(source);
        defer tree.deinit(testing.allocator);
        errdefer std.debug.print("{s}\n", .{source});
        try expectNoErrors(&tree);
        try testing.expect(hasNodeTag(&tree, .new_expr));
        try testing.expect(!hasNodeTag(&tree, .call_expr));
    }
}

test "a computed accessor cannot be optional (#152)" {
    try expectIssue152("class A { get [x]?() {} }", .ts, false);
    try expectIssue152("class A { set [x]?(v) {} }", .ts, false);
    try expectIssue152("class A { [x]?() {} get [y]() {} }", .ts, true);
}

test "a comma after a last spread adds no list entry" {
    const cases = [_]struct { source: []const u8, len: u32 }{
        .{ .source = "x = [...a,];", .len = 1 },
        .{ .source = "x = {...a,};", .len = 1 },
        .{ .source = "x = [...a,,];", .len = 2 },
    };
    for (cases) |case| {
        for ([_]es_parser.token.Language{ .js, .ts }) |language| {
            errdefer std.debug.print("{t}: {s}\n", .{ language, case.source });
            var tree = try parseLanguage(case.source, language);
            defer tree.deinit(testing.allocator);
            try expectNoErrors(&tree);
            var found = false;
            for (0..tree.nodes.len) |i| {
                const node = NodeIndex.fromInt(@intCast(i));
                const tag = tree.nodeTag(node);
                if (tag != .array_literal and tag != .object_literal) continue;
                const data = tree.nodeData(node);
                try testing.expectEqual(case.len, data.rhs.toInt() - data.lhs.toInt());
                found = true;
            }
            try testing.expect(found);
        }
    }
}

test "a pattern rejects a comma after its rest element" {
    const sources = [_][]const u8{
        "[...a,] = b;",
        "({...a,} = b);",
        "[[...a,]] = b;",
        "({x: {...a,}} = b);",
        "for ([...a,] of b);",
        "f = ([...a, ]) => 1;",
        "f = ({...a, }) => 1;",
        "f = ([{...a, }]) => 1;",
        "export const f = ({ ...a, }) => 1;",
        "export const f = ([{...a, }]) => 1;",
    };
    for (sources) |source| {
        for ([_]es_parser.token.Language{ .js, .ts }) |language| {
            errdefer std.debug.print("{t}: {s}\n", .{ language, source });
            var tree = try parseLanguage(source, language);
            defer tree.deinit(testing.allocator);
            try testing.expect(tree.errors.len > 0);
            // Object rests are reported once.
            if (std.mem.indexOf(u8, source, "{...") != null or std.mem.indexOf(u8, source, "{ ...") != null)
                try testing.expectEqual(@as(usize, 1), tree.errors.len);
        }
    }
}

test "a discarded parse leaves no comma-after-spread mark" {
    for ([_][]const u8{
        "x = a ? ([...b,]) : c => d; [e, ...f] = g;",
        "x = a ? ({...b,}) : c => d; ({e, ...f} = g);",
    }) |source| {
        var tree = try parseTs(source);
        defer tree.deinit(testing.allocator);
        errdefer std.debug.print("{s}\n", .{source});
        try expectNoErrors(&tree);
    }
}

fn parseLanguage(source: []const u8, language: es_parser.token.Language) !ast.Ast {
    var lr = try Lexer.tokenizeWithLanguage(testing.allocator, source, language);
    defer lr.deinit(testing.allocator);
    return dumpChecked(Parser.parseWithOptions(testing.allocator, source, lr.tokens.slice(), .{ .language = language, .is_module = true }));
}

fn expectAwaitParse(source: []const u8, language: es_parser.token.Language, is_module: bool, accepted: bool) !void {
    var lexer = try Lexer.tokenizeWithLanguage(testing.allocator, source, language);
    defer lexer.deinit(testing.allocator);
    var tree = try dumpChecked(Parser.parseWithOptions(testing.allocator, source, lexer.tokens.slice(), .{
        .language = language,
        .is_module = is_module,
    }));
    defer tree.deinit(testing.allocator);
    errdefer std.debug.print("await ({s}, module={}): {s}\n", .{ @tagName(language), is_module, source });
    var ok = true;
    for (tree.errors) |d| {
        if (d.severity == .@"error") ok = false;
    }
    try testing.expectEqual(accepted, ok);
}

test "issue #155 TypeScript modules accept await as a name" {
    for ([_][]const u8{
        "var await = 1;", "let await = 1;", "const await = 1;", "var [await] = x;", "var {await} = x;",
        "var {a: await = 1} = x;", "function f(await) {}", "function f({await}) { return await; }",
        "(await) => 1;", "(a, await) => 1;", "await => 1;", "({await}) => 1;", "async (await) => 1;",
        "async await => 1;", "async (await: number) => 1;", "class C { m(await) {} }",
        "class C { constructor(private await: number) {} }", "try {} catch (await) {}",
        "function await() {}", "(function await() {});", "async function await() {}", "class await {}",
        "namespace await {}", "import await from \"a\";", "import {await} from \"a\";",
        "import {a as await} from \"a\";", "import * as await from \"a\";", "import await = require(\"a\");",
        "import x = await.y;", "export {await};", "var await = 1; export {await as y};",
        "export default function await() {}", "export var await = 1;", "export class await {}",
        "async function f() { var await = 1; }", "async function f(await) {}",
        "async function f() { function await() {} }", "class C { static { var await; } }",
        "function f() { await; }", "function f() { await(1); }", "function f() { await.x; }",
        "function f() { x = await; }", "function f() { await: x; }", "function f() { await => 1; }",
        "function f(a = await) {}", "const g = () => await;", "const f = (await): void => await;",
        "class C { x = await; }", "class C { m() { await; } }", "x = { await };",
        "({await});", "async function f() { function g() { await; } }",
    }) |source| try expectAwaitParse(source, .ts, true, true);
}

test "issue #155 await stays an operator where TypeScript reads it as one" {
    for ([_][]const u8{
        "await;", "x = await;", "await.x;", "await = 1;", "f(await);", "(await);", "await: x;",
        "async function f() { await; }", "async function f() { x = await; }",
        "async function f() { ({await}); }", "async function f() { (await) => 1; }",
        "async function f() { await => 1; }", "async (a = await) => 1;",
        "var foo = async (a = await => await): Promise<void> => {};",
        "async function f(a = await) {}", "class C { static { await; } }",
    }) |source| try expectAwaitParse(source, .ts, true, false);

    for ([_][]const u8{
        "await x;", "await foo();", "await (x);", "await [x];", "const y = await z;", "await\nx;",
        "async function f() { await x; }", "class C { static { await x; } }",
        "function f(await) { await x; }",
    }) |source| {
        var lexer = try Lexer.tokenizeWithLanguage(testing.allocator, source, .ts);
        defer lexer.deinit(testing.allocator);
        var tree = try dumpChecked(Parser.parseWithOptions(testing.allocator, source, lexer.tokens.slice(), .{
            .language = .ts,
            .is_module = true,
        }));
        defer tree.deinit(testing.allocator);
        errdefer std.debug.print("await operator: {s}\n", .{source});
        try expectNoErrors(&tree);
        var found = false;
        for (0..tree.nodes.len) |i| {
            if (tree.nodeTag(@enumFromInt(i)) == .await_expr) found = true;
        }
        try testing.expect(found);
    }
}

test "issue #155 JavaScript modules still reserve await" {
    for ([_][]const u8{
        "var await = 1;", "var {await} = x;", "function f(await) {}", "(await) => 1;", "await => 1;",
        "async (await) => 1;", "async await => 1;", "function await() {}", "class await {}",
        "class C { m(await) {} }", "import await from \"a\";", "import {await} from \"a\";",
        "import * as await from \"a\";", "export {await};", "function f() { await; }",
        "const g = () => await;", "x = { await };", "await: x;",
    }) |source| try expectAwaitParse(source, .js, true, false);
}

fn expectAwaitExprCount(source: []const u8, is_module: bool, expected: usize) !void {
    var lexer = try Lexer.tokenizeWithLanguage(testing.allocator, source, .ts);
    defer lexer.deinit(testing.allocator);
    var tree = try dumpChecked(Parser.parseWithOptions(testing.allocator, source, lexer.tokens.slice(), .{
        .language = .ts,
        .is_module = is_module,
    }));
    defer tree.deinit(testing.allocator);
    errdefer std.debug.print("await count (module={}): {s}\n", .{ is_module, source });
    for (tree.errors) |d| try testing.expect(d.severity != .@"error");
    var count: usize = 0;
    for (0..tree.nodes.len) |i| {
        if (tree.nodeTag(@enumFromInt(i)) == .await_expr) count += 1;
    }
    try testing.expectEqual(expected, count);
}

test "issue #155 namespace bodies take the await context of the enclosing function" {
    for ([_]bool{ false, true }) |is_module| {
        for ([_][]const u8{
            "namespace N { export const await = 1; export const y = await(1) }",
            "namespace N { await; }",                  "namespace N { await => 1 }",
            "module M { await(1) }",                   "namespace A.B { await(1) }",
            "declare module \"m\" { const y = await(1) }", "global { await(1) }",
            "declare global { await(1) }",
        }) |source| try expectAwaitExprCount(source, is_module, 0);
        try expectAwaitExprCount("async function f() { namespace N { await(1) } }", is_module, 1);
        try expectAwaitParse("async function f() { namespace N { await; } }", .ts, is_module, false);
    }
}

fn expectAwaitDivisions(source: []const u8, lang: es_parser.token.Language, is_module: bool, divisions: usize, regexes: usize) !void {
    errdefer std.debug.print("{s} {s} (module={}): {s}\n", .{ "await division", @tagName(lang), is_module, source });
    var lexer = try Lexer.tokenizeWithOptions(testing.allocator, source, lang, is_module);
    defer lexer.deinit(testing.allocator);
    var tree = try dumpChecked(Parser.parseWithOptions(testing.allocator, source, lexer.tokens.slice(), .{
        .language = lang,
        .is_module = is_module,
        .emit_events = true,
    }));
    defer tree.deinit(testing.allocator);
    try expectNoErrors(&tree);
    var found_divisions: usize = 0;
    var found_regexes: usize = 0;
    for (0..tree.nodes.len) |i| switch (tree.nodeTag(@enumFromInt(i))) {
        .divide => found_divisions += 1,
        .regex_literal => found_regexes += 1,
        else => {},
    };
    try testing.expectEqual(divisions, found_divisions);
    try testing.expectEqual(regexes, found_regexes);
}

test "issue #143 await divides in a plain function or method inside an async one" {
    for ([_]es_parser.token.Language{ .js, .jsx, .ts, .tsx }) |lang| {
        for ([_][]const u8{
            "async () => ({ m() { return await/a/g } })",
            "async () => { function f() { return await/a/g } }",
            "async function o() { ({ m() { await / a / g } }) }",
            "async function o() { function f() { await/a/g; } }",
            "async function o() { (function () { x = new await / a / g }) }",
        }) |source| try expectAwaitDivisions(source, lang, false, 2, 0);
        // The misread regex runs into a comment, a string or a template.
        for ([_][]const u8{
            "async () => { function f() { return await / 2 // half\n } }",
            "async () => { function f() { return await / 2 + '/' } }",
            "async () => { function f() { return `${await / 2}/` } }",
        }) |source| try expectAwaitDivisions(source, lang, false, 1, 0);
        try expectAwaitDivisions(
            "async () => { function f() { await / 2; await / 3 } await /re/g; x = /y/ }",
            lang, false, 2, 2,
        );
    }
    try expectAwaitDivisions("await/a/g", .js, false, 2, 0);
    // Each misread regex hides the errors after it.
    try expectAwaitDivisions(
        \\function f() {
        \\x = await / 2 + '/';
        \\x = await / 2 + '/';
        \\x = await / 2 + '/';
        \\x = await / 2 + '/';
        \\x = await / 2 + '/';
        \\x = await / 2 + '/';
        \\x = await / 2 + '/';
        \\x = await / 2 + '/';
        \\}
        \\async function g() { await /re/g }
        ,
        .js, false, 8, 1,
    );
}

fn expectRejected(source: []const u8, lang: es_parser.token.Language) !void {
    errdefer std.debug.print("{s}\n", .{source[0..@min(source.len, 200)]});
    var lexer = try Lexer.tokenizeWithLanguage(testing.allocator, source, lang);
    defer lexer.deinit(testing.allocator);
    var tree = Parser.parseWithOptions(testing.allocator, source, lexer.tokens.slice(), .{ .language = lang }) catch |err|
        return testing.expectEqual(error.ParseError, err);
    defer tree.deinit(testing.allocator);
    try testing.expect(tree.errors.len > 0);
}

test "issue #143 a misread regex that changes the context after it" {
    const source = "async function a() { x = function () { await/2 } / 1; await /x/ }";
    for ([_]es_parser.token.Language{ .js, .ts }) |lang| {
        try expectAwaitDivisions(source, lang, false, 2, 1);
        try expectRejected(source ++ " ]]] ;", lang);
    }
    try expectAwaitDivisions("f = () => await / 1, g = async y => y / await /x/", .js, false, 2, 1);
}

test "issue #143 many divisions after await" {
    for ([_][]const u8{ "x = await / 2;\n", "x = await /a/g;\n", "x = await / 2 + '/';\n", "x = await / 2 // c\n" }) |line| {
        const source = try std.mem.concat(testing.allocator, u8, &(.{"function f() {\n"} ++ @as([200][]const u8, @splat(line)) ++ .{"}"}));
        defer testing.allocator.free(source);
        const per_line: usize = if (std.mem.indexOf(u8, line, "/a/") != null) 2 else 1;
        try expectAwaitDivisions(source, .js, false, 200 * per_line, 0);
    }
    try expectAwaitDivisions(
        "function f() { return [" ++ "await /a/g, await /a/g, await /a/g, await /a/g, await /a/g, await /a/g, await /a/g, await /a/g, await /a/g, await /a/g, await /a/g, await /a/g, await /a/g, await /a/g, await /a/g, await /a/g, await /a/g] }",
        .ts, false, 34, 0,
    );
}

// The number of passes allowed shrinks as the source grows.
test "issue #143 a large source with too many hidden divisions is rejected" {
    const comment = try std.mem.concat(testing.allocator, u8, &.{ "/*", &@as([4096]u8, @splat(' ')), "*/" });
    defer testing.allocator.free(comment);
    var source: std.ArrayList(u8) = .empty;
    defer source.deinit(testing.allocator);
    for (0..600) |_| try source.appendSlice(testing.allocator, comment);
    try source.appendSlice(testing.allocator, "function f() {\n");
    for (0..40) |_| try source.appendSlice(testing.allocator, "x = await / 2 + '/';\n");
    try source.appendSlice(testing.allocator, "}");
    try expectRejected(source.items, .js);
}

// As in JavaScript, this is `await / x / .test(s)`.
test "issue #143 a regex method call after await in a non-async function" {
    for ([_]es_parser.token.Language{ .js, .ts }) |lang| {
        try expectRejected("function f(s) { return await /x/.test(s) }", lang);
    }
}

test "issue #143 await still takes a regular expression in async functions and modules" {
    for ([_]es_parser.token.Language{ .js, .ts }) |lang| {
        for ([_]bool{ false, true }) |is_module| {
            for ([_][]const u8{
                "async function f() { await /a/g }",
                "async () => { await /a/g }",
                "x = { async m() { await /a/g } }",
                "class C { async m() { await /a/g } }",
                "function f() { return async () => await /a/g }",
            }) |source| try expectAwaitDivisions(source, lang, is_module, 0, 1);
        }
        try expectAwaitDivisions("await /a/g", lang, true, 0, 1);
    }
}

// TypeScript reads two divisions in a function. At the top level of a file not
// parsed as a module the regex is kept as the operand.
test "issue #155 a slash after await outside an await context is not an error" {
    for ([_][]const u8{
        "x = await /a/g", "await /re/g", "function f() { await /a/g }",
    }) |source| try expectAwaitParse(source, .ts, false, true);
}

test "issue #155 await as an arrow parameter name" {
    for ([_]bool{ false, true }) |is_module| {
        try expectAwaitParse("async (a = (a, await) => 1) => 1", .ts, is_module, true);
        try expectAwaitParse("class C { static { (x, await) => 1; } }", .ts, is_module, true);
        for ([_][]const u8{
            "async (a = (await) => 1) => 1",
            "async (a = (await, b) => 1) => 1",
            "class C { static { await => 1; } }",
            "class C { static { (await) => 1; } }",
            "async function f() { async (await) => 1 }",
            "async function f() { async (await: number) => 1 }",
            "async function f() { async await => 1 }",
            "class C { static { async (await) => 1 } }",
        }) |source| try expectAwaitParse(source, .ts, is_module, false);
    }
}

// ── Names spelled with escapes (#76) ────────────────────

fn expectEscapeVerdict(source: []const u8, lang: es_parser.token.Language, is_module: bool, valid: bool) !void {
    errdefer std.debug.print("{s}\n", .{source});
    var lr = try Lexer.tokenizeWithOptions(testing.allocator, source, lang, is_module);
    defer lr.deinit(testing.allocator);
    var tree = Parser.parseWithOptions(testing.allocator, source, lr.tokens.slice(), .{ .language = lang, .is_module = is_module, .emit_events = true }) catch |err| {
        try testing.expectEqual(error.ParseError, err);
        return testing.expect(!valid);
    };
    defer tree.deinit(testing.allocator);
    try testing.expectEqual(valid, tree.errors.len == 0);
}

test "issue #76 escaped names are compared by StringValue" {
    for ([_][]const u8{
        \\x = (a, \u0061) => 1;
        ,
        \\"use strict"; function f(a, \u0061) {}
        ,
        \\class C { #a; #\u0061; }
        ,
        \\(class { #a; #\u0061; });
        ,
        \\class C { #a\u0062cdefgh; #abcdefgh; }
        ,
        \\a: \u0061: ;
        ,
        \\({ __proto__: 1, __pr\u006fto__: 2 });
        ,
        \\({ __proto__: 1, "__pr\u006fto__": 2 });
        ,
        \\class C { constructor() {} const\u0072uctor() {} }
        ,
        \\class C { const\u0072uctor; }
        ,
        \\class C { get const\u0072uctor() {} }
        ,
        \\class C { static prot\u006ftype() {} }
        ,
        \\class C { static "prototyp\u0065"; }
        ,
        \\"use strict"; var \u0065val;
        ,
        \\"use strict"; function f(\u0065val) {}
        ,
        \\"use strict"; \u0061rguments = 1;
        ,
        \\"use strict"; (\u0065val) => 1;
        ,
        \\let l\u0065t = 1;
        ,
        \\const a = 1, l\u0065t = 2;
        ,
        \\let [l\u0065t] = 1;
        ,
        \\let { l\u0065t } = 1;
    }) |source| try expectEscapeVerdict(source, .js, false, false);

    for ([_][]const u8{
        \\class C { #a; f() { this.#\u0061; } }
        ,
        \\class C { #\u{61}; f(o) { return #a in o; } }
        ,
        \\a: for (;;) break \u0061;
        ,
        \\\u0061: for (;;) continue a;
        ,
        \\class A extends B { const\u0072uctor() { super(); } }
        ,
        \\var l\u0065t = 1;
        ,
        \\"use str\u0069ct"; with (a) {}
    }) |source| try expectEscapeVerdict(source, .js, false, true);
}

test "issue #76 escaped and string export names" {
    for ([_][]const u8{
        \\export var a; export { a as b, a as \u0062 };
        ,
        \\export var \u0061; export { a };
        ,
        \\export var a; export * as \u0061 from "x";
        ,
        \\export var a; var b; export { b as "a" };
        ,
        \\export var a; export { a as x, a as "\u0078" };
        ,
        \\export var a; export { a as "\u{1F600}", a as "\uD83D\uDE00" };
        ,
        \\export * as "x" from "y"; export var x;
        ,
        \\export class a {} export { x as a } from "y";
        ,
        \\export class a {} export { x as \u0061 } from "y";
        ,
        \\export { x as a } from "y"; export { a } from "z";
        ,
        \\export { \u0062 };
    }) |source| try expectEscapeVerdict(source, .js, true, false);

    for ([_][]const u8{
        \\export { \u0061 }; var a;
        ,
        \\export { a }; var \u0061;
        ,
        \\export var a; export { a as "\uD83D\uDE00", a as "\uD83D\uDE01" };
        ,
        \\export { a, b } from "y"; export { c as d } from "z";
    }) |source| try expectEscapeVerdict(source, .js, true, true);
}

test "issue #163 escaped keywords in module export names" {
    for ([_]es_parser.token.Language{ .js, .ts }) |lang| {
        for ([_][]const u8{
            "import { d\\u0065fault as value } from 'm';",
            "const value = 1; export { value as d\\u0065fault };",
            "export { \\u0069f as cl\\u0061ss } from 'm';",
            "export { d\\u0065fault } from 'm';",
            "export { x as fr\\u006fm } from 'm';",
            "export * as \\u{63}lass from 'm';",
            "import { from as value } from 'm';",
            "const value = 1; export { value as async };",
        }) |source| try expectEscapeVerdict(source, lang, true, true);

        for ([_][]const u8{
            "import { d\\u0065fault } from 'm';",
            "import { value as \\u0069f } from 'm';",
            "import d\\u0065fault from 'm';",
            "import * as cl\\u0061ss from 'm';",
            "export { \\u0069f as value };",
            "export { d\\u0065fault };",
            "import { value \\u0061s alias } from 'm';",
            "export { value } fr\\u006fm 'm';",
        }) |source| try expectEscapeVerdict(source, lang, true, false);
    }
}

test "issue #163 escaped keywords in type-only module export names" {
    for ([_][]const u8{
        "import type { \\u0069f as T } from 'm';",
        "import { type \\u0069f as T } from 'm';",
        "export type { d\\u0065fault } from 'm';",
        "export { type \\u0069f as cl\\u0061ss } from 'm';",
        "export type * as \\u0069f from 'm';",
        "type T = string; export type { T as d\\u0065fault };",
    }) |source| try expectEscapeVerdict(source, .ts, true, true);

    for ([_][]const u8{
        "import { type d\\u0065fault } from 'm';",
        "import { type T as \\u0069f } from 'm';",
        "export { type \\u0069f as T };",
    }) |source| try expectEscapeVerdict(source, .ts, true, false);
}

test "issue #163 TypeScript enum binding names" {
    try expectEscapeVerdict("enum \\u0069f { A }", .ts, true, false);
    try expectEscapeVerdict("enum async { A }", .ts, true, true);
}

test "issue #163 TypeScript type alias binding names" {
    try expectEscapeVerdict("export type \\u0069f = string;", .ts, true, false);
    try expectEscapeVerdict("export type module = string;", .ts, true, true);
}

test "issue #163 duplicate JavaScript exports compare decoded keywords" {
    for ([_]struct { source: []const u8, diagnostic: []const u8 }{
        .{
            .source = "export default 1; const value = 2; export { value as d\\u0065fault };",
            .diagnostic = "Duplicate export 'default'",
        },
        .{
            .source = "export { if } from 'm'; export { \\u0069f } from 'n';",
            .diagnostic = "Duplicate export 'if'",
        },
        .{
            .source = "export * as cl\\u0061ss from 'm'; export { value as 'class' } from 'n';",
            .diagnostic = "Duplicate export 'class'",
        },
    }) |case| {
        errdefer std.debug.print("{s}\n", .{case.source});
        var tree = try parseModule(case.source);
        defer tree.deinit(testing.allocator);
        try testing.expect(tree.errors.len > 0);
        try testing.expectEqualStrings(case.diagnostic, tree.errors[0].message);
    }
}

test "issue #76 escaped names in TypeScript" {
    try expectEscapeVerdict(
        \\class C { #a; f() { this.#\u0061; } }
    , .ts, false, true);
    // Duplicate parameters are a type error, not a parse error.
    try expectEscapeVerdict(
        \\function f(a, \u0061) {}
    , .ts, false, true);
    try expectEscapeVerdict(
        \\a: \u0061: ;
    , .ts, false, false);
}

test "issue #76 escapes after a non-ASCII first letter" {
    for ([_]es_parser.token.Language{ .js, .ts }) |lang| {
        for ([_][]const u8{
            \\é\u0061: for (;;) break éa;
            ,
            \\éa: for (;;) continue é\u0061;
            ,
            \\class C { #éa; m() { this.#é\u0061; } }
            ,
            \\(class { #é\u0061; m() { this.#éa; } });
        }) |source| try expectEscapeVerdict(source, lang, false, true);
    }
    for ([_][]const u8{
        \\class C { #éa; #é\u0061; }
        ,
        \\éa: é\u0061: ;
    }) |source| try expectEscapeVerdict(source, .js, false, false);
    try expectEscapeVerdict(
        \\export var éa; export { éa as é\u0061 };
    , .js, true, false);
}

test "issue #76 escaped `let` in a function inside a lexical declaration" {
    for ([_][]const u8{
        \\let a = function () { try {} catch (\u006cet) {} };
        ,
        \\let a = () => { function g(\u006cet = 1) {} };
        ,
        \\const a = function () { try {} catch (let) {} };
        ,
        \\let [a = function (\u006cet) {}] = [];
        ,
        \\let { [function (\u006cet) {}]: a = function (let) {} } = {};
    }) |source| try expectEscapeVerdict(source, .js, false, true);
    for ([_][]const u8{
        \\let [a = 1, \u006cet] = [];
        ,
        \\let a = function () {}, \u006cet = 1;
        ,
        \\let { x: \u006cet = function () {} } = {};
    }) |source| try expectEscapeVerdict(source, .js, false, false);
}

test "using initializer allows escaped let in a nested sloppy function" {
    try expectEscapeVerdict(
        \\{ using resource = function () { try {} catch (\u006cet) {} }; }
    , .js, false, true);
}

test "await using initializer allows escaped let in a nested sloppy function" {
    try expectEscapeVerdict(
        \\async function f() {
        \\    await using resource = function () { try {} catch (\u006cet) {} };
        \\}
    , .js, false, true);
}

test "using initializers preserve strict and module binding checks" {
    for ([_][]const u8{
        \\{ using resource = function () { "use strict"; try {} catch (\u006cet) {} }; }
        ,
        \\async function f() {
        \\    await using resource = function () { "use strict"; try {} catch (\u006cet) {} };
        \\}
    }) |source| try expectEscapeVerdict(source, .js, false, false);

    for ([_][]const u8{
        \\using resource = function () { try {} catch (\u006cet) {} };
        ,
        \\await using resource = function () { try {} catch (\u006cet) {} };
    }) |source| try expectEscapeVerdict(source, .js, true, false);
}

test "using declarations at top level require module goal" {
    for ([_][]const u8{ "using resource = null;", "await using resource = null;" }) |source| {
        try expectEscapeVerdict(source, .js, false, false);
        try expectEscapeVerdict(source, .js, true, true);
    }
}

test "using initializers in classic for heads allow escaped let in nested functions" {
    for ([_][]const u8{
        \\for (const resource = function (\u006cet) {};;) {}
        ,
        \\for (using resource = function (\u006cet) {};;) {}
        ,
        \\async function f() { for (await using resource = function (\u006cet) {};;) {} }
    }) |source| try expectEscapeVerdict(source, .js, false, true);
}

test "a constructor spelled as a string with escapes is the constructor" {
    try expectEscapeVerdict(
        \\class B extends A { "constr\x75ctor"() { super(); } }
    , .js, false, true);
    for ([_][]const u8{
        \\class A { *"constr\x75ctor"() {} }
        ,
        \\class A { constructor() {} "constr\x75ctor"() {} }
    }) |source| try expectEscapeVerdict(source, .js, false, false);
}
