//! Parent-pointer construction for the AST — the parser-side primitive.
//!
//! `setChildParents` writes parents[child] = parent_idx from a node's structure.
//! `buildParentsOnly` runs a single forward scan over an already-built tree,
//! then replays `parent_fixups` for the few non-structural links. child_idx <
//! parent_idx for all non-root nodes (bottom-up build), so one pass suffices.
//! The parser does not build parents — semantic calls this on demand.
//!
//! The traversal + ESTree bridge that consumes these parents (pre_order,
//! post_order, dfs_events, resolved_parents, type_overrides) lives in Ez's
//! `cli/traversal_builder.zig`: it shapes a JS-linter visit stream over the
//! serialized buffer and has no place in a general parser.
const std = @import("std");
const ast_mod = @import("ast.zig");
const meta_compat = @import("meta_compat.zig");
const Ast = ast_mod.Ast;
const NodeIndex = ast_mod.NodeIndex;
const SubRange = ast_mod.SubRange;

pub const NONE: u32 = std.math.maxInt(u32);

pub fn setChildParents(parents: []u32, extra: []const u32, tag: ast_mod.Node.Tag, data: ast_mod.Node.Data, idx: u32) void {
    const setter: ParentSetter = .{ .parents = parents, .parent = idx };
    forEachChild(extra, tag, data, &setter);
}

const ParentSetter = struct {
    parents: []u32,
    parent: u32,

    inline fn visit(self: *const ParentSetter, child: NodeIndex) void {
        sp(self.parents, child, self.parent);
    }
};

