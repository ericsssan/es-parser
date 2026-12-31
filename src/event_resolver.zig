//! Event-driven semantic analyzer — produces the same `SemanticResult` as
//! `semantic.zig`'s tree-walking analyzer, but by iterating the parser's
//! scope-event stream instead of visiting every AST node.
//!
//! For acorn.js (243 KB):
//!   tree walk  : 36 521 nodes / ~190 µs
//!   event scan : ~8 700 events / ~60 µs   (~3× faster)
//!
//! Output tables are byte-for-byte compatible with downstream rule runners.
const std = @import("std");
const parser_mod = @import("parser.zig");

const ast_mod = @import("ast.zig");
const Ast = ast_mod.Ast;
const NodeIndex = ast_mod.NodeIndex;
const TokenIndex = ast_mod.TokenIndex;

const scope_mod = @import("scope.zig");
const ScopeTree = scope_mod.ScopeTree;
const ScopeKind = scope_mod.ScopeKind;
const ScopeId = scope_mod.ScopeId;

const symbol_mod = @import("symbol.zig");
const SymbolTable = symbol_mod.SymbolTable;
const SymbolId = symbol_mod.SymbolId;
const BindingKind = symbol_mod.BindingKind;

const reference_mod = @import("reference.zig");
const ReferenceTable = reference_mod.ReferenceTable;
const ReferenceId = reference_mod.ReferenceId;
const ReferenceKind = reference_mod.ReferenceKind;

const Diagnostic = @import("diagnostic.zig").Diagnostic;
const semantic_mod = @import("semantic.zig");

const scope_events = @import("scope_events.zig");
const Event = scope_events.Event;
const EventKind = scope_events.EventKind;
const ref_pad = scope_events.ref_pad;
const scope_pad = scope_events.scope_pad;
const declare_pad = scope_events.declare_pad;

const code_path_mod = @import("code_path.zig");
const CodePathBuilder = code_path_mod.CodePathBuilder;
const Origin = code_path_mod.Origin;

/// Phase of the event-stream walk. Used to gate work in the unified resolver
/// implementation so the same code can run as the full pass (default), or as
/// the scope/symbol/reference-only pass (lazy-CFG fast path).
///   .both        — run all event handlers (scope + CFG); produce SemanticResult.
///   .scope_only  — run scope/symbols/references work only; skip all cpb.*
///                  calls and CFG bookkeeping.
pub const ResolverPhase = enum { both, scope_only };

/// Output of a `.scope_only` walk. Contains everything except CFG-derived
/// fields (seg_ids on references, node_reachable, loop_exit_reachable,
/// code_path_result).
pub const ScopePart = struct {
    scopes: ScopeTree,
    symbols: SymbolTable,
    references: ReferenceTable,
    ref_by_sym: []ReferenceId,

    pub fn deinit(self: *ScopePart, allocator: std.mem.Allocator) void {
        self.scopes.deinit();
        self.symbols.deinit();
        self.references.deinit();
        if (self.ref_by_sym.len != 0) allocator.free(self.ref_by_sym);
    }
};

// ── Options / minimal summary ───────────────────────────────────────

pub const Options = struct {
    /// Emit redeclaration diagnostics (same-scope duplicate detection).
    /// Off by default in the PoC — enable when replacing semantic.zig.
    diagnose_redeclare: bool = false,
    /// Whether Annex B extensions are active.  When false, duplicate plain
    /// FunctionDeclarations in blocks are always errors (no B.3.3.4 exemption).
    annex_b: bool = true,
    /// Skip reference resolution inner scope-chain walk.  Bench-only.
    skip_resolve: bool = false,
    /// Skip buildRefRanges (the counting sort that groups references by symbol).
    /// Enable when no active rule calls symbols.getRefRange().  Currently only
    /// no_func_assign uses ref ranges.
    skip_ref_ranges: bool = false,
    /// Null-separated list of global names to pre-declare in the global scope
    /// (ESLint `languageOptions.globals` whose value is anything other than
    /// `"off"`).  References to these names resolve to the pre-declared
    /// implicit-global symbol instead of remaining unresolved.
    globals: []const u8 = &.{},
    /// When set, the CFG analyzer's adjacency target pools (prev_targets,
    /// all_prev_targets, collapsed_prev_targets) are pre-allocated from this
    /// allocator instead of the analyzer's transient arena. The pools end up
    /// in the JS buffer so writeCfgGraph can publish their offsets directly.
    cfg_pool_alloc: ?std.mem.Allocator = null,
};

/// Returns the "looping target" node for a loop — the child node that ESLint's
/// `isLoopingTarget` function recognises as the loop's entry point on each
/// iteration.  This is the node that the loop-body segment's seg_start event
/// must be keyed to so that `onCodePathSegmentStart(seg, node)` fires with the
/// right node.
///
/// Mirrors ESLint's `isLoopingTarget` check (no-unreachable-loop):
///   WhileStatement  → test (condition)
///   DoWhileStatement → body
///   ForStatement    → update || test || body
///   ForIn/ForOf     → left (binding)
fn loopingTargetNode(ast: *const ast_mod.Ast, n: NodeIndex, loop_type: code_path_mod.LoopType) NodeIndex {
    const data = ast.nodes.items(.data)[@backingInt(n)];
    return switch (loop_type) {
        .while_stmt => data.lhs, // condition
        .do_while_stmt => data.lhs, // body
        .for_stmt => blk: {
            const fd = ast.extraData(ast_mod.ForData, @backingInt(data.lhs));
            if (fd.update != .none) break :blk fd.update;
            if (fd.condition != .none) break :blk fd.condition;
            break :blk data.rhs; // body (for (;;) { ... })
        },
        // For `for await` the loop_type is .for_of_stmt (the parser emits
        // LoopKind.for_of; the node tag stays .for_await_of_stmt) and the
        // node's extra data is the same ForInOfData (#112).
        .for_in_stmt, .for_of_stmt => blk: {
            const fd = ast.extraData(ast_mod.ForInOfData, @backingInt(data.lhs));
            break :blk fd.binding; // left (binding)
        },
    };
}

// ── Full resolver that returns a SemanticResult ─────────────────────

fn ResultFor(comptime phase: ResolverPhase) type {
    return switch (phase) {
        .both => semantic_mod.SemanticResult,
        .scope_only => ScopePart,
    };
}

/// XORed into a name hash to key the type namespace apart from the value one.
const type_space_salt: u64 = 0xd6e8feb86659fd93;

/// The namespaces a declaration of each kind puts its name in, following
/// typescript-eslint's scope manager.
fn bindingSpaces(kind: BindingKind) struct { value: bool, type: bool } {
    return switch (kind) {
        .type_decl, .interface_decl, .type_param => .{ .value = false, .type = true },
        .class_decl, .class_expr_name, .enum_decl, .enum_member, .namespace_decl, .import_binding, .type_import_binding, .implicit_global => .{ .value = true, .type = true },
        .@"var", .let, .@"const", .function_decl, .function_decl_annex_b, .parameter, .catch_param, .fn_expr_name => .{ .value = true, .type = false },
    };
}

/// The namespaces a reference looks its name up in.
const RefSpace = enum {
    value,
    type,
    /// Whichever binding of the two is nearer.
    either,
    /// The type, or failing that the value.
    type_first,

    inline fn of(kind: ReferenceKind, pad: u16) RefSpace {
        if (pad & ref_pad.value_space != 0) return .value;
        const either = pad & ref_pad.either_space != 0;
        if (kind == .type_read) return if (either) .type_first else .type;
        return if (either) .either else .value;
    }
};

/// Of two bindings visible from one place, the one in the inner scope (scopes
/// are numbered as they open). Within a scope, `tie` picks by declaration order:
/// the latest so far while events are read, the first for a forward reference.
fn nearerBinding(symbols: *const SymbolTable, a: ?SymbolId, b: ?SymbolId, tie: enum { first, latest }) ?SymbolId {
    const x = a orelse return b;
    const y = b orelse return a;
    const xs = symbols.getScope(x).toInt();
    const ys = symbols.getScope(y).toInt();
    if (xs != ys) return if (xs > ys) x else y;
    return if ((x.toInt() > y.toInt()) == (tie == .latest)) x else y;
}

const SignatureParams = std.AutoHashMapUnmanaged(SymbolId, void);

/// What the resolver needs to know about a scope beyond the `ScopeTree`.
const ScopeInfo = struct {
    /// The reference and symbol counts where a function body begins; 0 for a
    /// scope that is not a function's.
    body_ref: u32 = 0,
    body_sym: u32 = 0,
    /// A conditional type that declares `infer` types.
    infer_scope: bool = false,
};

/// Find the nearest binding of a namespace key among all the declarations of
/// the scopes around a reference, including those that follow it. A signature's
/// type parameter sits in the scope around it, so it is found only when nothing
/// else declares the name.
fn lexicalBinding(hoist_map: anytype, scopes: *const ScopeTree, infos: []const ScopeInfo, signature_params: *const SignatureParams, ref_id: ReferenceId, ref_scope: ScopeId, key: u64) ?SymbolId {
    const scope_count: u32 = @intCast(scopes.len());
    var sid = ref_scope;
    var signature: ?SymbolId = null;
    while (sid.toInt() < scope_count) {
        const hk = key ^ (@as(u64, sid.toInt()) *% 0x9e3779b97f4a7c15);
        if (hoist_map.get(hk)) |sym_id| {
            // Parameters and the return type cannot see what the body declares.
            const info = infos[sid.toInt()];
            if (ref_id.toInt() >= info.body_ref or sym_id.toInt() < info.body_sym) {
                if (!signature_params.contains(sym_id)) return sym_id;
                signature = signature orelse sym_id;
            }
        }
        const p = scopes.parent(sid);
        if (!p.isValid() or p.toInt() == sid.toInt()) break;
        sid = p;
    }
    return signature;
}

