//! AST pretty-printer for Ez.
//!
//! Usage:
//!     try debug.dumpAst(&tree, writer);
//!
//! Produces indented tree output like:
//!
//!     root
//!       fn_decl "foo"
//!         formal_parameters
//!           identifier "a"
//!           identifier "b"
//!         block_stmt
//!           return_stmt
//!             add
//!               identifier "a"
//!               identifier "b"

const std = @import("std");
const ast = @import("ast.zig");
const Ast = ast.Ast;
const NodeIndex = ast.NodeIndex;
const parent_builder = @import("parent_builder.zig");

/// Dump the full AST to `writer` starting from the root node.
pub fn dumpAst(tree: *const Ast, writer: anytype) !void {
    try dumpNode(tree, NodeIndex.root, 0, writer);
}

/// Deepest level `dumpAst` prints. Left-assoc chains such as `a+a+…` build
/// arbitrarily deep left-leaning trees without deep parser recursion, so the
/// recursive dump stops here instead of overflowing the stack.
pub const max_dump_depth: u32 = 256;

/// Recursively dump a single node and its children, up to `max_dump_depth`.
fn dumpNode(tree: *const Ast, index: NodeIndex, indent: u32, writer: anytype) anyerror!void {
    if (index == .none) return;
    if (index.toInt() >= tree.nodes.len) {
        try writeIndent(writer, indent);
        try writer.print("<invalid node {d}>\n", .{index.toInt()});
        return;
    }
    if (indent / 2 >= max_dump_depth) {
        try writeIndent(writer, indent);
        try writer.writeAll("… (deeper levels omitted)\n");
        return;
    }

    const tag = tree.nodeTag(index);
    const data = tree.nodeData(index);
    const main_tok = tree.nodeMainToken(index);

    // Write indentation
    try writeIndent(writer, indent);

    // Write tag name
    try writer.writeAll(@tagName(tag));

    // Write token text annotation for leaf/named nodes
    switch (tag) {
        .identifier,
        .number_literal,
        .string_literal,
        .boolean_literal,
        .null_literal,
        .regex_literal,
        .bigint_literal,
        .template_element,
        => {
            const text = tree.tokenText(main_tok);
            try writer.print(" \"{s}\"", .{text});
        },
        .break_label,
        .continue_label,
        .labeled_stmt,
        .ts_named_tuple_member,
        => {
            const text = tree.tokenText(main_tok);
            try writer.print(" \"{s}\"", .{text});
        },
        else => {},
    }

    try writer.writeByte('\n');

    // Children come from `parent_builder.forEachChild`, the single table of
    // where each tag stores its children (node indices in lhs/rhs, SubRanges
    // or structs in extra_data). Decoding lhs/rhs here by hand drifted from
    // the parser and indexed nodes with extra_data offsets (#104).
    var v: ChildDumper(@TypeOf(writer)) = .{ .tree = tree, .indent = indent + 2, .writer = writer };
    parent_builder.forEachChild(tree.extra_data, tag, data, &v);
    if (v.err) |err| return err;
}

fn ChildDumper(comptime W: type) type {
    return struct {
        tree: *const Ast,
        indent: u32,
        writer: W,
        err: ?anyerror = null,

        pub fn visit(self: *@This(), child: NodeIndex) void {
            if (self.err != null or child == .none) return;
            dumpNode(self.tree, child, self.indent, self.writer) catch |err| {
                self.err = err;
            };
        }
    };
}

/// Write `n` spaces for indentation.
fn writeIndent(writer: anytype, n: u32) !void {
    const spaces = "                                                                ";
    var remaining = n;
    while (remaining > 0) {
        const batch = @min(remaining, spaces.len);
        try writer.writeAll(spaces[0..batch]);
        remaining -= batch;
    }
}

// ── Tests ────────────────────────────────────────────────────
test "writeIndent produces correct spaces" {
    var aw: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer aw.deinit();
    const w = &aw.writer;

    try writeIndent(w, 4);
    const written = aw.written();
    try std.testing.expectEqualStrings("    ", written);
}