/// Call `visitor.visit(child)` once for every direct child of a node, given
/// its `tag`, `data` and the tree's `extra` array. Absent optional children
/// arrive as `.none`, which the visitor must ignore. This switch is the single description of where each tag keeps its
/// children (plain node indices in `lhs`/`rhs`, SubRanges into `extra`, or
/// extra-data structs), so anything walking the tree uses it instead of
/// guessing that `lhs`/`rhs` are nodes. The switch is exhaustive: a new tag
/// does not compile until it is listed here.
pub fn forEachChild(extra: []const u32, tag: ast_mod.Node.Tag, data: ast_mod.Node.Data, visitor: anytype) void {
    const lhs = data.lhs;
    const rhs = data.rhs;
    switch (tag) {
        .root => {
            visitSub(extra, @intFromEnum(lhs), @intFromEnum(rhs), visitor);
        },
        .block_stmt, .static_block => {
            visitSub(extra, @intFromEnum(lhs), @intFromEnum(rhs), visitor);
        },
        .if_stmt => {
            visitor.visit(lhs);
            visitor.visit(rhs);
        },
        .if_else_stmt => {
            const ed = extraData(ast_mod.IfData, extra, @intFromEnum(rhs));
            visitor.visit(lhs);
            visitor.visit(ed.consequent);
            visitor.visit(ed.alternate);
        },
        .while_stmt, .do_while_stmt => {
            visitor.visit(lhs);
            visitor.visit(rhs);
        },
        .for_stmt => {
            const ed = extraData(ast_mod.ForData, extra, @intFromEnum(lhs));
            visitor.visit(ed.init);
            visitor.visit(ed.condition);
            visitor.visit(ed.update);
            visitor.visit(rhs);
        },
        .for_in_stmt, .for_of_stmt, .for_await_of_stmt => {
            const ed = extraData(ast_mod.ForInOfData, extra, @intFromEnum(lhs));
            visitor.visit(ed.binding);
            visitor.visit(ed.expr);
            visitor.visit(ed.body);
        },
        .switch_stmt => {
            const sub = extraData(SubRange, extra, @intFromEnum(rhs));
            visitor.visit(lhs);
            visitSub(extra, sub.start, sub.end, visitor);
        },
        .switch_case => {
            const sub = extraData(SubRange, extra, @intFromEnum(rhs));
            visitor.visit(lhs);
            visitSub(extra, sub.start, sub.end, visitor);
        },
        .switch_default => {
            const sub = extraData(SubRange, extra, @intFromEnum(rhs));
            visitSub(extra, sub.start, sub.end, visitor);
        },
        .try_stmt => {
            const ed = extraData(ast_mod.TryData, extra, @intFromEnum(rhs));
            visitor.visit(lhs);
            visitor.visit(ed.catch_node);
            visitor.visit(ed.finally_body);
        },
        .catch_clause => {
            visitor.visit(lhs);
            visitor.visit(rhs);
        },
        .expression_stmt, .return_stmt, .throw_stmt => {
            visitor.visit(lhs);
        },
        .labeled_stmt => {
            visitor.visit(lhs);
            visitor.visit(rhs);
        },
        .break_label, .continue_label => {
            visitor.visit(lhs);
        },
        .with_stmt => {
            visitor.visit(lhs);
            visitor.visit(rhs);
        },
        .var_decl, .let_decl, .const_decl => {
            visitSub(extra, @intFromEnum(lhs), @intFromEnum(rhs), visitor);
        },
        .declarator => {
            visitor.visit(lhs);
            visitor.visit(rhs);
        },
        .fn_decl, .async_fn_decl, .generator_fn_decl, .async_generator_fn_decl,
        .fn_expr, .async_fn_expr, .generator_fn_expr, .async_generator_fn_expr,
        .ts_declare_function,
        => {
            const ed = extraData(ast_mod.FnData, extra, @intFromEnum(lhs));
            visitor.visit(ed.name);
            visitSub(extra, ed.type_params, ed.type_params_end, visitor);
            visitSub(extra, ed.params, ed.params_end, visitor);
            visitor.visit(ed.return_type);
            visitor.visit(ed.body);
        },
        .arrow_fn, .async_arrow_fn => {
            const ed = extraData(ast_mod.ArrowData, extra, @intFromEnum(lhs));
            if (ed.type_params_end > ed.type_params) {
                visitSub(extra, ed.type_params, ed.type_params_end, visitor);
            }
            visitSub(extra, ed.params_start, ed.params_end, visitor);
            visitor.visit(ed.return_type);
            visitor.visit(ed.body);
        },

        .class_decl, .class_expr => {
            const ed = extraData(ast_mod.ClassData, extra, @intFromEnum(lhs));
            visitor.visit(ed.name);
            visitSub(extra, ed.type_params, ed.type_params_end, visitor);
            visitor.visit(ed.super_class);
            visitor.visit(ed.body);
        },
        .class_body => {
            visitSub(extra, @intFromEnum(lhs), @intFromEnum(rhs), visitor);
        },
        .method_def, .computed_method_def,
        .getter_def, .computed_getter_def,
        .setter_def, .computed_setter_def,
        .constructor_def,
        => {
            const ed = extraData(ast_mod.MethodData, extra, @intFromEnum(rhs));
            visitor.visit(lhs);
            visitSub(extra, ed.type_params, ed.type_params_end, visitor);
            visitSub(extra, ed.params_start, ed.params_end, visitor);
            visitor.visit(ed.return_type);
            visitor.visit(ed.body);
        },
        .property_def, .computed_property_def => {
            const pd = extraData(ast_mod.PropertyData, extra, @intFromEnum(rhs));
            visitor.visit(lhs);
            visitor.visit(pd.value);
            visitor.visit(pd.type_annotation);
        },
        .formal_parameters => {
            visitSub(extra, @intFromEnum(lhs), @intFromEnum(rhs), visitor);
        },
        .import_decl => {
            if (lhs != .none) {
                const ed = extraData(ast_mod.ImportData, extra, @intFromEnum(lhs));
                visitSub(extra, ed.specifiers_start, ed.specifiers_end, visitor);
                visitor.visit(ed.source);
            } else if (rhs != .none) {
                visitor.visit(rhs);
            }
        },
        .import_specifier => {
            visitor.visit(lhs);
            visitor.visit(rhs);
        },
        .import_default_specifier, .import_namespace_specifier => {
            visitor.visit(lhs);
        },
        .export_specifier => {
            visitor.visit(lhs);
            visitor.visit(rhs);
        },
        .export_named => {
            if (rhs == .none) {
                visitor.visit(lhs);
            } else {
                visitSub(extra, @intFromEnum(lhs), @intFromEnum(rhs), visitor);
            }
        },
        .export_named_from => {
            const ed = extraData(ast_mod.ImportData, extra, @intFromEnum(lhs));
            visitSub(extra, ed.specifiers_start, ed.specifiers_end, visitor);
            visitor.visit(ed.source);
        },
        .export_default_expr, .export_default_fn, .export_default_class => {
            visitor.visit(lhs);
        },
        .export_all => {
            visitor.visit(lhs);
            visitor.visit(rhs);
        },
        .new_target, .import_meta => {
            visitor.visit(lhs);
            visitor.visit(rhs);
        },
        .array_literal, .object_literal, .template_literal,
        .array_pattern, .object_pattern,
        .sequence_expr, .jsx_fragment,
        => {
            visitSub(extra, @intFromEnum(lhs), @intFromEnum(rhs), visitor);
        },
        .call_expr, .optional_call_expr, .new_expr => {
            visitor.visit(lhs);
            if (rhs != .none) {
                const sub = extraData(SubRange, extra, @intFromEnum(rhs));
                visitSub(extra, sub.start, sub.end, visitor);
            }
        },
        .member_expr, .optional_member_expr,
        .computed_member_expr, .optional_computed_member_expr,
        => {
            visitor.visit(lhs);
            visitor.visit(rhs);
        },
        .property_ident, .property_literal => {},
        .add, .subtract, .multiply, .divide, .modulo, .exponentiate,
        .equal, .not_equal, .strict_equal, .strict_not_equal,
        .less_than, .greater_than, .less_equal, .greater_equal,
        .instanceof_expr, .in_expr,
        .bitwise_and, .bitwise_or, .bitwise_xor,
        .shift_left, .shift_right, .unsigned_shift_right,
        .logical_and, .logical_or, .nullish_coalesce,
        .assign, .add_assign, .sub_assign, .mul_assign, .div_assign,
        .mod_assign, .exp_assign, .and_assign, .or_assign, .xor_assign,
        .shl_assign, .shr_assign, .ushr_assign,
        .logical_and_assign, .logical_or_assign, .nullish_assign,
        .assignment_pattern, .tagged_template,
        => {
            visitor.visit(lhs);
            visitor.visit(rhs);
        },
        .unary_plus, .unary_minus, .bitwise_not, .logical_not,
        .typeof_expr, .void_expr, .delete_expr, .await_expr,
        .yield_expr, .yield_delegate,
        .prefix_inc, .prefix_dec, .postfix_inc, .postfix_dec,
        .spread_element,
        .grouping_expr, .ts_non_null_expr,
        => {
            visitor.visit(lhs);
        },
        .ts_as_expr, .ts_satisfies_expr => {
            visitor.visit(lhs);
            visitor.visit(rhs);
        },
        .import_expr => {
            visitor.visit(lhs);
            visitor.visit(rhs);
        },
        .rest_element => {
            visitor.visit(lhs);
            visitor.visit(rhs);
        },
        .ts_type_assertion => {
            visitor.visit(lhs);
            visitor.visit(rhs);
        },
        .conditional => {
            const ed = extraData(ast_mod.Conditional, extra, @intFromEnum(rhs));
            visitor.visit(lhs);
            visitor.visit(ed.consequent);
            visitor.visit(ed.alternate);
        },
        .property, .computed_property => {
            visitor.visit(lhs);
            visitor.visit(rhs);
        },
        .shorthand_property => {
            visitor.visit(lhs);
        },
        .ts_interface_decl => {
            const ed = extraData(ast_mod.InterfaceData, extra, @intFromEnum(lhs));
            visitSub(extra, ed.type_params, ed.type_params_end, visitor);
            visitSub(extra, ed.extends_start, ed.extends_end, visitor);
            visitSub(extra, ed.body_start, ed.body_end, visitor);
            visitor.visit(rhs); // rhs = name Identifier
        },
        .ts_type_alias_decl => {
            const ed = extraData(ast_mod.TypeAliasData, extra, @intFromEnum(lhs));
            visitSub(extra, ed.type_params, ed.type_params_end, visitor);
            visitor.visit(ed.type_node);
            visitor.visit(rhs); // rhs = name Identifier
        },
        .ts_enum_decl => {
            const ed = extraData(ast_mod.EnumData, extra, @intFromEnum(lhs));
            visitSub(extra, ed.members_start, ed.members_end, visitor);
        },
        .ts_enum_member => {
            visitor.visit(lhs);
            visitor.visit(rhs);
        },
        .ts_namespace_decl, .ts_module_decl => {
            visitor.visit(lhs);
            visitor.visit(rhs);
        },
        .jsx_element => {
            const ed = extraData(ast_mod.JsxElementData, extra, @intFromEnum(lhs));
            visitor.visit(ed.opening);
            visitSub(extra, ed.children_start, ed.children_end, visitor);
            visitor.visit(ed.closing);
        },
        .jsx_self_closing, .jsx_opening_element => {
            const ed = extraData(ast_mod.JsxOpeningData, extra, @intFromEnum(lhs));
            visitor.visit(ed.name);
            visitSub(extra, ed.attrs_start, ed.attrs_end, visitor);
        },
        .jsx_closing_element => {
            visitor.visit(lhs);
        },
        .jsx_attribute => {
            visitor.visit(lhs);
            visitor.visit(rhs);
        },
        .jsx_spread_attribute => {
            visitor.visit(lhs);
        },
        .jsx_expression_container, .jsx_spread_child => {
            visitor.visit(lhs);
        },
        .jsx_member_expr, .jsx_namespaced_name => {
            visitor.visit(lhs);
            visitor.visit(rhs);
        },
        .empty_stmt, .break_stmt, .continue_stmt,
        .debugger_stmt, .this_expr, .super_expr,
        .number_literal, .string_literal, .boolean_literal, .null_literal,
        .regex_literal, .bigint_literal, .template_element,
        .jsx_text_node, .jsx_gap_node, .jsx_empty_expr, .jsx_identifier, .error_node,
        .ts_type_query,
        => {},
        // lhs = inferred name, rhs = optional `extends` constraint (#108).
        .ts_infer_type => {
            visitor.visit(lhs);
            visitor.visit(rhs);
        },
        .ts_parameter_property => {
            visitor.visit(lhs);
            visitor.visit(rhs);
        },
        .ts_type_literal, .ts_mapped_type, .ts_template_literal_type => {
            visitSub(extra, @intFromEnum(lhs), @intFromEnum(rhs), visitor);
        },
        .ts_function_type, .ts_constructor_type => {
            const ed = extraData(ast_mod.FnData, extra, @intFromEnum(lhs));
            visitSub(extra, ed.params, ed.params_end, visitor);
            visitor.visit(ed.body);
            if (ed.type_params_end > ed.type_params) {
                visitSub(extra, ed.type_params, ed.type_params_end, visitor);
            }
        },
        .ts_type_reference => {
            visitor.visit(lhs);
            if (rhs != .none) {
                const sr = extraData(ast_mod.SubRange, extra, @intFromEnum(rhs));
                visitSub(extra, sr.start, sr.end, visitor);
            }
        },
        .identifier => {
            visitor.visit(rhs);
        },
        .ts_type_annotation => {
            visitor.visit(lhs);
            visitor.visit(rhs);
        },
        .ts_array_type => {
            visitor.visit(lhs);
        },
        .ts_indexed_access_type => {
            visitor.visit(lhs);
            visitor.visit(rhs);
        },
        .ts_keyof_type, .ts_typeof_type, .ts_parenthesized_type => {
            visitor.visit(lhs);
        },
        .ts_type_predicate => {
            visitor.visit(lhs);
            visitor.visit(rhs);
        },
        .ts_union_type, .ts_intersection_type, .ts_tuple_type, .ts_conditional_type => {
            visitSub(extra, @intFromEnum(lhs), @intFromEnum(rhs), visitor);
        },
        .ts_call_signature, .ts_construct_signature, .ts_method_signature => {
            const ed = extraData(ast_mod.InterfaceSigData, extra, @intFromEnum(lhs));
            if (tag == .ts_method_signature) visitor.visit(ed.key);
            visitSub(extra, ed.type_params, ed.type_params_end, visitor);
            visitSub(extra, ed.params_start, ed.params_end, visitor);
            visitor.visit(ed.return_type);
        },
        .ts_property_signature => {
            visitor.visit(lhs);
            visitor.visit(rhs);
        },
        .ts_named_tuple_member => {
            // lhs = element type; rhs is an optional flag (.root/.none), not a node.
            visitor.visit(lhs);
        },
        .ts_index_signature => {
            visitor.visit(lhs);
            visitor.visit(rhs);
        },
        .decorator => {
            visitor.visit(lhs);
        },
        .ts_instantiation_expr => {
            visitor.visit(lhs);
            if (rhs != .none) {
                const sr = extraData(ast_mod.SubRange, extra, @intFromEnum(rhs));
                visitSub(extra, sr.start, sr.end, visitor);
            }
        },
        .ts_type_parameter => {
            visitor.visit(lhs);
            visitor.visit(rhs);
        },
        .ts_import_type => {
            // No AST children — argument string and qualifier dot-chain are
            // consumed as tokens during parsing, not stored as child nodes.
        },
    }
}