/// `lexicalBinding` in the namespaces a reference looks in.
fn declaredBinding(hoist_map: anytype, scopes: *const ScopeTree, symbols: *const SymbolTable, infos: []const ScopeInfo, signature_params: *const SignatureParams, ref_id: ReferenceId, ref_scope: ScopeId, name_hash: u64, space: RefSpace) ?SymbolId {
    const value_key = name_hash;
    const type_key = name_hash ^ type_space_salt;
    return switch (space) {
        .value => lexicalBinding(hoist_map, scopes, infos, signature_params, ref_id, ref_scope, value_key),
        .type => lexicalBinding(hoist_map, scopes, infos, signature_params, ref_id, ref_scope, type_key),
        .either => nearerBinding(
            symbols,
            lexicalBinding(hoist_map, scopes, infos, signature_params, ref_id, ref_scope, value_key),
            lexicalBinding(hoist_map, scopes, infos, signature_params, ref_id, ref_scope, type_key),
            .first,
        ),
        .type_first => lexicalBinding(hoist_map, scopes, infos, signature_params, ref_id, ref_scope, type_key) orelse
            lexicalBinding(hoist_map, scopes, infos, signature_params, ref_id, ref_scope, value_key),
    };
}

/// Public entry: full pass — produces a complete `SemanticResult`.
pub fn resolveFull(
    allocator: std.mem.Allocator,
    ast: *const Ast,
    events: []const Event,
    opts: Options,
) !semantic_mod.SemanticResult {
    return resolveFullImpl(.both, allocator, ast, events, opts);
}

/// Public entry: scope/symbols/references only — the lazy-CFG fast path used
/// when no active rule needs control-flow analysis.
pub fn resolveFullScope(
    allocator: std.mem.Allocator,
    ast: *const Ast,
    events: []const Event,
    opts: Options,
) !ScopePart {
    return resolveFullImpl(.scope_only, allocator, ast, events, opts);
}

