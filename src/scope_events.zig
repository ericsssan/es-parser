//! Semantic event stream produced by the parser.
//!
//! Rather than walking the full AST in semantic analysis (36k+ nodes on acorn.js,
//! ~30% of which have no scope/binding/reference significance), the parser emits
//! a linear stream of events as it parses.  Semantic analysis then performs a
//! single linear pass over this stream — no per-node tag dispatch, no recursion,
//! no visiting of literal nodes.
//!
//! Event packing: 8 bytes each.  Fits 8 per cache line.
//!   kind:   u8   (EventKind — 35 variants)
//!   aux:    u8   (BindingKind for declare, ReferenceKind for reference,
//!                 ScopeKind for open, unused for close)
//!   _pad:   u16
//!   node:   u32  (NodeIndex — for declarations: name token's owning node;
//!                 for references: identifier node; for scopes: the node
//!                 that owns the scope, e.g. block_stmt or fn_decl)
//!
//! The consumer resolves names lazily via the node's main_token.
const std = @import("std");

pub const EventKind = enum(u8) {
    scope_open,   // aux = ScopeKind
    scope_close,  // aux unused
    declare,      // aux = BindingKind; _pad = 1 for `import type * as x`
    reference,    // aux = ReferenceKind; _pad = ref_pad bits
    /// A JSX element or fragment that calls the classic-runtime factory.
    /// aux: 0 = `Ast.jsx_factory_name`, 1 = `Ast.jsx_fragment_name`.
    /// node: not a node. Bit `n` is set when the function `n` scopes above the
    /// site's scope has the site in its parameter list.
    jsx_factory,
    /// A statement that terminates the current control-flow path:
    /// return, throw, break, continue.  Used by the event-driven CFG
    /// approximation to compute `node_reachable` for rules like
    /// `no-unreachable`.  aux byte: 0=return, 1=throw, 2=break, 3=continue.
    terminator,
    /// `if` statement entry — the next two `branch_close` events belong
    /// to this if.  aux: 0 = has-alternate, 1 = no-alternate.
    /// node: the if_stmt node.
    branch_open,
    /// End of the consequent branch of a `branch_open`.  After this event
    /// the resolver reverts to the pre-branch alive state to process the
    /// alternate branch (if any).
    branch_else,
    /// End of a branch_open (closes the if entirely).  The alive state
    /// after this event is the OR of the two branches' alive states.
    branch_close,
    /// Loop boundary events.  aux byte: 0=while, 1=do_while, 2=for,
    /// 3=for_in, 4=for_of.  node: the loop statement node.
    loop_open,
    /// End of loop test expression (before body).  For for-stmt this fires
    /// after the test expression; for do-while it fires before the test.
    /// aux/node: same as the paired loop_open.
    loop_test_end,
    /// End of loop body (before back-edge).  aux/node: same as loop_open.
    loop_body_end,
    loop_close,
    /// Try statement events.  aux: 0=no-finalizer, 1=has-finalizer.  node: try_stmt.
    try_open,
    /// End of try body (entering catch, or finally if no catch).
    try_body_end,
    /// Start of catch block.  node: catch_clause.
    try_catch_start,
    /// End of catch block.  node: catch_clause.
    try_catch_end,
    /// Start of finally block.  node: try_stmt (finalizer block).
    try_finally_start,
    try_close,
    /// Switch statement events.  node: switch_stmt.  aux: 0=no-default, 1=has-default.
    switch_open,
    /// Start of a case (or default).  aux: 0=case, 1=default.  node: switch_case.
    switch_case_start,
    /// End of a case body.  node: switch_case.
    switch_case_end,
    switch_close,
    /// Logical expression events (short-circuiting: &&, ||, ??).
    /// aux: 0=logical_and, 1=logical_or, 2=nullish_coalesce.  node: logical expr.
    logical_open,
    /// Boundary between left and right operand of a logical expression.
    logical_right,
    logical_close,
    /// Conditional (ternary ?:) expression events.  node: conditional_expr.
    cond_open,
    /// Fork at condition.exit (fires before consequent is parsed).
    /// node: the condition expression.  Transitions to the true-fork path.
    /// Separating fork from cond_alt ensures outer-fork events precede
    /// any nested-ternary events in the resolver stream, matching DFS order.
    cond_fork,
    /// End of consequent, start of alternate.  node: the consequent expression.
    cond_alt,
    cond_close,
    /// A labeled statement begins.  node: labeled_stmt.  aux: 0=non-loop, 1=loop.
    label_open,
    label_close,
    /// A potentially-throwing expression (call / member access / new / yield)
    /// evaluated directly in a `try` block body. Makes the `catch` clause
    /// reachable from the try entry. node: the expression node. aux unused.
    throwable,
    /// `if (cond) consequent [else alternate]` — CodePath-specific events.
    /// node: if_stmt or if_else_stmt.  aux: 0=no-alternate, 1=has-alternate.
    if_open,
    if_alt,
    if_close,
    /// Cancelled event — no-op in all resolvers.  Used to neutralise
    /// reference events of names that turned out to be arrow function
    /// parameters, and declare events of what turned out not to be parameters.
    nop,
};

/// `aux` of the `nop` that marks where the body of the function whose scope is
/// open begins. A cancelled event keeps a binding or reference kind in `aux`,
/// which is never this.
pub const body_start_aux: u8 = 0xff;

/// `_pad` bits of a `scope_open` event.
pub const scope_pad = struct {
    pub const strict: u16 = 1;
    /// The scope of a conditional type that declares `infer` types.
    pub const infer_scope: u16 = 2;
};

/// `_pad` values of a `declare` event.
pub const declare_pad = struct {
    /// `import type * as x`, which is declared as a value import.
    pub const erased_import: u16 = 1;
    /// `infer R`, which belongs to the enclosing conditional type.
    pub const infer: u16 = 2;
    /// A type parameter of a member signature. It is declared in the scope
    /// around the signature, so a reference already resolved further out does
    /// not move to it.
    pub const signature: u16 = 3;
};

/// `_pad` bits of a `reference` event that change which namespace it resolves
/// in. Without them a `type_read` names a type and every other kind a value.
pub const ref_pad = struct {
    /// The name in a `typeof x` type query, which is a value.
    pub const value_space: u16 = 1;
    /// A name that may be either, as in `export { x }`. On a `type_read` the
    /// type is preferred and the value is the fallback.
    pub const either_space: u16 = 2;
};

pub const Event = packed struct(u64) {
    kind: EventKind,
    aux: u8,
    _pad: u16 = 0,
    node: u32,
};

/// Growable, unmanaged event buffer.  Caller provides the allocator.
pub const EventStream = struct {
    events: std.ArrayList(Event) = .empty,

    pub fn deinit(self: *EventStream, alloc: std.mem.Allocator) void {
        self.events.deinit(alloc);
    }

    pub inline fn push(self: *EventStream, alloc: std.mem.Allocator, ev: Event) !void {
        // Fast path: pre-ensured capacity — avoid loading the allocator vtable.
        if (self.events.items.len < self.events.capacity) {
            self.events.appendAssumeCapacity(ev);
        } else {
            try self.events.append(alloc, ev);
        }
    }

    pub fn ensureCapacity(self: *EventStream, alloc: std.mem.Allocator, n: usize) !void {
        try self.events.ensureTotalCapacity(alloc, n);
    }

    pub inline fn items(self: *const EventStream) []const Event {
        return self.events.items;
    }

    pub inline fn len(self: *const EventStream) usize {
        return self.events.items.len;
    }
};