/// Quick path: produce JUST the `parents` array (the only thing needed to
/// start writeSemanticData) in ~0.3ms instead of waiting for the full ~10ms
/// buildTraversal.
/// @returns owned
pub fn buildParentsOnly(tree: *const Ast, alloc: std.mem.Allocator) ![]u32 {
    const n = tree.nodes.len;
    const parents = try alloc.alloc(u32, n);
    if (n == 0) return parents;
    @memset(parents, NONE);
    const tags  = tree.nodes.items(.tag);
    const data  = tree.nodes.items(.data);
    const extra = tree.extra_data;
    for (0..n) |i| {
        setChildParents(parents, extra, tags[i], data[i], @intCast(i));
    }
    // Replay non-structural parent links the forward scan can't derive
    // (e.g. type annotations on destructured params). Flat (child, parent).
    var fi: usize = 0;
    while (fi + 1 < tree.parent_fixups.len) : (fi += 2) {
        const child = tree.parent_fixups[fi];
        if (child < n) parents[child] = tree.parent_fixups[fi + 1];
    }
    return parents;
}


// ── setChildParents primitives ────────────────────────────────────────────

inline fn sp(parents: []u32, child: NodeIndex, parent: u32) void {
    if (child == .none) return;
    const ci = child.toInt();
    if (ci < parents.len) parents[ci] = parent;
}