/// Production entry: consume `events` and build a full `SemanticResult`
/// (ScopeTree, SymbolTable, ReferenceTable, node_reachable) suitable for
/// hand-off to rule runners.  Runs the same post-passes as `semantic.zig`.
fn resolveFullImpl(
    comptime phase: ResolverPhase,
    allocator: std.mem.Allocator,
    ast: *const Ast,
    events: []const Event,
    opts: Options,
) !ResultFor(phase) {
    const do_cfg = comptime phase != .scope_only;
    const skip_resolve = opts.skip_resolve;
    const skip_ref_ranges = opts.skip_ref_ranges;

    // Pre-sized tables (same heuristics as semantic.zig).
    const node_n: u32 = @intCast(ast.nodes.len);
    const est_scopes = @max(16, node_n / 20);
    const est_syms = @max(64, node_n / 6);

    var scopes = ScopeTree.init(allocator);
    errdefer scopes.deinit();
    try scopes.ensureCapacity(est_scopes);

    var symbols = SymbolTable.init(allocator);
    errdefer symbols.deinit();
    try symbols.ensureCapacity(est_syms);

    var references = ReferenceTable.init(allocator);
    errdefer references.deinit();
    try references.ensureCapacity(est_syms * 2);

    // Dedicated arena for ephemeral scope-resolution data.
    // Scope builders, the sorted flat entry buffer, and scope-range table are
    // all freed together at function exit — no per-scope allocations hit the
    // outer allocator, giving FixedBufferAllocator-like throughput in production.
    var scope_arena = std.heap.ArenaAllocator.init(allocator);
    defer scope_arena.deinit();
    const sa = scope_arena.allocator();

    const escaped = ast.tokens.items(.has_unicode_escape);
    var transient_names: std.heap.ArenaAllocator.State = .init; // lives in `sa`

    // Single HashMap from name_hash → sym_id for all currently-visible names.
    // Updated on every declare (add) and scope_close (undo).
    // O(1) reference resolution instead of O(depth × entries_per_scope) linear scan.
    // Identity hash context: our keys are already Wyhash-derived u64s — skip the
    // redundant re-hash that AutoHashMapUnmanaged would apply.
    const NameHashCtx = struct {
        pub fn hash(_: @This(), key: u64) u64 {
            return key;
        }
        pub fn eql(_: @This(), a: u64, b: u64) bool {
            return a == b;
        }
    };
    var scope_map: std.HashMapUnmanaged(u64, SymbolId, NameHashCtx, 80) = .empty;
    try scope_map.ensureTotalCapacity(sa, @intCast(est_syms));
    // Hoisting map: var/function_decl declarations keyed by
    // (name_hash ^ scope_id * prime) → SymbolId.  The retry pass uses this
    // for O(1) lookups per var-scope level instead of O(log N) binary search.
    var hoist_map: std.HashMapUnmanaged(u64, SymbolId, NameHashCtx, 80) = .empty;
    try hoist_map.ensureTotalCapacity(sa, @intCast(est_syms / 2));

    // Sibling-canonical map: when `var x` is redeclared in the same scope,
    // ESLint scope analysis treats all such declarations as ONE Variable.
    // The analyzer creates separate symbols (for distinct decl_node tracking),
    // but every reference to `x` should resolve to the FIRST/canonical symbol
    // so refs are not split across siblings.  Without this routing, the JS
    // runner has to merge sibling Variables on every getDeclaredVariables
    // call (see eslint-runner.js `_buildScopeVarsAndSet` and
    // `_computeDeclaredVariables`), which on bundled JS like typescript.js
    // accumulates so many array entries that `Array.prototype.push.apply`
    // overflows JSC's argument limit and produces phantom plugin errors.
    //
    // sym_to_canonical[sym_id] = canonical symbol for that sym_id (defaults
    // to sym_id itself; only set when a sibling is detected at declare time).
    var sym_to_canonical = std.ArrayList(SymbolId).empty;
    try sym_to_canonical.ensureTotalCapacity(sa, @intCast(est_syms));

    // Direct-mapped L1 cache in front of scope_map.  Absorbs repeated lookups
    // for the same identifier (common in any function body) without hitting the
    // HashMap.  512 entries × 16 bytes = 8 KB — stays hot in L1D.
    // Entry is "empty" when hash == 0 (Wyhash(0, name) == 0 is negligibly rare).
    var ref_cache: [512]RefCacheEntry = @splat(.{ .hash = 0, .sym = .none });

    // Per-depth undo stacks: on declare we record (name_hash, sym_id, prev) at
    // target_depth so scope_close can restore the previous binding in scope_map.
    const UndoEntry = struct { name_hash: u64, sym_id: SymbolId, prev: ?SymbolId };
    var undo_stacks: []std.ArrayList(UndoEntry) = try sa.alloc(std.ArrayList(UndoEntry), 256);
    for (undo_stacks) |*u| u.* = .empty;
    // (freed by scope_arena.deinit)

    // Unresolved ref ids collected during the main pass so the retry pass can
    // iterate only the small set (~5-20K) instead of scanning all refs (245K).
    const UnresolvedRef = struct { ref_id: ReferenceId, name_hash: u64, space: RefSpace };
    var unresolved_refs = std.ArrayList(UnresolvedRef).empty;
    // (freed by scope_arena.deinit)

    // Where the JSX factory and fragment factory are called, in source order.
    var jsx_sites: [2]std.ArrayList(JsxSite) = @splat(.empty);
    // Indexed by ScopeId.
    var scope_infos = std.ArrayList(ScopeInfo).empty;
    try scope_infos.ensureTotalCapacity(sa, est_scopes);
    // Symbols shadowed by a declaration that may follow references meant for
    // it, parallel to `sym_to_canonical`.
    var shadowed = std.ArrayList(bool).empty;
    try shadowed.ensureTotalCapacity(sa, @intCast(est_syms));
    var any_shadowed = false;
    // Type parameters of member signatures, which sit in the scope around them.
    var signature_params: SignatureParams = .empty;
    // `import type * as x` symbols, which are declared as value imports.
    var erased_imports: std.ArrayList(SymbolId) = .empty;

    // node_reachable — default all-alive (no CFG in event path yet).
    const reach_size: usize = ast.nodes.len;
    const node_reachable = try allocator.alloc(u8, reach_size);
    errdefer allocator.free(node_reachable);
    @memset(node_reachable, 1);
    const loop_exit_reachable = try allocator.alloc(u8, reach_size);
    errdefer allocator.free(loop_exit_reachable);
    @memset(loop_exit_reachable, 1);

    var cpb = CodePathBuilder.init(allocator);
    cpb.allocator = cpb.arena.allocator();
    cpb.bump_alloc = opts.cfg_pool_alloc;
    errdefer cpb.deinit();
    // fork_context starts `undefined`; establish an empty root so a segment op
    // reached before the first enterCodePath (only under a malformed event stream
    // on a non-zeroing allocator) reads an empty context instead of segfaulting.
    if (do_cfg) try cpb.initForkContext();

    // Pre-size cpb ArrayLists.  ev_len is a safe upper bound for all per-event
    // arrays (measured peak ratios: segs 0.27, evts 0.62, aprev 0.40 — all < 1).
    // Over-allocation is harmless; the arena is freed wholesale after analysis.
    {
        const ev_len: u32 = @intCast(events.len);
        if (do_cfg) try cpb.ensureCapacity(ev_len, ev_len / 10);
    }

    // Scope stack — holds ScopeIds as we enter/leave scopes during the event
    // pass. Initial 256 covers typical source; it grows on demand and NEVER
    // drops a scope_open. (The parser caps nesting at max_recursion_depth = 400,
    // so a fixed 256 sat below the reachable depth: dropping an open while still
    // honoring its scope_close misaligned the stack and collapsed distinct scopes
    // into one — producing spurious redeclaration diagnostics past depth 256.)
    var stack: []ScopeId = try sa.alloc(ScopeId, 256);
    // Parallel kind/node side-stacks — populated on every scope_open and used
    // by scope_close instead of indexing scopes.kinds/node_ids (avoids two
    // indirect ArrayList loads per scope_close).
    var kind_stack: []ScopeKind = try sa.alloc(ScopeKind, 256);
    var node_stack: []NodeIndex = try sa.alloc(NodeIndex, 256);
    var sp: u32 = 0;

    const node_tags = ast.nodes.items(.tag);
    const node_datas = ast.nodes.items(.data);
    // Pending label text set by label_open (aux=1) before the loop_open it wraps.
    var pending_label: []const u8 = "";

    // Control-flow state — cfg_alive tracks whether the current path is live.
    // Terminators set it to false; branch_open/else/close save/restore/merge
    // the state.  `branch_stack` holds {save, consequent_alive} per nesting.
    var cfg_alive: bool = true;
    var branch_save: []bool = try sa.alloc(bool, 64); // alive state at branch_open
    var branch_cons: []bool = try sa.alloc(bool, 64); // alive state at branch_else
    var bsp: u32 = 0;
    // A function boundary resets cfg_alive since the body starts with a
    // fresh path.  Track this via scope_open(.function) events.
    var fn_alive_stack: []bool = try sa.alloc(bool, 64);
    var fsp: u32 = 0;

    // Module/global root scope — always the first scope.  We don't see a
    // scope_open event for it (parser could emit one, but we create it here
    // to stay consistent with the tree-walking analyzer that creates the
    // global scope explicitly in analyzeModule).
    //
    // Actually the parser DOES emit a scope_open for the root — so no
    // explicit creation here.

    var ev_i: usize = 0;
    const events_view: []const Event = events;
    const ev_visible: usize = events_view.len;

    while (ev_i < ev_visible) {
        const e = events_view[ev_i];
        ev_i += 1;
        switch (e.kind) {
            .scope_open => {
                const kind: ScopeKind = @fromBackingInt(@intCast(e.aux));
                // Elided scopes (parser-emitted block scopes that turned out empty
                // — no let/const/class) have no matching scope_close, so skip them.
                if (kind == .elided) continue;
                const parent: ScopeId = if (sp == 0) ScopeId.fromInt(std.math.maxInt(u32)) else stack[sp - 1];
                const node: NodeIndex = @fromBackingInt(@intCast(e.node));
                const sid: ScopeId = try scopes.addScope(kind, parent, node);
                // Directive-based strictness: scope_open carries the parser's
                // in_strict (bit 0 of the event pad). Records `"use strict"` that
                // addScope's kind/parent inheritance can't see (e.g. a block in a
                // sloppy script after a "use strict" prologue).
                try scope_infos.append(sa, .{ .infer_scope = (e._pad & scope_pad.infer_scope) != 0 });
                if ((e._pad & scope_pad.strict) != 0) {
                    var sf = scopes.getFlags(sid);
                    if (!sf.strict_mode) {
                        sf.strict_mode = true;
                        scopes.setFlags(sid, sf);
                    }
                }
                if (sp == stack.len) {
                    // Grow all depth-indexed scope stacks in lockstep; never drop a
                    // scope_open. undo_stacks is indexed by target_depth (always < sp),
                    // so it must stay the same length as stack.
                    const new_cap = stack.len * 2;
                    stack = try sa.realloc(stack, new_cap);
                    kind_stack = try sa.realloc(kind_stack, new_cap);
                    node_stack = try sa.realloc(node_stack, new_cap);
                    const old_cap = undo_stacks.len;
                    undo_stacks = try sa.realloc(undo_stacks, new_cap);
                    for (undo_stacks[old_cap..]) |*u| u.* = .empty;
                }
                stack[sp] = sid;
                kind_stack[sp] = kind;
                node_stack[sp] = node;
                sp += 1;
                // A function body starts with a live control-flow path; save the
                // outer alive state so exit from the function restores it.
                if (kind == .function or kind == .arrow_function or kind == .global or
                    kind == .module or kind == .static_block or kind == .class_field_initializer)
                {
                    if (fsp == fn_alive_stack.len) fn_alive_stack = try sa.realloc(fn_alive_stack, fn_alive_stack.len * 2);
                    fn_alive_stack[fsp] = cfg_alive;
                    fsp += 1;
                    cfg_alive = true;

                    // CodePath entry.  For module/global the owner node is root(0);
                    // for functions/static-blocks/class-field-inits it's the owning
                    // construct (fn_decl, fn_expr, arrow_fn, static_block_def, property, …).
                    const origin: Origin = switch (kind) {
                        .global, .module => .program,
                        .function, .arrow_function => .function,
                        .static_block => .class_static_block,
                        .class_field_initializer => .class_field_initializer,
                        else => unreachable,
                    };
                    if (do_cfg) try cpb.enterCodePath(node, origin, node);
                }
            },
            .scope_close => {
                if (sp > 0) {
                    _ = stack[sp - 1];
                    sp -= 1;
                    {
                        const closed_undos = undo_stacks[sp].items;
                        if (closed_undos.len > 0) {
                            // Restore scope_map and ref_cache to pre-scope state (LIFO).
                            var j: usize = closed_undos.len;
                            while (j > 0) {
                                j -= 1;
                                const undo = closed_undos[j];
                                const cur_ptr = scope_map.getPtr(undo.name_hash);
                                // Skip if a shallower-target (hoisted) declaration has
                                // already overwritten this scope's entry. That declaration's
                                // own undo (at a shallower depth) will handle restoration.
                                if (cur_ptr == null or cur_ptr.?.* != undo.sym_id) continue;
                                if (undo.prev) |prev| {
                                    cur_ptr.?.* = prev;
                                    ref_cache[undo.name_hash & 511] = .{ .hash = undo.name_hash, .sym = prev };
                                } else {
                                    _ = scope_map.remove(undo.name_hash);
                                    ref_cache[undo.name_hash & 511] = .{ .hash = undo.name_hash, .sym = .none };
                                }
                            }
                            undo_stacks[sp].clearRetainingCapacity();
                        }
                    }
                    const closed_kind = kind_stack[sp];
                    if (closed_kind == .function or closed_kind == .arrow_function or
                        closed_kind == .global or closed_kind == .module or
                        closed_kind == .static_block or closed_kind == .class_field_initializer)
                    {
                        if (fsp > 0) {
                            fsp -= 1;
                            cfg_alive = fn_alive_stack[fsp];
                        } else {
                            cfg_alive = true;
                        }
                        const closed_node = node_stack[sp];
                        if (do_cfg) try cpb.exitCodePath(closed_node);
                    }
                }
            },
            .terminator => {
                // Mark this node as alive (the return/throw itself is reachable
                // if cfg_alive was true coming in), then set cfg_alive = false
                // for everything that follows in this basic block.
                const ni = e.node;
                if (ni < node_reachable.len and !cfg_alive) node_reachable[ni] = 0;
                cfg_alive = false;

                // Drive CodePathBuilder state.  aux: 0=return, 1=throw, 2=break, 3=continue.
                const term_node: NodeIndex = @fromBackingInt(@intCast(e.node));
                const term_i = @backingInt(term_node);
                switch (e.aux) {
                    0 => if (do_cfg) {
                        const has_arg = term_i < node_tags.len and node_datas[term_i].lhs != .none;
                        try cpb.makeReturn(term_node, has_arg);
                    },
                    1 => if (do_cfg) try cpb.makeThrow(term_node),
                    2 => if (term_i < node_tags.len and node_tags[term_i] == .break_label) blk: {
                        const lbl_n = node_datas[term_i].lhs;
                        const lbl = try nameValue(ast, escaped, lbl_n, &transient_names, sa);
                        if (do_cfg) try cpb.makeBreakLabeled(lbl, term_node);
                        break :blk;
                    } else if (do_cfg) try cpb.makeBreak(term_node),
                    3 => if (term_i < node_tags.len and node_tags[term_i] == .continue_label) blk: {
                        const lbl_n = node_datas[term_i].lhs;
                        const lbl = try nameValue(ast, escaped, lbl_n, &transient_names, sa);
                        if (do_cfg) try cpb.makeContinueLabeled(lbl, term_node);
                        break :blk;
                    } else if (do_cfg) try cpb.makeContinue(term_node),
                    else => if (do_cfg) try cpb.makeUnreachable(term_node),
                }
            },
            .branch_open => {
                // Save the pre-branch alive state.
                if (bsp == branch_save.len) {
                    const new_cap = branch_save.len * 2;
                    branch_save = try sa.realloc(branch_save, new_cap);
                    branch_cons = try sa.realloc(branch_cons, new_cap);
                }
                branch_save[bsp] = cfg_alive;
                branch_cons[bsp] = cfg_alive; // placeholder; updated on branch_else/close
                bsp += 1;
                // Entering the consequent: alive state carries in.
            },
            .branch_else => {
                // End of consequent: snapshot its alive state, reset to pre-branch
                // alive to process the alternate.
                if (bsp > 0) {
                    branch_cons[bsp - 1] = cfg_alive;
                    cfg_alive = branch_save[bsp - 1];
                }
            },
            .branch_close => {
                // Merge: alive = consequent_alive OR alternate_alive.  If there
                // was no branch_else (no alternate), the outer path is still
                // alive because the branch might not have been taken.
                if (bsp > 0) {
                    bsp -= 1;
                    const save = branch_save[bsp];
                    const cons = branch_cons[bsp];
                    const alt = cfg_alive;
                    // If cons was never updated (no branch_else seen), cons == save.
                    // In that case the "no alternate" path means alive = save.
                    if (cons == save and alt == save) {
                        cfg_alive = save;
                    } else {
                        cfg_alive = cons or alt;
                    }
                }
            },
            .declare => {
                if (sp == 0) continue;
                // CFG-side concern: dead-path declare marks node unreachable.
                if (do_cfg and !cfg_alive and e.node < node_reachable.len) node_reachable[e.node] = 0;
                // Defensive: an error-recovered parse can emit a declare whose node
                // index was never created (out of range) — skip symbol creation
                // rather than indexing past the node array in nodeName below. The
                // linter's parallel path runs sem even when tree.errors.len > 0, so
                // sem must be robust to broken ASTs (mirrors the .loop_open guard).
                if (e.node >= ast.nodes.len) continue;
                const kind: BindingKind = @fromBackingInt(@intCast(e.aux));
                // var hoists to the nearest enclosing var-scope (function /
                // global / module / static_block / class_field_init).  let /
                // const / class / params stay in the current lexical scope.
                //
                // function_decl is more subtle: per ES6 in strict mode,
                // function-in-block is block-scoped (not hoisted out).  In
                // sloppy mode, Annex B B.3.2.1 hoists for if/labeled positions
                // (which the parser flags as `function_decl_annex_b`) but ALSO
                // applies to plain blocks via the legacy "FunctionDeclaration
                // in Block" semantics — that case isn't covered here today.
                // For the strict cases that matter (modules, class static
                // blocks, "use strict" functions), treat function_decl as
                // staying in its current scope; only function_decl_annex_b
                // hoists.
                const is_infer = e._pad == declare_pad.infer;
                const target_depth: u32 = blk: {
                    if (is_infer) {
                        var j = sp;
                        while (j > 0) {
                            j -= 1;
                            if (scope_infos.items[stack[j].toInt()].infer_scope) break :blk j;
                        }
                        // Outside a conditional type, which is an error.
                        break :blk sp - 1;
                    }
                    if (kind == .@"var" or kind == .function_decl_annex_b) {
                        var j: i32 = @as(i32, @intCast(sp)) - 1;
                        while (j >= 0) : (j -= 1) {
                            const sk = kind_stack[@intCast(j)];
                            switch (sk) {
                                .global, .module, .function, .static_block, .class_field_initializer, .arrow_function, .ts_namespace => break :blk @intCast(j),
                                else => {},
                            }
                        }
                    }
                    // function_decl placed DIRECTLY in a var-scope (function
                    // body, static block, etc.) still belongs to that scope —
                    // current scope IS the var-scope.  Function in a block
                    // stays in the block.
                    break :blk sp - 1;
                };
                const scope_id = stack[target_depth];
                // Name byte-range is precomputed per node (handles the `ts_enum_decl`
                // case where the name lives in EnumData, not main_token).
                const name = try nameValue(ast, escaped, @fromBackingInt(@intCast(e.node)), &symbols.decoded_names, symbols.gpa);
                const name_hash = std.hash.Wyhash.hash(0, name);
                const flags = symbol_mod.flagsFromBindingKind(kind);
                const decl_node: NodeIndex = @fromBackingInt(@intCast(e.node));
                const sym_id = try symbols.addSymbol(name, flags, kind, scope_id, decl_node);
                // Default canonical = self.  Below we overwrite to the first sibling
                // for var/function_decl redeclarations.
                try sym_to_canonical.append(sa, sym_id);
                try shadowed.append(sa, false);
                if (e._pad == declare_pad.erased_import) try erased_imports.append(sa, sym_id);
                // hoist_map is consulted by the retry pass at end-of-resolve to
                // patch up forward-references (refs that fired before their
                // binding was visible in the live scope_map).  Two flavours:
                //
                //   • var / function_decl: keyed by (name_hash, var-scope id) —
                //     the retry walks var-scope ancestors. Sibling redeclarations
                //     route to the first sym (canonical-by-source-order).
                //   • let / const / class / etc.: keyed by (name_hash, lexical
                //     scope id) — the retry's lexical walk handles the
                //     "closure captures a let declared later in source" case.
                //     E.g. `let x; const cb = () => { x = 1; };` where the
                //     callback's body fires its `.reference` event before the
                //     `let x` declare event in the parent scope.
                // A name is keyed once per namespace the binding belongs to.
                const spaces = bindingSpaces(kind);
                var keys: [2]u64 = undefined;
                var key_count: usize = 0;
                if (spaces.value) {
                    keys[key_count] = name_hash;
                    key_count += 1;
                }
                // Only TypeScript has type references.
                if (spaces.type and ast.is_ts) {
                    keys[key_count] = name_hash ^ type_space_salt;
                    key_count += 1;
                }
                const is_signature = e._pad == declare_pad.signature;
                if (is_signature) try signature_params.put(sa, sym_id, {});
                for (keys[0..key_count]) |key| {
                    const hk = key ^ (@as(u64, scope_id.toInt()) *% 0x9e3779b97f4a7c15);
                    if (kind == .@"var" or kind == .function_decl) {
                        const ghop = try hoist_map.getOrPut(sa, hk);
                        if (!ghop.found_existing) {
                            ghop.value_ptr.* = sym_id;
                        } else {
                            // Sibling redeclaration — route refs to the first one.
                            sym_to_canonical.items[sym_id.toInt()] = ghop.value_ptr.*;
                        }
                    } else {
                        // First-write wins for non-redeclarable decls — preserves
                        // the canonical-by-source-order property for downstream
                        // resolution. Subsequent same-name decls in the same scope
                        // are duplicate-decl errors (the parser handles those
                        // separately) and shouldn't shadow the original entry.
                        const ghop = try hoist_map.getOrPut(sa, hk);
                        if (!ghop.found_existing or (!is_signature and signature_params.contains(ghop.value_ptr.*))) {
                            // A declaration of the scope itself replaces a
                            // signature's type parameter.
                            ghop.value_ptr.* = sym_id;
                        } else if (is_infer) {
                            // `[infer U, infer U]` declares one type.
                            sym_to_canonical.items[sym_id.toInt()] = ghop.value_ptr.*;
                        }
                    }
                    const gop = try scope_map.getOrPut(sa, key);
                    const prev: ?SymbolId = if (gop.found_existing) gop.value_ptr.* else null;
                    try undo_stacks[target_depth].append(sa, .{ .name_hash = key, .sym_id = sym_id, .prev = prev });
                    if (prev) |outer| {
                        if (symbols.getScope(outer) != scope_id) {
                            shadowed.items[sym_to_canonical.items[outer.toInt()].toInt()] = true;
                            any_shadowed = true;
                        }
                    }
                    gop.value_ptr.* = sym_id;
                    ref_cache[key & 511] = .{ .hash = key, .sym = sym_id };
                }
                // Track running per-scope count — used by downstream code that
                // expects `bindings_count` to be populated (see semantic.zig).
                scopes.list.items(.bindings_count)[scope_id.toInt()] += 1;
            },
            .reference => {
                const scope_id: ScopeId = if (sp == 0)
                    ScopeId.fromInt(0) // orphan reference — assign to root
                else
                    stack[sp - 1];
                const ref_kind: ReferenceKind = @fromBackingInt(@intCast(e.aux));
                const ref_node: NodeIndex = @fromBackingInt(@intCast(e.node));
                const ref_id = try references.addReference(ref_kind, ref_node, scope_id, .none);
                if (do_cfg) {
                    references.list.items(.seg_id)[ref_id.toInt()] = cpb.currentSegId();
                    if (!cfg_alive and e.node < node_reachable.len) node_reachable[e.node] = 0;
                }

                if (skip_resolve) continue;
                // Defensive: error-recovered ref node may be out of range — leave the
                // reference unresolved rather than indexing past the node array.
                if (e.node >= ast.nodes.len) continue;
                const name_hash = std.hash.Wyhash.hash(0, try nameValue(ast, escaped, @fromBackingInt(@intCast(e.node)), &transient_names, sa));

                // O(1) resolve via the scope_map (name_hash → sym_id for all visible names).
                const space = RefSpace.of(ref_kind, e._pad);
                if (sp == 0) {
                    try unresolved_refs.append(sa, .{ .ref_id = ref_id, .name_hash = name_hash, .space = space });
                    continue;
                }
                const sym_id: ?SymbolId = switch (space) {
                    .value => visibleBinding(&ref_cache, &scope_map, name_hash),
                    .type, .type_first => visibleBinding(&ref_cache, &scope_map, name_hash ^ type_space_salt),
                    .either => nearerBinding(
                        &symbols,
                        visibleBinding(&ref_cache, &scope_map, name_hash),
                        visibleBinding(&ref_cache, &scope_map, name_hash ^ type_space_salt),
                        .latest,
                    ),
                };
                if (sym_id) |sid| {
                    references.resolve(ref_id, sym_to_canonical.items[sid.toInt()]);
                } else {
                    // Unresolved → retry pass handles forward refs (hoisted var/function).
                    try unresolved_refs.append(sa, .{ .ref_id = ref_id, .name_hash = name_hash, .space = space });
                }
            },

            .jsx_factory => {
                if (sp == 0) continue;
                const sites = &jsx_sites[@min(e.aux, 1)];
                const scope_id = stack[sp - 1];
                // A repeat of the previous site would resolve the same way.
                if (sites.getLastOrNull()) |last| {
                    if (last.scope == scope_id and last.in_params == e.node) continue;
                }
                try sites.append(sa, .{
                    .scope = scope_id,
                    .in_params = e.node,
                    .seg_id = if (do_cfg) cpb.currentSegId() else std.math.maxInt(u32),
                });
            },

            // ── If statement CodePath events ─────────────────────────
            // cfg_alive logic merged here (branch_open/else/close no longer
            // emitted for if-statements; branch_* still fired by loops/try).
            .if_open => {
                if (bsp == branch_save.len) {
                    const new_cap = branch_save.len * 2;
                    branch_save = try sa.realloc(branch_save, new_cap);
                    branch_cons = try sa.realloc(branch_cons, new_cap);
                }
                branch_save[bsp] = cfg_alive;
                branch_cons[bsp] = cfg_alive;
                bsp += 1;
                if (do_cfg) try cpb.pushChoiceContext(.test_kind, false);
                const n: NodeIndex = @fromBackingInt(@intCast(e.node));
                if (do_cfg) try cpb.makeIfConsequent(n);
            },
            .if_alt => {
                if (bsp > 0) {
                    branch_cons[bsp - 1] = cfg_alive;
                    cfg_alive = branch_save[bsp - 1];
                }
                const n: NodeIndex = @fromBackingInt(@intCast(e.node));
                if (do_cfg) try cpb.makeIfAlternate(n);
            },
            .if_close => {
                if (bsp > 0) {
                    bsp -= 1;
                    const save = branch_save[bsp];
                    const cons = branch_cons[bsp];
                    const alt = cfg_alive;
                    cfg_alive = if (cons == save and alt == save) save else cons or alt;
                }
                const n: NodeIndex = @fromBackingInt(@intCast(e.node));
                if (do_cfg) try cpb.popChoiceContext(n);
            },

            // ── Loop CodePath events ─────────────────────────────────
            .loop_open => {
                const node_raw = e.node;
                // Defensive: skip CFG/loop processing if node is unpatched (still .none)
                // or out-of-range — happens when the parser hits a recoverable error
                // mid-loop (e.g. `for (using x of arr) {}` — `using` not yet handled)
                // and unwinds before patching the loop_open event.  Without this
                // guard, loopingTargetNode below would index ast.nodes with maxInt(u32)
                // and panic.  Note: the linter's parallel path calls sem unconditionally
                // even when tree.errors.len > 0, so sem must be robust to broken ASTs.
                if (node_raw >= ast.nodes.len) {
                    pending_label = "";
                    continue;
                }
                if (!cfg_alive and node_raw < node_reachable.len) node_reachable[node_raw] = 0;
                const loop_type: code_path_mod.LoopType = switch (e.aux) {
                    0 => .while_stmt,
                    1 => .do_while_stmt,
                    2 => .for_stmt,
                    3 => .for_in_stmt,
                    else => .for_of_stmt,
                };
                const n: NodeIndex = @fromBackingInt(@intCast(node_raw));
                const target = loopingTargetNode(ast, n, loop_type);
                // has_skip_path: false for do-while (always executes once), for(;;) /
                // for(init;;update) (no condition), and while(true) (condition is always truthy).
                const has_skip_path: bool = switch (loop_type) {
                    .do_while_stmt => false,
                    .for_stmt => blk: {
                        const fd = ast.extraData(ast_mod.ForData, @backingInt(node_datas[@backingInt(n)].lhs));
                        break :blk fd.condition != .none;
                    },
                    .while_stmt => blk: {
                        const cond = node_datas[@backingInt(n)].lhs;
                        if (cond == .none) break :blk false;
                        if (node_tags[@backingInt(cond)] != .boolean_literal) break :blk true;
                        // while(true): condition is always truthy — no skip path
                        break :blk !std.mem.eql(u8, ast.nodeName(cond), "true");
                    },
                    else => true, // for-in, for-of always have a skip path
                };
                const loop_label: ?[]const u8 = if (pending_label.len > 0) pending_label else null;
                pending_label = "";
                if (do_cfg) try cpb.pushLoopContext(loop_type, loop_label, n, target, has_skip_path);
            },
            .loop_test_end => if (do_cfg) cpb.setLoopContinueDest(),
            .loop_body_end => {
                const n: NodeIndex = @fromBackingInt(@intCast(e.node));
                if (do_cfg) try cpb.makeLoopBackEdge(n);
            },
            .loop_close => {
                const n: NodeIndex = @fromBackingInt(@intCast(e.node));
                if (do_cfg) try cpb.popLoopContext(n);
            },

            // ── Try/catch/finally CodePath events ────────────────────
            .try_open => {
                const has_finalizer = e.aux == 1;
                const n: NodeIndex = @fromBackingInt(@intCast(e.node));
                if (do_cfg) try cpb.pushTryContext(has_finalizer, n);
            },
            .try_body_end => {},
            .try_catch_start => {
                const n: NodeIndex = @fromBackingInt(@intCast(e.node));
                if (do_cfg) try cpb.makeCatchBlock(n);
            },
            .try_catch_end => {},
            .try_finally_start => {
                const n: NodeIndex = @fromBackingInt(@intCast(e.node));
                if (do_cfg) try cpb.makeFinallyBlock(n);
            },
            .try_close => {
                const n: NodeIndex = @fromBackingInt(@intCast(e.node));
                if (do_cfg) try cpb.popTryContext(n);
            },

            // ── Switch CodePath events ───────────────────────────────
            .switch_open => if (do_cfg) try cpb.pushSwitchContext(e.aux == 1, null),
            .switch_case_start => {
                const n: NodeIndex = @fromBackingInt(@intCast(e.node));
                if (do_cfg) try cpb.makeSwitchCaseBody(e.aux == 1, n);
            },
            .switch_case_end => {},
            .switch_close => {
                const n: NodeIndex = @fromBackingInt(@intCast(e.node));
                if (do_cfg) try cpb.popSwitchContext(n);
            },

            // ── Logical/conditional short-circuit CodePath events ────
            .logical_open => {
                const ck: code_path_mod.ChoiceKind = switch (e.aux) {
                    0 => .logical_and,
                    1 => .logical_or,
                    else => .nullish,
                };
                if (do_cfg) try cpb.pushChoiceContext(ck, true);
            },
            .logical_right => {
                const n: NodeIndex = @fromBackingInt(@intCast(e.node));
                if (do_cfg) try cpb.makeLogicalRight(n);
            },
            .logical_close => {
                const n: NodeIndex = @fromBackingInt(@intCast(e.node));
                if (do_cfg) try cpb.popChoiceContext(n);
            },
            .cond_open => {
                if (do_cfg) try cpb.pushChoiceContext(.test_kind, true);
            },
            .cond_fork => {
                // n = condition node.  Fork at condition.exit so the outer-ternary fork
                // event precedes any nested-ternary events, matching DFS playback order.
                const n: NodeIndex = @fromBackingInt(@intCast(e.node));
                if (do_cfg) try cpb.makeConsequent(n);
            },
            .cond_alt => {
                // n = consequent node.  Transition to the false-fork at consequent.exit.
                const n: NodeIndex = @fromBackingInt(@intCast(e.node));
                if (do_cfg) try cpb.makeConditionalAlternate(n);
            },
            .cond_close => {
                const n: NodeIndex = @fromBackingInt(@intCast(e.node));
                if (do_cfg) try cpb.popChoiceContext(n);
            },

            // ── Labeled statements (break/continue targets) ─────────
            .label_open => {
                if (e.aux == 1) { // loop label — extract text for upcoming loop_open
                    // Defensive: out-of-range node on error-recovered input → no label.
                    pending_label = if (e.node >= ast.nodes.len) "" else try nameValue(ast, escaped, @fromBackingInt(@intCast(e.node)), &transient_names, sa);
                } else if (do_cfg) { // non-loop label — break target for `break <label>`
                    const lbl = if (e.node >= ast.nodes.len) "" else try nameValue(ast, escaped, @fromBackingInt(@intCast(e.node)), &transient_names, sa);
                    try cpb.pushLabelBreakContext(lbl);
                }
            },
            .label_close => {
                pending_label = ""; // consumed or no loop found — clear either way
                if (e.aux == 0 and do_cfg) try cpb.popLabelBreakContext(@fromBackingInt(@intCast(e.node)));
            },
            .throwable => {
                const n: NodeIndex = @fromBackingInt(@intCast(e.node));
                if (do_cfg) try cpb.makeFirstThrowablePathInTryBlock(n);
            },
            .nop => if (e.aux == scope_events.body_start_aux and sp > 0) {
                const info = &scope_infos.items[stack[sp - 1].toInt()];
                info.body_ref = @intCast(references.count());
                info.body_sym = @intCast(symbols.count());
            },
        }
    }

    // Retry unresolved references: those to names declared further on.
    if (!skip_resolve) {
        for (unresolved_refs.items) |ur| {
            const ref_scope = references.getScope(ur.ref_id);
            if (!ref_scope.isValid()) continue;
            const found = declaredBinding(&hoist_map, &scopes, &symbols, scope_infos.items, &signature_params, ur.ref_id, ref_scope, ur.name_hash, ur.space);
            if (found) |sym_id| references.resolve(ur.ref_id, sym_id);
        }
    }

    // A reference that found an outer binding belongs to an inner one declared
    // after it, as in `let x; { x; let x; }`.
    if (!skip_resolve and any_shadowed) {
        var ref_count: u32 = 0;
        for (events) |e| {
            if (e.kind != .reference) continue;
            const ref_id = ReferenceId.fromInt(ref_count);
            ref_count += 1;
            const current = references.getSymbol(ref_id);
            if (current == .none or !shadowed.items[current.toInt()]) continue;
            const name_hash = std.hash.Wyhash.hash(0, try nameValue(ast, escaped, @fromBackingInt(@intCast(e.node)), &transient_names, sa));
            const space = RefSpace.of(@fromBackingInt(@intCast(e.aux)), e._pad);
            const found = declaredBinding(&hoist_map, &scopes, &symbols, scope_infos.items, &signature_params, ref_id, references.getScope(ref_id), name_hash, space) orelse continue;
            // A `typeof` in a parameter's annotation stays with the binding
            // around the function (#53).
            if (e._pad & ref_pad.value_space != 0 and symbols.getBindingKind(found) == .parameter) continue;
            // Nor can it see into a signature it is not part of.
            if (signature_params.contains(found)) continue;
            // Scopes are numbered as they open, so a greater one is further in.
            if (symbols.getScope(found).toInt() > symbols.getScope(current).toInt()) {
                references.resolve(ref_id, sym_to_canonical.items[found.toInt()]);
            }
        }
    }

    if (!skip_resolve) {
        for (0..references.count()) |i| {
            const ref_id = ReferenceId.fromInt(@intCast(i));
            const sym_id = references.getSymbol(ref_id);
            if (sym_id == .none) continue;
            const kind = references.getKind(ref_id);
            if (kind.isRead()) symbols.markRead(sym_id);
            if (kind.isWrite() and kind != .write_init) symbols.markWritten(sym_id);
            if (kind == .type_of) symbols.markTypeOf(sym_id);
        }
    }

    if (!skip_resolve) {
        for ([_]?[]const u8{ ast.jsx_factory_name, ast.jsx_fragment_name }, jsx_sites) |name, sites| {
            if (name) |n| try referenceJsxName(n, sites.items, erased_imports.items, &symbols, &scopes, &references, sa);
        }
    }

    // Resolve pre-declared globals (ES builtins + user-configured) as implicit_global
    // symbols in scope 0.  Eliminates the JS-side ~200-object builtin creation per
    // file and removes the need for the eager `void globalScope.through` in the runner.
    // Refs that match a global name get resolved here so ref.resolved is non-null;
    // the Zig through CSR excludes implicit_global refs, keeping scope.through clean.
    if (!skip_resolve and opts.globals.len > 0 and scopes.len() > 0) {
        const global_scope_id = ScopeId.fromInt(0);
        const implicit_flags = symbol_mod.flagsFromBindingKind(.implicit_global);

        // Build a hash → sym_id map for O(1) lookup during the ref scan.
        const NameHashCtx2 = struct {
            pub fn hash(_: @This(), k: u64) u64 {
                return k;
            }
            pub fn eql(_: @This(), a: u64, b: u64) bool {
                return a == b;
            }
        };
        var global_lookup: std.HashMapUnmanaged(u64, symbol_mod.SymbolId, NameHashCtx2, 80) = .empty;
        // Capacity must cover ES builtins + user-configured globals
        // (browser env alone is ~1100 entries).  Grow up-front so
        // putAssumeCapacity inside the loop doesn't silently truncate.
        const approx_globals: u32 = blk: {
            var n: u32 = 64; // baseline for builtins
            var counter = std.mem.splitScalar(u8, opts.globals, 0);
            while (counter.next()) |s| {
                if (s.len > 0) n += 1;
            }
            break :blk n;
        };
        try global_lookup.ensureTotalCapacity(sa, @max(512, approx_globals * 2));

        var git = std.mem.splitScalar(u8, opts.globals, 0);
        while (git.next()) |name| {
            if (name.len == 0) continue;
            const h = std.hash.Wyhash.hash(0, name);
            // Skip duplicate names (same hash) — first one wins.
            if (global_lookup.contains(h)) continue;
            const sym_id = try symbols.addSymbol(name, implicit_flags, .implicit_global, global_scope_id, ast_mod.NodeIndex.none);
            try sym_to_canonical.append(sa, sym_id);
            global_lookup.putAssumeCapacity(h, sym_id);
        }

        if (global_lookup.count() > 0) {
            for (unresolved_refs.items) |ur| {
                const ref_id = ur.ref_id;
                if (references.isResolved(ref_id)) continue;
                if (global_lookup.get(ur.name_hash)) |sym_id| {
                    references.resolve(ref_id, sym_id);
                    const rk = references.getKind(ref_id);
                    if (rk.isRead()) symbols.markRead(sym_id);
                    if (rk.isWrite() and rk != .write_init) symbols.markWritten(sym_id);
                    if (rk == .type_of) symbols.markTypeOf(sym_id);
                }
            }
        }
    }

    // Post-passes: sort by symbol / scope for downstream lookups, matching
    // `semantic.zig`'s `buildRefRanges` and `buildScopeBindings`.
    const ref_by_sym: []ReferenceId = if (!skip_ref_ranges)
        try buildRefRanges(&symbols, &references, sa, allocator)
    else
        &.{};

    try buildScopeBindings(&scopes, &symbols, allocator);

    // Duplicate-binding early-errors (opt-in).
    const redeclare_diags: []Diagnostic = if (opts.diagnose_redeclare)
        try checkRedeclarations(allocator, sa, ast, &symbols, &scopes, opts)
    else
        &.{};

    // finish() transfers the arena into the Result; do NOT call cpb.deinit() after.
    const cpb_result = cpb.finish();

    return switch (phase) {
        .both => semantic_mod.SemanticResult{
            .scopes = scopes,
            .symbols = symbols,
            .references = references,
            .ref_by_sym = ref_by_sym,
            .diagnostics = redeclare_diags,
            .node_reachable = node_reachable,
            .loop_exit_reachable = loop_exit_reachable,
            .code_path_result = cpb_result,
        },
        .scope_only => ScopePart{
            .scopes = scopes,
            .symbols = symbols,
            .references = references,
            .ref_by_sym = ref_by_sym,
        },
    };
}

