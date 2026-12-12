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
///
/// The walk is iterative (an explicit heap stack, no recursion) and expands
/// each node at most once: a node reached a second time, which a well-formed
/// tree never has, prints as `<repeated node N>` with no children. Output is
/// therefore bounded by the AST size: at most one line per node plus one per
/// child edge, each indented at most `max_dump_depth` levels (#100, #110).
///
/// On error (from the writer or an allocation) the writer holds partial
/// output; callers must discard it rather than treat it as a dump.
pub fn dumpAst(tree: *const Ast, writer: anytype) !void {
    return dumpAstAlloc(std.heap.smp_allocator, tree, writer);
}

/// `dumpAst` with an explicit allocator for the walk's stack and visited set.
pub fn dumpAstAlloc(gpa: std.mem.Allocator, tree: *const Ast, writer: anytype) !void {
    var visited = try std.DynamicBitSetUnmanaged.initEmpty(gpa, tree.nodes.len);
    defer visited.deinit(gpa);
    var stack: std.ArrayList(Item) = .empty;
    defer stack.deinit(gpa);
    var children: ChildCollector = .{ .gpa = gpa };
    defer children.list.deinit(gpa);

    try stack.append(gpa, .{ .index = NodeIndex.root, .depth = 0 });
    while (stack.pop()) |item| {
        const index = item.index;
        const indent = item.depth * 2;
        if (index.toInt() >= tree.nodes.len) {
            try writeIndent(writer, indent);
            try writer.print("<invalid node {d}>\n", .{index.toInt()});
            continue;
        }
        if (item.depth >= max_dump_depth) {
            try writeIndent(writer, indent);
            try writer.writeAll("… (deeper levels omitted)\n");
            continue;
        }
        if (visited.isSet(index.toInt())) {
            try writeIndent(writer, indent);
            try writer.print("<repeated node {d}>\n", .{index.toInt()});
            continue;
        }
        visited.set(index.toInt());
        try writeNodeLine(tree, index, indent, writer);

        // Children come from `parent_builder.forEachChild`, the single table
        // of where each tag stores its children (node indices in lhs/rhs,
        // SubRanges or structs in extra_data). Decoding lhs/rhs here by hand
        // drifted from the parser and walked extra_data offsets as nodes
        // (#104), which on some inputs revisited the same subtrees
        // exponentially often (#100).
        children.list.clearRetainingCapacity();
        parent_builder.forEachChild(tree.extra_data, tree.nodeTag(index), tree.nodeData(index), &children);
        if (children.err) |err| return err;
        // Push in reverse so children print in source order.
        var i = children.list.items.len;
        while (i > 0) {
            i -= 1;
            try stack.append(gpa, .{ .index = children.list.items[i], .depth = item.depth + 1 });
        }
    }
}

/// Deepest level `dumpAst` prints. Left-assoc chains such as `a+a+…` build
/// arbitrarily deep left-leaning trees; deeper levels are summarised in one
/// line, which keeps indentation (and so output) linear in the node count.
/// The walk itself is iterative, so the cap no longer guards the call stack.
pub const max_dump_depth: u32 = 256;

const Item = struct { index: NodeIndex, depth: u32 };

const ChildCollector = struct {
    gpa: std.mem.Allocator,
    list: std.ArrayList(NodeIndex) = .empty,
    err: ?std.mem.Allocator.Error = null,

    pub fn visit(self: *@This(), child: NodeIndex) void {
        if (self.err != null or child == .none) return;
        self.list.append(self.gpa, child) catch |err| {
            self.err = err;
        };
    }
};

/// Print one node's line: indentation, tag name and, for leaf and named
/// nodes, its token text.
fn writeNodeLine(tree: *const Ast, index: NodeIndex, indent: u32, writer: anytype) !void {
    const tag = tree.nodeTag(index);
    try writeIndent(writer, indent);
    try writer.writeAll(@tagName(tag));
    switch (tag) {
        .identifier,
        .number_literal,
        .string_literal,
        .boolean_literal,
        .null_literal,
        .regex_literal,
        .bigint_literal,
        .template_element,
        .break_label,
        .continue_label,
        .labeled_stmt,
        .ts_named_tuple_member,
        => {
            const text = tree.tokenText(tree.nodeMainToken(index));
            try writer.print(" \"{s}\"", .{text});
        },
        else => {},
    }
    try writer.writeByte('\n');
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