/// Visit every NodeIndex in extra[start..end].
inline fn visitSub(extra: []const u32, start: u32, end: u32, visitor: anytype) void {
    if (start >= end or end > extra.len) return;
    for (extra[start..end]) |ci| visitor.visit(@enumFromInt(ci));
}

/// Read an extra-data struct from the flat u32 array without going through Ast.
/// Bounds-checked: fields that fall outside `extra` read as `.none` (node
/// fields) or 0 (index fields, so ranges come out empty), and a malformed
/// tree yields no children instead of reading out of bounds.
inline fn extraData(comptime T: type, extra: []const u32, index: u32) T {
    var result: T = undefined;
    inline for (0..meta_compat.fieldCount(T)) |i| {
        const name = comptime meta_compat.structFieldName(T, i);
        const FieldT = @FieldType(T, name);
        const pos = @as(u64, index) + i;
        const in_bounds = pos < extra.len;
        const raw: u32 = if (in_bounds) extra[@intCast(pos)] else if (FieldT == NodeIndex) @intFromEnum(NodeIndex.none) else 0;
        @field(result, name) = switch (FieldT) {
            NodeIndex => @enumFromInt(raw),
            u32       => raw,
            else      => @compileError("unsupported extra field type: " ++ @typeName(FieldT)),
        };
    }
    return result;
}