const RefCacheEntry = struct { hash: u64, sym: SymbolId };

/// The binding a key names at this point of the event stream. A cached `.none`
/// means known-unresolved in the current scope.
inline fn visibleBinding(cache: *[512]RefCacheEntry, scope_map: anytype, key: u64) ?SymbolId {
    const slot = &cache[key & 511];
    if (slot.hash != key) slot.* = .{ .hash = key, .sym = scope_map.get(key) orelse .none };
    return if (slot.sym != .none) slot.sym else null;
}

const JsxSite = struct {
    scope: ScopeId,
    /// The `node` field of the `jsx_factory` event.
    in_params: u32,
    seg_id: u32,
};

/// The value bindings of the factory name in one scope.
const JsxBinding = struct {
    declared: ?u32 = null,
    /// A function or class expression's own name, which is the outer of the two
    /// when `declared` is set too.
    own_name: ?u32 = null,
};

fn orderSymbolId(a: SymbolId, b: SymbolId) std.math.Order {
    return std.math.order(a.toInt(), b.toInt());
}

/// Add the implicit reads of a JSX factory: one on each binding that `name`
/// means at some JSX site, placed at the first such site. No binding, no
/// reference.
fn referenceJsxName(
    name: []const u8,
    sites: []const JsxSite,
    erased_imports: []const SymbolId,
    symbols: *SymbolTable,
    scopes: *const ScopeTree,
    references: *ReferenceTable,
    sa: std.mem.Allocator,
) !void {
    if (sites.len == 0) return;
    const names = symbols.list.items(.name);
    const kinds = symbols.list.items(.binding_kind);
    const scope_ids = symbols.list.items(.scope_id);

    var by_scope: std.AutoHashMapUnmanaged(ScopeId, JsxBinding) = .empty;
    var binding_count: u32 = 0;
    for (names, kinds, scope_ids, 0..) |symbol_name, kind, scope_id, i| {
        switch (kind) {
            .type_decl, .interface_decl, .type_param, .implicit_global => continue,
            else => {},
        }
        if (!std.mem.eql(u8, symbol_name, name)) continue;
        const entry = try by_scope.getOrPut(sa, scope_id);
        if (!entry.found_existing) entry.value_ptr.* = .{};
        switch (kind) {
            .fn_expr_name, .class_expr_name => {
                entry.value_ptr.own_name = @intCast(i);
                binding_count += 1;
            },
            else => if (entry.value_ptr.declared == null) {
                entry.value_ptr.declared = @intCast(i);
                binding_count += 1;
            },
        }
    }
    if (by_scope.count() == 0) return;

    // Scopes from which the lookup has already run, seeing every declaration.
    var searched = try std.DynamicBitSetUnmanaged.initEmpty(sa, scopes.len());
    var referenced: std.AutoHashMapUnmanaged(SymbolId, void) = .empty;
    for (sites) |site| {
        var scope_id = site.scope;
        var depth: u32 = 0;
        while (true) : (depth += 1) {
            if (depth >= 32 or site.in_params >> @intCast(depth) == 0) {
                if (searched.isSet(scope_id.toInt())) break;
                searched.set(scope_id.toInt());
            }
            if (by_scope.get(scope_id)) |binding| found: {
                // A parameter default cannot see the function body.
                const in_params = depth < 32 and site.in_params & (@as(u32, 1) << @intCast(depth)) != 0;
                const declared = if (binding.declared) |d|
                    (if (in_params and kinds[d] != .parameter) null else d)
                else
                    null;
                const i = declared orelse binding.own_name orelse break :found;
                // A type-only import is erased, so it cannot be the factory.
                const sym_id = SymbolId.fromInt(i);
                // `erased_imports` is in declaration order, so sorted by id.
                if (kinds[i] == .type_import_binding or
                    std.sort.binarySearch(SymbolId, erased_imports, sym_id, orderSymbolId) != null) break;
                if ((try referenced.getOrPut(sa, sym_id)).found_existing) break;
                const decl_node = symbols.list.items(.decl_node)[i];
                const ref_id = try references.addReference(.read, decl_node, scope_id, .none);
                references.list.items(.seg_id)[ref_id.toInt()] = site.seg_id;
                references.resolve(ref_id, sym_id);
                symbols.markRead(sym_id);
                if (referenced.count() == binding_count) return;
                break;
            }
            const parent = scopes.parent(scope_id);
            if (!parent.isValid() or parent == scope_id) break;
            scope_id = parent;
        }
    }
}

/// The StringValue of a node's name. `escaped` is the tokens'
/// `has_unicode_escape` column; only names it flags are decoded into `arena`.
inline fn nameValue(
    ast: *const Ast,
    escaped: []const bool,
    node: NodeIndex,
    arena: *std.heap.ArenaAllocator.State,
    child: std.mem.Allocator,
) ![]const u8 {
    const token = ast.nodeNameToken(node);
    const text = ast.tokenText(token);
    if (!escaped[token]) return text;
    return decodedName(text, arena, child);
}

noinline fn decodedName(text: []const u8, arena: *std.heap.ArenaAllocator.State, child: std.mem.Allocator) ![]const u8 {
    var promoted = arena.promote(child);
    defer arena.* = promoted.state;
    return try parser_mod.decodeName(promoted.allocator(), text) orelse text;
}

// ── Post-passes (copied from semantic.zig internals) ────────────────

// buildRefRanges builds an indirect ref-by-symbol index without touching the
// main reference arrays.  Instead of permuting all 5 SoA columns in place
// (the old sortBySymbolWithMax approach, ~12 passes + 5 dupe allocs ≈ 6 MB),
// we do a 3-pass counting sort over a single new array:
//
//   ref_by_sym[i]  — ref_id at sorted position i  (owned by SemanticResult)
//   sym_ref_range  — [start, end) into ref_by_sym per symbol
//
// Total: 3 passes over N refs + 1 pass over K symbols, 1.76 MB temp (arena).
// Callers access refs as: ref_by_sym[range.start .. range.end].
fn buildRefRanges(
    symbols: *SymbolTable,
    references: *ReferenceTable,
    sa: std.mem.Allocator, // scope_arena — temp arrays freed in bulk
    allocator: std.mem.Allocator, // outer allocator — ref_by_sym persists
) ![]ReferenceId {
    const sym_count: u32 = @intCast(symbols.count());
    const ref_count: u32 = references.count();
    if (ref_count == 0 or sym_count == 0) return &.{};

    const sym_ids = references.list.items(.symbol_id);
    const buckets = sym_count + 1; // last bucket holds unresolved (.none)

    // Pass 1: count refs per symbol.
    const counts = try sa.alloc(u32, buckets);
    @memset(counts, 0);
    for (sym_ids) |s| {
        counts[if (s == .none) sym_count else s.toInt()] += 1;
    }

    // Pass 2: prefix sum → per-symbol start positions.
    // Only valid symbol IDs (0..sym_count-1) get entries in the symbol table.
    // The last bucket (index sym_count) holds unresolved refs — no symbol entry.
    const starts = try sa.alloc(u32, buckets);
    var acc: u32 = 0;
    for (0..sym_count) |i| {
        starts[i] = acc;
        symbols.setRefRange(@fromBackingInt(@intCast(i)), .{ .start = acc, .end = acc + counts[i] });
        acc += counts[i];
    }
    starts[sym_count] = acc;

    // Pass 3: scatter ref_ids into the sorted index.
    const ref_by_sym = try allocator.alloc(ReferenceId, ref_count);
    const cursor = try sa.alloc(u32, buckets);
    @memcpy(cursor, starts);
    for (sym_ids, 0..) |s, old| {
        const b = if (s == .none) sym_count else s.toInt();
        ref_by_sym[cursor[b]] = ReferenceId.fromInt(@intCast(old));
        cursor[b] += 1;
    }

    return ref_by_sym;
}