test "forEachChild reads out-of-range extra data as no children" {
    const Collect = struct {
        seen: [8]NodeIndex = undefined,
        n: usize = 0,
        fn visit(self: *@This(), child: NodeIndex) void {
            if (child == .none) return;
            self.seen[self.n] = child;
            self.n += 1;
        }
    };
    const extra = [_]u32{ 7, 8 };
    // if_else_stmt: lhs = condition node, rhs = extra index of IfData. An
    // index past the end must not read out of bounds.
    var c: Collect = .{};
    forEachChild(&extra, .if_else_stmt, .{ .lhs = @enumFromInt(3), .rhs = @enumFromInt(2) }, &c);
    try std.testing.expectEqual(@as(usize, 1), c.n);
    try std.testing.expectEqual(@as(NodeIndex, @enumFromInt(3)), c.seen[0]);
    // Partly in range: the consequent (extra[1]) is read, the alternate is not.
    c = .{};
    forEachChild(&extra, .if_else_stmt, .{ .lhs = @enumFromInt(3), .rhs = @enumFromInt(1) }, &c);
    try std.testing.expectEqual(@as(usize, 2), c.n);
    try std.testing.expectEqual(@as(NodeIndex, @enumFromInt(8)), c.seen[1]);
    // Index near maxInt must not overflow either.
    c = .{};
    forEachChild(&extra, .for_stmt, .{ .lhs = @enumFromInt(std.math.maxInt(u32) - 1), .rhs = .none }, &c);
    try std.testing.expectEqual(@as(usize, 0), c.n);
}