fn buildScopeBindings(
    scopes: *ScopeTree,
    symbols: *SymbolTable,
    allocator: std.mem.Allocator,
) !void {
    const sym_count: u32 = @intCast(symbols.count());
    const scope_count: u32 = @intCast(scopes.len());
    if (sym_count == 0) return;

    // Count symbols per scope.
    const counts = try allocator.alloc(u32, scope_count);
    defer allocator.free(counts);
    @memset(counts, 0);
    for (symbols.list.items(.scope_id)) |sid| {
        const s = sid.toInt();
        if (s < scope_count) counts[s] += 1;
    }

    // Prefix-sum → starts per scope.
    const starts = try allocator.alloc(u32, scope_count);
    defer allocator.free(starts);
    var total: u32 = 0;
    for (0..scope_count) |i| {
        starts[i] = total;
        scopes.setBindings(@fromBackingInt(@intCast(i)), total, counts[i]);
        total += counts[i];
    }
}

// ── Redeclaration early-errors ──────────────────────────────────────────────

const RedeclKey = struct { scope: u32, name: []const u8 };
const RedeclCtx = struct {
    pub fn hash(_: RedeclCtx, k: RedeclKey) u64 {
        var h = std.hash.Wyhash.init(k.scope);
        h.update(k.name);
        return h.final();
    }
    pub fn eql(_: RedeclCtx, a: RedeclKey, b: RedeclKey) bool {
        return a.scope == b.scope and std.mem.eql(u8, a.name, b.name);
    }
};

/// ECMAScript duplicate-binding early-errors. Within one scope, a *lexical*
/// binding (`let`/`const`/`class`, and a top-level `function` in a Module) may
/// not coexist with another binding of the same name — neither another lexical
/// one nor a `var`. Two var-like bindings (two `var`s, or `function`s at Script
/// top level / in a function body) are allowed and not reported.
///
/// Bindings that are not value-level lexical declarations are skipped:
/// parameters/catch params (the parser handles duplicate params), imports,
/// TypeScript declaration-merging kinds (type/interface/enum/namespace/type
/// param), and named function/class *expression* self-bindings.
fn checkRedeclarations(
    allocator: std.mem.Allocator, // owns the returned diagnostics
    sa: std.mem.Allocator, // scope arena — map is temp, freed in bulk
    ast: *const Ast,
    symbols: *const SymbolTable,
    scopes: *const ScopeTree,
    opts: Options,
) ![]Diagnostic {
    const n = symbols.count();
    if (n == 0) return &.{};
    // `diagnose_redeclare` models the JavaScript duplicate-binding early error.
    // TypeScript has declaration merging (function overloads, namespace/interface/
    // class merges), so this JS rule does not apply — skip it for TS.
    if (ast.is_ts) return &.{};

    const Cat = enum { lexical, varlike };
    var map: std.HashMapUnmanaged(RedeclKey, bool, RedeclCtx, std.hash_map.default_max_load_percentage) = .empty;
    defer map.deinit(sa);

    var diags: std.ArrayList(Diagnostic) = .empty;
    errdefer diags.deinit(allocator);

    const names = symbols.list.items(.name);
    const kinds = symbols.list.items(.binding_kind);
    const scope_ids = symbols.list.items(.scope_id);
    const decls = symbols.list.items(.decl_node);

    var i: u32 = 0;
    while (i < n) : (i += 1) {
        const scope_id = scope_ids[i];
        if (!scope_id.isValid()) continue;
        const cat: Cat = switch (kinds[i]) {
            // import bindings are lexical (duplicate imports / import-vs-let are
            // errors); catch params are lexical within their catch scope (catches
            // `catch([a, a])` duplicate destructured names).
            .let, .@"const", .class_decl, .import_binding, .catch_param => .lexical,
            // A Module's top-level function is lexical; elsewhere a function is
            // var-like (Script/function-body hoisting). The Annex B B.3.3 case
            // (`function_decl_annex_b` — a sloppy function nested in if/label) is
            // exempt from the redeclaration early error, so it is skipped entirely.
            .function_decl => if (scopes.kind(scope_id) == .module) .lexical else .varlike,
            .@"var" => .varlike,
            else => continue,
        };
        const gop = try map.getOrPut(sa, .{ .scope = scope_id.toInt(), .name = names[i] });
        if (!gop.found_existing) {
            gop.value_ptr.* = (cat == .lexical); // value = "a lexical binding seen"
            continue;
        }
        // Another relevant binding of this name already exists in this scope.
        // It is an error when either side is lexical.
        if (cat == .lexical or gop.value_ptr.*) {
            try diags.append(allocator, .{
                .message = "Identifier has already been declared",
                .span = ast.nodeSpan(decls[i]),
                .severity = .@"error",
            });
        }
        if (cat == .lexical) gop.value_ptr.* = true;
    }

    // ── Pass 2: lexical-in-block vs `var` declared within that block ──────────
    // `var` hoists to the enclosing function/script scope, so the scope-grouping
    // pass above can't see `{ let x; var x; }`. For each lexical binding in a
    // *block-like* scope, flag a same-named `var` that (a) hoists to that block's
    // enclosing var-scope and (b) is declared within the block's byte range.
    // Condition (a) excludes a `var` inside a nested function within the block
    // (it hoists to that nested function, not here) — avoiding false positives.
    {
        const VarEntry = struct { scope: u32, pos: u32 };
        var var_map: std.HashMapUnmanaged([]const u8, std.ArrayList(VarEntry), std.hash_map.StringContext, std.hash_map.default_max_load_percentage) = .empty;
        defer {
            var it = var_map.valueIterator();
            while (it.next()) |v| v.deinit(sa);
            var_map.deinit(sa);
        }
        var k: u32 = 0;
        while (k < n) : (k += 1) {
            if (kinds[k] != .@"var") continue;
            if (!scope_ids[k].isValid()) continue;
            const gop = try var_map.getOrPut(sa, names[k]);
            if (!gop.found_existing) gop.value_ptr.* = .empty;
            try gop.value_ptr.append(sa, .{ .scope = scope_ids[k].toInt(), .pos = ast.nodeSpan(decls[k]).start });
        }
        if (var_map.count() > 0) {
            const node_end = ast.node_end_toks;
            const tok_lens = ast.tokens.items(.len);
            var li: u32 = 0;
            while (li < n) : (li += 1) {
                // Block-scoped function decls are lexically declared; the lex-vs-var
                // rule has no AnnexB exemption (`{ var f; function f(){} }` is an error).
                switch (kinds[li]) {
                    .let, .@"const", .class_decl, .function_decl, .function_decl_annex_b => {},
                    else => continue,
                }
                const sid = scope_ids[li];
                if (!sid.isValid()) continue;
                switch (scopes.kind(sid)) {
                    .block, .switch_stmt, .catch_clause, .static_block => {},
                    else => continue,
                }
                // A function at function-body top is var-scoped (it merges with a
                // same-named `var` — S10.2.1), NOT lexical; only a function in a
                // NESTED block is lexically declared. So skip a function decl whose
                // block's parent is a function/arrow scope. (let/const/class always
                // conflict, so they are not skipped.)
                switch (kinds[li]) {
                    .function_decl, .function_decl_annex_b => switch (scopes.kind(scopes.parent(sid))) {
                        .function, .arrow_function => continue,
                        else => {},
                    },
                    else => {},
                }
                const entries = var_map.get(names[li]) orelse continue;
                const bnode = scopes.nodeId(sid);
                const bstart = ast.nodeSpan(bnode).start;
                const bni = bnode.toInt();
                const bend: u32 = if (bni < node_end.len) blk: {
                    const et = node_end[bni];
                    break :blk ast.tokenStart(et) + tok_lens[et];
                } else bstart;
                // Enclosing var-scope of this block.
                var vs = sid;
                while (vs.isValid()) : (vs = scopes.parent(vs)) {
                    switch (scopes.kind(vs)) {
                        .function, .arrow_function, .global, .module, .ts_namespace => break,
                        else => {},
                    }
                }
                const vs_int = vs.toInt();
                // A block function may also create an AnnexB var binding at its own
                // position; that self-binding is not a redeclaration.
                const self_pos = ast.nodeSpan(decls[li]).start;
                for (entries.items) |ve| {
                    if (ve.pos == self_pos) continue;
                    if (ve.scope == vs_int and ve.pos >= bstart and ve.pos < bend) {
                        try diags.append(allocator, .{
                            .message = "Identifier has already been declared",
                            .span = ast.nodeSpan(decls[li]),
                            .severity = .@"error",
                        });
                        break;
                    }
                }
            }
        }
    }

    // ── Pass 3: duplicate function declarations in a block ────────────────────
    // Sloppy + AnnexB allows duplicate *plain* FunctionDeclarations in a block
    // (B.3.3.4). Generators / async functions are never AnnexB-eligible, and
    // strict/module contexts forbid all duplicates → error. (function-vs-var and
    // function-vs-let are handled by passes 2 and 1 respectively.)
    {
        const main_tokens = ast.nodes.items(.main_token);
        const tok_tags = ast.tokens.items(.tag);
        var fmap: std.HashMapUnmanaged(RedeclKey, bool, RedeclCtx, std.hash_map.default_max_load_percentage) = .empty;
        defer fmap.deinit(sa);
        var fi: u32 = 0;
        while (fi < n) : (fi += 1) {
            switch (kinds[fi]) {
                .function_decl, .function_decl_annex_b => {},
                else => continue,
            }
            const sid = scope_ids[fi];
            if (!sid.isValid()) continue;
            switch (scopes.kind(sid)) {
                .block, .switch_stmt, .static_block => {},
                else => continue,
            }
            // A block whose parent is a function/arrow/method scope is the
            // function-body-top block. Function declarations there are var-scoped
            // (merge with var, S10.2.1), so duplicates including generators are OK.
            if (scopes.kind(sid) == .block) {
                const parent_sid = scopes.parent(sid);
                if (parent_sid.isValid()) switch (scopes.kind(parent_sid)) {
                    .function, .arrow_function => continue,
                    else => {},
                };
            }
            // Flavor: walk back from the name token to `function`; a generator
            // (`function*`) or async (`async function`) is never AnnexB-eligible.
            var t: i64 = main_tokens[decls[fi].toInt()];
            while (t >= 0 and tok_tags[@intCast(t)] != .kw_function) : (t -= 1) {}
            const plain = blk: {
                if (t < 0) break :blk true;
                const ft: usize = @intCast(t);
                const is_gen = ft + 1 < tok_tags.len and tok_tags[ft + 1] == .asterisk;
                const is_async = ft > 0 and tok_tags[ft - 1] == .kw_async;
                break :blk !(is_gen or is_async);
            };
            const ok = plain and !scopes.getFlags(sid).strict_mode and opts.annex_b; // AnnexB-dup-eligible
            const gop = try fmap.getOrPut(sa, .{ .scope = sid.toInt(), .name = names[fi] });
            if (!gop.found_existing) {
                gop.value_ptr.* = ok;
                continue;
            }
            // A duplicate is allowed only if this and every prior one are
            // AnnexB-dup-eligible (plain + sloppy).
            if (!(ok and gop.value_ptr.*)) {
                try diags.append(allocator, .{
                    .message = "Identifier has already been declared",
                    .span = ast.nodeSpan(decls[fi]),
                    .severity = .@"error",
                });
            }
            gop.value_ptr.* = gop.value_ptr.* and ok;
        }
    }

    // ── Pass 4: parameter vs body-block lexical ───────────────────────────────
    // A parameter (or catch parameter) conflicts with a let/const/class in the
    // function/catch *body block* (`function(a){ let a; }`, `catch(e){ let e; }`).
    // The param lives in the function/catch scope; the body lexical in its
    // immediate child block. Restricting to that child (parent is a function/
    // arrow/catch scope) means a NESTED block legally shadows the param. `var`
    // is allowed to redeclare a param, so only let/const/class are checked.
    {
        var pmap: std.HashMapUnmanaged(RedeclKey, void, RedeclCtx, std.hash_map.default_max_load_percentage) = .empty;
        defer pmap.deinit(sa);
        var pi: u32 = 0;
        while (pi < n) : (pi += 1) {
            switch (kinds[pi]) {
                .parameter, .catch_param => {},
                else => continue,
            }
            if (!scope_ids[pi].isValid()) continue;
            try pmap.put(sa, .{ .scope = scope_ids[pi].toInt(), .name = names[pi] }, {});
        }
        if (pmap.count() > 0) {
            var bi: u32 = 0;
            while (bi < n) : (bi += 1) {
                const is_fn = switch (kinds[bi]) {
                    .let, .@"const", .class_decl => false,
                    .function_decl, .function_decl_annex_b => true,
                    else => continue,
                };
                const sid = scope_ids[bi];
                if (!sid.isValid() or scopes.kind(sid) != .block) continue;
                const par = scopes.parent(sid);
                if (!par.isValid()) continue;
                // let/const/class conflict with a param in a function/arrow/catch
                // body block. A function in the catch body also conflicts with the
                // catch param, but a function at function-body top is var-scoped and
                // may share a param's name — so functions only count under catch.
                const ok = switch (scopes.kind(par)) {
                    .catch_clause => true,
                    .function, .arrow_function => !is_fn,
                    else => false,
                };
                if (!ok) continue;
                if (pmap.contains(.{ .scope = par.toInt(), .name = names[bi] })) {
                    try diags.append(allocator, .{
                        .message = "Identifier has already been declared",
                        .span = ast.nodeSpan(decls[bi]),
                        .severity = .@"error",
                    });
                }
            }
        }
    }

    // ── Pass 5: destructuring catch param vs var in catch body ───────────────
    // `catch ([a]) { var a; }` is a SyntaxError (B.3.5 exemption applies only to
    // simple-identifier catch params, not patterns). For each catch_clause scope
    // whose catch param is a pattern, flag any `var` declared within the catch
    // clause's byte span that matches a catch param bound name.
    {
        const node_tags = ast.nodes.items(.tag);
        const node_data = ast.nodes.items(.data);
        const node_end = ast.node_end_toks;
        var cpi: u32 = 0;
        while (cpi < n) : (cpi += 1) {
            if (kinds[cpi] != .catch_param) continue;
            const csid = scope_ids[cpi];
            if (!csid.isValid() or scopes.kind(csid) != .catch_clause) continue;
            const catch_node = scopes.nodeId(csid);
            if (catch_node == .none or catch_node.toInt() >= node_data.len) continue;
            // catch_clause.lhs = the catch param node
            const cp_node = node_data[catch_node.toInt()].lhs;
            if (cp_node == .none or cp_node.toInt() >= node_tags.len) continue;
            // B.3.5: simple identifier catch param is allowed to have a same-named
            // var in the catch body (sloppy mode). Pattern catch params always error.
            if (node_tags[cp_node.toInt()] == .identifier) continue;
            // Pattern catch param — check for var conflicts within the catch clause's span.
            const catch_span = ast.nodeSpan(catch_node);
            const catch_end_tok = node_end[catch_node.toInt()];
            const catch_end = if (catch_end_tok < ast.tokens.items(.start).len)
                ast.tokens.items(.start)[catch_end_tok] + ast.tokens.items(.len)[catch_end_tok]
            else
                catch_span.end;
            // Find the enclosing var-scope of this catch clause.
            const enclosing_var_scope = blk: {
                var s = scopes.parent(csid);
                while (s.isValid()) {
                    switch (scopes.kind(s)) {
                        .global, .module, .function, .static_block, .class_field_initializer, .arrow_function, .ts_namespace => break :blk s,
                        else => s = scopes.parent(s),
                    }
                }
                break :blk s;
            };
            if (!enclosing_var_scope.isValid()) continue;
            var vj: u32 = 0;
            while (vj < n) : (vj += 1) {
                if (kinds[vj] != .@"var") continue;
                if (scope_ids[vj] != enclosing_var_scope) continue;
                const var_pos = ast.nodeSpan(decls[vj]).start;
                if (var_pos < catch_span.start or var_pos > catch_end) continue;
                // Check if this var name matches any catch_param in this scope.
                var pk: u32 = 0;
                while (pk < n) : (pk += 1) {
                    if (kinds[pk] != .catch_param) continue;
                    if (scope_ids[pk] != csid) continue;
                    if (!std.mem.eql(u8, names[pk], names[vj])) continue;
                    try diags.append(allocator, .{
                        .message = "Identifier has already been declared",
                        .span = ast.nodeSpan(decls[vj]),
                        .severity = .@"error",
                    });
                    break;
                }
            }
        }
    }

    return diags.toOwnedSlice(allocator);
}
