const std = @import("std");

/// Calling convention for the small hot helpers (`advance`, `peek`,
/// `addNode`, `emit*`, …): forced inline in optimized builds, a normal call in
/// Debug. Debug gives every inlined copy its own stack slots, which made the
/// recursive-descent frames tens of KiB and overflowed an 8 MiB stack before
/// the nesting cap (#103).
pub const hot_inline: std.builtin.CallingConvention = if (@import("builtin").mode == .debug) .auto else .@"inline";
const ast = @import("ast.zig");
const meta_compat = @import("meta_compat.zig");
const Ast = ast.Ast;
const Node = ast.Node;
const NodeIndex = ast.NodeIndex;
const ExtraIndex = ast.ExtraIndex;
const SubRange = ast.SubRange;
const TokenIndex = ast.TokenIndex;
const Token = @import("token.zig");
const TokenTag = Token.Tag;
const Span = @import("span.zig").Span;
const Diagnostic = @import("diagnostic.zig").Diagnostic;

const TokenList = Ast.TokenList;
const scalar_lexer = @import("scalar_lexer.zig");
const LexHelpers = @import("lexer_helpers.zig");

const scope_events_mod = @import("scope_events.zig");
const ScopeEventStream = scope_events_mod.EventStream;
const ScopeEvent = scope_events_mod.Event;
// Scope/binding kinds used for the event stream — mirror the semantic tables.
const ScopeKindU8 = @import("scope.zig").ScopeKind;
const BindingKindU8 = @import("symbol.zig").BindingKind;
const ReferenceKindU8 = @import("reference.zig").ReferenceKind;

/// Always-reserved words (cannot appear as IdentifierReference even via escape).
pub fn isAlwaysReservedStr(text: []const u8) bool {
    const list = [_][]const u8{
        "null", "true", "false", "if", "else", "for", "while", "do",
        "function", "return", "break", "continue", "switch", "case",
        "default", "try", "catch", "finally", "throw", "new", "delete",
        "typeof", "void", "instanceof", "in", "var", "const", "class",
        "extends", "super", "this", "import", "export", "debugger", "with",
        "enum",
    };
    inline for (list) |kw| {
        if (std.mem.eql(u8, text, kw)) return true;
    }
    return false;
}

/// Resolve \uXXXX and \u{XXXX} escapes in identifier text.
/// Returns the resolved string as a slice of `buf`, or null if invalid.
pub fn resolveUnicodeEscapesParser(text: []const u8, buf: *[256]u8) ?[]const u8 {
    const len = decodeIdentifierEscapes(text, buf, false) orelse return null;
    return buf[0..len];
}

fn decodeIdentifierEscapes(text: []const u8, out: []u8, truncate: bool) ?usize {
    const end = std.math.cast(u32, text.len) orelse return null;
    var i: u32 = 0;
    var written: usize = 0;
    while (i < end) {
        if (truncate and written == out.len) break;
        if (text[i] != '\\') {
            if (written == out.len) return null;
            out[written] = text[i];
            written += 1;
            i += 1;
            continue;
        }
        if (end - i < 2 or text[i + 1] != 'u') return null;
        const escape = scalar_lexer.parseUnicodeEscape(text, i, end);
        if (!escape.ok) return null;
        i = escape.end;
        var utf8: [4]u8 = undefined;
        const len = std.unicode.utf8Encode(@intCast(escape.cp), &utf8) catch return null;
        if (len > out.len - written) {
            if (truncate) continue;
            return null;
        }
        @memcpy(out[written..][0..len], utf8[0..len]);
        written += len;
    }
    return written;
}

/// Decode an identifier spelled with escapes into memory from `allocator`.
/// Returns null if an escape is invalid.
pub fn decodeName(allocator: std.mem.Allocator, text: []const u8) !?[]const u8 {
    // A decoded name is never longer than its spelling.
    const out = try allocator.alloc(u8, text.len);
    const len = decodeIdentifierEscapes(text, out, false) orelse return null;
    return out[0..len];
}

/// Write the StringValue of a string literal body (quotes removed) into `out`,
/// which must be at least as long as `body` to hold any result. Unpaired
/// surrogates stay distinct (WTF-8). Returns null if `out` is too small or an
/// escape is malformed.
fn decodeStringValue(body: []const u8, out: []u8) ?[]const u8 {
    var i: usize = 0;
    var written: usize = 0;
    var high: ?u21 = null;
    while (i < body.len) {
        var cp: u21 = undefined;
        var raw = true; // `cp` is one source byte, copied through unchanged
        if (body[i] != '\\') {
            cp = body[i];
            i += 1;
        } else {
            i += 1;
            if (i >= body.len) return null;
            const esc = body[i];
            i += 1;
            raw = false;
            switch (esc) {
                'n' => cp = '\n',
                't' => cp = '\t',
                'r' => cp = '\r',
                'b' => cp = 0x08,
                'f' => cp = 0x0C,
                'v' => cp = 0x0B,
                'x' => {
                    if (body.len - i < 2) return null;
                    cp = std.fmt.parseInt(u8, body[i..][0..2], 16) catch return null;
                    i += 2;
                },
                'u' => {
                    const start = i - 2;
                    const escape = scalar_lexer.parseUnicodeEscape(body, @intCast(start), @intCast(body.len));
                    if (escape.ok) {
                        cp = @intCast(escape.cp);
                        i = escape.end;
                    } else {
                        // A surrogate half, which is only valid in strings.
                        if (body.len - i < 4) return null;
                        cp = std.fmt.parseInt(u16, body[i..][0..4], 16) catch return null;
                        i += 4;
                    }
                },
                '0'...'7' => {
                    cp = esc - '0';
                    const max_digits: usize = if (esc <= '3') 2 else 1;
                    var n: usize = 0;
                    while (n < max_digits and i < body.len and body[i] >= '0' and body[i] <= '7') : (n += 1) {
                        cp = cp * 8 + (body[i] - '0');
                        i += 1;
                    }
                },
                // Line continuations add nothing to the value.
                '\n' => continue,
                '\r' => {
                    if (i < body.len and body[i] == '\n') i += 1;
                    continue;
                },
                0xE2 => {
                    if (body.len - i >= 2 and body[i] == 0x80 and (body[i + 1] == 0xA8 or body[i + 1] == 0xA9)) {
                        i += 2;
                        continue;
                    }
                    cp = esc;
                    raw = true;
                },
                else => {
                    cp = esc;
                    raw = true;
                },
            }
        }
        // Join a surrogate pair written as two escapes.
        if (high) |h| {
            if (!raw and cp >= 0xDC00 and cp <= 0xDFFF) {
                written -= 3;
                cp = 0x10000 + ((h - 0xD800) << 10) + (cp - 0xDC00);
            }
        }
        high = if (!raw and cp >= 0xD800 and cp <= 0xDBFF) cp else null;
        if (raw) {
            if (written == out.len) return null;
            out[written] = @intCast(cp);
            written += 1;
        } else {
            var utf8: [4]u8 = undefined;
            const len = std.unicode.wtf8Encode(cp, &utf8) catch return null;
            if (len > out.len - written) return null;
            @memcpy(out[written..][0..len], utf8[0..len]);
            written += len;
        }
    }
    return out[0..written];
}

test "string values decode escapes" {
    var buf: [64]u8 = undefined;
    try std.testing.expectEqualStrings("a\u{e9}b\u{1F600}", decodeStringValue("\\x61\\xe9\\\nb\\uD83D\\uDE00", &buf).?);
    try std.testing.expectEqualStrings("S\x000", decodeStringValue("\\123\\0\\60", &buf).?);
    try std.testing.expect(!std.mem.eql(u8, decodeStringValue("\\uD800", &buf).?, ""));
}

test "identifier decoding validates Unicode scalars" {
    var buf: [256]u8 = undefined;
    const valid = resolveUnicodeEscapesParser("\\u{000061}\\u{10FFFF}", &buf) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings("a\u{10FFFF}", valid);
    try std.testing.expect(resolveUnicodeEscapesParser("\\u{110000}", &buf) == null);
    try std.testing.expect(resolveUnicodeEscapesParser("\\uD800", &buf) == null);
}

pub const Error = error{ParseError} || std.mem.Allocator.Error;

// ── Syntactic statement-validation helpers ──────────────────────────────────
//
// Module-level helpers that walk the already-built AST (nodes/extra_data are
// stable) to support scope-free syntactic early errors. Binding redeclaration
// checks live in the semantic analyzer (event_resolver.checkRedeclarations),
// not here.

/// Collect the simple identifier name from a binding pattern node.
/// Appends to buf/count; stops when buf is full.
fn collectBindingName(
    p: *const Parser,
    binding: NodeIndex,
    buf: [][]const u8,
    count: *usize,
) void {
    if (binding == .none or count.* >= buf.len) return;
    const bi = binding.toInt();
    if (bi >= p.nodes.len) return;
    const tag = p.node_tags_ptr[bi];
    const data = p.node_data_ptr[bi];
    switch (tag) {
        .identifier => {
            const tok = p.node_main_token_ptr[bi];
            const s = p.tok_starts_ptr[tok];
            const l = p.tok_lens_ptr[tok];
            if (s + l <= p.source.len) {
                buf[count.*] = p.source[s .. s + l];
                count.* += 1;
            }
        },
        .array_pattern => {
            // lhs/rhs are SubRange start/end direct indices into extra_data
            const s = data.lhs.toInt();
            const e = data.rhs.toInt();
            if (s <= e and e <= p.extra_data.items.len) {
                for (p.extra_data.items[s..e]) |raw| {
                    if (count.* >= buf.len) return;
                    const child: NodeIndex = @enumFromInt(raw);
                    if (child == .none) continue;
                    collectBindingName(p, child, buf, count);
                }
            }
        },
        .object_pattern => {
            const s = data.lhs.toInt();
            const e = data.rhs.toInt();
            if (s <= e and e <= p.extra_data.items.len) {
                for (p.extra_data.items[s..e]) |raw| {
                    if (count.* >= buf.len) return;
                    const prop: NodeIndex = @enumFromInt(raw);
                    if (prop == .none) continue;
                    const pi = prop.toInt();
                    if (pi >= p.nodes.len) continue;
                    const ptag = p.node_tags_ptr[pi];
                    const pdata = p.node_data_ptr[pi];
                    switch (ptag) {
                        .shorthand_property => collectBindingName(p, pdata.lhs, buf, count),
                        .property, .computed_property => collectBindingName(p, pdata.rhs, buf, count),
                        .rest_element => collectBindingName(p, pdata.lhs, buf, count),
                        else => {},
                    }
                }
            }
        },
        .assignment_pattern => {
            collectBindingName(p, data.lhs, buf, count);
        },
        .rest_element => {
            collectBindingName(p, data.lhs, buf, count);
        },
        else => {},
    }
}

/// True for a token that can only come after a class member's name, so that
/// a modifier keyword before it is the name itself: `async?: T`, `static!: T`,
/// `accessor: T`, `readonly<T>() {}`.
fn isAfterMemberName(tag: TokenTag) bool {
    return switch (tag) {
        .colon, .question, .bang, .less_than => true,
        else => false,
    };
}

/// Returns true if `node` is a LabelledStatement whose innermost LabelledItem
/// is a FunctionDeclaration (possibly through nested labels). Per spec 14.13.1,
/// IsLabelledFunction is true for doubly-nested labels leading to a fn decl.
fn isLabelledFunction(p: *const Parser, node: NodeIndex) bool {
    if (node == .none) return false;
    const idx = node.toInt();
    if (idx >= p.nodes.len) return false;
    if (p.node_tags_ptr[idx] != .labeled_stmt) return false;
    const inner = p.node_data_ptr[idx].lhs;
    if (inner == .none) return false;
    const inner_tag = p.node_tags_ptr[inner.toInt()];
    if (inner_tag == .fn_decl or inner_tag == .async_fn_decl) return true;
    return isLabelledFunction(p, inner);
}


/// Recursive descent parser for JavaScript/ES2024.
///
/// Follows the Zig compiler's pattern: MultiArrayList-backed nodes,
/// extra_data for overflow children, scratch space for building lists.
/// All ArrayLists are unmanaged (Zig 0.16 convention) — the allocator
/// is passed explicitly to each mutating call.
const Language = @import("token.zig").Language;

pub const Parser = struct {
    const LabelEntry = struct { name: []const u8, fn_depth: u16, is_loop: bool = false };

    const TokenSplit = struct {
        idx: u32,
        tag: TokenTag,
        start: u32,
        len: u32,
        newline: bool,
    };

    source: []const u8,
    tokens: TokenList.Slice,
    /// Cached pointer to the tag array — avoids MultiArrayList.items(.tag)
    /// overhead on the hot peek() path.  Mutable: TS parser rewrites `>>`
    /// into `>` when closing generic type arguments.
    tags_ptr: [*]TokenTag,
    /// Cached pointer to has_newline_before — used by isOnNewLine (called once
    /// per parseExpressionPrec iteration).
    newlines_ptr: [*]bool,
    /// Cached pointer to has_unicode_escape — lets isStrictReservedWord skip
    /// the O(n) indexOfScalar backslash scan for plain identifiers.
    has_escape_ptr: [*]const bool,
    /// Cached pointer to token byte starts (mutable for TS `>>` splitting).
    tok_starts_ptr: [*]u32,
    /// Cached pointer to token byte lengths.
    tok_lens_ptr: [*]u32,
    tok_i: usize,
    /// Visible token count for the parser. Equals `tokens.len` (the lexer has
    /// finalized the token array before parsing begins).
    parsed_len: usize,
    nodes: Ast.NodeList,
    /// Cached pointers into the nodes SoA — refreshed whenever nodes grows.
    /// `MultiArrayList.items(.tag)` reconstructs the slice (loops over field
    /// sizes + pointer arithmetic) on every call; caching saves that work on
    /// every nodeTag/nodeData read.
    node_tags_ptr: [*]Node.Tag,
    node_data_ptr: [*]Node.Data,
    node_main_token_ptr: [*]TokenIndex,
    extra_data: std.ArrayList(u32),
    scratch: std.ArrayList(u32),
    /// List of exported names — used to detect duplicate ExportedBindings
    /// per spec early errors. Tracks bare names like "foo" or "default".
    exported_names: std.StringHashMapUnmanaged(void) = .empty,
    /// Decoded names spelled with escapes. The label, private-name and export
    /// lists borrow from it; all other names borrow from the source.
    name_arena: std.heap.ArenaAllocator.State = .init,
    /// Flat stack of declared private names across all open classes.
    /// AllPrivateNamesValid: every #x reference must resolve to a #x decl
    /// in the lexically-enclosing class chain.
    private_decls: std.ArrayList([]const u8) = .empty,
    /// Flat stack of pending #x references (token of the `#` punctuator).
    private_refs: std.ArrayList(TokenIndex) = .empty,
    /// Depth of currently-open class bodies. When we close the outermost
    /// (depth goes from 1 to 0) any unresolved private refs are SyntaxErrors.
    class_body_depth: u32 = 0,
    /// Set true by parseExpressionPrec when entering at relational precedence
    /// or lower, so parsePrimary's `.hash` branch knows we're in a position
    /// where `#x` could form `#x in expr`.
    private_in_lhs_allowed: bool = false,
    /// Set true while parsing the body of an IfStatement or LabelledStatement
    /// (NOT a Block). Annex B B.3.2.1 makes function-decls in these positions
    /// eligible for the "skip when conflict" extension — the dup-check uses
    /// this to choose `function_decl_annex_b` vs `function_decl`.
    in_annexb_fn_position: bool = false,
    /// Local names referenced by named exports without `from` — must resolve
    /// to a declared module-level binding by end of parsing.
    pending_export_local_toks: std.ArrayList(TokenIndex) = .empty,
    diagnostics: std.ArrayList(Diagnostic),
    /// Semantic events emitted during parse.  Enabled when `emit_scope_events`
    /// is true — zero-cost otherwise (all `emitScope*` helpers become dead code
    /// that LLVM eliminates).
    scope_events: ScopeEventStream = .{},
    emit_scope_events: bool = false,
    /// Hoisted write cursor into scope_events.events.items — avoids struct
    /// indirections on the hot emitReference / emitScope* paths.
    /// Initialized from scope_events.events.items.ptr after pre-allocation;
    /// synced back to scope_events.events.items.len at end of parse.
    ev_ptr: [*]ScopeEvent = undefined,
    /// Hoisted write cursor length. Declared as usize (not u32) so Zig places
    /// this in the 8-byte alignment group adjacent to ev_ptr, keeping both on
    /// the same cache line. The actual event count always fits in u32.
    ev_len: usize = 0,
    /// Indices of object_literal nodes created during parsing (JS mode only).
    /// The post-parse duplicate-__proto__ scan iterates this list instead of
    /// scanning ALL nodes — reduces an O(total_nodes) pass to O(object_literals).
    proto_check_nodes: std.ArrayList(u32) = .empty,
    /// Array and object literals whose last element is a spread followed by a
    /// comma: valid as a literal, an error as a pattern. Ascending node indices.
    comma_after_spread: std.ArrayList(u32) = .empty,
    /// Reusable scratch for checkUniqueParams — avoids a malloc/free per function.
    param_names_scratch: std.ArrayList([]const u8) = .empty,

    /// Direct-indexed cache of node-id → event-index for the most recent
    /// reference event for that node. Indexed by NodeIndex value; 0 is the
    /// sentinel (values stored as event_idx+1). Eliminates O(N) backward
    /// scans in cancelReferenceForNode and upgradeReferenceKindUnbounded.
    /// Sized to estimated_node_count at parse start;
    /// auto-grows alongside nodes. Direct array beats AutoHashMap because
    /// emitReference fires per-reference (~1.8M times on typescript.js) and
    /// each put incurred wyhash + bucket probe + amortized grow.
    ref_event_idx: []u32 = &.{},
    /// Per-node end token: last consumed token index at addNode time.
    /// Parallel to nodes; pre-allocated to estimated_node_count in parseInternal.
    node_end_toks: []u32 = &.{},
    /// Event bookkeeping for the parameter list being parsed (`beginParamList`).
    param_list: ParamList = .{},
    /// Declaration segments that `finishParamList` has to move, for all open
    /// parameter lists; each list owns the entries from its `segments_base`.
    param_segments: std.ArrayList(ParamSegment) = .empty,
    /// Scratch for the events `finishParamList` moves.
    param_event_scratch: std.ArrayList(ScopeEvent) = .empty,
    /// Current declarator's binding name — set by parseDeclaratorConst
    /// around its init expression parse.  Used by parseFunctionExpression
    /// (and parseClassExpression) to emit `.fn_expr_name` instead of
    /// `.function_decl` when the NFE name matches the outer var name —
    /// matches ESLint's fn_expr_exceptions rule (affects no-shadow).
    decl_name_text: []const u8 = &.{},
    /// Non-structural (child, parent) parent links recorded for `Ast.parent_fixups`.
    /// The parser does NOT build the parent array (semantic does, via
    /// `buildParentsOnly`); it only records the few links that aren't derivable
    /// from the final tree (type annotations on destructured params/bindings).
    parent_fixups: std.ArrayList(u32) = .empty,
    gpa: std.mem.Allocator,
    max_nodes: usize,

    /// Consumed angle bytes, recorded without moving later tokens. The saved
    /// fields let speculation undo each split and let the final AST materialize
    /// each committed byte as its own token.
    token_splits: std.ArrayList(TokenSplit) = .empty,
    /// One past the highest rewritten token index. Speculation restores it.
    tok_mut_end: u32 = 0,

    // Failure memos for TS speculative parses that start at a `<`. A key is
    // `(byte offset of the '<') << 32 | speculationContext()`. A parse that
    // starts at a given `<` over unrewritten tokens (`tok_mut_end` at or
    // before it) in the same context gets the same result, so a recorded
    // failure lets a later attempt from that `<` skip the work. Without them
    // `a < a < … b` re-parses up to the nesting cap at every `<`, and nested
    // `<A>(a = <A>(…))` re-parses every level twice (exponential).
    //
    // Only failures inside an enclosing speculation that started at another
    // `<` are recorded (`spec_depth`, `spec_start_tok`); that is where the
    // repeated work comes from. An attempt the parser simply makes twice at
    // the same `<` runs both times, as it did before the memos.
    //
    // The value is the nesting budget (`max_recursion_depth - recursion_depth`)
    // the failed attempt started with if it ran into the nesting cap, or
    // `spec_budget_any` if it did not. A cap-limited failure is reused only
    // at a similar budget (`failedWithBudget`), so a `<` that failed only
    // because an enclosing attempt reached it near the cap is parsed again
    // when the parser gets to it with room to spare.

    /// Type-argument lists (`parseTypeArguments`) that failed.
    ts_failed_type_args: std.AutoHashMapUnmanaged(u64, u16) = .empty,
    /// Type-argument lists that failed without parsing an `infer` type. Only
    /// the `infer` branch of the type parser reads `in_conditional_extends`
    /// and `infer_allowed`, so these are keyed without those two flags
    /// (`spec_infer_flags`): a failure inside a conditional type's `extends`
    /// clause then also covers the same `<` in expression position.
    ts_failed_type_args_no_infer: std.AutoHashMapUnmanaged(u64, u16) = .empty,
    /// Generic-arrow heads (`<T>(params) =>` in `parseTsTypeAssertion`) that
    /// failed.
    ts_failed_generic_arrows: std.AutoHashMapUnmanaged(u64, u16) = .empty,
    /// Readings as an arrow function that `tryArrow` gave up, keyed by the
    /// token they started at. Without this, nested `c ? (a) : b => …` would
    /// re-run each inner attempt for every outer one.
    ts_failed_arrows: std.AutoHashMapUnmanaged(u64, u16) = .empty,
    /// `infer X extends U` constraints (in `parsePrimaryType`) that were
    /// rejected: `U` failed to parse, or a `?` after it made the `extends` a
    /// conditional type's. Keyed by the `extends` token, with the same values
    /// as the memos above. The parser re-reads a rejected constraint as the
    /// conditional type's `extends` clause, so without this memo nested
    /// `infer b extends infer b extends …` parses every level twice or more.
    /// Every rejection is recorded, nested in a `<` speculation or not.
    ts_failed_infer_constraints: std.AutoHashMapUnmanaged(u64, u16) = .empty,
    /// Conditional types (`T extends U ? …` in `parseType`) whose `extends`
    /// clause was rejected: `U` failed to parse or no `?` followed. Keyed by
    /// the `extends` token like `ts_failed_infer_constraints`. In
    /// `{a: infer b extends {a: infer b extends …` each level's `extends` is
    /// tried as a constraint, then as a conditional type, and the type
    /// literal's error recovery then parses the rest of the input again.
    ts_failed_conditional_extends: std.AutoHashMapUnmanaged(u64, u16) = .empty,
    /// Set while parsing the type after `extends` in an `infer X extends U`
    /// constraint or a conditional type. Both attempts are thrown away when
    /// they fail, and the parser then reads the same tokens another way. A
    /// type literal whose member list hits a token that cannot start a member
    /// fails at once instead of recovering, which would read every following
    /// token as more members up to a `}` or the end of the input. In
    /// `{a: infer b extends {a: infer b extends …` that read reaches the end
    /// of the input from every level, which is quadratic. The members after
    /// a mapped type's `[K in T]: V` stop the same way. Turned off again
    /// where a type contains an expression (`parseExpressionInType`), which
    /// has speculations of its own that carry on after a failed type.
    ts_type_literal_bail: bool = false,
    /// Memo key (`speculationKey`) of the `<` whose type-argument attempt in
    /// `parseExpressionPrec`'s operator loop last failed, cleared each time
    /// `parseExpressionPrec` starts an operand; `allow_arrow` is masked out
    /// (`spec_allow_arrow_flag`). An enclosing operator loop that reaches the
    /// same `<` before any other operand was parsed is retrying it one level
    /// shallower. With the same tokens and context only the nesting budget
    /// differs, so a failure that did not depend on it is reused. (A
    /// list that runs into the nesting cap one level down and parses one
    /// level up must not silently turn `a < f<B<…>>(y)` into
    /// `(a < f)<B<…>>(y)`; see `ts_type_args_retry_capped`.)
    ts_type_args_retry_key: ?u64 = null,
    /// The failure under `ts_type_args_retry_key` depended on the nesting
    /// budget: it ran into the cap or reused a failure that had
    /// (`depth_cap_hits` moved). The enclosing loop then tries the `<`
    /// again rather than reuse it, since one more level may be enough. If
    /// that succeeds, the parse depends on where the cap falls, so it also
    /// reports `maximum nesting depth exceeded` rather than parse
    /// `a < f<[[…]]>(y)` as comparisons at one length and as a call at the
    /// next.
    ts_type_args_retry_capped: bool = false,
    /// Exact re-runs left for `reuseFailure` outside any speculation.
    ts_exact_reruns_left: u16 = 64,
    /// Running `<`/`>` count per token and its suffix minimum, for
    /// `angleListCanClose`; empty until first used.
    angle_balance: []i32 = &.{},
    /// Number of `<` speculations (`tryParseTsTypeArguments`, the generic-arrow
    /// attempt in `parseTsTypeAssertion`) in progress, and the token index of
    /// the innermost one's `<`.
    spec_depth: u32 = 0,
    spec_start_tok: usize = std.math.maxInt(usize),
    /// Count of `infer` types parsed so far (see `ts_failed_type_args_no_infer`).
    ts_infer_types_parsed: u32 = 0,
    /// Count of times `enterRecursion` refused at the nesting cap, so a failed
    /// speculation can tell whether the cap took part in the failure.
    depth_cap_hits: u32 = 0,

    /// Current recursive-descent nesting depth, bumped at each statement /
    /// expression / type / JSX recursion chokepoint via `enterRecursion`.
    /// Guards against native stack overflow on pathologically nested input.
    recursion_depth: u16 = 0,
    /// Frame address at parse entry. Debug builds only: `enterRecursion`
    /// also refuses once the parse has used `debug_stack_budget` bytes of
    /// stack (#103), since some Debug frames are too large for 400 levels
    /// to fit an 8 MiB thread.
    stack_base: usize = 0,

    // Context flags
    in_function: bool,
    in_async: bool,
    in_generator: bool,
    in_class: bool,
    /// True inside a class static initialization block. `await` is reserved
    /// even though no enclosing function is async.
    in_static_block: bool,
    /// True if `new.target` is allowed at the current position. Set on entry
    /// to non-arrow function, method, class field initializer, or static block.
    /// Arrow functions inherit this from the enclosing context.
    new_target_allowed: bool,
    in_loop: bool,
    in_switch: bool,
    allow_in: bool,
    /// False when parsing at a precedence higher than assignment (binary RHS, unary operand).
    /// Arrow functions are only valid as AssignmentExpressions, not as binary operands.
    allow_arrow: bool,
    is_module: bool,
    /// parserOptions.ecmaFeatures.globalReturn — wraps top-level in a
    /// function-like scope (Node-CJS / RequireJS shape). In script mode,
    /// causes parseProgram to emit a synthetic outer global scope above the
    /// program-level scope so top-level vars live inside the inner one.
    global_return: bool = false,
    /// AnnexB web-compat extensions enabled. Default true (matches V8/JSC/SM).
    annex_b: bool = true,
    in_export_default: bool,
    in_strict: bool,
    in_block: bool,
    in_class_field: bool,
    in_constructor: bool,
    /// Set when the lexically-enclosing class has an `extends` clause.
    /// Required for `super(...)` calls in the constructor.
    class_has_heritage: bool = false,
    /// Set while parsing the binding pattern of a `let`/`const` declaration.
    /// `let` as a binding name is forbidden anywhere in the pattern.
    in_lexical_decl: bool = false,
    /// Set while parsing FormalParameters. `yield`/`await` expressions inside
    /// initializers are forbidden when the function is a generator/async.
    in_fn_params: bool = false,
    in_method: bool,
    in_conditional_extends: bool,
    /// True when `infer T` is syntactically valid — set when entering a
    /// conditional-type extends clause, NOT reset inside nested parens or
    /// mapped-type constraints (unlike in_conditional_extends which IS reset
    /// for disambiguation purposes).
    infer_allowed: bool,
    /// True when parsing a function/method return type annotation.
    /// Type predicates (`x is T`, `this is T`) are only valid in return type
    /// position; when false, we emit TS1228.
    in_return_type: bool,
    /// True when parsing the consequent of a `cond ? consequent : alt` ternary.
    /// Used to disable speculative typed-arrow parsing of `(params): Type => body`
    /// — in this position the `:` belongs to the conditional, not a return type.
    in_conditional_consequent: bool = false,
    language: Language,
    /// Cached `language.isTs()` and `language.isJsx()` results. Parser
    /// methods test these on hot paths millions of times across a large
    /// file; reading a precomputed bool beats re-evaluating
    /// `language == .ts or language == .tsx` per call.
    is_ts: bool,
    is_jsx: bool,
    /// Set when a JSX text/gap node is built in TSX, so the post-parse pass
    /// (`rewriteTsxJsxTextTokens`) only runs when there is something to rewrite (#70).
    has_jsx_text: bool = false,
    /// True when parsing inside the body of a `with` statement.
    /// TypeScript does not emit TS1108 for `return` inside a `with` body at top level.
    in_with: bool = false,
    /// True when parsing inside a `declare` ambient context (e.g. `declare namespace N { ... }`).
    /// In ambient contexts, `const` declarations without initializers are valid.
    in_ts_ambient: bool = false,
    /// True when parsing inside an abstract class body.
    in_abstract_class: bool = false,
    /// Await context of the class's decorators, before entering method parameters.
    class_decorator_await_reserved: bool = false,
    /// True when using legacy TypeScript experimental decorators (TS1.x decorator semantics).
    /// Affects which class member decorator placements are allowed.
    experimental_decorators: bool = false,
    /// True when parsing inside a TypeScript namespace/module body (even non-ambient).
    /// Exports are valid in namespace bodies regardless of in_block.
    in_ts_namespace: bool = false,
    /// True when parsing statements directly inside a `try` block body. Used to emit
    /// `throwable` events for call/member/new/yield expressions so the CFG can make
    /// the `catch` clause reachable. Stays set inside nested functions within the try
    /// (the CFG scopes try_context per code path, so those events are ignored) (#57).
    in_try_body: bool = false,
    /// True when parsing statements directly inside a switch case/default clause
    /// (not inside a nested block within the clause). Used to detect TS1547/TS1548.
    in_case_clause: bool = false,
    /// True when parseTypeParameterList is being called from a function declaration
    /// or method definition (not from class-level type params, type aliases, or
    /// interface declarations). Used to emit type_param declares in the right scope
    /// so no-shadow can detect when a function generic shadows an outer type variable.
    emit_fn_type_params: bool = false,
    /// Heap-allocated (lazy) stack for TS duplicate-label and cross-function-
    /// boundary checks.  Kept out-of-line (a 16-byte slice header) so it does
    /// not bloat the Parser struct and push hot fields (ev_len, gpa, is_ts)
    /// to distant cache lines.  Empty until the first label push; grows on
    /// demand (doubling from 32) so deeply nested labels never silently stop
    /// being tracked — break/continue-target and duplicate-label validation
    /// must hold at any nesting depth (#19). `ts_label_count` is the live
    /// label-scope depth (saved/restored per statement and reset per function);
    /// the backing slice only ever grows.
    ts_label_stack: []LabelEntry = &.{},
    ts_label_count: u32 = 0,
    /// Incremented each time we enter a non-arrow function body; used to detect TS1107.
    ts_label_fn_depth: u16 = 0,
    /// Root identifier of the JSX factory — from a `@jsx` pragma comment in
    /// source, else `ParseOptions.jsx_pragma` (default `"React"`). null =
    /// automatic runtime: no synthetic factory reference. Only meaningful
    /// when `is_jsx` is true.
    jsx_factory_name: ?[]const u8 = "React",
    /// Root identifier of the fragment factory (`@jsxFrag` pragma, else
    /// `ParseOptions.jsx_fragment_name`). null = fragments use the factory.
    jsx_fragment_name: ?[]const u8 = null,
    /// Set when a JSX element or fragment emitted a `jsx_factory` event, so
    /// the factory name has to travel with the Ast.
    jsx_has_factory_site: bool = false,
    /// Same, for `<>…</>` and the fragment factory name.
    jsx_has_fragment_site: bool = false,
    /// Offsets of the slashes to lex as division on the next pass, owned by
    /// `parseInternal`. See `requireDivisionAfterAwait`.
    divisions: *std.ArrayList(u32),
    /// How many of `divisions`, sorted, this pass's tokens were lexed with.
    lexed_divisions: usize,

    // ────────────────────────────────────────────────────────────
    // Public API
    // ────────────────────────────────────────────────────────────

    /// Main entry point. Creates a Parser, parses all top-level statements,
    /// builds the root node, and returns the completed Ast.
    /// @returns ast
    pub fn parse(allocator: std.mem.Allocator, source: []const u8, tokens: TokenList.Slice) !Ast {
        // Emit scope events into the returned Ast by default so downstream
        // `analyze()` calls automatically take the event-driven fast path.
        // Emission cost is ~1-2% of parse; fast path saves ~10-20% on the
        // semantic side — net win across the whole pipeline.
        return parseWithOptions(allocator, source, tokens, .{ .emit_events = true });
    }

    pub const ParseOptions = struct {
        language: Language = .js,
        is_module: bool = false,
        /// Allow top-level return and new.target in script mode, as in Node.js
        /// CommonJS. Also adds a function scope around the program, inside the
        /// global scope.
        /// Ignored when `is_module` is true.
        global_return: bool = false,
        /// When non-null, overrides the strict mode that is otherwise implied by
        /// `is_module`. Use `false` for CommonJS/AMD/System modules that allow
        /// ES-module syntax but are NOT automatically strict.
        is_strict: ?bool = null,
        /// AnnexB web-compat extensions (default ON). When false, parser-level
        /// AnnexB rules are disabled (call-as-assignment-target rejected,
        /// function-in-block redecl checked strictly, etc).
        annex_b: bool = true,
        /// When true, enables legacy TypeScript experimental decorators mode.
        /// Affects which decorator placements are allowed vs. rejected.
        experimental_decorators: bool = false,
        /// If non-null, parser emits a linear stream of scope/declare/reference
        /// events into this buffer.  Used by the event-driven semantic analyzer.
        events_out: ?*ScopeEventStream = null,
        /// Emit scope/declare/reference events into the returned Ast's
        /// `scope_events` field.  Enables the fast-path semantic analyzer
        /// automatically when the caller passes the Ast to analyze().
        emit_events: bool = false,
        /// JSX factory root identifier for the classic runtime, e.g. "React"
        /// or "h". null = automatic runtime: no synthetic factory reference is
        /// emitted. An in-file `@jsx` pragma overrides this, as in Babel and
        /// TypeScript; `@jsxRuntime automatic` behaves like null and
        /// `@jsxRuntime classic` restores this value (or "React" when null).
        jsx_pragma: ?[]const u8 = "React",
        /// Fragment factory root for `<>…</>`, e.g. "Fragment". null = use
        /// jsx_pragma. An in-file `@jsxFrag` pragma overrides this.
        jsx_fragment_name: ?[]const u8 = null,
    };

    pub fn parseWithOptions(allocator: std.mem.Allocator, source: []const u8, tokens: TokenList.Slice, opts: ParseOptions) !Ast {
        const is_strict = opts.is_strict orelse opts.is_module;
        return parseInternal(allocator, source, tokens, opts.language, opts.is_module, opts.global_return, is_strict, opts.events_out, opts.emit_events, opts.annex_b, opts.experimental_decorators, opts.jsx_pragma, opts.jsx_fragment_name);
    }

    /// Parse with a specific language mode (js/ts/jsx/tsx).
    /// Always emits scope events — the event-driven semantic analyzer is the
    /// sole path (tree walker was removed). AnnexB extensions are ON by default.
    pub fn parseWithLanguage(allocator: std.mem.Allocator, source: []const u8, tokens: TokenList.Slice, language: Language, is_module_file: bool) !Ast {
        return parseInternal(allocator, source, tokens, language, is_module_file, false, is_module_file, null, true, true, false, "React", null);
    }

    /// Same as parseWithLanguage but with an explicit AnnexB flag.
    pub fn parseWithLanguageOpts(allocator: std.mem.Allocator, source: []const u8, tokens: TokenList.Slice, language: Language, is_module_file: bool, annex_b: bool) !Ast {
        return parseInternal(allocator, source, tokens, language, is_module_file, false, is_module_file, null, true, annex_b, false, "React", null);
    }

    const JsxPragmas = struct {
        jsx: ?[]const u8 = null,
        frag: ?[]const u8 = null,
        runtime: enum { unset, classic, automatic } = .unset,
    };

    /// Scan `source` for `@jsx <factory>`, `@jsxFrag <name>` and
    /// `@jsxRuntime classic|automatic` pragmas inside block comments
    /// (`/* … */`).  Factory names are reduced to their root identifier (the
    /// part before the first `.`) so that both `React.createElement` and
    /// plain `h` are handled. The first occurrence of each pragma wins.
    fn scanJsxPragmas(source: []const u8) JsxPragmas {
        var out: JsxPragmas = .{};
        var i: usize = 0;
        // UTF-8 BOM, skipped like tsc.
        if (std.mem.startsWith(u8, source, "\xEF\xBB\xBF")) i = 3;
        // Hashbang line.
        if (i + 2 <= source.len and source[i] == '#' and source[i + 1] == '!') {
            while (i < source.len and source[i] != '\n') i += 1;
        }
        // Only leading comments are scanned (like tsc): stop at the first
        // token that is not whitespace or a comment, so `/* @jsx … */` inside
        // a string, template or regex literal is never read as a pragma.
        while (i < source.len) {
            const c = source[i];
            if (c == ' ' or c == '\t' or c == '\n' or c == '\r' or c == 0x0B or c == 0x0C) {
                i += 1;
            } else if (c == '/' and i + 1 < source.len and source[i + 1] == '/') {
                while (i < source.len and source[i] != '\n') i += 1;
            } else if (c == '/' and i + 1 < source.len and source[i + 1] == '*') {
                i += 2;
                while (i + 1 < source.len) {
                    if (source[i] == '*' and source[i + 1] == '/') {
                        i += 2;
                        break;
                    }
                    if (source[i] == '@' and i + 4 <= source.len and
                        std.mem.eql(u8, source[i .. i + 4], "@jsx"))
                    {
                        var j = i + 4;
                        while (j < source.len and std.ascii.isAlphabetic(source[j])) j += 1;
                        const kw = source[i + 4 .. j];
                        const after: u8 = if (j < source.len) source[j] else ' ';
                        if (after == ' ' or after == '\t' or after == '\n' or after == '\r') {
                            while (j < source.len and (source[j] == ' ' or source[j] == '\t')) j += 1;
                            const start = j;
                            while (j < source.len) {
                                switch (source[j]) {
                                    '.', ' ', '\t', '\n', '\r', '*', '/' => break,
                                    else => {},
                                }
                                j += 1;
                            }
                            if (j > start) {
                                const val = source[start..j];
                                if (kw.len == 0) {
                                    if (out.jsx == null) out.jsx = val;
                                } else if (std.mem.eql(u8, kw, "Frag")) {
                                    if (out.frag == null) out.frag = val;
                                } else if (std.mem.eql(u8, kw, "Runtime") and out.runtime == .unset) {
                                    if (std.mem.eql(u8, val, "automatic")) out.runtime = .automatic
                                    else if (std.mem.eql(u8, val, "classic")) out.runtime = .classic;
                                }
                            }
                            i = j;
                            continue;
                        }
                    }
                    i += 1;
                }
            } else {
                break;
            }
        }
        return out;
    }

    /// The lexer has no function context, so it always starts a regular
    /// expression after `await`. Where a pass finds `await` used as a name, the
    /// source is lexed again with those slashes as division and parsed afresh.
    ///
    /// A pass goes on past a misread regex that `isContainedRegex` accepts, so
    /// that one pass finds most of them. Past any other one the rest of the
    /// pass may see the wrong context, and what it finds there is dropped. The
    /// number of passes is limited in proportion to 1 / source length, which
    /// bounds the total work.
    fn parseInternal(
        allocator: std.mem.Allocator,
        source: []const u8,
        tokens: TokenList.Slice,
        language: Language,
        is_module_file: bool,
        global_return: bool,
        is_strict_mode: bool,
        events_out: ?*ScopeEventStream,
        emit_events: bool,
        annex_b: bool,
        experimental_decorators: bool,
        jsx_pragma: ?[]const u8,
        jsx_fragment_name: ?[]const u8,
    ) !Ast {
        var divisions: std.ArrayList(u32) = .empty;
        defer divisions.deinit(allocator);
        var relexed: TokenList = .empty;
        defer relexed.deinit(allocator);
        var pass_tokens = tokens;
        const max_relexes = @max(32, (64 << 20) / @max(source.len, 1));
        var relexes: usize = 0;
        while (true) : (relexes += 1) {
            const known = divisions.items.len;
            var result = parsePass(allocator, source, pass_tokens, language, is_module_file, global_return, is_strict_mode, events_out, emit_events, annex_b, experimental_decorators, jsx_pragma, jsx_fragment_name, &divisions);
            if (divisions.items.len == known) {
                var tree = try result;
                // An Ast with split tokens already owns its own buffer.
                if (relexed.capacity > 0 and !tree.owns_tokens) {
                    tree.owns_tokens = true;
                    relexed = .empty;
                }
                return tree;
            }
            if (result) |*tree| {
                tree.deinit(allocator);
                if (events_out) |out| {
                    out.deinit(allocator);
                    out.* = .{};
                }
            } else |err| if (err == error.OutOfMemory) return err;
            if (relexes == max_relexes) return error.ParseError;

            std.mem.sort(u32, divisions.items[known..], {}, std.sort.asc(u32));
            for (divisions.items[known..], known..) |offset, i| {
                if (isContainedRegex(source, offset)) continue;
                divisions.shrinkRetainingCapacity(i + 1);
                break;
            }
            std.mem.sort(u32, divisions.items, {}, std.sort.asc(u32));
            const next = try scalar_lexer.tokenizeScalarWithOptions(allocator, source, language, .{
                .is_module = is_module_file,
                .annex_b = annex_b,
                .division_at = divisions.items,
            });
            relexed.deinit(allocator);
            relexed = next;
            pass_tokens = relexed.slice();
        }
    }

    /// Whether reading the regex at `slash` as an opaque operand leaves the
    /// parse after it in the same context as reading the division would: its
    /// text closes every bracket and quote it opens, and holds no arrow and
    /// does not run into a comment.
    fn isContainedRegex(source: []const u8, slash: u32) bool {
        const end = LexHelpers.regexEnd(source, slash);
        if (end < source.len and (source[end] == '/' or source[end] == '*')) return false;
        var body = source[slash + 1 .. end];
        if (std.mem.lastIndexOfScalar(u8, body, '/')) |close| {
            const flags = body[close + 1 ..];
            if (std.mem.eql(u8, flags, "async") or std.mem.eql(u8, flags, "function")) return false;
            body = body[0..close];
        }
        if (std.mem.indexOf(u8, body, "=>") != null) return false;
        var depth: usize = 0;
        var i: usize = 0;
        while (i < body.len) : (i += 1) {
            switch (body[i]) {
                '(', '[', '{' => depth += 1,
                ')', ']', '}' => {
                    if (depth == 0) return false;
                    depth -= 1;
                },
                '\'', '"', '`' => |quote| i = std.mem.indexOfScalarPos(u8, body, i + 1, quote) orelse return false,
                '/', '\\' => return false,
                else => {},
            }
        }
        return depth == 0;
    }

    fn parsePass(
        allocator: std.mem.Allocator,
        source: []const u8,
        tokens: TokenList.Slice,
        language: Language,
        is_module_file: bool,
        global_return: bool,
        is_strict_mode: bool,
        events_out: ?*ScopeEventStream,
        emit_events: bool,
        annex_b: bool,
        experimental_decorators: bool,
        jsx_pragma: ?[]const u8,
        jsx_fragment_name: ?[]const u8,
        divisions: *std.ArrayList(u32),
    ) !Ast {
        var p = Parser{
            .divisions = divisions,
            .lexed_divisions = divisions.items.len,
            .stack_base = @frameAddress(),
            .source = source,
            .tokens = tokens,
            .tags_ptr = tokens.items(.tag).ptr,
            .newlines_ptr = tokens.items(.has_newline_before).ptr,
            .has_escape_ptr = tokens.items(.has_unicode_escape).ptr,
            .tok_starts_ptr = tokens.items(.start).ptr,
            .tok_lens_ptr = tokens.items(.len).ptr,
            .tok_i = 0,
            .parsed_len = tokens.len,
            .nodes = .empty,
            .node_tags_ptr = undefined,
            .node_data_ptr = undefined,
            .node_main_token_ptr = undefined,
            .extra_data = .empty,
            .scratch = .empty,
            .diagnostics = .empty,
            .gpa = allocator,
            .max_nodes = tokens.len * 16,
            .in_function = false,
            // Top-level await: allowed in modules (ES2022) and in TypeScript
            // (TSe / tsc accept it in script files too).
            .in_async = is_module_file or language == .ts or language == .tsx,
            .in_generator = false,
            .in_class = false,
            .in_static_block = false,
            .new_target_allowed = global_return and !is_module_file,
            .in_loop = false,
            .in_switch = false,
            .allow_in = true,
            .allow_arrow = true,
            .is_module = is_module_file,
            .global_return = global_return,
            .annex_b = annex_b,
            .experimental_decorators = experimental_decorators,
            .in_export_default = false,
            .in_strict = is_strict_mode,
            .in_block = false,
            .in_class_field = false,
            .in_constructor = false,
            .in_method = false,
            .in_conditional_extends = false,
            .infer_allowed = false,
            .in_return_type = false,
            .language = language,
            .is_ts = language.isTs(),
            .is_jsx = language.isJsx(),
        };
        p.emit_scope_events = events_out != null or emit_events;
        if (p.is_jsx) {
            const prag = scanJsxPragmas(source);
            p.jsx_factory_name = prag.jsx orelse switch (prag.runtime) {
                .automatic => null,
                .classic => jsx_pragma orelse "React",
                .unset => jsx_pragma,
            };
            p.jsx_fragment_name = if (p.jsx_factory_name == null) null else prag.frag orelse jsx_fragment_name;
        }
        defer p.nodes.deinit(allocator);
        defer p.extra_data.deinit(allocator);
        defer p.scratch.deinit(allocator);
        defer p.parent_fixups.deinit(allocator);
        // A stream handed back through `events_out` is reset first.
        defer p.scope_events.deinit(allocator);
        defer if (p.ref_event_idx.len > 0) allocator.free(p.ref_event_idx);
        defer if (p.node_end_toks.len > 0) allocator.free(p.node_end_toks);
        defer p.private_decls.deinit(allocator);
        defer p.private_refs.deinit(allocator);
        defer p.token_splits.deinit(allocator);
        // The input buffer belongs to the caller. Also restore it on errors
        // before the expanded token slice can be handed to the AST.
        defer p.restoreTokenSplits(.{ .len = 0, .end = 0 });
        defer p.ts_failed_type_args.deinit(allocator);
        defer p.ts_failed_type_args_no_infer.deinit(allocator);
        defer p.ts_failed_generic_arrows.deinit(allocator);
        defer p.ts_failed_arrows.deinit(allocator);
        defer p.ts_failed_infer_constraints.deinit(allocator);
        defer p.ts_failed_conditional_extends.deinit(allocator);
        defer if (p.angle_balance.len > 0) allocator.free(p.angle_balance);
        defer p.exported_names.deinit(allocator);
        defer p.name_arena.promote(allocator).deinit();
        defer p.pending_export_local_toks.deinit(allocator);
        defer p.proto_check_nodes.deinit(allocator);
        defer p.comma_after_spread.deinit(allocator);
        defer p.param_names_scratch.deinit(allocator);
        defer p.param_segments.deinit(allocator);
        defer p.param_event_scratch.deinit(allocator);
        defer if (p.ts_label_stack.len > 0) allocator.free(p.ts_label_stack);
        // Note: diagnostics ownership transfers to the returned Ast,
        // but we need a defer in case of early error.
        var diag_transferred = false;
        defer if (!diag_transferred) {
            // Free any diagnostic messages we allocated.
            for (p.diagnostics.items) |d| {
                allocator.free(d.message);
            }
            p.diagnostics.deinit(allocator);
        };

        // Empirically ~0.75 AST nodes per token; extra_data grows larger than
        // the 3/8 estimate for typical JS — use 3/4 to avoid regrowths during
        // long statement / arg lists (each grow is an allocator round-trip
        // plus memcpy).
        const sizing_count = tokens.len;
        const estimated_node_count: usize = @max(sizing_count * 3 / 4, 1);
        const estimated_extra_count: usize = @max(sizing_count * 3 / 4, 1);
        try p.nodes.ensureTotalCapacity(allocator, estimated_node_count);
        p.refreshNodePtrs();
        // Allocate to the actual (rounded-up) capacity so the hot path in addNode
        // is always in-bounds. nodes.capacity may exceed estimated_node_count.
        p.node_end_toks = try allocator.alloc(u32, p.nodes.capacity);
        try p.extra_data.ensureTotalCapacity(allocator, estimated_extra_count);
        // Scratch is a stack used by statement-list / arg-list parsers. Peak
        // depth depends on the largest block in the file (could be thousands
        // of top-level statements). Pre-size generously to avoid growth.
        try p.scratch.ensureTotalCapacity(allocator, @max(1024, sizing_count / 16));

        // Pre-size the event buffer. TS/complex JS generates ~0.4× events per
        // token; use 1× tokens as a safe margin (covers TS with headroom).
        if (p.emit_scope_events) {
            try p.scope_events.ensureCapacity(allocator, sizing_count);
            // Wire hoisted cursor — avoids struct traversal on every event emit.
            p.ev_ptr = p.scope_events.events.items.ptr;
            p.ev_len = 0;
        }

        // Pre-size ref_event_idx to estimated node count — direct array indexed
        // by NodeIndex. Sentinel 0 = "no event recorded"; stored value is event_idx+1.
        // Zero sentinel enables dc zva zero-fill on ARM64 (2x faster than scalar stores).
        // When the parser struct is reused, nodes.capacity may already exceed the
        // estimate, so allocate to the larger of the two to keep the invariant.
        if (p.emit_scope_events) {
            const ref_idx_count = @max(estimated_node_count, p.nodes.capacity);
            p.ref_event_idx = try allocator.alloc(u32, ref_idx_count);
            // Zero the sentinel ("no event" = 0) unconditionally. A prior
            // optimization skipped this in ReleaseFast assuming OS-zeroed mmap
            // pages, but that only holds for fresh whole-page allocations — an
            // arena (or any allocator returning reused memory) hands back
            // garbage, and reading an unwritten entry as an event index then
            // wild-accesses the event stream (a ReleaseFast-only crash).
            @memset(p.ref_event_idx, 0);
        }

        p.syncYieldLex();
        try p.parseProgram();

        const owns_tokens = try p.expandTokenSplits();
        errdefer if (owns_tokens) p.tokens.deinit(allocator);

        // TSX only: rewrite the token stream so each JSX text child is one jsx_text
        // token (matching .jsx), remapping all token-index references (#70). Runs
        // before the nodes/tokens/extra_data handoff below, and is a no-op unless a
        // JSX text/gap node was built.
        try p.rewriteTsxJsxTextTokens();

        // Transfer extra_data without a shrink-realloc memcpy. The pre-allocated
        // capacity (3/4 × token count) typically exceeds actual usage; rather than
        // calling toOwnedSlice (which allocates a new smaller buffer, copies all
        // data, and frees the old one — up to 4MB copied per parse), we hand the
        // over-allocated buffer directly to the Ast and record the true capacity so
        // deinit can free with the correct size.
        const extra_data_slice = p.extra_data.items;
        const extra_data_cap: u32 = @intCast(p.extra_data.capacity);
        p.extra_data.items = &.{};
        p.extra_data.capacity = 0;
        // defer p.extra_data.deinit(allocator) is already registered above and
        // will now be a no-op (empty ArrayList). Free on errpath explicitly.
        errdefer if (extra_data_cap > 0)
            allocator.free(extra_data_slice.ptr[0..extra_data_cap]);

        const errors = try p.diagnostics.toOwnedSlice(allocator);
        errdefer allocator.free(errors);
        diag_transferred = true;

        // Sync the hoisted ev_len cursor back into the ArrayList so that
        // toOwnedSlice / resizeTo see the correct length.  Elided scope_open
        // events are kept in-stream; resolveFull already skips them with a
        // `continue`.
        if (p.emit_scope_events) {
            p.scope_events.events.items.len = p.ev_len;
        }
        // Similarly transfer scope_events without a shrink-realloc memcpy.
        // Pre-allocated capacity (1× token count) is ~2× actual event count;
        // skipping toOwnedSlice avoids copying ~5MB per parse.
        var ast_events_cap: u32 = 0;
        const ast_events: []const scope_events_mod.Event = blk: {
            if (events_out) |out| {
                out.* = p.scope_events;
                p.scope_events = .{};
                break :blk &.{};
            }
            if (p.emit_scope_events) {
                const s = p.scope_events.events.items;
                ast_events_cap = @intCast(p.scope_events.events.capacity);
                p.scope_events.events.items = &.{};
                p.scope_events.events.capacity = 0;
                p.scope_events = .{};
                break :blk s;
            }
            break :blk &.{};
        };
        errdefer if (ast_events_cap > 0)
            allocator.free(ast_events.ptr[0..ast_events_cap]);

        // Transfer node_end_toks to Ast (only first nodes.len entries are valid).
        const final_node_count = p.nodes.len;
        const ast_node_end_toks: []const u32 = p.node_end_toks[0..final_node_count];
        const ast_node_end_toks_cap: u32 = @intCast(p.node_end_toks.len);
        p.node_end_toks = &.{}; // hand off; prevent defer from double-freeing
        errdefer if (ast_node_end_toks_cap > 0) allocator.free(ast_node_end_toks.ptr[0..ast_node_end_toks_cap]);

        // The parser does not build the parent array — semantic builds it on
        // demand via `buildParentsOnly` (structural scan + `parent_fixups`).
        const ast_parent_fixups: []const u32 = try p.parent_fixups.toOwnedSlice(allocator);
        const ast_parent_fixups_cap: u32 = @intCast(ast_parent_fixups.len);
        errdefer if (ast_parent_fixups_cap > 0) allocator.free(ast_parent_fixups.ptr[0..ast_parent_fixups_cap]);

        // Copied, so the Ast does not borrow the caller's option strings.
        const factory_name: ?[]const u8 = if (p.jsx_has_factory_site)
            try allocator.dupe(u8, p.jsx_factory_name.?)
        else
            null;
        errdefer if (factory_name) |n| allocator.free(n);
        const fragment_name: ?[]const u8 = if (p.jsx_has_fragment_site)
            try allocator.dupe(u8, p.jsx_fragment_name.?)
        else
            null;
        errdefer if (fragment_name) |n| allocator.free(n);

        return Ast{
            .source = source,
            .jsx_factory_name = factory_name,
            .jsx_fragment_name = fragment_name,
            .is_ts = p.is_ts,
            .nodes = p.nodes.toOwnedSlice(),
            .tokens = p.tokens,
            .owns_tokens = owns_tokens,
            .extra_data = extra_data_slice,
            .extra_data_cap = extra_data_cap,
            .errors = errors,
            .scope_events = ast_events,
            .scope_events_cap = ast_events_cap,
            .node_end_toks = ast_node_end_toks,
            .node_end_toks_cap = ast_node_end_toks_cap,
            .parent_fixups = ast_parent_fixups,
            .parent_fixups_cap = ast_parent_fixups_cap,
        };
    }

    // ────────────────────────────────────────────────────────────
    // Token helpers
    // ────────────────────────────────────────────────────────────

    /// No-op kept to avoid touching the many call sites in expressions.zig.
    /// The monolithic lexer doesn't need this hook — yield/regex disambiguation
    /// is handled at lex time via tokenizeWithLanguage's built-in flags.
    pub fn syncYieldLex(_: *Parser) callconv(hot_inline) void {}

    /// Current token index as TokenIndex (u32 cast from usize tok_i).
    pub fn tokIdx(self: *const Parser) callconv(hot_inline) TokenIndex { return @intCast(self.tok_i); }

    /// Consume the current token and return its index.
    pub fn advance(self: *Parser) callconv(hot_inline) TokenIndex {
        const result: TokenIndex = @intCast(self.tok_i);
        // Hot path identical for iter + non-iter: peek already brought the
        // current token into the materialized buffer (iter mode) or it was
        // pre-tokenized (non-iter mode). Just bump tok_i.
        if (self.tok_i < self.parsed_len - 1) {
            @branchHint(.likely);
            self.tok_i += 1;
            return result;
        }
        return self.advanceSlow(result);
    }

    fn advanceSlow(_: *Parser, result: TokenIndex) TokenIndex {
        @branchHint(.cold);
        return result;
    }

    /// Does a token exist at absolute index `idx`? A plain bounds check against
    /// the materialized token array.
    pub fn tokenExists(self: *Parser, idx: usize) bool {
        return idx < self.tokens.len;
    }

    /// Skip balanced parentheses, consuming from `(` to matching `)`.
    pub fn skipBalancedParens(self: *Parser) void {
        if (self.peek() != .l_paren) return;
        _ = self.advance(); // consume '('
        var depth: u32 = 1;
        while (depth > 0 and !self.isAtEnd()) {
            const tok = self.peek();
            if (tok == .l_paren) depth += 1;
            if (tok == .r_paren) depth -= 1;
            _ = self.advance();
        }
    }

    /// If the current token matches `tag`, consume it and return its index; otherwise null.
    pub fn eat(self: *Parser, tag: TokenTag) callconv(hot_inline) ?TokenIndex {
        if (self.peek() == tag) {
            return self.advance();
        }
        return null;
    }

    /// Consume a token of the given `tag` or emit a diagnostic and return error.
    pub fn expect(self: *Parser, tag: TokenTag) callconv(hot_inline) Error!TokenIndex {
        if (self.eat(tag)) |tok| {
            @branchHint(.likely);
            return tok;
        }
        return self.expectFail(tag);
    }

    fn expectFail(self: *Parser, tag: TokenTag) Error!TokenIndex {
        @branchHint(.cold);
        const lexeme = tag.lexeme() orelse "<token>";
        try self.emitDiagnostic(
            self.currentSpan(),
            "expected '{s}'",
            .{lexeme},
        );
        return error.ParseError;
    }

    /// Return the tag of the current token.
    pub fn peek(self: *Parser) callconv(hot_inline) TokenTag {
        if (self.tok_i < self.parsed_len) {
            @branchHint(.likely);
            return self.tags_ptr[self.tok_i];
        }
        return self.peekSlow();
    }

    fn peekSlow(_: *Parser) TokenTag {
        @branchHint(.cold);
        return .eof;
    }

    /// Look ahead by `offset` tokens from the current position.
    pub fn peekAt(self: *Parser, offset: u32) callconv(hot_inline) TokenTag {
        const idx = self.tok_i + offset;
        if (idx < self.parsed_len) {
            @branchHint(.likely);
            return self.tags_ptr[idx];
        }
        return self.peekAtSlow(@intCast(idx));
    }

    fn peekAtSlow(_: *Parser, _: u32) TokenTag {
        @branchHint(.cold);
        return .eof;
    }

    /// Look ahead from the current position through any chained labeled statements
    /// to determine if the ultimate statement is an iteration statement.
    /// Used by parseLabeledStatement to compute is_loop correctly for nested labels.
    fn peeksAtIterationStmt(self: *Parser) bool {
        var offset: u32 = 0;
        while (true) {
            const tok = self.peekAt(offset);
            switch (tok) {
                .kw_while, .kw_for, .kw_do => return true,
                // Identifier followed by colon = another label, peek through it.
                .identifier, .kw_yield, .kw_await, .kw_let, .kw_static,
                .kw_get, .kw_set, .kw_of, .kw_from, .kw_as,
                => {
                    if (self.peekAt(offset + 1) == .colon) {
                        offset += 2; // skip identifier + colon
                        continue;
                    }
                    return false;
                },
                else => return false,
            }
        }
    }

    /// Get the source text for the token at `index`.
    /// @returns borrowed_from(self)
    pub fn tokenText(self: *const Parser, index: TokenIndex) []const u8 {
        const tag = self.tags_ptr[index];
        // Variable-lexeme tokens carry their own source text. They are the first 9
        // enum variants (0..identifier) and the tail group escaped_keyword/at_sign/
        // hashbang — a range check is cheaper than the 80-arm lexeme() switch. jsx_text
        // is also variable-lexeme but sits before eof in the enum (outside the tail
        // range), so it needs an explicit case; lexeme(.jsx_text) is null, so without
        // this it would null-deref. (eof/invalid keep their fixed `<eof>`/`<invalid>`.)
        const ti = @intFromEnum(tag);
        if (ti <= @intFromEnum(TokenTag.identifier) or ti >= @intFromEnum(TokenTag.escaped_keyword) or tag == .jsx_text) {
            const start = self.tok_starts_ptr[index];
            const len = self.tok_lens_ptr[index];
            return self.source[start .. start + len];
        }
        // Fixed-lexeme tokens (keywords, punctuation) — return the canonical string.
        return tag.lexeme().?;
    }

    /// Check whether we have reached the end of input.
    pub fn isAtEnd(self: *Parser) bool {
        return self.peek() == .eof;
    }

    /// Return the byte position of the current token.
    pub fn currentStart(self: *const Parser) u32 {
        // tok_i < parsed_len holds because peek/peekAt drain the iter on
        // miss, and any caller of currentStart has already peeked.
        return self.tok_starts_ptr[self.tok_i];
    }

    /// Return a Span covering the current token's start position.
    pub fn currentSpan(self: *const Parser) Span {
        const s = self.currentStart();
        return .{ .start = s, .end = s };
    }

    /// Return the byte start position for a given token index.
    pub fn tokenStart(self: *const Parser, index: TokenIndex) u32 {
        return self.tok_starts_ptr[index];
    }

    /// Return the tag for a given token index.
    pub fn tokenTagAt(self: *const Parser, index: TokenIndex) TokenTag {
        return self.tags_ptr[index];
    }

    // ────────────────────────────────────────────────────────────
    // AST building helpers
    // ────────────────────────────────────────────────────────────

    /// Append a node to the nodes list and return its index.
    pub fn addNode(self: *Parser, node: Node) callconv(hot_inline) !NodeIndex {
        const result: u32 = @intCast(self.nodes.len);
        // Fast path: capacity and bound checks almost always pass (cold branches).
        if (result > self.max_nodes) {
            @branchHint(.cold);
            return error.OutOfMemory;
        }
        if (result >= self.nodes.capacity) {
            @branchHint(.cold);
            try self.nodes.ensureTotalCapacity(self.gpa, self.nodes.capacity * 2 + 16);
            self.refreshNodePtrs();
            if (self.ref_event_idx.len < self.nodes.capacity) {
                const old_len = self.ref_event_idx.len;
                self.ref_event_idx = try self.gpa.realloc(self.ref_event_idx, self.nodes.capacity);
                // Always zero the grown tail: realloc does NOT zero new bytes
                // (only fresh whole-page mmap does), so the ReleaseFast skip here
                // left garbage on arena/reused allocators — see parseInternal.
                @memset(self.ref_event_idx[old_len..], 0);
            }
            if (self.node_end_toks.len < self.nodes.capacity) {
                self.node_end_toks = try self.gpa.realloc(self.node_end_toks, self.nodes.capacity);
            }
        }
        // Write via hoisted raw pointers — skips MultiArrayList's internal
        // pointer-chain lookups (fields[0], fields[1], fields[2]).
        self.node_tags_ptr[result]       = node.tag;
        self.node_main_token_ptr[result] = node.main_token;
        self.node_data_ptr[result]       = node.data;
        self.nodes.len += 1;
        self.node_end_toks[result] = self.lastConsumedToken();
        // Emit a `throwable` event for call/member/new/yield expressions evaluated in
        // a try body, so the CFG makes the catch reachable (#57). `in_try_body` is
        // almost always false — a single predictable bool read on the hot path.
        if (self.in_try_body) {
            @branchHint(.unlikely);
            try self.maybeEmitThrowable(node.tag, NodeIndex.fromInt(result));
        }
        return NodeIndex.fromInt(result);
    }

    /// Emit a `throwable` event if `tag` is a potentially-throwing expression
    /// (CallExpression / MemberExpression / NewExpression / YieldExpression, and
    /// their optional-chaining variants). Mirrors ESLint's makeFirstThrowablePath
    /// triggers. Only called when `in_try_body` and event emission is on.
    fn maybeEmitThrowable(self: *Parser, tag: Node.Tag, node: NodeIndex) callconv(hot_inline) !void {
        if (!self.emit_scope_events) return;
        switch (tag) {
            .call_expr, .optional_call_expr, .new_expr,
            .member_expr, .optional_member_expr,
            .computed_member_expr, .optional_computed_member_expr,
            .yield_expr, .yield_delegate => {
                try self.evPush(.{ .kind = .throwable, .aux = 0, .node = @intFromEnum(node) });
            },
            else => {},
        }
    }

    // ── Event cursor helpers ───────────────────────────────────────

    /// Write one event via hoisted cursor. Grows the EventStream on overflow
    /// (rare — capacity is pre-sized to 1× token count).
    fn evPush(self: *Parser, ev: ScopeEvent) callconv(hot_inline) !void {
        const n = self.ev_len;
        if (n >= self.scope_events.events.capacity) {
            @branchHint(.cold);
            // The hoisted cursor (`ev_ptr`/`ev_len`) writes events without
            // touching the ArrayList's `items.len`, which lags at its last
            // synced value. `ensureTotalCapacity` only copies `items.len`
            // elements into the grown buffer — so before growing we must expose
            // the `n` events already written through `ev_ptr`, or the realloc
            // drops them and leaves the new buffer's [0..n) uninitialized. (That
            // surfaced as dropped/garbage events whenever the pre-sized event
            // capacity was exceeded; benign under zero-filled pages, fatal under
            // any allocator returning reused memory.)
            self.scope_events.events.items.len = n;
            try self.scope_events.events.ensureTotalCapacity(self.gpa, @max(self.scope_events.events.capacity * 2 + 16, n + 1));
            self.ev_ptr = self.scope_events.events.items.ptr;
        }
        self.ev_ptr[n] = ev;
        self.ev_len = n + 1;
    }

    // ── Semantic event emission (opt-in) ───────────────────────────
    // These helpers push a scope event onto the stream when emission is on.
    // When off, LLVM sees `emit_scope_events == false` at the call site and
    // the body is eliminated — zero cost for the default parse path.

    pub fn emitScopeOpen(self: *Parser, kind: ScopeKindU8, node: NodeIndex) callconv(hot_inline) !u32 {
        if (!self.emit_scope_events) return 0;
        const idx: u32 = @intCast(self.ev_len);
        // Carry the current strictness so the scope tree records directive-based
        // `"use strict"` (a block opens AFTER the prologue, so in_strict is set).
        // Module/class always-strict is handled separately in addScope.
        try self.evPush(.{
            .kind = .scope_open,
            .aux = @intFromEnum(kind),
            ._pad = if (self.in_strict) @as(u16, 1) else 0,
            .node = @intFromEnum(node),
        });
        return idx;
    }

    /// Overwrite the `node` field of a previously-emitted scope_open event.
    /// Used when the owning AST node (block_stmt, for_stmt, function, class, …)
    /// is created AFTER the scope is opened, so the event initially carried
    /// `.none` and needs back-patching once the node index is known.
    pub fn patchScopeOpenNode(self: *Parser, event_idx: u32, node: NodeIndex) callconv(hot_inline) void {
        if (!self.emit_scope_events) return;
        self.ev_ptr[event_idx].node = @intFromEnum(node);
    }

    pub fn markInferScope(self: *Parser, event_idx: u32) void {
        if (!self.emit_scope_events) return;
        self.ev_ptr[event_idx]._pad |= scope_events_mod.scope_pad.infer_scope;
    }

    /// Drop a scope that turned out to declare nothing. It gets no scope_close.
    pub fn elideScope(self: *Parser, event_idx: u32) void {
        if (!self.emit_scope_events) return;
        self.ev_ptr[event_idx].aux = @intFromEnum(ScopeKindU8.elided);
    }

    pub fn emitScopeClose(self: *Parser, node: NodeIndex) callconv(hot_inline) !void {
        if (!self.emit_scope_events) return;
        try self.evPush(.{
            .kind = .scope_close,
            .aux = 0,
            .node = @intFromEnum(node),
        });
    }

    /// Declare the name of an `infer` type.
    pub fn emitInferDeclare(self: *Parser, node: NodeIndex) !void {
        if (!self.emit_scope_events) return;
        try self.evPush(.{
            .kind = .declare,
            .aux = @intFromEnum(BindingKindU8.type_param),
            ._pad = scope_events_mod.declare_pad.infer,
            .node = @intFromEnum(node),
        });
    }

    /// Flag the type parameters declared since `mark` as a member signature's,
    /// which sit in the scope around the signature.
    pub fn markSignatureTypeParams(self: *Parser, mark: u32) void {
        if (!self.emit_scope_events) return;
        for (self.ev_ptr[mark..self.ev_len]) |*ev| {
            if (ev.kind == .declare and ev.aux == @intFromEnum(BindingKindU8.type_param)) {
                ev._pad = scope_events_mod.declare_pad.signature;
            }
        }
    }

    /// Mark the start of a function body: what it declares is not visible to
    /// references in the parameters or the return type.
    pub fn emitBodyStart(self: *Parser) !void {
        if (!self.emit_scope_events) return;
        try self.evPush(.{ .kind = .nop, .aux = scope_events_mod.body_start_aux, .node = 0 });
    }

    pub fn emitDeclare(self: *Parser, kind: BindingKindU8, node: NodeIndex) callconv(hot_inline) !void {
        if (!self.emit_scope_events) return;
        try self.evPush(.{
            .kind = .declare,
            .aux = @intFromEnum(kind),
            .node = @intFromEnum(node),
        });
    }

    /// Given a `.declarator` node, emit a declare event for its binding.
    /// Handles both simple identifier bindings and destructuring patterns.
    fn emitDeclareFromDeclarator(self: *Parser, decl_node: NodeIndex, kind: BindingKindU8) !void {
        if (!self.emit_scope_events) return;
        if (decl_node == .none) return;
        const d = self.node_data_ptr[decl_node.toInt()];
        try self.emitDeclaresFromPattern(d.lhs, kind);
        // For bindings with an initializer, emit a write_init reference for each
        // leaf binding identifier.  This matches eslint-scope's behavior:
        // declaration + init is a write reference, enabling liveness analysis to
        // flag useless initial values (e.g. no-useless-assignment).
        if (d.rhs != .none and d.lhs != .none) {
            const binding_tag = self.node_tags_ptr[@intFromEnum(d.lhs)];
            if (binding_tag == .identifier) {
                try self.emitReference(.write_init, d.lhs);
            } else {
                try self.emitWriteInitsFromPattern(d.lhs);
            }
        }
    }

    /// Walk a binding pattern and emit a write_init reference for each leaf
    /// identifier binding.  Used by destructuring declarators.
    fn emitWriteInitsFromPattern(self: *Parser, node: NodeIndex) std.mem.Allocator.Error!void {
        if (node == .none) return;
        const idx = @intFromEnum(node);
        if (idx >= self.nodes.len) return;
        const tag = self.node_tags_ptr[idx];
        const data = self.node_data_ptr[idx];
        switch (tag) {
            .identifier => try self.emitReference(.write_init, node),
            .assignment_pattern => try self.emitWriteInitsFromPattern(data.lhs),
            .rest_element => try self.emitWriteInitsFromPattern(data.lhs),
            .ts_parameter_property => try self.emitWriteInitsFromPattern(data.lhs),
            .array_pattern, .object_pattern => {
                const start = @intFromEnum(data.lhs);
                const end = @intFromEnum(data.rhs);
                if (start <= end and end <= self.extra_data.items.len) {
                    for (self.extra_data.items[start..end]) |raw| {
                        const child: NodeIndex = @enumFromInt(raw);
                        try self.emitWriteInitsFromPattern(child);
                    }
                }
            },
            .property, .computed_property => try self.emitWriteInitsFromPattern(data.rhs),
            .shorthand_property => try self.emitWriteInitsFromPattern(data.lhs),
            else => {},
        }
    }

    /// Walk a binding pattern (identifier / array_pattern / object_pattern /
    /// assignment_pattern / rest_element) and emit declare events for every
    /// leaf identifier binding.  Called from declarators, parameters, catch.
    pub fn emitDeclaresFromPattern(self: *Parser, node: NodeIndex, kind: BindingKindU8) std.mem.Allocator.Error!void {
        if (!self.emit_scope_events) return;
        try emitDeclaresFromPatternImpl(self, node, kind);
    }

    /// The current scope-event high-water mark. Paired with `openArrowScope`
    /// to bracket the events emitted while parsing an arrow's parameter list,
    /// or with `resetEventsTo` to discard events emitted during a speculative
    /// parse that is later backtracked.
    pub fn eventMark(self: *const Parser) callconv(hot_inline) u32 {
        return @intCast(self.ev_len);
    }

    /// Discard every scope event emitted at or after `mark` — the event-stream
    /// analogue of restoring `tok_i`/`nodes`/`extra_data` after a speculative
    /// parse fails. Stale `ref_event_idx` entries left pointing past the new
    /// length are harmless: their consumers re-check `ev_idx < ev_len` and the
    /// event's node before acting, and `emitReference` overwrites the slot when
    /// the node index is reused after the backtrack.
    pub fn resetEventsTo(self: *Parser, mark: u32) callconv(hot_inline) void {
        if (!self.emit_scope_events) return;
        if (mark < self.ev_len) self.ev_len = mark;
    }

    // ── Parameter bindings ─────────────────────────────────────────
    //
    // Every function ends up with the same event order, whatever syntax its
    // parameters were parsed from:
    //
    //   scope_open, declarations, values
    //
    // `declarations` holds, per parameter, the events of its type annotation
    // and then its `declare`s: a parameter is not in scope for its own
    // annotation, but is for those of later parameters (#53). `values` holds
    // the events of defaults and computed keys, which see every parameter, also
    // from inside a nested function (#56, #144).

    const ParamList = struct {
        start: u32 = 0,
        /// Length of the declarations already at the front of the list.
        prefix: u32 = 0,
        segments_base: u32 = 0,
    };
    const ParamSegment = struct { start: u32, end: u32 };

    /// Start a parameter list whose parameters are declared as they are parsed.
    /// Restore the returned value with `defer`, and call `finishParamList` once
    /// the list is complete.
    pub fn beginParamList(self: *Parser) ParamList {
        const prev = self.param_list;
        self.param_list = .{
            .start = self.eventMark(),
            .segments_base = @intCast(self.param_segments.items.len),
        };
        return prev;
    }

    pub fn endParamList(self: *Parser, prev: ParamList) void {
        self.param_segments.shrinkRetainingCapacity(self.param_list.segments_base);
        self.param_list = prev;
    }

    /// Declare the bindings of one parameter. `annotation_mark` is the event
    /// mark between its pattern and its type annotation.
    pub fn declareParam(self: *Parser, pattern: NodeIndex, annotation_mark: u32) std.mem.Allocator.Error!void {
        if (!self.emit_scope_events) return;
        try emitDeclaresFromPatternImpl(self, pattern, .parameter);
        const end = self.eventMark();
        const list = &self.param_list;
        if (annotation_mark == list.start + list.prefix) {
            list.prefix = end - list.start;
        } else if (end > annotation_mark) {
            try self.param_segments.append(self.gpa, .{ .start = annotation_mark, .end = end });
        }
    }

    /// Move the declarations that follow a value to the front of the list.
    pub fn finishParamList(self: *Parser) std.mem.Allocator.Error!void {
        if (!self.emit_scope_events) return;
        self.markParamJsxSites(self.param_list.start, self.eventMark());
        const segments = self.param_segments.items[self.param_list.segments_base..];
        if (segments.len == 0) return;
        const scratch = &self.param_event_scratch;
        scratch.clearRetainingCapacity();
        for (segments) |seg| try scratch.appendSlice(self.gpa, self.ev_ptr[seg.start..seg.end]);

        const first = self.param_list.start + self.param_list.prefix;
        // Shift the values between the segments to the end, last one first.
        var dst: u32 = segments[segments.len - 1].end;
        var n = segments.len;
        while (n > 0) {
            n -= 1;
            const from = if (n == 0) first else segments[n - 1].end;
            const len = segments[n].start - from;
            dst -= len;
            std.mem.copyBackwards(ScopeEvent, self.ev_ptr[dst..][0..len], self.ev_ptr[from..][0..len]);
        }
        @memcpy(self.ev_ptr[first..dst], scratch.items);
        self.reindexReferences(first, segments[segments.len - 1].end);
    }

    /// Record on each JSX factory site in `[start, end)`, a parameter list,
    /// that the function owning the list is still in its parameters there, so
    /// declarations in its body are not visible. See `EventKind.jsx_factory`.
    fn markParamJsxSites(self: *Parser, start: u32, end: u32) void {
        if (!self.jsx_has_factory_site) return;
        // Scopes opened inside the list and still open.
        var depth: u32 = 0;
        for (self.ev_ptr[start..end]) |*ev| {
            switch (ev.kind) {
                .scope_open => if (ev.aux != @intFromEnum(ScopeKindU8.elided)) {
                    depth += 1;
                },
                .scope_close => depth -|= 1,
                .jsx_factory => if (depth < 32) {
                    ev.node |= @as(u32, 1) << @intCast(depth);
                },
                else => {},
            }
        }
    }

    /// Open the scope of an arrow function whose parameters are already parsed.
    /// `mark` is the event mark before the parameters (and type parameters).
    /// With `cover_params` the parameters were parsed as expressions and are
    /// declared here; otherwise `declareParam` has done it.
    pub fn openArrowScope(self: *Parser, mark: u32, cover_params: ?SubRange) std.mem.Allocator.Error!u32 {
        if (!self.emit_scope_events) return 0;
        const tail = self.eventMark();
        // Without `cover_params`, `finishParamList` has already done this.
        if (cover_params != null) self.markParamJsxSites(mark, tail);
        _ = try self.emitScopeOpen(.arrow_function, .none);
        if (cover_params) |range| {
            var i = range.start;
            while (i < range.end) : (i += 1) {
                try emitDeclaresFromPatternImpl(self, @enumFromInt(self.extra_data.items[i]), .parameter);
            }
        }
        // Plain parameter names leave only cancelled references behind.
        for (self.ev_ptr[mark..tail]) |ev| {
            if (ev.kind != .nop) break;
        } else return tail;
        const end = self.eventMark();
        std.mem.rotate(ScopeEvent, self.ev_ptr[mark..end], tail - mark);
        self.reindexReferences(mark, end);
        return mark;
    }

    /// Cancel the declarations made since `mark` for what turned out not to be
    /// a parameter list.
    pub fn cancelDeclaresSince(self: *Parser, mark: u32) void {
        if (!self.emit_scope_events) return;
        var depth: i32 = 0;
        for (self.ev_ptr[mark..self.ev_len]) |*ev| {
            switch (ev.kind) {
                .scope_open => depth += 1,
                .scope_close => depth -= 1,
                .declare => if (depth == 0) {
                    ev.kind = .nop;
                },
                else => {},
            }
        }
    }

    /// Cancel the declarations of `type_params`, parsed right after `mark`, for
    /// what turned out to be type arguments. Declarations inside the arguments
    /// that follow, as in `async<T>(x as { m<U>(): U })`, stay.
    pub fn cancelTypeParamDeclares(self: *Parser, mark: u32, type_params: SubRange) void {
        if (!self.emit_scope_events) return;
        var i = type_params.start;
        for (self.ev_ptr[mark..self.ev_len]) |*ev| {
            if (i == type_params.end) return;
            if (ev.kind != .declare or ev.node != self.extra_data.items[i]) continue;
            ev.kind = .nop;
            i += 1;
        }
    }

    /// Point `ref_event_idx` at the references in `[start, end)` after a move.
    pub fn reindexReferences(self: *Parser, start: u32, end: u32) void {
        for (self.ev_ptr[start..end], start..) |ev, i| {
            if (ev.kind == .reference) self.ref_event_idx[ev.node] = @intCast(i + 1);
        }
    }

    fn emitDeclaresFromPatternImpl(self: *Parser, node: NodeIndex, kind: BindingKindU8) std.mem.Allocator.Error!void {
        if (node == .none) return;
        const idx = @intFromEnum(node);
        if (idx >= self.nodes.len) return;
        const tag = self.node_tags_ptr[idx];
        const data = self.node_data_ptr[idx];
        switch (tag) {
            .identifier => {
                self.cancelReferenceForNode(node);
                try self.emitDeclare(kind, node);
            },
            // Default value: `x = 1` — lhs is the inner pattern, rhs is default expression.
            .assignment_pattern => try emitDeclaresFromPatternImpl(self, data.lhs, kind),
            // Rest: `...x` — lhs is the inner pattern.
            .rest_element => try emitDeclaresFromPatternImpl(self, data.lhs, kind),
            // TS-type-annotated binding: lhs = identifier, rhs = type annotation.
            // We don't care about the annotation, just recurse into lhs.
            // TS parameter property wraps a real param — recurse.
            .ts_parameter_property => try emitDeclaresFromPatternImpl(self, data.lhs, kind),
            // Elements and properties are stored in extra_data[lhs..rhs].
            .array_pattern, .object_pattern => {
                const start = @intFromEnum(data.lhs);
                const end = @intFromEnum(data.rhs);
                if (start <= end and end <= self.extra_data.items.len) {
                    for (self.extra_data.items[start..end]) |raw| {
                        const child: NodeIndex = @enumFromInt(raw);
                        try emitDeclaresFromPatternImpl(self, child, kind);
                    }
                }
            },
            // Object pattern members: the VALUE is the binding target. The cover
            // grammar stores `{ a = 1 }` as a bare `assignment_pattern` member.
            .property, .computed_property => try emitDeclaresFromPatternImpl(self, data.rhs, kind),
            .shorthand_property => try emitDeclaresFromPatternImpl(self, data.lhs, kind),
            else => {}, // unknown — skip
        }
    }

    pub fn emitReference(self: *Parser, kind: ReferenceKindU8, node: NodeIndex) callconv(hot_inline) !void {
        if (!self.emit_scope_events) return;
        const event_idx: u32 = @intCast(self.ev_len);
        try self.evPush(.{
            .kind = .reference,
            .aux = @intFromEnum(kind),
            .node = @intFromEnum(node),
        });
        // Direct-array cache (no hashing). ref_event_idx is always sized to
        // nodes.capacity (kept in sync in addNode's grow path), and node indices
        // are always < nodes.len <= nodes.capacity, so the write is always in bounds.
        self.ref_event_idx[@intFromEnum(node)] = event_idx + 1;
    }

    /// Set `scope_events_mod.ref_pad` bits on the reference event of `node`. Does
    /// nothing for a node that is not itself a reference.
    pub fn setReferencePad(self: *Parser, node: NodeIndex, bits: u16) void {
        if (!self.emit_scope_events or node == .none) return;
        const idx = self.ref_event_idx[@intFromEnum(node)];
        if (idx == 0 or idx > self.ev_len) return;
        const ev = &self.ev_ptr[idx - 1];
        if (ev.kind == .reference and ev.node == @intFromEnum(node)) ev._pad |= bits;
    }

    /// Mark a JSX element, or with `.fragment` a `<>…</>`, at its position in
    /// the event stream. Semantic analysis references the factory by name from
    /// the scope that is open here.
    pub fn emitJsxFactorySite(self: *Parser, site: enum(u8) { element, fragment }) !void {
        if (!self.emit_scope_events or self.jsx_factory_name == null) return;
        self.jsx_has_factory_site = true;
        try self.evPush(.{ .kind = .jsx_factory, .aux = 0, .node = 0 });
        if (site == .fragment and self.jsx_fragment_name != null) {
            self.jsx_has_fragment_site = true;
            try self.evPush(.{ .kind = .jsx_factory, .aux = 1, .node = 0 });
        }
    }

    pub const TerminatorKind = enum(u8) { @"return", @"throw", @"break", @"continue" };

    pub fn emitTerminator(self: *Parser, kind: TerminatorKind, node: NodeIndex) callconv(hot_inline) !void {
        if (!self.emit_scope_events) return;
        try self.evPush(.{
            .kind = .terminator,
            .aux = @intFromEnum(kind),
            .node = @intFromEnum(node),
        });
    }

    pub fn emitBranchOpen(self: *Parser, node: NodeIndex) callconv(hot_inline) !void {
        if (!self.emit_scope_events) return;
        try self.evPush(.{
            .kind = .branch_open,
            .aux = 0,
            .node = @intFromEnum(node),
        });
    }

    pub fn emitBranchElse(self: *Parser, node: NodeIndex) callconv(hot_inline) !void {
        if (!self.emit_scope_events) return;
        try self.evPush(.{
            .kind = .branch_else,
            .aux = 0,
            .node = @intFromEnum(node),
        });
    }

    pub fn emitBranchClose(self: *Parser, node: NodeIndex) callconv(hot_inline) !void {
        if (!self.emit_scope_events) return;
        try self.evPush(.{
            .kind = .branch_close,
            .aux = 0,
            .node = @intFromEnum(node),
        });
    }

    pub const LoopKind = enum(u8) { @"while", do_while, @"for", for_in, for_of };

    pub fn emitLoopOpen(self: *Parser, kind: LoopKind, node: NodeIndex) callconv(hot_inline) !u32 {
        if (!self.emit_scope_events) return 0;
        const idx: u32 = @intCast(self.ev_len);
        try self.evPush(.{
            .kind = .loop_open,
            .aux = @intFromEnum(kind),
            .node = @intFromEnum(node),
        });
        return idx;
    }

    pub fn emitLoopTestEnd(self: *Parser, kind: LoopKind, node: NodeIndex) callconv(hot_inline) !void {
        if (!self.emit_scope_events) return;
        try self.evPush(.{
            .kind = .loop_test_end,
            .aux = @intFromEnum(kind),
            .node = @intFromEnum(node),
        });
    }

    pub fn emitLoopBodyEnd(self: *Parser, kind: LoopKind, node: NodeIndex) callconv(hot_inline) !void {
        if (!self.emit_scope_events) return;
        try self.evPush(.{
            .kind = .loop_body_end,
            .aux = @intFromEnum(kind),
            .node = @intFromEnum(node),
        });
    }

    pub fn emitLoopClose(self: *Parser, kind: LoopKind, node: NodeIndex) callconv(hot_inline) !void {
        if (!self.emit_scope_events) return;
        try self.evPush(.{
            .kind = .loop_close,
            .aux = @intFromEnum(kind),
            .node = @intFromEnum(node),
        });
    }

    pub fn emitTryOpen(self: *Parser, has_finalizer: bool, node: NodeIndex) callconv(hot_inline) !u32 {
        if (!self.emit_scope_events) return 0;
        const idx: u32 = @intCast(self.ev_len);
        try self.evPush(.{
            .kind = .try_open,
            .aux = if (has_finalizer) 1 else 0,
            .node = @intFromEnum(node),
        });
        return idx;
    }

    pub fn emitTryBodyEnd(self: *Parser, node: NodeIndex) callconv(hot_inline) !void {
        if (!self.emit_scope_events) return;
        try self.evPush(.{
            .kind = .try_body_end,
            .aux = 0,
            .node = @intFromEnum(node),
        });
    }

    pub fn emitTryCatchStart(self: *Parser, node: NodeIndex) callconv(hot_inline) !u32 {
        if (!self.emit_scope_events) return 0;
        const idx: u32 = @intCast(self.ev_len);
        try self.evPush(.{
            .kind = .try_catch_start,
            .aux = 0,
            .node = @intFromEnum(node),
        });
        return idx;
    }

    pub fn emitTryCatchEnd(self: *Parser, node: NodeIndex) callconv(hot_inline) !void {
        if (!self.emit_scope_events) return;
        try self.evPush(.{
            .kind = .try_catch_end,
            .aux = 0,
            .node = @intFromEnum(node),
        });
    }

    pub fn emitTryFinallyStart(self: *Parser, node: NodeIndex) callconv(hot_inline) !u32 {
        if (!self.emit_scope_events) return 0;
        const idx: u32 = @intCast(self.ev_len);
        try self.evPush(.{
            .kind = .try_finally_start,
            .aux = 0,
            .node = @intFromEnum(node),
        });
        return idx;
    }

    pub fn emitTryClose(self: *Parser, node: NodeIndex) callconv(hot_inline) !void {
        if (!self.emit_scope_events) return;
        try self.evPush(.{
            .kind = .try_close,
            .aux = 0,
            .node = @intFromEnum(node),
        });
    }

    pub fn emitSwitchOpen(self: *Parser, has_default: bool, node: NodeIndex) callconv(hot_inline) !u32 {
        if (!self.emit_scope_events) return 0;
        const idx: u32 = @intCast(self.ev_len);
        try self.evPush(.{
            .kind = .switch_open,
            .aux = if (has_default) 1 else 0,
            .node = @intFromEnum(node),
        });
        return idx;
    }

    pub fn emitSwitchCaseStart(self: *Parser, is_default: bool, node: NodeIndex) callconv(hot_inline) !u32 {
        if (!self.emit_scope_events) return 0;
        const idx: u32 = @intCast(self.ev_len);
        try self.evPush(.{
            .kind = .switch_case_start,
            .aux = if (is_default) 1 else 0,
            .node = @intFromEnum(node),
        });
        return idx;
    }

    pub fn emitSwitchCaseEnd(self: *Parser, node: NodeIndex) callconv(hot_inline) !void {
        if (!self.emit_scope_events) return;
        try self.evPush(.{
            .kind = .switch_case_end,
            .aux = 0,
            .node = @intFromEnum(node),
        });
    }

    pub fn emitSwitchClose(self: *Parser, node: NodeIndex) callconv(hot_inline) !u32 {
        if (!self.emit_scope_events) return 0;
        const idx: u32 = @intCast(self.ev_len);
        try self.evPush(.{
            .kind = .switch_close,
            .aux = 0,
            .node = @intFromEnum(node),
        });
        return idx;
    }

    pub const LogicalKind = enum(u8) { logical_and, logical_or, nullish_coalesce };

    pub fn emitLogicalOpen(self: *Parser, kind: LogicalKind, node: NodeIndex) callconv(hot_inline) !u32 {
        if (!self.emit_scope_events) return 0;
        const idx: u32 = @intCast(self.ev_len);
        try self.evPush(.{
            .kind = .logical_open,
            .aux = @intFromEnum(kind),
            .node = @intFromEnum(node),
        });
        return idx;
    }

    pub fn emitLogicalRight(self: *Parser, kind: LogicalKind, node: NodeIndex) callconv(hot_inline) !void {
        if (!self.emit_scope_events) return;
        try self.evPush(.{
            .kind = .logical_right,
            .aux = @intFromEnum(kind),
            .node = @intFromEnum(node),
        });
    }

    pub fn emitLogicalClose(self: *Parser, kind: LogicalKind, node: NodeIndex) callconv(hot_inline) !void {
        if (!self.emit_scope_events) return;
        try self.evPush(.{
            .kind = .logical_close,
            .aux = @intFromEnum(kind),
            .node = @intFromEnum(node),
        });
    }

    pub fn emitCondOpen(self: *Parser, node: NodeIndex) callconv(hot_inline) !u32 {
        if (!self.emit_scope_events) return 0;
        const idx: u32 = @intCast(self.ev_len);
        try self.evPush(.{
            .kind = .cond_open,
            .aux = 0,
            .node = @intFromEnum(node),
        });
        return idx;
    }

    pub fn emitCondFork(self: *Parser, node: NodeIndex) callconv(hot_inline) !void {
        if (!self.emit_scope_events) return;
        try self.evPush(.{
            .kind = .cond_fork,
            .aux = 0,
            .node = @intFromEnum(node),
        });
    }

    pub fn emitCondAlt(self: *Parser, node: NodeIndex) callconv(hot_inline) !void {
        if (!self.emit_scope_events) return;
        try self.evPush(.{
            .kind = .cond_alt,
            .aux = 0,
            .node = @intFromEnum(node),
        });
    }

    pub fn emitCondClose(self: *Parser, node: NodeIndex) callconv(hot_inline) !void {
        if (!self.emit_scope_events) return;
        try self.evPush(.{
            .kind = .cond_close,
            .aux = 0,
            .node = @intFromEnum(node),
        });
    }

    pub fn emitIfOpen(self: *Parser, has_else: bool, node: NodeIndex) callconv(hot_inline) !u32 {
        if (!self.emit_scope_events) return 0;
        const idx: u32 = @intCast(self.ev_len);
        try self.evPush(.{
            .kind = .if_open,
            .aux = if (has_else) 1 else 0,
            .node = @intFromEnum(node),
        });
        return idx;
    }

    pub fn emitIfAlt(self: *Parser, node: NodeIndex) callconv(hot_inline) !u32 {
        if (!self.emit_scope_events) return 0;
        const idx: u32 = @intCast(self.ev_len);
        try self.evPush(.{
            .kind = .if_alt,
            .aux = 0,
            .node = @intFromEnum(node),
        });
        return idx;
    }

    pub fn emitIfClose(self: *Parser, node: NodeIndex) callconv(hot_inline) !void {
        if (!self.emit_scope_events) return;
        try self.evPush(.{
            .kind = .if_close,
            .aux = 0,
            .node = @intFromEnum(node),
        });
    }

    pub fn emitLabelOpen(self: *Parser, is_loop: bool, node: NodeIndex) callconv(hot_inline) !u32 {
        if (!self.emit_scope_events) return 0;
        const idx: u32 = @intCast(self.ev_len);
        try self.evPush(.{
            .kind = .label_open,
            .aux = if (is_loop) 1 else 0,
            .node = @intFromEnum(node),
        });
        return idx;
    }

    pub fn emitLabelClose(self: *Parser, is_loop: bool, node: NodeIndex) callconv(hot_inline) !void {
        if (!self.emit_scope_events) return;
        try self.evPush(.{
            .kind = .label_close,
            .aux = if (is_loop) 1 else 0,
            .node = @intFromEnum(node),
        });
    }

    pub fn patchEventNode(self: *Parser, event_idx: u32, node: NodeIndex) callconv(hot_inline) void {
        if (!self.emit_scope_events) return;
        // Streaming: the resolver may race ahead and read the node field before
        // this patch fires. Use a release-store on the whole packed-u64 event so
        // the acquire-spin in the resolver's loop_open handler sees the real node.
        const ev_u64: *u64 = @ptrCast(&self.ev_ptr[event_idx]);
        const old = @atomicLoad(u64, ev_u64, .monotonic);
        @atomicStore(u64, ev_u64, (old & 0x00000000_FFFFFFFF) | (@as(u64, @intFromEnum(node)) << 32), .release);
    }

    /// Walk back through recently-emitted events to find the reference event
    /// for `node` and upgrade its kind — used by the assignment parser to turn
    /// a speculative `.read` into `.write` / `.read_write` once we see `=` / `+=`.
    ///
    /// Searches up to `max_back` events to handle compound expressions where
    /// the target identifier may be wrapped (e.g. `(x) = 1`).
    pub fn upgradeReferenceKind(self: *Parser, node: NodeIndex, new_kind: ReferenceKindU8) void {
        if (!self.emit_scope_events) return;
        const node_u32 = @intFromEnum(node);
        const cur_len = self.ev_len;
        const max_back: usize = 8;
        const start: usize = if (cur_len > max_back) cur_len - max_back else 0;
        var i: usize = cur_len;
        while (i > start) {
            i -= 1;
            const e = self.ev_ptr[i];
            if (e.kind == .reference and e.node == node_u32) {
                self.ev_ptr[i].aux = @intFromEnum(new_kind);
                return;
            }
        }
    }

    /// Unbounded version of upgradeReferenceKind — searches all emitted events.
    /// Returns true if a ref was found and upgraded, false if none existed.
    /// Used for destructuring assignment LHS patterns where identifiers may be
    /// many events back.
    pub fn upgradeReferenceKindUnbounded(self: *Parser, node: NodeIndex, new_kind: ReferenceKindU8) bool {
        if (!self.emit_scope_events) return false;
        const node_u32 = @intFromEnum(node);
        // ref_event_idx is always sized to nodes.capacity and node indices are always
        // < nodes.len <= nodes.capacity, so the load is always in bounds.
        const idx = self.ref_event_idx[node_u32];
        if (idx == 0) return false;
        const ev_idx = idx - 1;
        if (ev_idx < self.ev_len and self.ev_ptr[ev_idx].kind == .reference and self.ev_ptr[ev_idx].node == node_u32) {
            self.ev_ptr[ev_idx].aux = @intFromEnum(new_kind);
            return true;
        }
        return false;
    }

    /// Walk a destructuring assignment LHS pattern and upgrade all identifier
    /// ref events from read to write, emitting new write refs when no prior
    /// ref exists (e.g. for shorthand properties where parsePropertyName does
    /// not emit a ref). Called after reinterpretAsPattern for non-identifier LHS.
    pub fn upgradePatternRefsToWrite(self: *Parser, node: NodeIndex) std.mem.Allocator.Error!void {
        if (!self.emit_scope_events) return;
        if (node == .none) return;
        const idx = @intFromEnum(node);
        if (idx >= self.nodes.len) return;
        const tag = self.node_tags_ptr[idx];
        const data = self.node_data_ptr[idx];
        switch (tag) {
            .identifier => {
                // Try to upgrade existing read ref. If none (e.g. from parsePropertyName),
                // emit a fresh write ref so liveness analysis tracks this write.
                if (!self.upgradeReferenceKindUnbounded(node, .write)) {
                    try self.emitReference(.write, node);
                }
            },
            .member_expr, .optional_member_expr, .computed_member_expr, .optional_computed_member_expr => {
                // Member expressions are valid assignment targets but don't produce
                // symbol write refs — the object/property refs are reads.
            },
            .array_pattern => {
                const start = data.lhs.toInt();
                const end = data.rhs.toInt();
                var i = start;
                while (i < end) : (i += 1) {
                    if (i < self.extra_data.items.len)
                        try self.upgradePatternRefsToWrite(NodeIndex.fromInt(self.extra_data.items[i]));
                }
            },
            .object_pattern => {
                const start = data.lhs.toInt();
                const end = data.rhs.toInt();
                var i = start;
                while (i < end) : (i += 1) {
                    if (i < self.extra_data.items.len)
                        try self.upgradePatternRefsToWrite(NodeIndex.fromInt(self.extra_data.items[i]));
                }
            },
            .shorthand_property => try self.upgradePatternRefsToWrite(data.lhs),
            .property => try self.upgradePatternRefsToWrite(data.rhs),
            .computed_property => try self.upgradePatternRefsToWrite(data.rhs),
            .rest_element => try self.upgradePatternRefsToWrite(data.lhs),
            .assignment_pattern => try self.upgradePatternRefsToWrite(data.lhs),
            .grouping_expr => try self.upgradePatternRefsToWrite(data.lhs),
            else => {},
        }
    }

    pub fn cancelReferenceForNode(self: *Parser, node: NodeIndex) void {
        if (!self.emit_scope_events) return;
        const node_u32 = @intFromEnum(node);
        // ref_event_idx is always sized to nodes.capacity and node indices are always
        // < nodes.len <= nodes.capacity, so the load is always in bounds.
        const idx = self.ref_event_idx[node_u32];
        if (idx == 0) return;
        const ev_idx = idx - 1;
        if (ev_idx < self.ev_len and self.ev_ptr[ev_idx].kind == .reference and self.ev_ptr[ev_idx].node == node_u32) {
            self.ev_ptr[ev_idx].kind = .nop;
            self.ref_event_idx[node_u32] = 0;
        }
    }

    /// Refresh cached node SoA field pointers after nodes grows.  Must be
    /// called after any `ensureTotalCapacity` that may have reallocated.
    pub fn refreshNodePtrs(self: *Parser) void {
        const s = self.nodes.slice();
        self.node_tags_ptr = s.items(.tag).ptr;
        self.node_data_ptr = s.items(.data).ptr;
        self.node_main_token_ptr = s.items(.main_token).ptr;
    }

    /// Serialize a struct to extra_data as sequential u32 fields, return the start index.
    pub fn addExtra(self: *Parser, comptime T: type, data: T) callconv(hot_inline) !ExtraIndex {
        const field_count = comptime meta_compat.fieldCount(T);
        const cur_len = self.extra_data.items.len;
        // Fast path: pre-allocated capacity covers the common case — avoid loading the allocator vtable.
        if (cur_len + field_count > self.extra_data.capacity) {
            @branchHint(.cold);
            try self.extra_data.ensureTotalCapacity(self.gpa, @max(self.extra_data.capacity * 2 + 16, cur_len + field_count));
        }
        const result: ExtraIndex = @intCast(cur_len);
        const ptr = self.extra_data.items.ptr;
        inline for (0..field_count) |i| {
            const name = comptime meta_compat.structFieldName(T, i);
            const FieldT = @FieldType(T, name);
            const val = @field(data, name);
            const as_u32: u32 = if (FieldT == NodeIndex)
                @intFromEnum(val)
            else if (FieldT == u32)
                val
            else
                @compileError("unexpected field type: " ++ @typeName(FieldT));
            ptr[cur_len + i] = as_u32;
        }
        self.extra_data.items.len = cur_len + field_count;
        return result;
    }

    /// Write items to extra_data and return a SubRange covering them.
    pub fn listToSubRange(self: *Parser, items: []const u32) !SubRange {
        const start: ExtraIndex = @intCast(self.extra_data.items.len);
        // Fast path: pre-allocated capacity covers the common case — avoid loading the allocator vtable.
        if (start + items.len > self.extra_data.capacity) {
            @branchHint(.cold);
            try self.extra_data.ensureTotalCapacity(self.gpa, @max(self.extra_data.capacity * 2 + 16, start + items.len));
        }
        self.extra_data.appendSliceAssumeCapacity(items);
        return SubRange{
            .start = start,
            .end = @intCast(self.extra_data.items.len),
        };
    }

    // ────────────────────────────────────────────────────────────
    // ASI (Automatic Semicolon Insertion)
    // ────────────────────────────────────────────────────────────

    /// Consume `;` if present. If not, check if ASI applies:
    /// (a) current token is on a new line vs. previous token,
    /// (b) current is `}`, (c) current is `eof`.
    /// If ASI doesn't apply, emit a diagnostic.
    pub fn expectSemicolon(self: *Parser) callconv(hot_inline) !void {
        if (self.eat(.semicolon)) |_| return;

        // ASI: automatic semicolon insertion
        const asi_t = self.peek();
        if (asi_t == .r_brace or asi_t == .eof) return;
        if (self.isOnNewLine()) return;

        try self.emitDiagnostic(
            self.currentSpan(),
            "expected ';'",
            .{},
        );
    }

    /// Check if there is a newline between the previous token's end and the
    /// current token's start in the source text.
    pub fn isOnNewLine(self: *const Parser) callconv(hot_inline) bool {
        if (self.tok_i == 0) return false;
        return self.newlines_ptr[self.tok_i];
    }

    // ────────────────────────────────────────────────────────────
    // Error recovery
    // ────────────────────────────────────────────────────────────

    /// Skip tokens until reaching a synchronization point:
    /// `;`, `}`, `eof`, or a statement-starting keyword.
    pub fn synchronize(self: *Parser) void {
        // If previous token was already a semicolon, we're past the boundary.
        if (self.tok_i > 0 and self.tokenTagAt(@intCast(self.tok_i - 1)) == .semicolon) return;

        // SIMD bulk-advance: skip 16 tokens at a time until a potential stop is
        // found.  The SoA tags array is a dense u8 sequence — exactly what SIMD
        // needs.  Two tests per chunk cover all synchronize() stop tokens:
        //   (1) structural: semicolon | r_brace | eof   (exact match)
        //   (2) keyword range: tag in [kw_break, kw_class] — covers all 19
        //       statement-starting keywords; false positives (kw_else, kw_new …)
        //       cause early stop, which is safe for error recovery.
        {
            const V = @Vector(16, u8);
            const raw: [*]const u8 = @ptrCast(self.tags_ptr);
            const lim = self.parsed_len;
            const v_semi:   V = @splat(@intFromEnum(TokenTag.semicolon));
            const v_rbrace: V = @splat(@intFromEnum(TokenTag.r_brace));
            const v_eof:    V = @splat(@intFromEnum(TokenTag.eof));
            const kw_lo:    V = @splat(@intFromEnum(TokenTag.kw_break));  // = 9
            const kw_hi:    V = @splat(@intFromEnum(TokenTag.kw_class));  // = 42
            var i = self.tok_i;
            while (i + 16 <= lim) {
                const chunk: V = raw[i..][0..16].*;
                const structural = (chunk == v_semi) | (chunk == v_rbrace) | (chunk == v_eof);
                const in_kw     = (chunk >= kw_lo) & (chunk <= kw_hi);
                if (@reduce(.Or, structural | in_kw)) break;
                i += 16;
            }
            self.tok_i = i;
        }

        // Scalar finish: exact semantics for each stop token.
        while (!self.isAtEnd()) {
            switch (self.peek()) {
                .semicolon => { _ = self.advance(); return; },
                .r_brace, .eof => return,
                .kw_var, .kw_let, .kw_const, .kw_function, .kw_class,
                .kw_if, .kw_while, .kw_for, .kw_do, .kw_return, .kw_throw,
                .kw_try, .kw_switch, .kw_break, .kw_continue, .kw_debugger,
                .kw_with, .kw_export, .kw_import,
                => return,
                else => _ = self.advance(),
            }
        }
    }

    /// Create an error_node at the current position.
    pub fn makeErrorNode(self: *Parser) !NodeIndex {
        return self.addNode(.{
            .tag = .error_node,
            .main_token = @intCast(self.tok_i),
            .data = .{ .lhs = .none, .rhs = .none },
        });
    }

    /// Recovery helper: append a fresh error_node to the scratch stack.
    /// Used by statement / member-list loops after a `synchronize()` to keep
    /// a placeholder child so the surrounding list still produces a node.
    pub fn pushErrorNode(self: *Parser) !void {
        try self.scratchPush(try self.makeErrorNode());
    }

    /// Maximum recursive-descent nesting depth. Parsing pathologically nested
    /// input (e.g. thousands of nested `(`, `{`, type annotations, or JSX
    /// elements) would otherwise recurse until the native stack overflows and
    /// the process aborts. At this depth `enterRecursion` records a diagnostic
    /// and returns `error.ParseError` instead — recoverable like any other
    /// syntax error.
    ///
    /// Chokepoints: parseStatement, parseExpressionPrec (every expression
    /// operand, including right-recursive chains such as `a=a=…`, `a?b:a?b:…`,
    /// `a**a**…`, `a=>a=>…`, `yield yield …` and nested call arguments),
    /// parseUnaryOp, parseAwaitExpression, parseNewExpression,
    /// parseBindingPattern, parseType, parsePrimaryType (type operators such as
    /// `keyof keyof …`) and parseJsxElement. Any new self-recursive grammar
    /// path must pass through one of them.
    ///
    /// Sizing (macOS arm64, Zig 0.17, worst case at the cap): ~10 KiB per
    /// level in ReleaseSafe/ReleaseFast (≈4 MiB at 400), which fits an 8 MiB
    /// host thread such as Node's main thread. Debug frames are larger (the
    /// biggest recursive frames are ~4-6 KiB each since `hot_inline`, several
    /// per level), so Debug needs about 8 MiB at the cap and also stops at
    /// `debug_stack_budget` (#103). Real code stays far below it:
    /// the deepest of ~177k files surveyed (test262, Babel and TypeScript
    /// conformance suites plus several large node_modules trees) reaches 146,
    /// a Closure-compiled unrolled MD5 (`a=(r=(i=(s=(t=…` × 64).
    pub const max_recursion_depth: u16 = 400;

    /// Enter one level of recursive descent. Every successful call MUST be
    /// paired with `defer self.leaveRecursion();` at the call site. When the
    /// depth cap is reached this records a diagnostic and returns
    /// `error.ParseError` WITHOUT incrementing, so the (unpaired) error path
    /// never leaves the counter skewed.
    pub fn enterRecursion(self: *Parser) Error!void {
        if (self.recursion_depth >= max_recursion_depth or self.debugStackExhausted()) {
            self.depth_cap_hits +%= 1;
            try self.emitDiagnosticAtToken(self.tokIdx(), "maximum nesting depth ({d}) exceeded", .{max_recursion_depth});
            return error.ParseError;
        }
        self.recursion_depth += 1;
    }

    /// Stack the parse may use in Debug builds before `enterRecursion`
    /// refuses as if at the depth cap. A backstop for shapes whose Debug
    /// frames (even with `hot_inline` calls) still add up; it keeps a Debug build inside
    /// an 8 MiB host thread with ~2 MiB left for the leaf work below the
    /// last chokepoint (#103). Optimized builds rely on the depth cap alone.
    /// A `var` only so tests can lower it to reach the backstop.
    pub var debug_stack_budget: usize = 6 * 1024 * 1024;

    fn debugStackExhausted(self: *const Parser) callconv(hot_inline) bool {
        if (@import("builtin").mode != .debug) return false;
        const here = @frameAddress();
        // Stack grows down; a zero or inverted base (e.g. targets without
        // frame addresses) disables the check.
        return self.stack_base > here and self.stack_base - here > debug_stack_budget;
    }

    /// Leave one level of recursive descent. Pairs with `enterRecursion`.
    pub fn leaveRecursion(self: *Parser) callconv(hot_inline) void {
        self.recursion_depth -= 1;
    }

    // ────────────────────────────────────────────────────────────
    // Diagnostics
    // ────────────────────────────────────────────────────────────

    pub fn emitDiagnostic(
        self: *Parser,
        span: Span,
        comptime fmt: []const u8,
        args: anytype,
    ) !void {
        const msg = try std.fmt.allocPrint(self.gpa, fmt, args);
        try self.diagnostics.append(self.gpa, .{
            .message = msg,
            .span = span,
            .severity = .@"error",
        });
    }

    pub fn emitDiagnosticAtToken(
        self: *Parser,
        token: TokenIndex,
        comptime fmt: []const u8,
        args: anytype,
    ) !void {
        const s = self.tokenStart(token);
        try self.emitDiagnostic(.{ .start = s, .end = s }, fmt, args);
    }

    /// Emit a `.warning`-severity diagnostic at a token. Unlike `emitDiagnostic`
    /// (which records `.@"error"`), this represents a suggestion that does NOT make
    /// the source unparseable — e.g. TS1540 (`module X {}` should use `namespace`).
    /// Consumers that gate on parse success must filter by severity; the AST is valid.
    pub fn emitWarningAtToken(
        self: *Parser,
        token: TokenIndex,
        comptime fmt: []const u8,
        args: anytype,
    ) !void {
        const s = self.tokenStart(token);
        const msg = try std.fmt.allocPrint(self.gpa, fmt, args);
        try self.diagnostics.append(self.gpa, .{
            .message = msg,
            .span = .{ .start = s, .end = s },
            .severity = .warning,
        });
    }

    // ────────────────────────────────────────────────────────────
    // Program / Top-level
    // ────────────────────────────────────────────────────────────

    /// Parse top-level statements/declarations until eof, build root node.
    pub fn parseProgram(self: *Parser) !void {
        // Root node must be index 0, matching the Zig compiler pattern.
        // Reserve the slot, fill in data after parsing.
        try self.nodes.append(self.gpa, .{
            .tag = .root,
            .main_token = 0,
            .data = .{ .lhs = .none, .rhs = .none },
        });

        // Skip hashbang if present
        if (self.peek() == .hashbang) {
            _ = self.advance();
        }

        // Detect "use strict" directive prologue
        self.checkDirectivePrologue();

        // Open module/global scope for event stream.
        //
        // ESLint's scope-manager creates two top-level scopes in two cases:
        //   • module mode: outer GLOBAL (builtins) + inner MODULE (user vars).
        //   • script mode + parserOptions.ecmaFeatures.globalReturn:
        //     outer GLOBAL (builtins) + inner FUNCTION (top-level wrapped).
        // Mirror that hierarchy so rules walking `scope.upper` (no-shadow,
        // no-redeclare with builtinGlobals, no-implicit-globals's
        // user-decl-vs-global classification) see the expected structure.
        // The wrapper holds no declarations at parse time — JS-side scope
        // building populates builtins / config globals at scope-construction.
        const needs_wrapper = self.is_module or self.global_return;
        const ScopeKind = @import("scope.zig").ScopeKind;
        const inner_kind: ScopeKind = if (self.is_module) .module
            else if (self.global_return) .function
            else .global;
        const wrapper_global_ev: u32 = if (needs_wrapper)
            try self.emitScopeOpen(.global, .root)
        else
            0;
        const program_scope_ev = try self.emitScopeOpen(inner_kind, .root);

        const scratch_top = self.scratch.items.len;
        defer self.scratch.shrinkRetainingCapacity(scratch_top);

        var consecutive_errors: u32 = 0;
        while (!self.isAtEnd()) {
            const before = self.tok_i;
            const scratch_before = self.scratch.items.len;
            const stmt = self.parseStatement() catch |err| switch (err) {
                error.ParseError => {
                    // Drop anything the failed statement left on the scratch
                    // stack, so it cannot turn into bogus sibling statements.
                    self.scratch.shrinkRetainingCapacity(scratch_before);
                    consecutive_errors += 1;
                    // Bail out after too many consecutive errors to avoid OOM
                    if (consecutive_errors > 100) {
                        while (!self.isAtEnd()) _ = self.advance();
                        break;
                    }
                    self.synchronize();
                    // Guarantee forward progress — if synchronize didn't advance,
                    // skip one token to avoid infinite loop on unrecoverable input.
                    if (self.tok_i == before) _ = self.advance();
                    try self.pushErrorNode();
                    continue;
                },
                error.OutOfMemory => return error.OutOfMemory,
            };
            consecutive_errors = 0; // reset on successful parse
            try self.scratchPush(stmt);
        }

        const stmts = self.scratch.items[scratch_top..];
        const range = try self.listToSubRange(stmts);

        // Fill in root node data: lhs/rhs encode SubRange start/end.
        const root_data = Node.Data{
            .lhs = NodeIndex.fromInt(range.start),
            .rhs = NodeIndex.fromInt(range.end),
        };
        self.node_data_ptr[0] = root_data;
        self.node_end_toks[0] = self.lastConsumedToken();

        // Validate that named exports without 'from' refer to declared bindings.
        // Spec: It is a SyntaxError if any element of ExportedBindings does
        // not also occur in either VarDeclaredNames or LexicallyDeclaredNames.
        // O(N+E) vs naive O(N×E): N can be 400+ on large bundles like angular-core.mjs.
        if (self.is_module and self.pending_export_local_toks.items.len > 0 and
            self.emit_scope_events)
        {
            var decl_names: std.StringHashMapUnmanaged(void) = .empty;
            defer decl_names.deinit(self.gpa);
            {
                const evs_ee = self.ev_ptr[0..self.ev_len][program_scope_ev + 1 ..];
                // Grow on demand so deep scope nesting can't skew the
                // function-depth count past a fixed cap (#19; same family as #25).
                var fn_stack: std.ArrayList(bool) = .empty;
                defer fn_stack.deinit(self.gpa);
                var fn_d: i32 = 0;
                for (evs_ee) |ev| {
                    switch (ev.kind) {
                        .scope_open => if (ev.aux != @intFromEnum(ScopeKindU8.elided)) {
                            const sk: ScopeKindU8 = @enumFromInt(ev.aux);
                            const is_fn = (sk == .function or sk == .class_field_initializer or sk == .static_block);
                            try fn_stack.append(self.gpa, is_fn);
                            if (is_fn) fn_d += 1;
                        },
                        .scope_close => {
                            if (fn_stack.pop()) |was_fn| {
                                if (was_fn) fn_d -= 1;
                            }
                        },
                        .declare => {
                            const bk: BindingKindU8 = @enumFromInt(ev.aux);
                            const is_var_at_module = (bk == .@"var" and fn_d == 0);
                            if (fn_stack.items.len == 0 or is_var_at_module) {
                                const dn_tok = self.node_main_token_ptr[@intCast(ev.node)];
                                try decl_names.put(self.gpa, try self.identifierName(dn_tok), {});
                            }
                        },
                        else => {},
                    }
                }
            }
            for (self.pending_export_local_toks.items) |tok_idx| {
                const want = try self.identifierName(tok_idx);
                if (!decl_names.contains(want) and !self.is_ts) {
                    const span = Span{ .start = self.tok_starts_ptr[tok_idx], .end = self.tok_starts_ptr[tok_idx] };
                    try self.emitDiagnostic(span, "Export '{s}' is not declared in the module", .{want});
                    return;
                }
            }
        }



        // Duplicate __proto__ in object literals (not patterns) is a SyntaxError.
        // proto_check_nodes holds only the nodes created as object_literal during
        // parsing. Nodes reinterpreted by reinterpretAsPattern will have been
        // retagged to object_pattern — the tag guard below skips those.
        for (self.proto_check_nodes.items) |ni| {
            if (self.node_tags_ptr[ni] != .object_literal) continue;
            const data = self.node_data_ptr[ni];
            const start = data.lhs.toInt();
            const end = data.rhs.toInt();
            var seen_proto = false;
            var i = start;
            while (i < end) : (i += 1) {
                const child = NodeIndex.fromInt(self.extra_data.items[i]);
                if (child == .none) continue;
                if (self.node_tags_ptr[child.toInt()] != .property) continue;
                const cd = self.node_data_ptr[child.toInt()];
                const key = cd.lhs;
                if (key == .none) continue;
                const key_tag = self.node_tags_ptr[key.toInt()];
                var is_proto = false;
                if (key_tag == .identifier or key_tag == .string_literal) {
                    const tok = self.node_main_token_ptr[key.toInt()];
                    if (self.tokenTagAt(tok) != .hash) is_proto = self.tokenNameIs(tok, "__proto__");
                }
                if (is_proto) {
                    if (seen_proto) {
                        try self.emitDiagnostic(self.currentSpan(), "Duplicate __proto__ fields are not allowed in object literals", .{});
                        break;
                    }
                    seen_proto = true;
                }
            }
        }

        // Close module/global scope for event stream.
        try self.emitScopeClose(.root);
        // Close the synthetic global wrapper for module / globalReturn modes.
        if (needs_wrapper) {
            _ = wrapper_global_ev;
            try self.emitScopeClose(.root);
        }
    }

    // ────────────────────────────────────────────────────────────
    // Statement parsers
    // ────────────────────────────────────────────────────────────

    /// Dispatch to the correct statement/declaration parser based on the
    /// current token.
    pub fn parseStatement(self: *Parser) Error!NodeIndex {
        try self.enterRecursion();
        defer self.leaveRecursion();
        const tag = self.peek();

        // Fast path: identifier is the most common statement-starting token.
        // Skip the TS dispatch and main switch entirely.
        if (tag == .identifier) {
            @branchHint(.likely);
            // 'using x = ...' — Explicit Resource Management (ES2025)
            if (self.tok_lens_ptr[self.tok_i] == 5) {
                const text = self.tokenText(@intCast(self.tok_i));
                const next_using = self.peekAt(1);
                // No LineTerminator may appear between `using` and its binding list.
                const no_nl_before_binding = !self.newlines_ptr[self.tok_i + 1];
                if (std.mem.eql(u8, text, "using") and no_nl_before_binding and
                    (next_using == .identifier or next_using == .escaped_keyword or
                    next_using == .kw_await or next_using == .kw_yield or
                    next_using == .kw_of or next_using == .kw_let))
                {
                    return self.parseUsingDeclaration(false);
                }
            }
            // TypeScript `global { ... }` — global augmentation block
            if (self.is_ts and self.tok_lens_ptr[self.tok_i] == 6 and self.peekAt(1) == .l_brace) {
                const text = self.tokenText(@intCast(self.tok_i));
                if (std.mem.eql(u8, text, "global")) {
                    _ = self.advance(); // eat 'global'
                    const prev_is_module = self.is_module;
                    const prev_in_block = self.in_block;
                    const prev_ts_ns = self.in_ts_namespace;
                    self.is_module = true;
                    self.in_block = false;
                    const prev_in_async = self.in_async;
                    self.in_async = self.inAsyncFunction();
                    self.in_ts_namespace = true;
                    const body = try self.parseBlockStatement();
                    self.in_async = prev_in_async;
                    self.is_module = prev_is_module;
                    self.in_block = prev_in_block;
                    self.in_ts_namespace = prev_ts_ns;
                    return body;
                }
            }
            return self.parseExprOrLabeledStatement();
        }

        // Fast paths for the most frequent non-identifier statement starters.
        // These tokens are not in the TS dispatch switch, so we can skip both
        // the is_ts check and the main switch lookup for the common cases.
        // (kw_function is the dominant statement type in deeply-nested TS files.)
        if (tag == .kw_function) return self.parseFunctionDeclaration();
        if (tag == .kw_return) return self.parseReturnStatement();
        if (tag == .kw_if) return self.parseIfStatement();

        // TypeScript declaration dispatch
        if (self.is_ts) {
            switch (tag) {
                .kw_interface => {
                    // `interface Name` is a TS declaration; standalone `interface` is an expression
                    // In TS, keywords like void/never/unknown are valid interface names
                    const iface_p1 = self.peekAt(1);
                    if (iface_p1 == .identifier or iface_p1.isKeyword()) {
                        return typescript.parseInterfaceDeclaration(self);
                    }
                },
                .kw_type => {
                    const type_p1 = self.peekAt(1);
                    // Only parse as type alias if NO newline between `type` and the name,
                    // OR if we're in an ambient/declare context (where TS1142 will be emitted).
                    // ASI: `type\nFoo` in script context is an expression statement.
                    const no_nl_before_name = !self.newlines_ptr[self.tok_i + 1];
                    if ((type_p1 == .identifier or type_p1.isKeyword()) and
                        (no_nl_before_name or self.in_ts_ambient))
                    {
                        return typescript.parseTypeAliasDeclaration(self);
                    }
                },
                .kw_namespace => {
                    const ns_p1 = self.peekAt(1);
                    if (ns_p1 == .identifier or ns_p1 == .string_literal or ns_p1 == .kw_await) {
                        return typescript.parseNamespaceDeclaration(self);
                    }
                },
                .kw_module => {
                    const mod_p1 = self.peekAt(1);
                    if (mod_p1 == .identifier or mod_p1 == .string_literal or mod_p1 == .kw_await) {
                        return typescript.parseModuleDeclaration(self);
                    }
                },
                .kw_enum => {
                    return typescript.parseEnumDeclaration(self);
                },
                .kw_declare => {
                    // `declare` modifies the next declaration — skip it and parse.
                    // Guard: only if followed by an actual declaration keyword.
                    const next = self.peekAt(1);
                    if (next == .kw_var or next == .kw_let or next == .kw_const or
                        next == .kw_function or next == .kw_class or next == .kw_enum or
                        next == .kw_interface or next == .kw_type or next == .kw_namespace or
                        next == .kw_module or next == .kw_abstract or
                        (next == .kw_export and self.in_ts_ambient))
                    {
                        // TS1038: TypeScript emits this when 'declare' appears in an already-ambient
                        // context. We skip this check — it is a semantic error, not a parse error.
                        // TS1184: Modifiers cannot appear here (declare inside a non-namespace block).
                        if (self.is_ts and (self.in_block or self.in_function or self.in_loop or self.in_switch) and !self.in_ts_namespace) {
                            try self.emitDiagnostic(self.currentSpan(), "Modifiers cannot appear here", .{});
                        }
                        _ = self.advance();
                        const prev_ambient = self.in_ts_ambient;
                        self.in_ts_ambient = true;
                        defer self.in_ts_ambient = prev_ambient;
                        return self.parseStatement();
                    }
                    // `declare global { ... }` — global augmentation
                    if (self.is_ts and next == .identifier and
                        std.mem.eql(u8, self.tokenText(@intCast(self.tok_i + 1)), "global"))
                    {
                        _ = self.advance(); // eat 'declare'
                        _ = self.advance(); // eat 'global'
                        const prev_is_module = self.is_module;
                        const prev_in_block = self.in_block;
                        const prev_ambient = self.in_ts_ambient;
                        const prev_ts_ns = self.in_ts_namespace;
                        self.is_module = true;
                        self.in_block = false;
                        self.in_ts_ambient = true;
                        const prev_in_async = self.in_async;
                        self.in_async = self.inAsyncFunction();
                        self.in_ts_namespace = true;
                        const body = try self.parseBlockStatement();
                        self.in_async = prev_in_async;
                        self.is_module = prev_is_module;
                        self.in_block = prev_in_block;
                        self.in_ts_ambient = prev_ambient;
                        self.in_ts_namespace = prev_ts_ns;
                        return body;
                    }
                    // TS1120: `declare export = x` — export assignment cannot have modifiers.
                    if (self.is_ts and next == .kw_export and self.peekAt(2) == .equal) {
                        try self.emitDiagnostic(self.currentSpan(), "An export assignment cannot have modifiers", .{});
                        return error.ParseError;
                    }
                    // Not a valid declare target — fall through to expression statement
                },
                .kw_abstract => {
                    if (self.peekAt(1) == .kw_class and !self.isOnNewLineAt(1)) {
                        _ = self.advance(); // skip 'abstract'
                        return self.parseClassDeclaration();
                    }
                },
                else => {},
            }
        }

        switch (tag) {
            .l_brace => return self.parseBlockStatement(),
            .semicolon => return self.parseEmptyStatement(),
            .kw_if => return self.parseIfStatement(),
            .kw_while => return self.parseWhileStatement(),
            .kw_do => return self.parseDoWhileStatement(),
            .kw_for => return self.parseForStatement(),
            .kw_switch => return self.parseSwitchStatement(),
            .kw_return => return self.parseReturnStatement(),
            .kw_throw => return self.parseThrowStatement(),
            .kw_break => return self.parseBreakStatement(),
            .kw_continue => return self.parseContinueStatement(),
            .kw_try => return self.parseTryStatement(),
            .kw_debugger => return self.parseDebuggerStatement(),
            .kw_with => return self.parseWithStatement(),
            .kw_var => return self.parseVariableDeclaration(),
            .kw_const => {
                // TS `const enum` declaration
                if (self.is_ts and self.peekAt(1) == .kw_enum) {
                    _ = self.advance(); // eat 'const'
                    return typescript.parseEnumDeclaration(self);
                }
                return self.parseVariableDeclaration();
            },
            .kw_let => {
                // In non-strict mode, `let` is only a declaration keyword when followed
                // (without a newline) by an identifier, `[`, or `{`.
                // With a newline, ASI kicks in and `let` is an identifier expression.
                // In strict mode or TypeScript mode, `let` is always a declaration keyword.
                if (self.in_strict or self.is_ts) return self.parseVariableDeclaration();
                const next = self.peekAt(1);
                // Only check for binding start tokens; skip newline check for non-ambiguous tokens
                const could_be_binding = next == .l_bracket or next == .l_brace or
                    next == .identifier or next == .escaped_keyword or
                    // Contextual keywords that can be binding names, but NOT
                    // reserved words that follow `let` as operators (instanceof, in, etc.)
                    next == .kw_yield or next == .kw_await or next == .kw_async or
                    next == .kw_of or next == .kw_from or next == .kw_as or
                    next == .kw_get or next == .kw_set or next == .kw_let or
                    next == .kw_static or next == .kw_type or next == .kw_declare or
                    next == .kw_namespace or next == .kw_module or next == .kw_interface or
                    next == .kw_abstract or next == .kw_readonly or next == .kw_override or
                    next == .kw_implements or next == .kw_target or next == .kw_meta;
                if (could_be_binding) {
                    if (!self.hasNewLineBetween(self.tokIdx(), @intCast(self.tok_i + 1))) {
                        return self.parseVariableDeclaration();
                    }
                    // There is no `[no LineTerminator here]` restriction between `let`
                    // and its BindingList: `let\n x`, `let\n [a] = …`, `let\n \u{…}`
                    // continue the LexicalDeclaration, so ASI must NOT fire — the
                    // ExpressionStatement lookahead forbids `let [`, and `let <id>` has no
                    // valid expression parse either (#59).
                    if (next == .identifier or next == .escaped_keyword or next == .l_bracket) {
                        return self.parseVariableDeclaration();
                    }
                    // With newline: `let\n{...} =` is still a destructuring declaration
                    // because `{...} = expr` has no valid parse as block + assignment.
                    if (next == .l_brace and self.looksLikeLetDestructuring()) {
                        return self.parseVariableDeclaration();
                    }
                    // Per spec: `let\nlet`, `let\nyield` (in generator), `let\nawait`
                    // (in async) match LexicalDeclaration; ASI does not apply. These
                    // produce SyntaxError via static-semantics early errors.
                    if (next == .kw_let) return self.parseVariableDeclaration();
                    if (next == .kw_yield and self.in_generator) return self.parseVariableDeclaration();
                    if (next == .kw_await and (self.in_async or self.is_module)) return self.parseVariableDeclaration();
                }
                return self.parseExprOrLabeledStatement();
            },
            .kw_function => return self.parseFunctionDeclaration(),
            .kw_class => return self.parseClassDeclaration(),
            .at_sign => {
                // Decorator: @expr class ...
                while (self.peek() == .at_sign) {
                    _ = self.advance(); // eat @
                    _ = try self.parseAssignmentExpression(); // decorator expression
                }
                const after_deco = self.peek();
                if (after_deco == .kw_class) {
                    return self.parseClassDeclaration();
                }
                if (after_deco == .kw_export) {
                    return self.parseExportDeclaration();
                }
                // TS1206: decorators are not valid on function declarations
                if (self.is_ts and (after_deco == .kw_function or
                    (after_deco == .kw_async and self.peekAt(1) == .kw_function)))
                {
                    try self.emitDiagnostic(self.currentSpan(), "Decorators are not valid here", .{});
                }
                if (after_deco == .kw_abstract and self.peekAt(1) == .kw_class) {
                    _ = self.advance(); // eat abstract
                    return self.parseClassDeclaration();
                }
                // A statement-level decorator must decorate a class declaration.
                // Any other follower is a grammar error in TypeScript (TS1146
                // "Declaration expected"); the `function` case already emitted the
                // more specific TS1206 just above, so exclude it here.
                if (self.is_ts and after_deco != .kw_function and
                    !(after_deco == .kw_async and self.peekAt(1) == .kw_function))
                {
                    try self.emitDiagnostic(self.currentSpan(), "Declaration expected", .{});
                }
                return self.parseExpressionStatement();
            },
            .kw_import => {
                // import.meta and import() are expressions, not declarations
                const imp_p1 = self.peekAt(1);
                if (imp_p1 == .dot or imp_p1 == .l_paren) {
                    return self.parseExpressionStatement();
                }
                if (!self.is_module) {
                    try self.emitDiagnostic(self.currentSpan(), "import declarations require module mode", .{});
                } else if (!self.is_ts and (self.in_block or self.in_function or self.in_loop or self.in_switch)) {
                    try self.emitDiagnostic(self.currentSpan(), "import declarations must be at top level", .{});
                }
                return self.parseImportDeclaration();
            },
            .kw_export => {
                if (!self.is_module) {
                    try self.emitDiagnostic(self.currentSpan(), "export declarations require module mode", .{});
                } else if (self.in_function) {
                    // export inside a function body is always invalid (TS1184)
                    try self.emitDiagnostic(self.currentSpan(), "export declarations must be at top level", .{});
                } else if (self.is_ts and (self.in_block or self.in_loop or self.in_switch) and !self.in_ts_namespace) {
                    // In TS mode, export inside a plain block (not a namespace body) is TS1184.
                    try self.emitDiagnostic(self.currentSpan(), "export declarations must be at top level", .{});
                } else if (!self.is_ts and (self.in_block or self.in_loop or self.in_switch)) {
                    // In non-TS mode, export inside any non-module context is invalid.
                    try self.emitDiagnostic(self.currentSpan(), "export declarations must be at top level", .{});
                }
                return self.parseExportDeclaration();
            },
            .kw_async => {
                // `async function` declaration
                if (self.peekAt(1) == .kw_function and !self.hasNewLineBetween(self.tokIdx(), @intCast(self.tok_i + 1))) {
                    return self.parseFunctionDeclaration();
                }
                // Otherwise fall through to expression statement
                return self.parseExprOrLabeledStatement();
            },
            .kw_await => {
                // `await using x = ...` — Explicit Resource Management (ES2025)
                if (self.peekAt(1) == .identifier and
                    std.mem.eql(u8, self.tokenText(@intCast(self.tok_i + 1)), "using"))
                {
                    const tok2 = self.peekAt(2);
                    if (tok2 == .identifier) {
                        return self.parseUsingDeclaration(true);
                    }
                    // `await using [...]` / `await using {...}`: fall through to expression
                    // parsing. `await using[x]` must parse as `await (using[x])` when
                    // `using` is a variable name (explicit-resource-management spec).
                }
                // Outside async/module, `await` is a regular identifier (can be label)
                const is_identifier = if (self.is_ts)
                    !self.tsAwaitContext() or (self.peekAt(1) == .arrow and !self.inAsyncFunction())
                else
                    !self.in_async and !self.is_module;
                if (is_identifier) {
                    return self.parseExprOrLabeledStatement();
                }
                return self.parseExpressionStatement();
            },
            // yield outside generators is a regular identifier (can be label, expression, etc.)
            .kw_yield => {
                if (!self.in_generator and !self.in_strict) {
                    return self.parseExprOrLabeledStatement();
                }
                return self.parseExpressionStatement();
            },
            // .identifier is handled by the fast path above; only .escaped_keyword
            // reaches here (contextual keywords encoded as escaped).
            .escaped_keyword => {
                return self.parseExprOrLabeledStatement();
            },
            else => return self.parseExpressionStatement(),
        }
    }

    /// Parse statements until `end_tag`, return SubRange of statement node indices.
    pub fn parseStatementList(self: *Parser, end_tag: TokenTag) Error!SubRange {
        const scratch_top = self.scratch.items.len;
        defer self.scratch.shrinkRetainingCapacity(scratch_top);

        var consecutive_errors: u32 = 0;
        while (true) {
            const cur = self.peek();
            if (cur == end_tag or cur == .eof) break;
            const before = self.tok_i;
            const scratch_before = self.scratch.items.len;
            const stmt = self.parseStatement() catch |err| switch (err) {
                error.ParseError => {
                    // See parseProgram: drop scratch left by the failed statement.
                    self.scratch.shrinkRetainingCapacity(scratch_before);
                    consecutive_errors += 1;
                    if (consecutive_errors > 100) {
                        // Skip remaining tokens in this block to avoid OOM
                        while (true) {
                            const t = self.peek();
                            if (t == end_tag or t == .eof) break;
                            _ = self.advance();
                        }
                        break;
                    }
                    self.synchronize();
                    if (self.tok_i == before) _ = self.advance();
                    try self.pushErrorNode();
                    continue;
                },
                error.OutOfMemory => return error.OutOfMemory,
            };
            consecutive_errors = 0;
            try self.scratchPush(stmt);
        }

        const stmts = self.scratch.items[scratch_top..];
        return self.listToSubRange(stmts);
    }

    /// Parse `{ ... }`.
    /// Classify a FunctionDeclaration's flavor by inspecting tokens around its name.
    /// Only plain (non-async, non-generator) FunctionDeclaration enjoys B.3.2 legacy semantics.
    pub fn parseBlockStatement(self: *Parser) Error!NodeIndex {
        return self.parseBlockStatementWithScope(.block);
    }

    /// Parse `{ ... }`, opening a scope of `scope_kind` for its body. Callers that
    /// want a plain block use `parseBlockStatement` (`.block`); namespace/module
    /// bodies pass `.ts_namespace` so `var` stops at the namespace boundary.
    pub fn parseBlockStatementWithScope(self: *Parser, scope_kind: ScopeKindU8) Error!NodeIndex {
        const lbrace = try self.expect(.l_brace);
        const prev_in_block = self.in_block;
        self.in_block = true;
        defer self.in_block = prev_in_block;
        const prev_in_case_clause = self.in_case_clause;
        self.in_case_clause = false;
        defer self.in_case_clause = prev_in_case_clause;
        const scope_ev = try self.emitScopeOpen(scope_kind, .none);
        const range = try self.parseStatementList(.r_brace);
        _ = try self.expect(.r_brace);
        try self.emitScopeClose(.none);
        const node = try self.addNode(.{
            .tag = .block_stmt,
            .main_token = lbrace,
            .data = .{
                .lhs = NodeIndex.fromInt(range.start),
                .rhs = NodeIndex.fromInt(range.end),
            },
        });
        self.patchScopeOpenNode(scope_ev, node);
        return node;
    }

    /// Parse `;`.
    pub fn parseEmptyStatement(self: *Parser) !NodeIndex {
        const semi = self.advance();
        // TS1036: Statements are not allowed in ambient contexts.
        if (self.is_ts and self.in_ts_ambient) {
            try self.emitDiagnostic(self.currentSpan(), "Statements are not allowed in ambient contexts", .{});
        }
        return self.addNode(.{
            .tag = .empty_stmt,
            .main_token = semi,
            .data = .{ .lhs = .none, .rhs = .none },
        });
    }

    /// Parse expression followed by semicolon.
    pub fn parseExpressionStatement(self: *Parser) Error!NodeIndex {
        const main_tok: u32 = self.tokIdx();
        const expr = try self.parseExpression();

        // Check for CoverInitializedName ({a = 0}) in expression context.
        // Valid only as destructuring target (LHS of =), not as expression.
        if (expr != .none) {
            const expr_tag = self.node_tags_ptr[expr.toInt()];
            if (expr_tag == .assign) {
                // LHS is destructuring target (valid), check only RHS
                const data = self.node_data_ptr[expr.toInt()];
                self.checkCoverInitializedNameFast(data.rhs);
            } else if (tagNeedsCoverCheck(expr_tag)) {
                // Use already-loaded tag to skip redundant read in checkCoverInitializedNameFast
                self.checkCoverInitializedName(expr);
            }
        }

        try self.expectSemicolon();
        return self.addNode(.{
            .tag = .expression_stmt,
            .main_token = main_tok,
            .data = .{ .lhs = expr, .rhs = .none },
        });
    }

    /// Disambiguate between labeled statement and expression statement
    /// when the current token is an identifier.
    pub fn parseExprOrLabeledStatement(self: *Parser) Error!NodeIndex {
        // Check for label: `identifier :` (includes contextual keywords used as labels)
        const is_label_start = self.peekAt(1) == .colon and switch (self.peek()) {
            .identifier, .kw_yield, .kw_await, .kw_let, .kw_static,
            .kw_get, .kw_set, .kw_of, .kw_from, .kw_as, .escaped_keyword,
            => true,
            else => false,
        };
        if (is_label_start) {
            return self.parseLabeledStatement();
        }
        return self.parseExpressionStatement();
    }

    /// Parse a statement that is NOT a function/class/generator declaration.
    /// Used for single-statement bodies of if/while/for/with where the spec
    /// forbids declarations.
    fn parseNonDeclStatement(self: *Parser) Error!NodeIndex {
        switch (self.peek()) {
            .kw_function => {
                try self.emitDiagnostic(self.currentSpan(), "function declaration not allowed in single-statement context", .{});
                return error.ParseError;
            },
            .kw_class => {
                try self.emitDiagnostic(self.currentSpan(), "class declaration not allowed in single-statement context", .{});
                return error.ParseError;
            },
            .kw_const => {
                if (self.is_ts and self.peekAt(1) == .kw_enum) return self.parseStatement();
                try self.emitDiagnostic(self.currentSpan(), "lexical declaration not allowed in single-statement context", .{});
                return error.ParseError;
            },
            .kw_let => {
                // `let` as a declaration is not allowed in single-statement context.
                // In non-strict, `let` followed by newline or non-binding token is an identifier.
                if (!self.in_strict) {
                    const next = self.peekAt(1);
                    // `let [` is forbidden regardless of newline: either a lex decl (not allowed
                    // here) or an ExpressionStatement starting with `let [` (also forbidden by
                    // the ExpressionStatement lookahead restriction).
                    if (next != .l_bracket) {
                        const could_be_binding = (next == .identifier or next == .l_brace or next.isKeyword());
                        if (!could_be_binding or self.hasNewLineBetween(self.tokIdx(), @intCast(self.tok_i + 1))) {
                            // `let` here is an identifier expression, not a declaration: a
                            // LexicalDeclaration is forbidden in single-statement context, so
                            // ASI fires after `let` (`let\n x` → body `let`, then `x` follows).
                            // Parse the expression directly — NOT via parseStatement, which now
                            // treats `let\n <id>` as a declaration in statement-list context (#59).
                            return self.parseExprOrLabeledStatement();
                        }
                    }
                }
                try self.emitDiagnostic(self.currentSpan(), "lexical declaration not allowed in single-statement context", .{});
                return error.ParseError;
            },
            .kw_import => {
                // import() and import.meta are expressions, allowed in single-statement context
                const imp_p1 = self.peekAt(1);
                if (imp_p1 == .dot or imp_p1 == .l_paren) {
                    return self.parseStatement();
                }
                try self.emitDiagnostic(self.currentSpan(), "import/export not allowed in single-statement context", .{});
                return error.ParseError;
            },
            .kw_export => {
                try self.emitDiagnostic(self.currentSpan(), "import/export not allowed in single-statement context", .{});
                return error.ParseError;
            },
            .kw_async => {
                // `async function` declarations are not allowed in single-statement context
                if (self.peekAt(1) == .kw_function and !self.hasNewLineBetween(self.tokIdx(), @intCast(self.tok_i + 1))) {
                    try self.emitDiagnostic(self.currentSpan(), "async function declaration not allowed in single-statement context", .{});
                    return error.ParseError;
                }
                return self.parseStatement();
            },
            .identifier => {
                const id_text_nds = self.tokenText(self.tokIdx());
                if (std.mem.eql(u8, id_text_nds, "using")) {
                    const next = self.peekAt(1);
                    if (next == .identifier or next == .kw_of or next == .kw_let or next == .kw_await) {
                        try self.emitDiagnostic(self.currentSpan(), "'using' declarations can only be declared inside a block", .{});
                        return error.ParseError;
                    }
                }
                return self.parseStatement();
            },
            .kw_type => {
                // TS1156: 'type' declarations cannot appear directly as a single-statement body.
                if (self.is_ts) {
                    const type_p1 = self.peekAt(1);
                    if ((type_p1 == .identifier or type_p1.isKeyword()) and !self.newlines_ptr[self.tok_i + 1]) {
                        const stmt = try self.parseStatement();
                        if (self.nodeTag(stmt.toInt()) == .ts_type_alias_decl) {
                            try self.emitDiagnosticAtToken(self.node_main_token_ptr[stmt.toInt()], "'type' declarations can only be declared inside a block", .{});
                        }
                        return stmt;
                    }
                }
                return self.parseStatement();
            },
            .kw_await => {
                if (self.peekAt(1) == .identifier and
                    std.mem.eql(u8, self.tokenText(@intCast(self.tok_i + 1)), "using") and
                    self.peekAt(2) == .identifier)
                {
                    try self.emitDiagnostic(self.currentSpan(), "'await using' declarations can only be declared inside a block", .{});
                    return error.ParseError;
                }
                return self.parseStatement();
            },
            else => return self.parseStatement(),
        }
    }

    /// Reject lexical declarations but allow function declarations (Annex B).
    /// In strict mode, function declarations are also rejected (not in a block).
    fn parseIfBody(self: *Parser) Error!NodeIndex {
        const tok = self.peek();
        // The overwhelmingly common case — skip the full switch dispatch.
        if (tok == .l_brace) return self.parseBlockStatement();
        switch (tok) {
            .kw_const => {
                if (self.is_ts and self.peekAt(1) == .kw_enum) return self.parseStatement();
                try self.emitDiagnostic(self.currentSpan(), "lexical declaration not allowed in single-statement context", .{});
                return error.ParseError;
            },
            .kw_let => {
                if (!self.in_strict) {
                    const next = self.peekAt(1);
                    // `let [` is forbidden (lex decl not allowed here, and ExpressionStatement
                    // starting with `let [` is also forbidden by lookahead restriction).
                    if (next != .l_bracket) {
                        const could_be_binding = (next == .identifier or next == .l_brace or next.isKeyword());
                        if (!could_be_binding or self.hasNewLineBetween(self.tokIdx(), @intCast(self.tok_i + 1))) {
                            // `let` here is an identifier expression, not a declaration: a
                            // LexicalDeclaration is forbidden in single-statement context, so
                            // ASI fires after `let` (`let\n x` → body `let`, then `x` follows).
                            // Parse the expression directly — NOT via parseStatement, which now
                            // treats `let\n <id>` as a declaration in statement-list context (#59).
                            return self.parseExprOrLabeledStatement();
                        }
                    }
                }
                try self.emitDiagnostic(self.currentSpan(), "lexical declaration not allowed in single-statement context", .{});
                return error.ParseError;
            },
            .kw_function => {
                if (self.in_strict or !self.annex_b) {
                    try self.emitDiagnostic(self.currentSpan(), "In non-strict mode code, functions can only be declared at top level or inside a block", .{});
                    return error.ParseError;
                }
                // Generator declarations (function*) are never allowed in if-body (even non-strict)
                if (self.peekAt(1) == .asterisk) {
                    try self.emitDiagnostic(self.currentSpan(), "generator function declaration not allowed in single-statement context", .{});
                    return error.ParseError;
                }
                // Mark this fn-decl as Annex B B.3.2.1 eligible.
                const prev = self.in_annexb_fn_position;
                self.in_annexb_fn_position = true;
                defer self.in_annexb_fn_position = prev;
                return self.parseStatement();
            },
            .kw_class => {
                try self.emitDiagnostic(self.currentSpan(), "class declaration not allowed in single-statement context", .{});
                return error.ParseError;
            },
            .kw_async => {
                // `async function` declarations are not allowed in if-body
                if (self.peekAt(1) == .kw_function and !self.hasNewLineBetween(self.tokIdx(), @intCast(self.tok_i + 1))) {
                    try self.emitDiagnostic(self.currentSpan(), "async function declaration not allowed in single-statement context", .{});
                    return error.ParseError;
                }
                return self.parseStatement();
            },
            .kw_import => {
                const imp_p1 = self.peekAt(1);
                if (imp_p1 == .dot or imp_p1 == .l_paren) return self.parseStatement();
                try self.emitDiagnostic(self.currentSpan(), "import/export not allowed in single-statement context", .{});
                return error.ParseError;
            },
            .kw_export => {
                try self.emitDiagnostic(self.currentSpan(), "import/export not allowed in single-statement context", .{});
                return error.ParseError;
            },
            .identifier => {
                const id_text_ifb = self.tokenText(self.tokIdx());
                if (std.mem.eql(u8, id_text_ifb, "using")) {
                    const next = self.peekAt(1);
                    if (next == .identifier or next == .kw_of or next == .kw_let or next == .kw_await) {
                        try self.emitDiagnostic(self.currentSpan(), "'using' declarations can only be declared inside a block", .{});
                        return error.ParseError;
                    }
                }
                return self.parseStatement();
            },
            .kw_type => {
                // TS1156: 'type' declarations cannot appear directly as a single-statement if body.
                if (self.is_ts) {
                    const type_p1 = self.peekAt(1);
                    if ((type_p1 == .identifier or type_p1.isKeyword()) and !self.newlines_ptr[self.tok_i + 1]) {
                        const stmt = try self.parseStatement();
                        if (self.nodeTag(stmt.toInt()) == .ts_type_alias_decl) {
                            try self.emitDiagnosticAtToken(self.node_main_token_ptr[stmt.toInt()], "'type' declarations can only be declared inside a block", .{});
                        }
                        return stmt;
                    }
                }
                return self.parseStatement();
            },
            .kw_await => {
                if (self.peekAt(1) == .identifier and
                    std.mem.eql(u8, self.tokenText(@intCast(self.tok_i + 1)), "using") and
                    self.peekAt(2) == .identifier)
                {
                    try self.emitDiagnostic(self.currentSpan(), "'await using' declarations can only be declared inside a block", .{});
                    return error.ParseError;
                }
                return self.parseStatement();
            },
            else => return self.parseStatement(),
        }
    }

    /// Parse `if (cond) consequent [else alternate]`.
    pub fn parseIfStatement(self: *Parser) Error!NodeIndex {
        const if_tok = self.advance(); // eat 'if'
        _ = try self.expect(.l_paren);
        const condition = try self.parseExpression();
        _ = try self.expect(.r_paren);
        // if_open/alt/close carry the cfg_alive logic (branch_open/else/close
        // are no longer emitted for if — the resolver merges them).
        const if_ev = try self.emitIfOpen(false, .none);
        const consequent = try self.parseIfBody();
        if (!self.in_strict and isLabelledFunction(self, consequent)) {
            try self.emitDiagnostic(self.currentSpan(), "Labeled function declarations are not allowed in loop or if-statement bodies", .{});
        }
        // TS1313: The body of an 'if' statement cannot be the empty statement.
        if (self.is_ts and self.nodeTag(consequent.toInt()) == .empty_stmt) {
            try self.emitDiagnostic(self.currentSpan(), "The body of an 'if' statement cannot be the empty statement.", .{});
        }

        if (self.eat(.kw_else)) |_| {
            if (self.emit_scope_events) self.ev_ptr[if_ev].aux = 1;
            const if_alt_ev = try self.emitIfAlt(.none);
            const alternate = try self.parseIfBody();
            if (!self.in_strict and isLabelledFunction(self, alternate)) {
                try self.emitDiagnostic(self.currentSpan(), "Labeled function declarations are not allowed in loop or if-statement bodies", .{});
            }
            const extra = try self.addExtra(ast.IfData, .{
                .consequent = consequent,
                .alternate = alternate,
            });
            const if_else_node = try self.addNode(.{
                .tag = .if_else_stmt,
                .main_token = if_tok,
                .data = .{
                    .lhs = condition,
                    .rhs = NodeIndex.fromInt(extra),
                },
            });
            try self.emitIfClose(if_else_node);
            // Patch if_open with the consequent node so makeIfConsequent fires at
            // consequent.enter — after visiting the condition, before entering consequent.
            self.patchEventNode(if_ev, consequent);
            // Patch if_alt to use the alternate body — gives the else-branch segment
            // a first/last range that covers only the else body, not the entire if-else.
            self.patchEventNode(if_alt_ev, alternate);
            return if_else_node;
        }

        const if_node = try self.addNode(.{
            .tag = .if_stmt,
            .main_token = if_tok,
            .data = .{
                .lhs = condition,
                .rhs = consequent,
            },
        });
        try self.emitIfClose(if_node);
        // Patch if_open with the consequent node so makeIfConsequent fires at
        // consequent.enter — after visiting the condition, before entering consequent.
        self.patchEventNode(if_ev, consequent);
        return if_node;
    }

    /// Parse `while (cond) body`.
    pub fn parseWhileStatement(self: *Parser) Error!NodeIndex {
        const while_tok = self.advance(); // eat 'while'
        _ = try self.expect(.l_paren);
        // Emit loop_open BEFORE parsing the condition so the resolver processes
        // pushLoopContext before any CFG events from nested ternaries inside the
        // condition.  This matches DFS playback order (loop entry fires at the
        // condition's enter phase, before any intra-condition events).
        const loop_ev = try self.emitLoopOpen(.@"while", .none);
        const condition = try self.parseExpression();
        _ = try self.expect(.r_paren);

        const prev_in_loop = self.in_loop;
        self.in_loop = true;
        defer self.in_loop = prev_in_loop;

        try self.emitLoopTestEnd(.@"while", .none);
        // Wrap loop body in branch_open/close so that terminators inside the
        // body (return, throw, break) don't poison the post-loop alive state:
        // the loop may not execute at all, so post-loop alive == pre-loop alive.
        try self.emitBranchOpen(.none);
        const body = try self.parseNonDeclStatement();
        if (!self.in_strict and isLabelledFunction(self, body)) {
            try self.emitDiagnostic(self.currentSpan(), "Labeled function declarations are not allowed in loop or if-statement bodies", .{});
        }
        try self.emitBranchClose(.none);
        try self.emitLoopBodyEnd(.@"while", .none);
        try self.emitLoopClose(.@"while", .none);

        const while_node = try self.addNode(.{
            .tag = .while_stmt,
            .main_token = while_tok,
            .data = .{
                .lhs = condition,
                .rhs = body,
            },
        });
        self.patchEventNode(loop_ev, while_node);
        return while_node;
    }

    /// Parse `do body while (cond);`.
    pub fn parseDoWhileStatement(self: *Parser) Error!NodeIndex {
        const do_tok = self.advance(); // eat 'do'

        const prev_in_loop = self.in_loop;
        self.in_loop = true;
        defer self.in_loop = prev_in_loop;

        const loop_ev = try self.emitLoopOpen(.do_while, .none);
        try self.emitBranchOpen(.none);
        const body = try self.parseNonDeclStatement();
        if (!self.in_strict and isLabelledFunction(self, body)) {
            try self.emitDiagnostic(self.currentSpan(), "Labeled function declarations are not allowed in loop or if-statement bodies", .{});
        }
        try self.emitBranchClose(.none);
        try self.emitLoopBodyEnd(.do_while, .none);
        _ = try self.expect(.kw_while);
        _ = try self.expect(.l_paren);
        const condition = try self.parseExpression();
        _ = try self.expect(.r_paren);
        try self.emitLoopTestEnd(.do_while, .none);
        try self.emitLoopClose(.do_while, .none);
        // Do-while has special ASI: semicolon is always auto-inserted after `)`.
        _ = self.eat(.semicolon);

        const do_node = try self.addNode(.{
            .tag = .do_while_stmt,
            .main_token = do_tok,
            .data = .{
                .lhs = body,
                .rhs = condition,
            },
        });
        self.patchEventNode(loop_ev, do_node);
        return do_node;
    }

    /// Parse `for (...)` — disambiguate for/for-in/for-of.
    /// Parse the init with `allow_in = false`, then check for `in`/`of` keyword.
    pub fn parseForStatement(self: *Parser) Error!NodeIndex {
        const for_tok = self.advance(); // eat 'for'

        // Check for `for await (...)`
        const is_await = self.eat(.kw_await) != null;
        if (is_await and !self.in_async and !self.is_ts) {
            try self.emitDiagnostic(self.currentSpan(), "'for await' is only valid inside an async function", .{});
            return error.ParseError;
        }

        _ = try self.expect(.l_paren);

        // For-let/const creates a new block scope containing the init binding
        // and the body.  For-var does not, but emitting an empty scope is
        // harmless — keeps the parser simple and events well-nested.
        const for_scope_ev = try self.emitScopeOpen(.block, .none);
        errdefer self.emitScopeClose(.none) catch {};

        const prev_in_loop = self.in_loop;
        self.in_loop = true;
        defer self.in_loop = prev_in_loop;

        // Parse init with allow_in = false to disambiguate for-in.
        // Use a block scope with defer so allow_in is reliably restored
        // even on error paths, before we proceed to parse in/of/rest.
        const init: NodeIndex = init_blk: {
            const prev_allow_in = self.allow_in;
            self.allow_in = false;
            defer self.allow_in = prev_allow_in;

            // Check for empty init: `for (;`
            if (self.eat(.semicolon)) |_| {
                break :init_blk .none;
            }

            // Check for var/let/const
            const for_init_tag = self.peek();
            if (for_init_tag == .kw_var or for_init_tag == .kw_const) {
                break :init_blk try self.parseVariableDeclarationNoSemicolon();
            }
            if (for_init_tag == .kw_let) {
                // In non-strict, `let` is only a declaration when followed by binding start
                if (self.in_strict) {
                    break :init_blk try self.parseVariableDeclarationNoSemicolon();
                }
                const next = self.peekAt(1);
                // In for-loop, `let in` and `let of` usually mean `let` is an identifier LHS.
                // Exception: `for (let of of ...)` — `let of` is a declaration, second `of` is for-of.
                if (next != .kw_in and
                    (next != .kw_of or self.peekAt(2) == .kw_of) and
                    (next == .l_bracket or next == .l_brace or
                    next == .identifier or next.isKeyword()))
                {
                    break :init_blk try self.parseVariableDeclarationNoSemicolon();
                }
                // Otherwise treat `let` as identifier expression (e.g. `for (let in obj)`)
            }
            // Check for `using x` or `await using x`
            // Also allow `using of = ...` (for (using of = null;;)) — `of` is a valid binding
            // identifier; the `of` lookahead restriction only applies to for-of/for-await-of.
            if (for_init_tag == .identifier and std.mem.eql(u8, self.tokenText(self.tokIdx()), "using") and
                (self.peekAt(1) == .identifier or self.peekAt(1) == .escaped_keyword or
                self.peekAt(1) == .kw_await or self.peekAt(1) == .kw_let or
                 (self.peekAt(1) == .kw_of and self.peekAt(2) == .equal))) {
                const main_tok: u32 = self.tokIdx();
                _ = self.advance(); // eat 'using'
                break :init_blk try self.parseUsingDeclaratorList(main_tok);
            }
            // `await using x` in for-of init (explicit resource management).
            // [no LineTerminator here] between `await` and `using`.
            if (for_init_tag == .kw_await and self.peekAt(1) == .identifier and
                !self.newlines_ptr[self.tok_i + 1] and
                std.mem.eql(u8, self.tokenText(@intCast(self.tok_i + 1)), "using") and
                (self.peekAt(2) == .identifier or self.peekAt(2) == .escaped_keyword or
                self.peekAt(2) == .kw_await or self.peekAt(2) == .kw_of or self.peekAt(2) == .kw_let))
            {
                const main_tok: u32 = self.tokIdx();
                _ = self.advance(); // eat 'await'
                _ = self.advance(); // eat 'using'
                // [no LineTerminator here] between `using` and the first binding name.
                if (self.newlines_ptr[self.tok_i]) {
                    try self.emitDiagnostic(self.currentSpan(), "No line terminator allowed between 'using' and binding in 'for await'", .{});
                    return error.ParseError;
                }
                break :init_blk try self.parseUsingDeclaratorList(main_tok);
            }
            break :init_blk try self.parseExpression();
        };

        // Handle empty init (semicolon already consumed above).
        if (init == .none) {
            if (is_await) {
                try self.emitDiagnostic(self.currentSpan(), "'for await' requires 'of'", .{});
                return error.ParseError;
            }
            const result = try self.parseForRest(for_tok, .none);
            try self.emitScopeClose(.none);
            self.patchScopeOpenNode(for_scope_ev, result);
            return result;
        }

        // Check for `in` or `of`
        if (self.eat(.kw_in)) |_| {
            if (is_await) {
                try self.emitDiagnostic(self.currentSpan(), "'for await' must use 'of', not 'in'", .{});
                return error.ParseError;
            }
            try self.rejectForInOfInitializer(init, true);
            try self.validateForInOfBinding(init, false);
            expressions.reinterpretAsPattern(self, init);
            try expressions.validatePattern(self, init);
            try self.upgradePatternRefsToWrite(init);
            const loop_ev = try self.emitLoopOpen(.for_in, .none);
            const right = try self.parseExpression();
            _ = try self.expect(.r_paren);
            try self.emitLoopTestEnd(.for_in, .none);
            try self.emitBranchOpen(.none);
            const body = try self.parseNonDeclStatement();
            if (!self.in_strict and isLabelledFunction(self, body)) {
                try self.emitDiagnostic(self.currentSpan(), "Labeled function declarations are not allowed in loop or if-statement bodies", .{});
            }
            try self.emitBranchClose(.none);
            try self.emitLoopBodyEnd(.for_in, .none);
            try self.emitLoopClose(.for_in, .none);
            try self.emitScopeClose(.none);

            const extra = try self.addExtra(ast.ForInOfData, .{
                .binding = init,
                .expr = right,
                .body = body,
            });
            const node = try self.addNode(.{
                .tag = .for_in_stmt,
                .main_token = for_tok,
                .data = .{
                    .lhs = NodeIndex.fromInt(extra),
                    .rhs = .none,
                },
            });
            self.patchScopeOpenNode(for_scope_ev, node);
            self.patchEventNode(loop_ev, node);
            return node;
        }

        if (self.eat(.kw_of)) |_| {
            // The left-hand side of a 'for...of' statement may not be 'async'
            // (only applies to for-of, not for-await-of).
            if (!is_await and init != .none) {
                const init_tag = self.node_tags_ptr[init.toInt()];
                const init_tok = self.node_main_token_ptr[init.toInt()];
                const is_async_id = init_tag == .identifier and
                    self.tokenTagAt(init_tok) == .kw_async;
                if (is_async_id) {
                    if (self.is_ts) {
                        try self.emitDiagnostic(self.currentSpan(), "The left-hand side of a 'for...of' statement may not be 'async'", .{});
                    } else {
                        try self.emitDiagnostic(self.currentSpan(), "'async' is not allowed as the LHS of a for-of loop", .{});
                        return error.ParseError;
                    }
                }
            }
            try self.rejectForInOfInitializer(init, false);
            try self.validateForInOfBinding(init, true);
            expressions.reinterpretAsPattern(self, init);
            try expressions.validatePattern(self, init);
            try self.upgradePatternRefsToWrite(init);
            const loop_ev = try self.emitLoopOpen(.for_of, .none);
            const right = try self.parseAssignmentExpression();
            _ = try self.expect(.r_paren);
            try self.emitLoopTestEnd(.for_of, .none);
            try self.emitBranchOpen(.none);
            const body = try self.parseNonDeclStatement();
            if (!self.in_strict and isLabelledFunction(self, body)) {
                try self.emitDiagnostic(self.currentSpan(), "Labeled function declarations are not allowed in loop or if-statement bodies", .{});
            }
            try self.emitBranchClose(.none);
            try self.emitLoopBodyEnd(.for_of, .none);
            try self.emitLoopClose(.for_of, .none);
            try self.emitScopeClose(.none);

            const extra = try self.addExtra(ast.ForInOfData, .{
                .binding = init,
                .expr = right,
                .body = body,
            });
            const tag: Node.Tag = if (is_await) .for_await_of_stmt else .for_of_stmt;
            const node = try self.addNode(.{
                .tag = tag,
                .main_token = for_tok,
                .data = .{
                    .lhs = NodeIndex.fromInt(extra),
                    .rhs = .none,
                },
            });
            self.patchScopeOpenNode(for_scope_ev, node);
            self.patchEventNode(loop_ev, node);
            return node;
        }

        // `for await` requires `of` — if we reach the standard for-loop path it's invalid.
        if (is_await) {
            try self.emitDiagnostic(self.currentSpan(), "'for await' requires 'of'", .{});
            return error.ParseError;
        }

        // Standard for loop: for (init; cond; update) body
        // Check CoverInitializedName in init (not destructured)
        if (init != .none) {
            const init_tag = self.node_tags_ptr[init.toInt()];
            if (init_tag != .assign and tagNeedsCoverCheck(init_tag))
                self.checkCoverInitializedName(init);
        }
        _ = try self.expect(.semicolon);
        const result = try self.parseForRest(for_tok, init);
        try self.emitScopeClose(.none);
        self.patchScopeOpenNode(for_scope_ev, result);
        return result;
    }

    /// Check for "use strict" directive at current position (without consuming tokens).
    fn checkDirectivePrologue(self: *Parser) void {
        _ = self.checkDirectivePrologueAt(@intCast(self.tok_i));
    }

    /// Check for "use strict" starting at a specific token position.
    /// Returns true if a "use strict" directive was found (regardless of whether
    /// strict mode changed — it may have already been active).
    fn checkDirectivePrologueAt(self: *Parser, start_pos: u32) bool {
        var pos = start_pos;
        while (pos < self.parsed_len) {
            const tag = self.tags_ptr[pos];
            if (tag != .string_literal) break;

            // A string literal is only a directive if it's a complete expression statement.
            // `"use strict".foo`, `"use strict"[x]`, `"use strict"(x)`, `"use strict"`tpl``
            // are NOT directives — they're member/call/tagged-template expressions.
            if (pos + 1 < self.parsed_len) {
                const next_tag = self.tags_ptr[pos + 1];
                if (next_tag == .dot or next_tag == .l_bracket or next_tag == .l_paren or
                    next_tag == .template_head or next_tag == .template_no_sub)
                    break; // expression continuation → not a directive prologue
            }

            const start = self.tok_starts_ptr[pos];
            const text = self.getStringContent(start);
            if (std.mem.eql(u8, text, "use strict")) {
                self.in_strict = true;
                self.syncYieldLex();
                return true;
            }

            pos += 1;
            if (pos < self.parsed_len and self.tags_ptr[pos] == .semicolon) {
                pos += 1;
            }
        }
        return false;
    }

    /// Extract string content (without quotes) from a string literal at the given position.
    /// @returns borrowed_from(self)
    /// The StringValue of the IdentifierName at `tok`: the source text unless
    /// the name is spelled with escapes.
    pub fn identifierName(self: *Parser, tok: TokenIndex) Error![]const u8 {
        const text = self.tokenText(tok);
        if (!self.has_escape_ptr[tok]) return text;
        var arena = self.name_arena.promote(self.gpa);
        defer self.name_arena = arena.state;
        return try decodeName(arena.allocator(), text) orelse text;
    }

    /// Like `identifierName`, but `tok` may also be a string literal.
    fn moduleExportName(self: *Parser, tok: TokenIndex) Error![]const u8 {
        if (self.tokenTagAt(tok) != .string_literal) return self.identifierName(tok);
        const body = self.getStringContent(self.tokenStart(tok));
        if (std.mem.indexOfScalar(u8, body, '\\') == null) return body;
        var arena = self.name_arena.promote(self.gpa);
        defer self.name_arena = arena.state;
        const out = try arena.allocator().alloc(u8, body.len);
        return decodeStringValue(body, out) orelse body;
    }

    /// Whether the identifier or string literal at `tok` has the StringValue
    /// `name`, which must be shorter than 64 bytes.
    pub inline fn tokenNameIs(self: *const Parser, tok: TokenIndex, name: []const u8) bool {
        if (!self.has_escape_ptr[tok] and self.tokenTagAt(tok) != .string_literal)
            return std.mem.eql(u8, self.tokenText(tok), name);
        return self.decodedNameIs(tok, name);
    }

    /// The rest of `tokenNameIs`: string literals and names spelled with escapes.
    noinline fn decodedNameIs(self: *const Parser, tok: TokenIndex, name: []const u8) bool {
        var buf: [64]u8 = undefined;
        if (self.tokenTagAt(tok) == .string_literal) {
            const body = self.getStringContent(self.tokenStart(tok));
            if (std.mem.indexOfScalar(u8, body, '\\') == null) return std.mem.eql(u8, body, name);
            const value = decodeStringValue(body, &buf) orelse return false;
            return std.mem.eql(u8, value, name);
        }
        const len = decodeIdentifierEscapes(self.tokenText(tok), &buf, false) orelse return false;
        return std.mem.eql(u8, buf[0..len], name);
    }

    pub fn getStringContent(self: *const Parser, start: u32) []const u8 {
        if (start >= self.source.len) return "";
        const quote = self.source[start];
        if (quote != '\'' and quote != '"') return "";
        var end = start + 1;
        while (end < self.source.len and self.source[end] != quote) {
            if (self.source[end] == '\\') end += 1;
            end += 1;
        }
        // Cap at source.len — escape sequence at EOF can run end past it,
        // and the closing quote is missing for unterminated string literals.
        if (end > self.source.len) end = @intCast(self.source.len);
        return self.source[start + 1 .. end];
    }

    /// Whether a node tag could contain a CoverInitializedName.
    /// Used to gate calls to checkCoverInitializedName when the tag is already loaded.
    pub fn tagNeedsCoverCheck(tag: Node.Tag) callconv(hot_inline) bool {
        return switch (tag) {
            // call_expr is omitted: args are now checked inline in parseArgumentList,
            // covering call/new/optional-call contexts uniformly and earlier.
            .object_literal, .array_literal,
            .expression_stmt, .grouping_expr,
            .unary_plus, .unary_minus, .bitwise_not, .logical_not, .typeof_expr,
            .void_expr, .delete_expr, .yield_expr, .yield_delegate, .spread_element,
            .prefix_inc, .prefix_dec, .await_expr => true,
            else => false,
        };
    }

    /// Fast inline entry for checkCoverInitializedName — skips the function call
    /// entirely for the common non-container cases (identifiers, member exprs, etc.).
    pub fn checkCoverInitializedNameFast(self: *Parser, node: NodeIndex) callconv(hot_inline) void {
        if (node == .none) return;
        const tag = self.node_tags_ptr[node.toInt()];
        if (tagNeedsCoverCheck(tag)) self.checkCoverInitializedName(node);
    }

    /// Check for CoverInitializedName ({a = 0}) in expression context.
    /// Recursively checks array/object literals for assignment_pattern children.
    pub fn checkCoverInitializedName(self: *Parser, node: NodeIndex) void {
        if (node == .none) return;
        const tag = self.node_tags_ptr[node.toInt()];
        const data = self.node_data_ptr[node.toInt()];
        switch (tag) {
            .object_literal => {
                const s = @intFromEnum(data.lhs);
                const e = @intFromEnum(data.rhs);
                var i = s;
                while (i < e) : (i += 1) {
                    const prop = NodeIndex.fromInt(self.extra_data.items[i]);
                    if (prop != .none) {
                        const pt = self.node_tags_ptr[prop.toInt()];
                        if (pt == .assignment_pattern) {
                            self.emitDiagnostic(self.nodeSpan(prop), "Invalid shorthand property initializer", .{}) catch {};
                        }
                    }
                }
            },
            .array_literal => {
                const s = @intFromEnum(data.lhs);
                const e = @intFromEnum(data.rhs);
                var i = s;
                while (i < e) : (i += 1) {
                    const elem = NodeIndex.fromInt(self.extra_data.items[i]);
                    self.checkCoverInitializedNameFast(elem);
                }
            },
            .expression_stmt, .grouping_expr,
            .unary_plus, .unary_minus, .bitwise_not, .logical_not, .typeof_expr,
            .void_expr, .delete_expr, .yield_expr, .yield_delegate, .spread_element,
            .prefix_inc, .prefix_dec, .await_expr,
            => self.checkCoverInitializedName(data.lhs),
            else => {},
        }
    }

    fn nodeSpan(self: *const Parser, node: NodeIndex) @import("span.zig").Span {
        const start = self.tok_starts_ptr[self.node_main_token_ptr[node.toInt()]];
        return .{ .start = start, .end = start };
    }

    /// Validate for-in/of binding: must be assignable (not this, literals, binary exprs).
    fn validateForInOfBinding(self: *Parser, init: NodeIndex, is_for_of: bool) Error!void {
        if (init == .none) return;
        const init_tag = self.node_tags_ptr[init.toInt()];
        // Parenthesized destructuring patterns are invalid in for-in/of:
        // `for(([a]) of x)` and `for(({a}) of x)` are syntax errors.
        if (init_tag == .grouping_expr) {
            const unwrapped = expressions.unwrapGrouping(self, init);
            if (unwrapped.tag == .array_literal or unwrapped.tag == .object_literal or
                unwrapped.tag == .array_pattern or unwrapped.tag == .object_pattern)
            {
                try self.emitDiagnostic(self.currentSpan(), "Invalid destructuring assignment target", .{});
                return error.ParseError;
            }
        }
        // Unwrap parenthesized expressions: (x), ((x))
        const unwrapped = expressions.unwrapGrouping(self, init);
        switch (unwrapped.tag) {
            .identifier, .member_expr, .computed_member_expr => {
                // `for(let of ...)` and `for(let.a of ...)` are prohibited in for-of:
                // "It is a Syntax Error if the first token of LHS is `let`" (13.7.5.1)
                // Note: `for(let in ...)` IS valid — `let` as identifier in for-in.
                // The `let` prohibition only applies when `let` is the FIRST token (unparenthesized).
                // `for ((let.foo) of bar)` is valid — `(` is the first token, not `let`.
                if (is_for_of and init_tag != .grouping_expr) {
                    var check_node = unwrapped.node;
                    var check_tag = unwrapped.tag;
                    while (check_tag == .member_expr or check_tag == .computed_member_expr) {
                        check_node = self.node_data_ptr[check_node.toInt()].lhs;
                        if (check_node == .none) break;
                        check_tag = self.node_tags_ptr[check_node.toInt()];
                    }
                    if (check_tag == .identifier) {
                        const tok = self.node_main_token_ptr[check_node.toInt()];
                        if (self.tokenTagAt(tok) == .kw_let) {
                            try self.emitDiagnostic(self.currentSpan(), "'let' is not allowed as a for-of binding identifier", .{});
                            return error.ParseError;
                        }
                    }
                }
            },
            .array_pattern, .object_pattern,
            => {},
            .array_literal => {
                try self.validateAssignmentTargetArray(unwrapped.node);
            },
            .object_literal => {
                try self.validateAssignmentTargetObject(unwrapped.node);
            },
            .var_decl, .let_decl, .const_decl => {
                // using/await using not allowed on for-in LHS (spec: only for-of).
                if (!is_for_of and init_tag == .const_decl) {
                    const decl_main = self.node_main_token_ptr[init.toInt()];
                    const decl_tag = self.tokenTagAt(decl_main);
                    if (decl_tag == .identifier and std.mem.eql(u8, self.tokenText(decl_main), "using")) {
                        try self.emitDiagnostic(self.currentSpan(), "The left-hand side of a 'for...in' statement cannot be a 'using' declaration", .{});
                        return error.ParseError;
                    } else if (decl_tag == .kw_await) {
                        try self.emitDiagnostic(self.currentSpan(), "The left-hand side of a 'for...in' statement cannot be an 'await using' declaration", .{});
                        return error.ParseError;
                    }
                }
                // Must have exactly one declarator
                const d = self.node_data_ptr[init.toInt()];
                const count = @intFromEnum(d.rhs) - @intFromEnum(d.lhs);
                if (count != 1) {
                    try self.emitDiagnostic(self.currentSpan(), "for-in/of must have a single binding", .{});
                }
                // using/await-using declarations cannot bind `let`.
                if (!self.is_ts and init_tag == .const_decl) {
                    const decl_main_tok = self.node_main_token_ptr[init.toInt()];
                    const decl_main_tag = self.tokenTagAt(decl_main_tok);
                    const is_using_decl = (decl_main_tag == .identifier and
                        std.mem.eql(u8, self.tokenText(decl_main_tok), "using")) or
                        decl_main_tag == .kw_await;
                    if (is_using_decl) {
                        var names: [8][]const u8 = undefined;
                        var names_n: usize = 0;
                        // Collect binding names from const_decl declarators.
                        const id = self.node_data_ptr[init.toInt()];
                        var di: usize = id.lhs.toInt();
                        while (di < id.rhs.toInt() and di < self.extra_data.items.len and names_n < names.len) : (di += 1) {
                            const dn = NodeIndex.fromInt(self.extra_data.items[di]);
                            if (dn == .none or dn.toInt() >= self.nodes.len) continue;
                            collectBindingName(self, self.node_data_ptr[dn.toInt()].lhs, &names, &names_n);
                        }
                        for (names[0..names_n]) |nm| {
                            if (std.mem.eql(u8, nm, "let")) {
                                try self.emitDiagnostic(self.currentSpan(),
                                    "'let' is not allowed as a 'using' binding name", .{});
                                return error.ParseError;
                            }
                        }
                    }
                }
            },
            .call_expr => {
                // AnnexB: f() as for-in/of LHS permitted in non-strict Script.
                if (self.in_strict or !self.annex_b) {
                    if (!self.is_ts) {
                        try self.emitDiagnostic(self.currentSpan(), "Invalid left-hand side in for-in/of: function call", .{});
                        return error.ParseError;
                    }
                }
            },
            // Arrow functions are never valid as for-in/of LHS (syntax error in all modes).
            .arrow_fn, .async_arrow_fn => {
                try self.emitDiagnostic(self.currentSpan(), "Invalid left-hand side in for-in/of: arrow function", .{});
                return error.ParseError;
            },
            .this_expr, .number_literal, .string_literal, .boolean_literal,
            .null_literal, .add, .subtract, .multiply,
            .new_expr, .unary_plus, .unary_minus,
            .prefix_inc, .prefix_dec, .postfix_inc, .postfix_dec,
            .logical_not, .bitwise_not, .typeof_expr, .void_expr, .delete_expr,
            .conditional, .assign,
            .fn_expr, .class_expr, .template_literal, .tagged_template,
            .logical_or, .logical_and, .bitwise_or, .bitwise_xor, .bitwise_and,
            .strict_equal, .strict_not_equal,
            .regex_literal, .import_meta,
            => {
                // In TS mode, invalid for-in/of LHS is a type error, not syntax error
                if (!self.is_ts) {
                    try self.emitDiagnostic(self.currentSpan(), "Invalid left-hand side in for-in/of", .{});
                    return error.ParseError;
                }
            },
            else => {},
        }
    }

    /// Validate that an array literal is a valid assignment target (destructuring assignment).
    fn validateAssignmentTargetArray(self: *Parser, node: NodeIndex) Error!void {
        const data = self.node_data_ptr[node.toInt()];
        const start_idx = @intFromEnum(data.lhs);
        const end_idx = @intFromEnum(data.rhs);
        var i = start_idx;
        while (i < end_idx) : (i += 1) {
            const elem = NodeIndex.fromInt(self.extra_data.items[i]);
            if (elem == .none) continue;
            try self.validateAssignmentTarget(elem);
        }
    }

    /// Validate that an object literal is a valid assignment target (destructuring assignment).
    fn validateAssignmentTargetObject(self: *Parser, node: NodeIndex) Error!void {
        const data = self.node_data_ptr[node.toInt()];
        const start_idx = @intFromEnum(data.lhs);
        const end_idx = @intFromEnum(data.rhs);
        var i = start_idx;
        while (i < end_idx) : (i += 1) {
            const prop = NodeIndex.fromInt(self.extra_data.items[i]);
            if (prop == .none) continue;
            const prop_tag = self.node_tags_ptr[prop.toInt()];
            // Getter/setter/method definitions are not valid destructuring targets
            if (prop_tag == .getter_def or prop_tag == .setter_def or prop_tag == .method_def or
                prop_tag == .computed_method_def or prop_tag == .computed_getter_def or
                prop_tag == .computed_setter_def)
            {
                try self.emitDiagnostic(self.currentSpan(), "Invalid destructuring target: method definition in pattern", .{});
                return error.ParseError;
            }
            if (prop_tag == .property) {
                const prop_data = self.node_data_ptr[prop.toInt()];
                if (prop_data.rhs != .none) {
                    try self.validateAssignmentTarget(prop_data.rhs);
                }
            }
        }
    }

    /// Validate that a node is a valid simple assignment target.
    fn validateAssignmentTarget(self: *Parser, node: NodeIndex) Error!void {
        if (node == .none) return;
        const tag = self.node_tags_ptr[node.toInt()];
        switch (tag) {
            .identifier, .member_expr, .computed_member_expr,
            .array_pattern, .object_pattern, .assignment_pattern,
            .rest_element, .spread_element,
            => {},
            .array_literal => try self.validateAssignmentTargetArray(node),
            .object_literal => try self.validateAssignmentTargetObject(node),
            .assign => {
                // `a = default` in destructuring is valid
                const data = self.node_data_ptr[node.toInt()];
                try self.validateAssignmentTarget(data.lhs);
            },
            else => {
                if (!self.is_ts) {
                    try self.emitDiagnostic(self.currentSpan(), "Invalid destructuring assignment target", .{});
                    return error.ParseError;
                }
            },
        }
    }

    /// Reject initializers in for-in/of: `for (let x = 1 in y)` is invalid.
    /// Exception (Annex B): `for (var x = expr in y)` is allowed in non-strict mode.
    fn rejectForInOfInitializer(self: *Parser, init: NodeIndex, is_for_in: bool) Error!void {
        if (init == .none) return;
        const init_tag = self.node_tags_ptr[init.toInt()];
        // Variable declarations with initializers
        if (init_tag == .var_decl or init_tag == .let_decl or init_tag == .const_decl) {
            // Annex B: `for (var x = expr in y)` is allowed in non-strict for-in ONLY for
            // simple (identifier) bindings. Destructuring patterns are always rejected.
            if (is_for_in and init_tag == .var_decl and !self.in_strict and !self.is_ts and self.annex_b) {
                // Check that the binding is a simple identifier (not a pattern).
                const init_data = self.node_data_ptr[init.toInt()];
                if (init_data.lhs.toInt() + 1 == init_data.rhs.toInt()) {
                    const decl_node = NodeIndex.fromInt(self.extra_data.items[init_data.lhs.toInt()]);
                    if (decl_node != .none and self.node_tags_ptr[decl_node.toInt()] == .declarator) {
                        const binding = self.node_data_ptr[decl_node.toInt()].lhs;
                        if (binding != .none and self.node_tags_ptr[binding.toInt()] == .identifier) {
                            return; // Simple binding: allow via AnnexB
                        }
                    }
                }
            }
            const init_data = self.node_data_ptr[init.toInt()];
            const range = ast.SubRange{
                .start = @intFromEnum(init_data.lhs),
                .end = @intFromEnum(init_data.rhs),
            };
            const decl_indices = self.extra_data.items[range.start..range.end];
            for (decl_indices) |decl_idx| {
                const decl_data = self.node_data_ptr[@intCast(decl_idx)];
                if (decl_data.rhs != .none) {
                    try self.emitDiagnostic(self.currentSpan(), "for-in/of loop variable cannot have an initializer", .{});
                    return;
                }
            }
        }
    }

    /// Parse the condition, update, and body parts of a standard `for` loop.
    /// `init` is .none if there was no initializer.
    pub fn parseForRest(self: *Parser, for_tok: TokenIndex, init: NodeIndex) Error!NodeIndex {
        const loop_ev = try self.emitLoopOpen(.@"for", .none);
        // condition (optional)
        const condition: NodeIndex = if (self.peek() != .semicolon)
            try self.parseExpression()
        else
            .none;
        _ = try self.expect(.semicolon);
        try self.emitLoopTestEnd(.@"for", .none);

        // update (optional)
        const update: NodeIndex = if (self.peek() != .r_paren)
            try self.parseExpression()
        else
            .none;
        _ = try self.expect(.r_paren);

        try self.emitBranchOpen(.none);
        const body = try self.parseNonDeclStatement();
        if (!self.in_strict and isLabelledFunction(self, body)) {
            try self.emitDiagnostic(self.currentSpan(), "Labeled function declarations are not allowed in loop or if-statement bodies", .{});
        }
        try self.emitBranchClose(.none);
        try self.emitLoopBodyEnd(.@"for", .none);
        try self.emitLoopClose(.@"for", .none);

        const extra = try self.addExtra(ast.ForData, .{
            .init = init,
            .condition = condition,
            .update = update,
        });
        const for_node = try self.addNode(.{
            .tag = .for_stmt,
            .main_token = for_tok,
            .data = .{
                .lhs = NodeIndex.fromInt(extra),
                .rhs = body,
            },
        });
        self.patchEventNode(loop_ev, for_node);
        return for_node;
    }

    /// Parse `switch (expr) { case/default }`.
    pub fn parseSwitchStatement(self: *Parser) Error!NodeIndex {
        const switch_tok = self.advance(); // eat 'switch'
        _ = try self.expect(.l_paren);
        const discriminant = try self.parseExpression();
        _ = try self.expect(.r_paren);
        _ = try self.expect(.l_brace);

        const prev_in_switch = self.in_switch;
        self.in_switch = true;
        defer self.in_switch = prev_in_switch;

        const scratch_top = self.scratch.items.len;
        defer self.scratch.shrinkRetainingCapacity(scratch_top);

        // Switch opens a lexical scope — let/const declared inside any case
        // is visible across all cases (matches ESLint scope model).
        const switch_scope_ev = try self.emitScopeOpen(.switch_stmt, .none);
        const switch_ev = try self.emitSwitchOpen(false, .none);
        var has_default = false;
        while (self.peek() != .r_brace and !self.isAtEnd()) {
            if (self.peek() == .kw_default) {
                if (has_default) {
                    try self.emitDiagnostic(self.currentSpan(), "Duplicate default clause in switch", .{});
                }
                has_default = true;
            }
            const case_node = try self.parseSwitchCase();
            try self.scratchPush(case_node);
        }
        if (self.emit_scope_events and has_default)
            self.ev_ptr[switch_ev].aux = 1;
        const switch_close_ev = try self.emitSwitchClose(.none);
        try self.emitScopeClose(.none);

        _ = try self.expect(.r_brace);

        const cases = self.scratch.items[scratch_top..];
        const range = try self.listToSubRange(cases);


        const range_extra = try self.addExtra(SubRange, .{
            .start = range.start,
            .end = range.end,
        });
        const switch_node = try self.addNode(.{
            .tag = .switch_stmt,
            .main_token = switch_tok,
            .data = .{
                .lhs = discriminant,
                .rhs = NodeIndex.fromInt(range_extra),
            },
        });
        self.patchScopeOpenNode(switch_scope_ev, switch_node);
        self.patchEventNode(switch_ev, switch_node);
        self.patchEventNode(switch_close_ev, switch_node);
        return switch_node;
    }

    /// Parse a single `case expr:` or `default:` clause with its consequent statements.
    pub fn parseSwitchCase(self: *Parser) Error!NodeIndex {
        if (self.eat(.kw_default)) |default_tok| {
            _ = try self.expect(.colon);
            const case_start_ev = try self.emitSwitchCaseStart(true, .none);

            const scratch_top = self.scratch.items.len;
            defer self.scratch.shrinkRetainingCapacity(scratch_top);

            const prev_in_case_clause = self.in_case_clause;
            self.in_case_clause = true;
            defer self.in_case_clause = prev_in_case_clause;

            while (true) {
                const tsc = self.peek();
                if (tsc == .kw_case or tsc == .kw_default or tsc == .r_brace or tsc == .eof) break;
                const stmt = self.parseStatement() catch |err| switch (err) {
                    error.ParseError => {
                        self.synchronize();
                        try self.pushErrorNode();
                        continue;
                    },
                    error.OutOfMemory => return error.OutOfMemory,
                };
                try self.scratchPush(stmt);
            }

            const stmts = self.scratch.items[scratch_top..];
            const range = try self.listToSubRange(stmts);

            const range_extra = try self.addExtra(SubRange, .{
                .start = range.start,
                .end = range.end,
            });
            const default_node = try self.addNode(.{
                .tag = .switch_default,
                .main_token = default_tok,
                .data = .{
                    .lhs = .none,
                    .rhs = NodeIndex.fromInt(range_extra),
                },
            });
            self.patchEventNode(case_start_ev, default_node);
            try self.emitSwitchCaseEnd(default_node);
            return default_node;
        }

        const case_tok = try self.expect(.kw_case);
        const test_expr = try self.parseExpression();
        _ = try self.expect(.colon);
        const case_start_ev2 = try self.emitSwitchCaseStart(false, .none);

        const scratch_top = self.scratch.items.len;
        defer self.scratch.shrinkRetainingCapacity(scratch_top);

        const prev_in_case_clause2 = self.in_case_clause;
        self.in_case_clause = true;
        defer self.in_case_clause = prev_in_case_clause2;

        while (true) {
            const tsc2 = self.peek();
            if (tsc2 == .kw_case or tsc2 == .kw_default or tsc2 == .r_brace or tsc2 == .eof) break;
            const stmt = self.parseStatement() catch |err| switch (err) {
                error.ParseError => {
                    self.synchronize();
                    try self.pushErrorNode();
                    continue;
                },
                error.OutOfMemory => return error.OutOfMemory,
            };
            try self.scratchPush(stmt);
        }

        const stmts = self.scratch.items[scratch_top..];
        const range = try self.listToSubRange(stmts);

        const range_extra = try self.addExtra(SubRange, .{
            .start = range.start,
            .end = range.end,
        });
        const case_node = try self.addNode(.{
            .tag = .switch_case,
            .main_token = case_tok,
            .data = .{
                .lhs = test_expr,
                .rhs = NodeIndex.fromInt(range_extra),
            },
        });
        self.patchEventNode(case_start_ev2, case_node);
        try self.emitSwitchCaseEnd(case_node);
        return case_node;
    }

    /// Parse `return [expr];` (expr optional if semicolon/newline/}/eof follows).
    pub fn parseReturnStatement(self: *Parser) Error!NodeIndex {
        const ret_tok = self.advance(); // eat 'return'

        const allows_global_return = self.global_return and !self.is_module and !self.in_static_block;
        // TypeScript doesn't emit TS1108 for `return` inside a `with` body.
        const ts_in_with = self.is_ts and self.in_with;
        if (!self.in_function and !ts_in_with and !allows_global_return) {
            try self.emitDiagnosticAtToken(ret_tok, "'return' outside of function", .{});
        }

        // ASI: return with no value is allowed if followed by newline, }, or eof.
        const expr: NodeIndex = if (self.peek() == .semicolon or
            self.peek() == .r_brace or
            self.peek() == .eof or
            self.isOnNewLine())
            .none
        else
            try self.parseExpression();

        try self.expectSemicolon();
        const node = try self.addNode(.{
            .tag = .return_stmt,
            .main_token = ret_tok,
            .data = .{ .lhs = expr, .rhs = .none },
        });
        try self.emitTerminator(.@"return", node);
        return node;
    }

    /// Parse `throw expr;` (NO ASI between throw and expr).
    pub fn parseThrowStatement(self: *Parser) Error!NodeIndex {
        const throw_tok = self.advance(); // eat 'throw'

        // No line terminator allowed between `throw` and the expression.
        if (self.isOnNewLine()) {
            try self.emitDiagnosticAtToken(throw_tok, "no line break is allowed between 'throw' and its expression", .{});
        }

        const throw_next = self.peek();
        if (throw_next == .semicolon or throw_next == .r_brace or throw_next == .eof) {
            try self.emitDiagnosticAtToken(throw_tok, "'throw' must be followed by an expression", .{});
            try self.expectSemicolon();
            const node = try self.addNode(.{
                .tag = .throw_stmt,
                .main_token = throw_tok,
                .data = .{ .lhs = .none, .rhs = .none },
            });
            try self.emitTerminator(.@"throw", node);
            return node;
        }

        const expr = try self.parseExpression();
        try self.expectSemicolon();

        const node = try self.addNode(.{
            .tag = .throw_stmt,
            .main_token = throw_tok,
            .data = .{ .lhs = expr, .rhs = .none },
        });
        try self.emitTerminator(.@"throw", node);
        return node;
    }

    /// Parse `break [label];`.
    pub fn parseBreakStatement(self: *Parser) Error!NodeIndex {
        const break_tok = self.advance(); // eat 'break'

        // Check if there's a label — `break label` is valid in any labeled block
        const has_label = self.peek() == .identifier and !self.isOnNewLine();

        // `break` without label requires loop or switch context
        if (!has_label and !self.in_loop and !self.in_switch) {
            try self.emitDiagnosticAtToken(break_tok, "'break' outside of loop or switch", .{});
        }

        // Label must be on the same line (no ASI between break and label).
        if (self.peek() == .identifier and !self.isOnNewLine()) {
            const label_tok = self.advance();
            // Create the label node BEFORE consuming `;` so its end_tok
            // records only the identifier (rules report on node.label range).
            const label_node = try self.addNode(.{
                .tag = .property_ident,
                .main_token = label_tok,
                .data = .{ .lhs = .none, .rhs = .none },
            });
            const label_name = try self.identifierName(label_tok);
            // Validate break label target.
            {
                var found = false;
                {
                    const stack = self.ts_label_stack;
                    var i: u32 = 0;
                    while (i < self.ts_label_count) : (i += 1) {
                        if (std.mem.eql(u8, stack[i].name, label_name)) {
                            if (self.ts_label_fn_depth > stack[i].fn_depth) {
                                if (self.is_ts) {
                                    try self.emitDiagnosticAtToken(label_tok, "Jump target cannot cross function boundary", .{});
                                } else {
                                    try self.emitDiagnosticAtToken(label_tok, "'break' target label cannot be inside a function", .{});
                                    return error.ParseError;
                                }
                            }
                            found = true;
                            break;
                        }
                    }
                }
                if (!found and !self.is_ts) {
                    try self.emitDiagnosticAtToken(label_tok, "Undefined label '{s}'", .{label_name});
                    return error.ParseError;
                } else if (!found and self.is_ts) {
                    try self.emitDiagnosticAtToken(label_tok, "A 'break' statement can only jump to a label of an enclosing statement", .{});
                }
            }
            try self.expectSemicolon();
            const node = try self.addNode(.{
                .tag = .break_label,
                .main_token = break_tok,
                .data = .{
                    .lhs = label_node,
                    .rhs = .none,
                },
            });
            try self.emitTerminator(.@"break", node);
            return node;
        }

        try self.expectSemicolon();
        const node = try self.addNode(.{
            .tag = .break_stmt,
            .main_token = break_tok,
            .data = .{ .lhs = .none, .rhs = .none },
        });
        try self.emitTerminator(.@"break", node);
        return node;
    }

    /// Parse `continue [label];`.
    pub fn parseContinueStatement(self: *Parser) Error!NodeIndex {
        const cont_tok = self.advance(); // eat 'continue'

        if (!self.in_loop) {
            try self.emitDiagnosticAtToken(cont_tok, "'continue' outside of loop", .{});
        }

        // Label must be on the same line (no ASI between continue and label).
        if (self.peek() == .identifier and !self.isOnNewLine()) {
            const label_tok = self.advance();
            // Create the label node BEFORE consuming `;` so its end_tok
            // records only the identifier.
            const label_node = try self.addNode(.{
                .tag = .property_ident,
                .main_token = label_tok,
                .data = .{ .lhs = .none, .rhs = .none },
            });
            const label_name = try self.identifierName(label_tok);
            // Validate continue label target.
            {
                var found = false;
                var is_loop_target = false;
                {
                    const stack = self.ts_label_stack;
                    var i: u32 = 0;
                    while (i < self.ts_label_count) : (i += 1) {
                        if (std.mem.eql(u8, stack[i].name, label_name)) {
                            if (self.ts_label_fn_depth > stack[i].fn_depth) {
                                if (self.is_ts) {
                                    try self.emitDiagnosticAtToken(label_tok, "Jump target cannot cross function boundary", .{});
                                } else {
                                    try self.emitDiagnosticAtToken(label_tok, "'continue' target label cannot be inside a function", .{});
                                    return error.ParseError;
                                }
                            }
                            found = true;
                            is_loop_target = stack[i].is_loop;
                            break;
                        }
                    }
                }
                if (!found and !self.is_ts) {
                    try self.emitDiagnosticAtToken(label_tok, "Undefined label '{s}'", .{label_name});
                    return error.ParseError;
                } else if (!found and self.is_ts) {
                    try self.emitDiagnosticAtToken(label_tok, "A 'continue' statement can only jump to a label of an enclosing iteration statement", .{});
                } else if (found and !is_loop_target and !self.is_ts) {
                    try self.emitDiagnosticAtToken(label_tok, "'continue' must refer to an enclosing iteration statement", .{});
                    return error.ParseError;
                }
            }
            try self.expectSemicolon();
            const node = try self.addNode(.{
                .tag = .continue_label,
                .main_token = cont_tok,
                .data = .{
                    .lhs = label_node,
                    .rhs = .none,
                },
            });
            try self.emitTerminator(.@"continue", node);
            return node;
        }

        try self.expectSemicolon();
        const node = try self.addNode(.{
            .tag = .continue_stmt,
            .main_token = cont_tok,
            .data = .{ .lhs = .none, .rhs = .none },
        });
        try self.emitTerminator(.@"continue", node);
        return node;
    }

    /// Parse `label: statement`.
    pub fn parseLabeledStatement(self: *Parser) Error!NodeIndex {
        const label_tok = self.advance(); // eat identifier (the label)
        // Check for contextual keyword labels that are restricted in certain contexts.
        const label_raw_tag = self.tokenTagAt(label_tok);
        if (label_raw_tag == .kw_await and !self.is_ts) {
            if (self.in_async or self.is_module or (self.in_static_block and !self.in_function)) {
                try self.emitDiagnosticAtToken(label_tok, "'await' cannot be used as a label in this context", .{});
                return error.ParseError;
            }
        }
        if (label_raw_tag == .kw_yield and !self.is_ts) {
            if (self.in_generator or self.in_strict) {
                try self.emitDiagnosticAtToken(label_tok, "'yield' cannot be used as a label in this context", .{});
                return error.ParseError;
            }
        }
        if (label_raw_tag == .escaped_keyword) {
            const text = self.tokenText(label_tok);
            var resolved_buf: [256]u8 = undefined;
            if (resolveUnicodeEscapesParser(text, &resolved_buf)) |resolved| {
                if (isAlwaysReservedStr(resolved) or
                    (self.in_strict and isStrictReservedStr(resolved)) or
                    (!self.is_ts and std.mem.eql(u8, resolved, "await") and
                        (self.in_async or self.is_module or (self.in_static_block and !self.in_function))) or
                    (std.mem.eql(u8, resolved, "yield") and (self.in_generator or self.in_strict)))
                {
                    try self.emitDiagnosticAtToken(label_tok, "escaped reserved word cannot be used as a label", .{});
                    return error.ParseError;
                }
            }
        }
        // Create the label node BEFORE consuming `:` so its end_tok records
        // only the identifier. Otherwise rules reporting on node.label (e.g.
        // no-unused-labels) get endColumn past the colon.
        const label_node = try self.addNode(.{
            .tag = .property_ident,
            .main_token = label_tok,
            .data = .{ .lhs = .none, .rhs = .none },
        });
        _ = try self.expect(.colon); // eat ':'

        const label_name = try self.identifierName(label_tok);

        // Duplicate label check — always a SyntaxError per spec (not strict-only).
        {
            {
                const stack = self.ts_label_stack;
                var i: u32 = 0;
                while (i < self.ts_label_count) : (i += 1) {
                    if (std.mem.eql(u8, stack[i].name, label_name)) {
                        try self.emitDiagnostic(self.currentSpan(), "Duplicate label", .{});
                        if (!self.is_ts) return error.ParseError;
                        break;
                    }
                }
            }
        }

        // Push label onto stack for scope tracking (break/continue validation, dup detection).
        const prev_label_count = self.ts_label_count;
        // Determine if the label transitively wraps an iteration statement by looking ahead
        // through any chained labels (e.g. `a: b: c: while(...)` → a is a loop label).
        const is_loop_label_for_push = self.peeksAtIterationStmt();
        // Grow the label stack on demand (doubling from 32) — never silently
        // drop a label past a fixed cap (#19). The slice only grows; the live
        // depth is ts_label_count, which is saved/restored by callers.
        if (self.ts_label_count == self.ts_label_stack.len) {
            const new_cap: usize = if (self.ts_label_stack.len == 0) 32 else self.ts_label_stack.len * 2;
            self.ts_label_stack = try self.gpa.realloc(self.ts_label_stack, new_cap);
        }
        self.ts_label_stack[self.ts_label_count] = .{
            .name = label_name,
            .fn_depth = self.ts_label_fn_depth,
            .is_loop = is_loop_label_for_push,
        };
        self.ts_label_count += 1;
        defer self.ts_label_count = prev_label_count;

        // Labeled declarations are mostly forbidden
        // In TS mode, TypeScript allows labeled declarations (TS1344 is a semantic warning).
        switch (self.peek()) {
            .kw_class => {
                if (!self.is_ts) {
                    try self.emitDiagnostic(self.currentSpan(), "class declaration not allowed after label", .{});
                    return error.ParseError;
                }
            },
            .kw_const => {
                if (!self.is_ts) {
                    try self.emitDiagnostic(self.currentSpan(), "lexical declaration not allowed after label", .{});
                    return error.ParseError;
                }
            },
            .kw_var => {
                // TS1344: TypeScript considers label on var/lex declaration a semantic error.
                // We allow it at parse time (TypeScript parses it successfully).
            },
            .kw_let => {
                const next = self.peekAt(1);
                // `let [` is always forbidden after a label: either a lex decl (not allowed)
                // or an ExpressionStatement starting with `let [` (blocked by lookahead restriction).
                if (next == .l_bracket) {
                    try self.emitDiagnostic(self.currentSpan(), "lexical declaration not allowed after label", .{});
                    return error.ParseError;
                }
                const is_decl = blk: {
                    if (self.in_strict) break :blk true;
                    const could_be_binding = (next == .identifier or next == .l_brace or next.isKeyword());
                    break :blk could_be_binding and !self.hasNewLineBetween(self.tokIdx(), @intCast(self.tok_i + 1));
                };
                if (is_decl and !self.is_ts) {
                    try self.emitDiagnostic(self.currentSpan(), "lexical declaration not allowed after label", .{});
                    return error.ParseError;
                }
                // `let` is an identifier expression — fall through to parseStatement
            },
            .kw_function => {
                if (!self.is_ts) {
                    if (self.peekAt(1) == .asterisk) {
                        try self.emitDiagnostic(self.currentSpan(), "generator declaration not allowed after label", .{});
                        return error.ParseError;
                    }
                    if (self.in_strict or !self.annex_b) {
                        try self.emitDiagnostic(self.currentSpan(), "In non-strict mode code, functions can only be declared at top level or inside a block", .{});
                        return error.ParseError;
                    }
                }
                // In TS mode: TypeScript allows labeled function/generator declarations
                // (emits TS1344 as a semantic warning, not a parse error).
            },
            .kw_async => {
                // `async function` and `async function*` are not allowed in labeled position.
                if (!self.is_ts and self.peekAt(1) == .kw_function and
                    !self.hasNewLineBetween(self.tokIdx(), @intCast(self.tok_i + 1)))
                {
                    try self.emitDiagnostic(self.currentSpan(), "async function declaration not allowed after label", .{});
                    return error.ParseError;
                }
            },
            .kw_await => {
                // `await using x = ...` is a declaration, not allowed after label.
                if (!self.is_ts and self.peekAt(1) == .identifier and
                    std.mem.eql(u8, self.tokenText(@intCast(self.tok_i + 1)), "using") and
                    !self.hasNewLineBetween(self.tokIdx(), @intCast(self.tok_i + 1)))
                {
                    try self.emitDiagnostic(self.currentSpan(), "'await using' declaration not allowed after label", .{});
                    return error.ParseError;
                }
            },
            .identifier => {
                // `using x = ...` is a declaration, not allowed after label.
                if (!self.is_ts and std.mem.eql(u8, self.tokenText(self.tokIdx()), "using")) {
                    const next = self.peekAt(1);
                    if ((next == .identifier or next == .kw_let) and
                        !self.hasNewLineBetween(self.tokIdx(), @intCast(self.tok_i + 1)))
                    {
                        try self.emitDiagnostic(self.currentSpan(), "'using' declaration not allowed after label", .{});
                        return error.ParseError;
                    }
                }
            },
            .kw_import, .kw_export => {
                try self.emitDiagnostic(self.currentSpan(), "import/export not allowed after label", .{});
                return error.ParseError;
            },
            else => {},
        }

        const is_loop_label = switch (self.peek()) {
            .kw_while, .kw_for, .kw_do => true,
            else => false,
        };
        // Emit before parsing body so loop_open fires while pending_label is set.
        // We pass label_node (property_ident) — event_resolver reads label text from it.
        _ = try self.emitLabelOpen(is_loop_label, label_node);

        // `lbl: let\n x` — a LexicalDeclaration is not a valid LabelledItem, so ASI
        // fires after `let` (the labeled body is just the `let` identifier
        // expression). Parse it directly, not via parseStatement, which now treats
        // `let\n <id>` as a declaration in statement-list context (#59).
        const stmt = blk: {
            if (!self.in_strict and self.peek() == .kw_let) {
                const ln = self.peekAt(1);
                if ((ln == .identifier or ln == .escaped_keyword or ln == .l_bracket) and
                    self.hasNewLineBetween(self.tokIdx(), @intCast(self.tok_i + 1)))
                {
                    break :blk try self.parseExprOrLabeledStatement();
                }
            }
            break :blk try self.parseStatement();
        };

        const node = try self.addNode(.{
            .tag = .labeled_stmt,
            .main_token = label_tok,
            .data = .{
                .lhs = stmt,
                .rhs = label_node,
            },
        });
        try self.emitLabelClose(is_loop_label, node);
        return node;
    }

    /// Parse `try { } [catch (e) { }] [finally { }]`.
    pub fn parseTryStatement(self: *Parser) Error!NodeIndex {
        const try_tok = self.advance(); // eat 'try'
        // Look ahead for finalizer (determines has_finalizer for try_open event).
        // We don't have a single-token lookahead that can see past `catch { ... }`,
        // so we pre-count: a finalizer flag patched in after parsing.
        const try_ev = try self.emitTryOpen(false, .none);
        try self.emitBranchOpen(.none); // keep branch compatibility for node_reachable
        const prev_in_try_body = self.in_try_body;
        self.in_try_body = true;
        errdefer self.in_try_body = prev_in_try_body; // restore if the body parse errors
        const block = try self.parseBlockStatement();
        self.in_try_body = prev_in_try_body;
        try self.emitTryBodyEnd(.none);

        var catch_node: NodeIndex = .none;
        var finally_body: NodeIndex = .none;

        // Parse catch clause — emit it as a real catch_clause node so JS code
        // gets a stable NodeView (required for ESLint identity checks).
        if (self.eat(.kw_catch)) |catch_tok| {
            try self.emitBranchElse(.none);
            const try_catch_ev = try self.emitTryCatchStart(.none);
            const catch_scope_ev = try self.emitScopeOpen(.catch_clause, .none);
            var catch_param: NodeIndex = .none;
            if (self.eat(.l_paren)) |_| {
                catch_param = try self.parseBindingPattern();
                // TypeScript: catch clause can have a type annotation: `catch (e: unknown)`
                // TS1196: only `any` and `unknown` are allowed.
                if (self.is_ts and self.peek() == .colon) {
                    const colon_tok = self.advance(); // eat ':'
                    const type_tok = self.tokIdx();
                    const type_node = try @import("typescript.zig").parseType(self);
                    // Wrap in a ts_type_annotation node and attach it to the catch
                    // binding's identifier (same treatment as variable/parameter
                    // bindings), so consumers can recover the `: any` / `: unknown`
                    // annotation instead of it being silently discarded.
                    const type_ann = try self.addNode(.{
                        .tag = .ts_type_annotation,
                        .main_token = colon_tok,
                        .data = .{ .lhs = type_node, .rhs = .none },
                    });
                    if (catch_param != .none and
                        self.node_tags_ptr[catch_param.toInt()] == .identifier)
                    {
                        self.node_data_ptr[catch_param.toInt()].rhs = type_ann;
                        // Extend the identifier range through the annotation so rules
                        // reporting `node: identifier` get the full typed span.
                        self.node_end_toks[catch_param.toInt()] = self.lastConsumedToken();
                    }
                    // Check if the type is `any` or `unknown` — only those are valid.
                    const tok_tag = self.tokenTagAt(type_tok);
                    const tok_text = if (tok_tag == .identifier) self.tokenText(type_tok) else "";
                    const is_any = tok_tag == .identifier and std.mem.eql(u8, tok_text, "any");
                    const is_unknown = tok_tag == .identifier and std.mem.eql(u8, tok_text, "unknown");
                    if (!is_any and !is_unknown) {
                        try self.emitDiagnosticAtToken(type_tok,
                            "Catch clause variable type annotation must be 'any' or 'unknown' if specified", .{});
                    }
                }
                try self.emitDeclaresFromPattern(catch_param, .catch_param);
                _ = try self.expect(.r_paren);
            }
            const catch_body = try self.parseBlockStatement();
            try self.emitScopeClose(.none);
            catch_node = try self.addNode(.{
                .tag = .catch_clause,
                .main_token = catch_tok,
                .data = .{ .lhs = catch_param, .rhs = catch_body },
            });
            self.patchScopeOpenNode(catch_scope_ev, catch_node);
            self.patchEventNode(try_catch_ev, catch_node);
            try self.emitTryCatchEnd(catch_node);
        }
        try self.emitBranchClose(.none);

        // Parse finally clause
        if (self.eat(.kw_finally)) |_| {
            const try_finally_ev = try self.emitTryFinallyStart(.none);
            // Mark has_finalizer retroactively on the try_open event.
            if (self.emit_scope_events)
                self.ev_ptr[try_ev].aux = 1;
            finally_body = try self.parseBlockStatement();
            self.patchEventNode(try_finally_ev, finally_body);
        }

        // Must have at least catch or finally.
        if (catch_node == .none and finally_body == .none) {
            try self.emitDiagnosticAtToken(try_tok, "'try' must be followed by 'catch' or 'finally'", .{});
        }

        const extra = try self.addExtra(ast.TryData, .{
            .catch_node = catch_node,
            .finally_body = finally_body,
        });

        const try_node = try self.addNode(.{
            .tag = .try_stmt,
            .main_token = try_tok,
            .data = .{
                .lhs = block,
                .rhs = NodeIndex.fromInt(extra),
            },
        });
        self.patchEventNode(try_ev, try_node);
        try self.emitTryClose(try_node);
        return try_node;
    }

    /// Parse `debugger;`.
    pub fn parseDebuggerStatement(self: *Parser) Error!NodeIndex {
        const dbg_tok = self.advance(); // eat 'debugger'
        try self.expectSemicolon();
        return self.addNode(.{
            .tag = .debugger_stmt,
            .main_token = dbg_tok,
            .data = .{ .lhs = .none, .rhs = .none },
        });
    }

    /// Parse `with (expr) stmt`.
    pub fn parseWithStatement(self: *Parser) Error!NodeIndex {
        // In TS mode, only emit the strict-mode 'with' error when strict mode comes from
        // a top-level "use strict" directive or ES module (in_function = false).  Class
        // bodies set in_strict = true but TypeScript handles that with TS1101 semantically.
        if (self.in_strict and (!self.is_ts or !self.in_function)) {
            try self.emitDiagnostic(self.currentSpan(), "'with' statements are not allowed in strict mode", .{});
            // Continue parsing to avoid cascading failures
        } else if (self.is_ts and self.in_async and self.in_function) {
            // TS1300: 'with' is not allowed inside an explicit async function body.
            // Note: in_async is true by default for all TS files (to allow top-level await),
            // so we also require in_function to distinguish async function bodies from top-level.
            try self.emitDiagnostic(self.currentSpan(), "'with' statements are not allowed in an async function block", .{});
        }
        const with_tok = self.advance(); // eat 'with'
        _ = try self.expect(.l_paren);
        const object = try self.parseExpression();
        _ = try self.expect(.r_paren);
        const with_scope_ev = try self.emitScopeOpen(.with_stmt, .none);
        const prev_in_with = self.in_with;
        self.in_with = true;
        defer self.in_with = prev_in_with;
        const body = try self.parseNonDeclStatement();
        if (!self.in_strict and isLabelledFunction(self, body)) {
            try self.emitDiagnostic(self.currentSpan(), "Labeled function declarations are not allowed in loop or if-statement bodies", .{});
        }
        try self.emitScopeClose(.none);

        const with_node = try self.addNode(.{
            .tag = .with_stmt,
            .main_token = with_tok,
            .data = .{
                .lhs = object,
                .rhs = body,
            },
        });
        self.patchScopeOpenNode(with_scope_ev, with_node);
        return with_node;
    }

    // ────────────────────────────────────────────────────────────
    // Declaration parsers
    // ────────────────────────────────────────────────────────────

    /// Parse `var/let/const declarators` with trailing semicolon.
    pub fn parseVariableDeclaration(self: *Parser) Error!NodeIndex {
        const decl_tok = self.advance(); // eat var/let/const
        const decl_tag: TokenTag = self.tokenTagAt(decl_tok);
        const is_const = decl_tag == .kw_const;
        // In TS mode, `const x;` is valid without initializer when in an ambient context
        // (`declare const x;`, inside `declare namespace { ... }`, etc.)
        const is_ts_ambient = self.is_ts and is_const and self.in_ts_ambient;

        const tag: Node.Tag = switch (decl_tag) {
            .kw_var => .var_decl,
            .kw_let => .let_decl,
            .kw_const => .const_decl,
            else => unreachable,
        };
        const binding_kind: BindingKindU8 = switch (decl_tag) {
            .kw_var => .@"var",
            .kw_let => .let,
            .kw_const => .@"const",
            else => unreachable,
        };

        // "let" as a binding name in let/const declaration is always invalid
        if ((decl_tag == .kw_let or decl_tag == .kw_const) and
            (self.peek() == .kw_let or (self.peek() == .escaped_keyword and self.tokenNameIs(self.tokIdx(), "let"))))
        {
            try self.emitDiagnostic(self.currentSpan(), "'let' is not allowed as a variable name in lexical declarations", .{});
            return error.ParseError;
        }

        const scratch_top = self.scratch.items.len;
        defer self.scratch.shrinkRetainingCapacity(scratch_top);

        const prev_lex = self.in_lexical_decl;
        self.in_lexical_decl = (decl_tag == .kw_let or decl_tag == .kw_const);
        defer self.in_lexical_decl = prev_lex;

        // Parse first declarator (required)
        const first = try self.parseDeclaratorConst(is_const, is_ts_ambient);
        try self.scratchPush(first);
        try self.emitDeclareFromDeclarator(first, binding_kind);

        // Parse additional declarators separated by commas
        while (self.eat(.comma) != null) {
            const decl = try self.parseDeclaratorConst(is_const, is_ts_ambient);
            try self.scratchPush(decl);
            try self.emitDeclareFromDeclarator(decl, binding_kind);
        }

        // Consume semicolon BEFORE creating the node so the range includes it
        try self.expectSemicolon();

        const decls = self.scratch.items[scratch_top..];
        const range = try self.listToSubRange(decls);

        return self.addNode(.{
            .tag = tag,
            .main_token = decl_tok,
            .data = .{
                .lhs = NodeIndex.fromInt(range.start),
                .rhs = NodeIndex.fromInt(range.end),
            },
        });
    }

    /// Parse `var/let/const declarators` without consuming trailing semicolon.
    /// Used by for-loop head parsing.
    pub fn parseVariableDeclarationNoSemicolon(self: *Parser) Error!NodeIndex {
        const decl_tok = self.advance(); // eat var/let/const
        const decl_tag: TokenTag = self.tokenTagAt(decl_tok);
        const is_const = decl_tag == .kw_const;
        const is_ts_ambient = self.is_ts and is_const and self.in_ts_ambient;

        const tag: Node.Tag = switch (decl_tag) {
            .kw_var => .var_decl,
            .kw_let => .let_decl,
            .kw_const => .const_decl,
            else => unreachable,
        };
        const binding_kind: BindingKindU8 = switch (decl_tag) {
            .kw_var => .@"var",
            .kw_let => .let,
            .kw_const => .@"const",
            else => unreachable,
        };

        // "let" as a binding name in let/const declaration is always invalid
        if ((decl_tag == .kw_let or decl_tag == .kw_const) and
            (self.peek() == .kw_let or (self.peek() == .escaped_keyword and self.tokenNameIs(self.tokIdx(), "let"))))
        {
            try self.emitDiagnostic(self.currentSpan(), "'let' is not allowed as a variable name in lexical declarations", .{});
            return error.ParseError;
        }

        const scratch_top = self.scratch.items.len;
        defer self.scratch.shrinkRetainingCapacity(scratch_top);

        const prev_lex = self.in_lexical_decl;
        self.in_lexical_decl = (decl_tag == .kw_let or decl_tag == .kw_const);
        defer self.in_lexical_decl = prev_lex;

        // Parse first declarator (required)
        const first = try self.parseDeclaratorConst(is_const, is_ts_ambient);
        try self.scratchPush(first);
        try self.emitDeclareFromDeclarator(first, binding_kind);

        // Parse additional declarators separated by commas
        while (self.eat(.comma) != null) {
            const decl = try self.parseDeclaratorConst(is_const, is_ts_ambient);
            try self.scratchPush(decl);
            try self.emitDeclareFromDeclarator(decl, binding_kind);
        }

        const decls = self.scratch.items[scratch_top..];
        const range = try self.listToSubRange(decls);

        return self.addNode(.{
            .tag = tag,
            .main_token = decl_tok,
            .data = .{
                .lhs = NodeIndex.fromInt(range.start),
                .rhs = NodeIndex.fromInt(range.end),
            },
        });
    }

    /// Parse `binding [: Type] = init`, with optional const-requires-initializer check.
    fn parseDeclaratorConst(self: *Parser, is_const: bool, is_ts_ambient: bool) Error!NodeIndex {
        const main_tok: u32 = self.tokIdx();
        const binding = try self.parseBindingPattern();

        // TS definite assignment: `let x!;` or `let x!: Type;`
        const had_definite_bang = self.is_ts and self.eat(.bang) != null;
        const type_annotation = try self.parseOptionalTypeAnnotation();

        // Attach type annotation to identifier binding (structurally derivable).
        if (type_annotation != .none) {
            const binding_tag = self.node_tags_ptr[binding.toInt()];
            if (binding_tag == .identifier) {
                self.node_data_ptr[binding.toInt()].rhs = type_annotation;
                // Extend identifier range through the type annotation so rules
                // that report `node: identifier` get the full typed span.
                // (Same treatment as parameter identifiers at parseParam.)
                self.node_end_toks[binding.toInt()] = self.lastConsumedToken();
                // The annotation now lives in the identifier's data.rhs, so its
                // parent is derivable by buildParentsOnly — no fixup needed.
            }
        }

        // Optional initializer.  If the binding is a simple identifier, snapshot
        // its name so named fn/class expressions inside the init can detect the
        // matching-name case (ESLint's fn_expr_exceptions rule).
        const saved_decl_name = self.decl_name_text;
        if (self.emit_scope_events and binding != .none) {
            if (self.node_tags_ptr[binding.toInt()] == .identifier) {
                self.decl_name_text = self.tokenText(self.node_main_token_ptr[binding.toInt()]);
            }
        }
        defer self.decl_name_text = saved_decl_name;

        // TS1263: `let x! = value` — definite assignment assertion with initializer is invalid.
        if (had_definite_bang and self.peek() == .equal) {
            try self.emitDiagnostic(self.currentSpan(), "Declarations with initializers cannot also have definite assignment assertions", .{});
        }

        const init: NodeIndex = if (self.eat(.equal) != null)
            try self.parseOutsideLexicalDecl()
        else
            .none;

        // Cover-grammar: `{x = 1}` shorthand-with-default is only valid as
        // destructuring pattern. As an initializer expression it's invalid.
        if (init != .none) try self.validateNoCoverInitName(init);

        // Destructuring patterns require an initializer — UNLESS in for-in/of context
        // where the value comes from the iterable (e.g., `for (const [a, b] of iter)`)
        const for_next = self.peek();
        if (init == .none and for_next != .kw_in and for_next != .kw_of) {
            const binding_tag = self.node_tags_ptr[binding.toInt()];
            if (binding_tag == .array_pattern or binding_tag == .object_pattern) {
                if (self.is_ts and self.in_ts_ambient) {
                    // TS1182 in ambient context is a semantic error; parser accepts it
                } else {
                    try self.emitDiagnostic(self.currentSpan(), "Missing initializer in destructuring declaration", .{});
                    if (!self.is_ts) return error.ParseError;
                }
            }
            // const declarations always require an initializer (except in TS ambient contexts)
            if (is_const and !(self.is_ts and is_ts_ambient)) {
                try self.emitDiagnostic(self.currentSpan(), "Missing initializer in const declaration", .{});
                // Soft error in TS — continue producing the declarator so
                // type-aware tools still see the binding's annotation.
                if (!self.is_ts) return error.ParseError;
            }
        }

        return self.addNode(.{
            .tag = .declarator,
            .main_token = main_tok,
            .data = .{
                .lhs = binding,
                .rhs = init,
            },
        });
    }

    /// Parse `[async] function [*] name(params) { body }`.
    /// Handle async (check if previous token was contextual 'async' on same line)
    /// and generator (*).
    pub fn parseFunctionDeclaration(self: *Parser) Error!NodeIndex {
        var is_async = false;
        var main_tok: u32 = self.tokIdx();

        // Check for `async function`
        if (self.peek() == .kw_async) {
            is_async = true;
            main_tok = self.advance(); // eat 'async'
        }

        _ = try self.expect(.kw_function);

        // Check for generator: `function*`
        const is_generator = self.eat(.asterisk) != null;
        // TS1221: Generators are not allowed in an ambient context.
        if (is_generator and self.is_ts and self.in_ts_ambient) {
            try self.emitDiagnostic(self.currentSpan(), "Generators are not allowed in an ambient context", .{});
        }

        // Declaration names use the enclosing grammar parameters.
        const name = try self.parseDeclarationName(
            self.in_generator,
            self.enclosingNameAwaitReserved(),
            .function_declaration,
        );

        if (name == .none and !self.in_export_default) {
            try self.emitDiagnostic(self.currentSpan(), "function declaration requires a name", .{});
        }

        // Function declaration binds its name in the enclosing scope, then
        // opens a function scope for params + body.
        if (name != .none) {
            const fn_kind: BindingKindU8 = if (self.in_annexb_fn_position) .function_decl_annex_b else .function_decl;
            try self.emitDeclare(fn_kind, name);
        }
        const fn_scope_ev = try self.emitScopeOpen(.function, .none);

        // Set generator/async flags BEFORE parsing params — yield/await are
        // reserved in the parameter list of generator/async functions.
        const prev_in_function = self.in_function;
        const prev_in_async = self.in_async;
        const prev_in_generator = self.in_generator;
        const prev_in_class_field = self.in_class_field;
        const prev_nta_fd = self.new_target_allowed;
        const prev_ts_label_fn_depth = self.ts_label_fn_depth;
        const prev_in_loop_fd = self.in_loop;
        const prev_in_switch_fd = self.in_switch;
        const prev_ts_label_count_fd = self.ts_label_count;
        self.in_function = true;
        const saved_constructor = self.in_constructor;
        self.in_constructor = false;
        defer self.in_constructor = saved_constructor;
        self.in_async = is_async;
        self.in_generator = is_generator;
        // Function body has its own `arguments` binding — clears class-field restriction.
        self.in_class_field = false;
        self.new_target_allowed = true;
        // Reset loop/switch/label context — they don't cross function boundaries.
        self.in_loop = false;
        self.in_switch = false;
        self.ts_label_count = 0;
        if (self.ts_label_fn_depth < std.math.maxInt(u16)) self.ts_label_fn_depth += 1;
        self.syncYieldLex();
        // Registered before the params so a failed parameter list restores too (#118).
        defer {
            self.in_function = prev_in_function;
            self.in_async = prev_in_async;
            self.in_generator = prev_in_generator;
            self.in_class_field = prev_in_class_field;
            self.new_target_allowed = prev_nta_fd;
            self.ts_label_fn_depth = prev_ts_label_fn_depth;
            self.in_loop = prev_in_loop_fd;
            self.in_switch = prev_in_switch_fd;
            self.ts_label_count = prev_ts_label_count_fd;
            self.syncYieldLex();
        }

        const fn_type_params = try self.parseFunctionTypeParameters();
        const params = try self.parseFormalParametersInContext(false);
        self.in_return_type = true;
        const fn_return_type = try self.parseOptionalTypeAnnotation();
        self.in_return_type = false;

        const prev_strict = self.in_strict;
        if (self.peek() == .l_brace) _ = self.checkDirectivePrologueAt(@intCast(self.tok_i + 1));
        if (self.in_strict != prev_strict) self.syncYieldLex();
        defer { self.in_strict = prev_strict; self.syncYieldLex(); }

        if (self.in_strict and !prev_strict) {
            try self.checkStrictDeclarationName(name);
            try self.checkParamsStrictMode(params);
            // ES2016+: 'use strict' directive forbidden when params are non-simple
            // (destructuring / default values / rest). In TypeScript, this is
            // TS1346/TS1347 (target-dependent, semantic-only), so skip in TS mode.
            if (!self.is_ts and hasNonSimpleParam(self, params)) {
                try self.emitError("Illegal 'use strict' directive in function with non-simple parameter list");
            }
        }
        // Duplicate params: rejected when strict OR params are non-simple.
        if (self.in_strict or hasNonSimpleParam(self, params)) {
            try self.checkUniqueParams(params);
        }

        // TS ambient/declare functions and overload signatures have no body.
        if (self.is_ts and self.peek() != .l_brace) {
            // TS1222: An overload signature cannot be declared as a generator.
            if (is_generator and !self.in_ts_ambient) {
                try self.emitDiagnostic(self.currentSpan(), "An overload signature cannot be declared as a generator", .{});
            }
            _ = self.eat(.semicolon);
            try self.emitScopeClose(.none); // close function scope (no body)
            const decl_extra = try self.addExtra(ast.FnData, .{
                .name = name,
                .params = params.start,
                .params_end = params.end,
                .body = .none,
                .return_type = fn_return_type,
                .type_params = fn_type_params.start,
                .type_params_end = fn_type_params.end,
            });
            // If preceded by 'declare' keyword, use that as main_token so the node
            // starts at 'declare' (important for comment attachment by ESLint).
            const decl_main_tok = if (main_tok > 0 and
                self.tokenTagAt(main_tok - 1) == .kw_declare)
                main_tok - 1
            else
                main_tok;
            const decl_node = try self.addNode(.{
                .tag = .ts_declare_function,
                .main_token = decl_main_tok,
                .data = .{ .lhs = NodeIndex.fromInt(decl_extra), .rhs = .none },
            });
            self.patchScopeOpenNode(fn_scope_ev, decl_node);
            return decl_node;
        }

        // TS1183: An implementation cannot be declared in ambient contexts.
        if (self.is_ts and self.in_ts_ambient) {
            try self.emitDiagnostic(self.currentSpan(), "An implementation cannot be declared in ambient contexts", .{});
        }
        const prev_fp_body = self.in_fn_params;
        self.in_fn_params = false; // body is outside params — clear for nested await/yield
        defer self.in_fn_params = prev_fp_body;
        try self.emitBodyStart();
        const body = try self.parseBlockStatement();
        try self.emitScopeClose(.none); // close function scope

        const tag: Node.Tag = if (is_async and is_generator)
            .async_generator_fn_decl
        else if (is_async)
            .async_fn_decl
        else if (is_generator)
            .generator_fn_decl
        else
            .fn_decl;

        const extra = try self.addExtra(ast.FnData, .{
            .name = name,
            .params = params.start,
            .params_end = params.end,
            .body = body,
            .return_type = fn_return_type,
            .type_params = fn_type_params.start,
            .type_params_end = fn_type_params.end,
        });

        const node = try self.addNode(.{
            .tag = tag,
            .main_token = main_tok,
            .data = .{
                .lhs = NodeIndex.fromInt(extra),
                .rhs = .none,
            },
        });
        self.patchScopeOpenNode(fn_scope_ev, node);
        return node;
    }

    /// Parse `class name [extends expr] { body }`.
    pub fn parseClassDeclaration(self: *Parser) Error!NodeIndex {
        const class_tok = self.advance(); // eat 'class'

        const name = try self.parseDeclarationName(
            self.in_generator,
            self.enclosingNameAwaitReserved(),
            .class,
        );

        // class declaration requires a name (unless export default)
        if (name == .none and !self.in_export_default) {
            try self.emitDiagnostic(self.currentSpan(), "class declaration requires a name", .{});
            return error.ParseError;
        }

        // Class declaration binds its name in the enclosing scope, then opens
        // a class scope for members (plus an inner body scope, but ESLint's
        // model uses just one class scope for declarations). The name is ALSO
        // declared inside the class's own scope (per ESLint's scope-manager
        // model — the class name is a self-reference visible inside the
        // class body). Rules like unicorn/prevent-abbreviations rely on
        // seeing both copies (outer + inner) of the class name.
        if (name != .none) try self.emitDeclare(.class_decl, name);
        const class_scope_ev = try self.emitScopeOpen(.class, .none);
        if (name != .none) try self.emitDeclare(.class_decl, name);

        const class_type_params = try self.parseBindingTypeParameters();

        // Class definitions (including extends clause and body) are always strict mode code.
        const prev_strict_class = self.in_strict;
        self.in_strict = true;
        self.syncYieldLex();
        defer { self.in_strict = prev_strict_class; self.syncYieldLex(); }

        // Optional: extends superClass (must be LeftHandSideExpression)
        const super_class: NodeIndex = if (self.eat(.kw_extends) != null) blk: {
            if (self.is_ts) {
                // Parse the first extends expression.
                // parseAssignmentExpression handles TS type arguments (A<T>) via tryParseTsTypeArguments,
                // so `class C extends React.Component<Props>` correctly produces a MemberExpression
                // for React.Component and consumes the <Props> type args.
                const expr = try self.parseAssignmentExpression();
                // TS1174: Classes can only extend a single class.
                if (self.peek() == .comma) {
                    try self.emitDiagnostic(self.currentSpan(), "Classes can only extend a single class", .{});
                    while (self.peek() == .comma) {
                        _ = self.advance();
                        _ = try typescript.parseType(self);
                    }
                }
                break :blk expr;
            }
            const expr = try self.parseAssignmentExpression();
            // Reject binary/unary expressions and arrow functions in extends
            const expr_tag = self.node_tags_ptr[expr.toInt()];
            switch (expr_tag) {
                .add, .subtract, .multiply, .divide, .modulo, .exponentiate,
                .equal, .not_equal, .strict_equal, .strict_not_equal,
                .less_than, .greater_than, .less_equal, .greater_equal,
                .logical_and, .logical_or, .nullish_coalesce,
                .bitwise_and, .bitwise_or, .bitwise_xor,
                .shift_left, .shift_right, .unsigned_shift_right,
                .logical_not, .bitwise_not, .unary_plus, .unary_minus,
                .instanceof_expr, .in_expr,
                .arrow_fn, .async_arrow_fn,
                => try self.emitDiagnostic(self.currentSpan(), "extends requires a constructor, not an expression", .{}),
                else => {},
            }
            break :blk expr;
        } else .none;

        // TS implements clause: class Foo implements Bar, Baz<T>
        // Store the main_token of each ts_type_reference (= the name identifier token).
        // JS reads these as plain token-index lookups into tokStarts/tokEnds.
        var impls_range = ast.SubRange{ .start = 0, .end = 0 };
        if (self.is_ts and self.peek() == .kw_implements) {
            _ = self.advance(); // eat 'implements'
            const scratch_top = self.scratch.items.len;
            errdefer self.scratchPop(scratch_top);
            const first_impl = try typescript.parseType(self);
            try self.scratchPush(self.node_main_token_ptr[@intFromEnum(first_impl)]);
            while (self.peek() == .comma) {
                _ = self.advance();
                const impl = try typescript.parseType(self);
                try self.scratchPush(self.node_main_token_ptr[@intFromEnum(impl)]);
            }
            impls_range = try self.listToSubRange(self.scratch.items[scratch_top..]);
            self.scratch.shrinkRetainingCapacity(scratch_top);
        }

        const l_brace_tok = try self.expect(.l_brace);
        const prev_heritage = self.class_has_heritage;
        self.class_has_heritage = (super_class != .none);
        defer self.class_has_heritage = prev_heritage;
        // Track if this is an abstract class (so parseClassMember can check TS1244).
        const is_abstract_class = self.is_ts and class_tok > 0 and
            self.tokenTagAt(class_tok - 1) == .kw_abstract and !self.newlines_ptr[class_tok];
        const prev_abstract = self.in_abstract_class;
        self.in_abstract_class = is_abstract_class;
        defer self.in_abstract_class = prev_abstract;
        const body_range = try self.parseClassBody();
        _ = try self.expect(.r_brace);
        try self.emitScopeClose(.none); // close class scope

        const class_body_node = try self.addNode(.{
            .tag = .class_body,
            .main_token = l_brace_tok,
            .data = .{
                .lhs = NodeIndex.fromInt(body_range.start),
                .rhs = NodeIndex.fromInt(body_range.end),
            },
        });
        const extra = try self.addExtra(ast.ClassData, .{
            .name = name,
            .super_class = super_class,
            .body = class_body_node,
            .impls_start = impls_range.start,
            .impls_end = impls_range.end,
            .type_params = class_type_params.start,
            .type_params_end = class_type_params.end,
        });

        const class_node = try self.addNode(.{
            .tag = .class_decl,
            .main_token = class_tok,
            .data = .{
                .lhs = NodeIndex.fromInt(extra),
                .rhs = .none,
            },
        });
        self.patchScopeOpenNode(class_scope_ev, class_node);
        return class_node;
    }

    /// Parse class members: methods, properties, static blocks, getters/setters,
    /// computed keys.
    pub fn parseClassBody(self: *Parser) Error!SubRange {
        const prev_in_class = self.in_class;
        const prev_strict = self.in_strict;
        const prev_in_static_block_cb = self.in_static_block;
        const prev_decorator_await_reserved = self.class_decorator_await_reserved;
        self.class_decorator_await_reserved = self.tsAwaitContext();
        defer self.class_decorator_await_reserved = prev_decorator_await_reserved;
        self.in_class = true;
        self.in_strict = true; // class bodies are always strict
        self.in_static_block = false; // nested class resets static-block context
        self.syncYieldLex();
        defer self.in_class = prev_in_class;
        defer self.in_static_block = prev_in_static_block_cb;
        defer { self.in_strict = prev_strict; self.syncYieldLex(); }

        // AllPrivateNamesValid: snapshot stack lengths to scope private decls
        // and refs to this class body. On exit, validate refs against decls.
        const private_decls_start = self.private_decls.items.len;
        const private_refs_start = self.private_refs.items.len;
        self.class_body_depth += 1;
        defer self.class_body_depth -= 1;

        const scratch_top = self.scratch.items.len;
        defer self.scratch.shrinkRetainingCapacity(scratch_top);

        while (self.peek() != .r_brace and !self.isAtEnd()) {
            // Skip empty statements (semicolons) in class body
            if (self.eat(.semicolon) != null) continue;

            const before = self.tok_i;
            const member = self.parseClassMember() catch |err| switch (err) {
                error.ParseError => {
                    self.synchronize();
                    // Guarantee forward progress: if recovery consumed nothing
                    // (e.g. on a `<<<<<<<` conflict marker), advance one token so
                    // the loop can't spin and exhaust memory appending error nodes.
                    if (self.tok_i == before) _ = self.advance();
                    try self.pushErrorNode();
                    continue;
                },
                error.OutOfMemory => return error.OutOfMemory,
            };
            try self.scratchPush(member);
        }

        const members = self.scratch.items[scratch_top..];

        // PrivateBoundNames: duplicates are SyntaxError (getter+setter pair allowed).
        // Also collects this class's private decls into self.private_decls so
        // AllPrivateNamesValid can resolve references.
        {
            var seen: std.StringHashMapUnmanaged(u32) = .empty;
            defer seen.deinit(self.gpa);
            for (members) |idx_int| {
                const m = NodeIndex.fromInt(idx_int);
                if (m == .none) continue;
                const m_tag = self.node_tags_ptr[m.toInt()];
                if (m_tag != .property_def and m_tag != .method_def and
                    m_tag != .getter_def and m_tag != .setter_def) continue;
                const m_data = self.node_data_ptr[m.toInt()];
                const key = m_data.lhs;
                if (key == .none) continue;
                const key_tag = self.node_tags_ptr[key.toInt()];
                if (key_tag != .identifier) continue;
                const key_tok = self.node_main_token_ptr[key.toInt()];
                if (self.tokenTagAt(key_tok) != .hash) continue;
                if (!self.tokenExists(key_tok + 1)) continue;
                const name_text = try self.identifierName(key_tok + 1);
                // Check if this member is static.
                const extra_idx = m_data.rhs.toInt();
                const is_static_member = if (extra_idx + 4 < self.extra_data.items.len)
                    (self.extra_data.items[extra_idx + 4] & ast.ModifierBit.@"static") != 0
                else
                    false;
                // Bit encoding: non-static getter=1, non-static setter=2, static getter=4,
                // static setter=8, non-static other=16, static other=32.
                // Allowed pairs: 1|2 (non-static g+s) or 4|8 (static g+s).
                const bit: u32 = switch (m_tag) {
                    .getter_def => if (is_static_member) @as(u32, 4) else @as(u32, 1),
                    .setter_def => if (is_static_member) @as(u32, 8) else @as(u32, 2),
                    else => if (is_static_member) @as(u32, 32) else @as(u32, 16),
                };
                const gop = try seen.getOrPut(self.gpa, name_text);
                if (!gop.found_existing) {
                    gop.value_ptr.* = bit;
                    try self.private_decls.append(self.gpa, name_text);
                } else {
                    const combined = gop.value_ptr.* | bit;
                    // Allowed: non-static getter+setter (1|2=3) or static getter+setter (4|8=12)
                    const allowed = combined == (1 | 2) or combined == (4 | 8);
                    if (!allowed and !self.is_ts) {
                        try self.emitError("Duplicate private name in class body");
                        return error.ParseError;
                    }
                    gop.value_ptr.* = combined;
                }
            }
        }

        // AllPrivateNamesValid: refs accumulated in this class body that don't
        // match a decl in scope are propagated to the parent class's pending
        // list (a decl in an enclosing class may still resolve them). When
        // the OUTERMOST class closes (depth was 1), any unresolved refs are
        // SyntaxErrors.
        {
            const refs_slice = self.private_refs.items[private_refs_start..];
            const decls_in_scope = self.private_decls.items;
            var write: usize = private_refs_start;
            const outermost = (self.class_body_depth == 1);
            // Unresolved refs are decoded again by each enclosing class, so
            // the decoded names are not kept in `name_arena`.
            var ref_names = std.heap.ArenaAllocator.init(self.gpa);
            defer ref_names.deinit();
            for (refs_slice) |hash_tok| {
                if (!self.tokenExists(hash_tok + 1)) continue;
                var name = self.tokenText(hash_tok + 1);
                if (self.has_escape_ptr[hash_tok + 1]) {
                    name = try decodeName(ref_names.allocator(), name) orelse name;
                }
                var found = false;
                for (decls_in_scope) |d| {
                    if (std.mem.eql(u8, d, name)) { found = true; break; }
                }
                if (!found) {
                    if (outermost and !self.is_ts) {
                        const span = Span{
                            .start = self.tok_starts_ptr[hash_tok],
                            .end = self.tok_starts_ptr[hash_tok],
                        };
                        try self.emitDiagnostic(span, "Reference to undeclared private name '#{s}'", .{name});
                        return error.ParseError;
                    }
                    self.private_refs.items[write] = hash_tok;
                    write += 1;
                }
            }
            self.private_refs.shrinkRetainingCapacity(write);
            self.private_decls.shrinkRetainingCapacity(private_decls_start);
        }

        // Duplicate constructor check: only one non-static constructor allowed per class.
        if (!self.is_ts) {
            var ctor_count: u8 = 0;
            for (members) |idx_int| {
                const m = NodeIndex.fromInt(idx_int);
                if (m == .none) continue;
                const m_tag = self.node_tags_ptr[m.toInt()];
                if (m_tag != .method_def) continue;
                const m_data = self.node_data_ptr[m.toInt()];
                const key = m_data.lhs;
                if (key == .none) continue;
                const key_tag = self.node_tags_ptr[key.toInt()];
                const key_tok = self.node_main_token_ptr[key.toInt()];
                const is_ctor_name = (key_tag == .identifier and
                    self.tokenNameIs(key_tok, "constructor")) or
                    (key_tag == .string_literal and
                    self.tokenNameIs(key_tok, "constructor"));
                if (!is_ctor_name) continue;
                // Check if static (bit 6 in modifiers at extra_data[rhs + 4])
                const extra_idx = m_data.rhs.toInt();
                if (extra_idx + 4 < self.extra_data.items.len) {
                    const modifiers = self.extra_data.items[extra_idx + 4];
                    if ((modifiers & ast.ModifierBit.@"static") != 0) continue;
                }
                ctor_count += 1;
                if (ctor_count > 1) {
                    try self.emitError("A class may only have one constructor");
                    return error.ParseError;
                }
            }
        }

        return self.listToSubRange(members);
    }

    const TsModifierFlags = struct {
        has_public: bool = false,
        has_private: bool = false,
        has_protected: bool = false,
        has_abstract: bool = false,
        has_override: bool = false,
        has_readonly: bool = false,
        has_declare: bool = false,
        has_export: bool = false,
        has_accessibility: bool = false, // any of public/private/protected
        has_accessor: bool = false,

        fn merge(self: TsModifierFlags, other: TsModifierFlags) TsModifierFlags {
            return .{
                .has_public = self.has_public or other.has_public,
                .has_private = self.has_private or other.has_private,
                .has_protected = self.has_protected or other.has_protected,
                .has_abstract = self.has_abstract or other.has_abstract,
                .has_override = self.has_override or other.has_override,
                .has_readonly = self.has_readonly or other.has_readonly,
                .has_declare = self.has_declare or other.has_declare,
                .has_export = self.has_export or other.has_export,
                .has_accessibility = self.has_accessibility or other.has_accessibility,
                .has_accessor = self.has_accessor or other.has_accessor,
            };
        }
    };

    /// Parse TypeScript class member modifiers with validation.
    /// Order: declare → access(public/private/protected) → static → abstract → override → readonly
    fn parseTsModifiers(self: *Parser) Error!TsModifierFlags {
        var flags = TsModifierFlags{};
        // Track modifier order phase (higher number = later in order)
        var last_phase: u8 = 0;
        while (true) {
            const mod_tag = self.peek();
            if (mod_tag != .identifier and mod_tag != .kw_abstract and
                mod_tag != .kw_readonly and mod_tag != .kw_override and
                mod_tag != .kw_declare and mod_tag != .kw_export) break;
            // Load token text only for .identifier (public/private/protected);
            // keyword tags (abstract, override, readonly, declare, export) skip text entirely.
            const text: []const u8 = if (mod_tag == .identifier) self.tokenText(self.tokIdx()) else "";
            const mod_kind: enum { access, abstract, override, readonly, declare, @"export", not_modifier } =
                switch (mod_tag) {
                    .kw_abstract => .abstract,
                    .kw_override => .override,
                    .kw_readonly => .readonly,
                    .kw_declare  => .declare,
                    .kw_export   => .@"export",
                    .identifier  => if (std.mem.eql(u8, text, "public") or
                                       std.mem.eql(u8, text, "private") or
                                       std.mem.eql(u8, text, "protected")) .access
                                    else .not_modifier,
                    else => .not_modifier,
                };

            if (mod_kind == .not_modifier) break;
            // A modifier other than `export` is on the line of what it
            // modifies; alone on its line it is a field name.
            if (mod_kind != .@"export" and self.isOnNewLineAt(1)) break;

            // Only consume if followed by something that could be a member name
            const next = self.peekAt(1);
            if (next == .l_paren or next == .equal or next == .semicolon or
                next == .r_brace or isAfterMemberName(next))
                break;

            // Check for duplicate modifiers
            switch (mod_kind) {
                .access => {
                    if (flags.has_accessibility) {
                        try self.emitDiagnostic(self.currentSpan(), "Accessibility modifier already seen", .{});
                    }
                    flags.has_accessibility = true;
                    if (std.mem.eql(u8, text, "public")) flags.has_public = true
                    else if (std.mem.eql(u8, text, "private")) flags.has_private = true
                    else flags.has_protected = true;
                },
                .abstract => {
                    if (flags.has_abstract) try self.emitDiagnostic(self.currentSpan(), "Duplicate modifier: 'abstract'", .{});
                    flags.has_abstract = true;
                },
                .override => {
                    if (flags.has_override) try self.emitDiagnostic(self.currentSpan(), "Duplicate modifier: 'override'", .{});
                    flags.has_override = true;
                },
                .readonly => {
                    if (flags.has_readonly) try self.emitDiagnostic(self.currentSpan(), "Duplicate modifier: 'readonly'", .{});
                    flags.has_readonly = true;
                },
                .declare => {
                    if (flags.has_declare) try self.emitDiagnostic(self.currentSpan(), "Duplicate modifier: 'declare'", .{});
                    flags.has_declare = true;
                },
                .@"export" => {
                    if (flags.has_export) try self.emitDiagnostic(self.currentSpan(), "Duplicate modifier: 'export'", .{});
                    flags.has_export = true;
                },
                .not_modifier => unreachable,
            }

            // Check modifier ordering: access(1) → abstract(2) → override(3) → readonly(4)
            // Note: 'static' is parsed separately between phases, so we don't track it here.
            const phase: u8 = switch (mod_kind) {
                .declare => 0,
                .access => 1,
                .abstract => 2,
                .override => 3,
                .readonly => 4,
                .@"export" => 0,
                .not_modifier => unreachable,
            };
            if (phase > 0 and phase < last_phase) {
                try self.emitDiagnostic(self.currentSpan(), "Modifier order is incorrect", .{});
            }
            if (phase > 0) last_phase = phase;

            _ = self.advance();
        }
        return flags;
    }

    /// Pack TsModifierFlags + is_static/is_async/is_generator into a u32 ModifierBit word.
    fn packMemberModifiers(ts: TsModifierFlags, is_static_m: bool, is_async_m: bool, is_generator_m: bool) u32 {
        var m: u32 = 0;
        if (ts.has_public) m |= ast.ModifierBit.acc_public
        else if (ts.has_private) m |= ast.ModifierBit.acc_private
        else if (ts.has_protected) m |= ast.ModifierBit.acc_protected;
        if (ts.has_readonly) m |= ast.ModifierBit.readonly;
        if (ts.has_override) m |= ast.ModifierBit.@"override";
        if (ts.has_declare) m |= ast.ModifierBit.declare;
        if (ts.has_abstract) m |= ast.ModifierBit.abstract;
        if (is_static_m) m |= ast.ModifierBit.@"static";
        if (is_async_m) m |= ast.ModifierBit.@"async";
        if (is_generator_m) m |= ast.ModifierBit.generator;
        if (ts.has_accessor) m |= ast.ModifierBit.accessor;
        return m;
    }

    /// Open the method scope before parsing constraints and defaults. The
    /// caller has already parsed the member name in the class scope.
    fn parseClassMethodTypeParameters(self: *Parser, method_scope: *?u32) Error!ast.SubRange {
        const scope_ev = try self.emitScopeOpen(.function, .none);
        errdefer self.resetEventsTo(scope_ev);
        const params = try self.parseFunctionTypeParameters();
        if (self.peek() == .l_paren) {
            method_scope.* = scope_ev;
        } else {
            // Recovery may still parse this member as a field.
            self.cancelTypeParamDeclares(scope_ev, params);
            self.elideScope(scope_ev);
        }
        return params;
    }

    /// Parse a single class member.
    pub fn parseClassMember(self: *Parser) Error!NodeIndex {
        // Decorator expressions are parsed but aren't attached to the member.
        var had_member_decorator = false;
        while (self.peek() == .at_sign) {
            had_member_decorator = true;
            _ = self.advance(); // eat @
            if (self.is_ts) {
                _ = try expressions.parseDecoratorExpression(self);
            } else if (self.peek() == .l_paren) {
                // @(expr) — parenthesized decorator expression
                _ = self.advance(); // eat (
                _ = try self.parseAssignmentExpression();
                _ = try self.expect(.r_paren);
            } else {
                _ = try self.parseIdentifier(); // decorator name
                while (self.eat(.dot) != null) {
                    _ = try self.parseIdentifier();
                }
                // call: @dec() or @dec(args)
                if (self.peek() == .l_paren) {
                    _ = self.advance(); // eat (
                    while (self.peek() != .r_paren and !self.isAtEnd()) {
                        _ = try self.parseAssignmentExpression();
                        if (self.peek() == .comma) _ = self.advance() else break;
                    }
                    _ = try self.expect(.r_paren);
                }
            }
        }

        // Handle `static { ... }` (static block)
        if (self.peek() == .kw_static and self.peekAt(1) == .l_brace) {
            // TS1206: Decorators are not valid on static blocks
            if (self.is_ts and had_member_decorator) {
                try self.emitDiagnostic(self.currentSpan(), "Decorators are not valid here", .{});
            }
            const static_tok = self.advance(); // eat 'static'
            _ = self.advance(); // eat '{'
            // Static blocks isolate break/continue/return context, async/generator
            // context. Per spec: [~Yield, +Await, ~Return] — but ContainsYield and
            // ContainsAwait are early errors, so we reset in_generator/in_async to
            // detect accidental use of yield/await from enclosing context.
            const prev_in_loop = self.in_loop;
            const prev_in_switch = self.in_switch;
            const prev_in_function = self.in_function;
            const prev_in_async_sb = self.in_async;
            const prev_in_generator_sb = self.in_generator;
            const prev_cf_sb = self.in_class_field;
            const prev_in_static_block = self.in_static_block;
            const prev_nta_sb = self.new_target_allowed;
            self.in_loop = false;
            self.in_switch = false;
            self.in_function = false;
            self.in_async = false;
            self.in_generator = false;
            self.in_class_field = true;
            self.in_static_block = true;
            self.new_target_allowed = true;
            self.syncYieldLex();
            const static_scope_ev = try self.emitScopeOpen(.static_block, .none);
            const range = try self.parseStatementList(.r_brace);
            try self.emitScopeClose(.none);

            self.in_loop = prev_in_loop;
            self.in_switch = prev_in_switch;
            self.in_function = prev_in_function;
            self.in_async = prev_in_async_sb;
            self.in_generator = prev_in_generator_sb;
            self.in_class_field = prev_cf_sb;
            self.in_static_block = prev_in_static_block;
            self.new_target_allowed = prev_nta_sb;
            self.syncYieldLex();
            _ = try self.expect(.r_brace);
            const static_node = try self.addNode(.{
                .tag = .static_block,
                .main_token = static_tok,
                .data = .{
                    .lhs = NodeIndex.fromInt(range.start),
                    .rhs = NodeIndex.fromInt(range.end),
                },
            });
            self.patchScopeOpenNode(static_scope_ev, static_node);
            return static_node;
        }

        // Parse and validate TypeScript access modifiers: private, protected, public,
        // abstract, override, readonly, declare.  These are identifiers in the
        // lexer so we match by text.  We loop because they can stack
        // (e.g. `public readonly abstract`).
        var ts_mod_flags: TsModifierFlags = .{};
        if (self.is_ts) {
            ts_mod_flags = try self.parseTsModifiers();
        }

        var is_static = false;
        var is_getter = false;
        var is_setter = false;

        // Parse modifiers: static, get, set
        // A newline between modifier and the next token means ASI applies:
        // the modifier is a field name, not a modifier.
        if (self.peek() == .kw_static) {
            const next = self.peekAt(1);
            // `static` is a modifier unless the next token shows it's being used
            // as a field/method name: `static(`, `static=`, `static;`, `static}`.
            // Newlines between `static` and the next token do NOT trigger ASI in
            // class bodies — `static\nconstructor(){}` is a valid static method.
            if (next != .l_paren and next != .equal and next != .semicolon and
                next != .r_brace and !isAfterMemberName(next))
            {
                is_static = true;
                _ = self.advance(); // eat 'static'
            }
        }

        // TS modifiers that may appear after static
        if (self.is_ts) {
            const extra_mods = try self.parseTsModifiers();
            // Access modifiers after 'static' is wrong order
            if (is_static and extra_mods.has_accessibility) {
                try self.emitDiagnostic(self.currentSpan(), "Accessibility modifier must precede 'static' modifier", .{});
            }
            ts_mod_flags = ts_mod_flags.merge(extra_mods);
        }

        // Validate modifiers on class elements
        if (self.is_ts and ts_mod_flags.has_export) {
            try self.emitDiagnostic(self.currentSpan(), "'export' modifier cannot appear on class elements", .{});
        }
        // TS1243: 'private' modifier cannot be used with 'abstract' modifier.
        if (self.is_ts and ts_mod_flags.has_private and ts_mod_flags.has_abstract) {
            try self.emitDiagnostic(self.currentSpan(), "'private' modifier cannot be used with 'abstract' modifier", .{});
        }
        // TS1244: Abstract methods can only appear within an abstract class.
        if (self.is_ts and ts_mod_flags.has_abstract and !self.in_abstract_class) {
            try self.emitDiagnostic(self.currentSpan(), "Abstract methods can only appear within an abstract class", .{});
        }
        // TS1206: Decorators are not valid on abstract or declare class members (ES decorators only).
        if (self.is_ts and had_member_decorator and !self.experimental_decorators and
            (ts_mod_flags.has_abstract or ts_mod_flags.has_declare))
        {
            try self.emitDiagnostic(self.currentSpan(), "Decorators are not valid here", .{});
        }

        // getter/setter detection
        // In TS, `get<T>()` is a generic method, not a getter — exclude `<`
        // Getters/setters can't be generators, so `get *` means `get` is a field name
        const gs_cur = self.peek();
        const gs_p1 = self.peekAt(1);
        if (gs_cur == .kw_get and gs_p1 != .l_paren and
            gs_p1 != .equal and gs_p1 != .semicolon and
            gs_p1 != .r_brace and gs_p1 != .asterisk and
            !(self.is_ts and isAfterMemberName(gs_p1)))
        {
            is_getter = true;
            _ = self.advance(); // eat 'get'
        } else if (gs_cur == .kw_set and gs_p1 != .l_paren and
            gs_p1 != .equal and gs_p1 != .semicolon and
            gs_p1 != .r_brace and gs_p1 != .asterisk and
            !(self.is_ts and isAfterMemberName(gs_p1)))
        {
            is_setter = true;
            _ = self.advance(); // eat 'set'
        }

        // `accessor` field modifier (ES2024 auto-accessors). Only treat
        // `accessor` as modifier when followed by a member-name token on
        // the SAME line (no ASI). On newline, `accessor` is the field name.
        const acc_p1 = self.peekAt(1);
        if (self.peek() == .identifier and std.mem.eql(u8, self.tokenText(self.tokIdx()), "accessor") and
            acc_p1 != .l_paren and acc_p1 != .equal and
            acc_p1 != .semicolon and acc_p1 != .r_brace and
            !(self.is_ts and isAfterMemberName(acc_p1)) and
            !self.hasNewLineBetween(self.tokIdx(), @intCast(self.tok_i + 1)))
        {
            ts_mod_flags.has_accessor = true;
            _ = self.advance(); // eat 'accessor'
        }

        // Async method: async name() or async *name() (generator)
        var is_async_method = false;
        const async_p1 = self.peekAt(1);
        if (self.peek() == .kw_async and async_p1 != .l_paren and
            async_p1 != .equal and async_p1 != .semicolon and async_p1 != .r_brace and
            !(self.is_ts and isAfterMemberName(async_p1)) and
            !self.hasNewLineBetween(self.tokIdx(), @intCast(self.tok_i + 1)))
        {
            is_async_method = true;
            _ = self.advance(); // eat 'async'
        }

        // Generator method: *name() or *#name()
        var is_generator_method = false;
        if (self.peek() == .asterisk) {
            is_generator_method = true;
            _ = self.advance(); // eat '*'
            // TS1221: Generators are not allowed in an ambient context.
            if (self.is_ts and self.in_ts_ambient) {
                try self.emitDiagnostic(self.currentSpan(), "Generators are not allowed in an ambient context", .{});
            }
        }

        // TS index signature in class body: `[key: Type]: ValueType;`
        const idx_p1 = self.peekAt(1);
        if (self.is_ts and self.peek() == .l_bracket and
            (idx_p1 == .identifier or idx_p1 == .kw_readonly) and
            self.peekAt(2) == .colon)
        {
            // Modifiers like public/private/protected/export are not allowed on index signatures
            if (ts_mod_flags.has_accessibility or ts_mod_flags.has_export) {
                try self.emitDiagnostic(self.currentSpan(), "Modifier cannot appear on an index signature", .{});
            }
            return typescript.parseIndexSignature(self);
        }

        // Computed key: `[expr]` — always allow `in` in computed keys
        if (self.peek() == .l_bracket) {
            const computed_main_tok: u32 = self.tokIdx(); // '[' token — used as main_token for the method node
            _ = self.advance(); // eat '['
            const prev_allow_in = self.allow_in;
            self.allow_in = true;
            const key_expr = try self.parseAssignmentExpression();
            self.allow_in = prev_allow_in;
            _ = try self.expect(.r_bracket);

            // TS: optional marker and generic type params on computed members
            const computed_is_optional: u32 = if (self.is_ts and self.eat(.question) != null) 1 else 0;
            if (computed_is_optional == 1 and (is_getter or is_setter)) {
                try self.emitDiagnostic(self.currentSpan(), "An accessor cannot be optional", .{});
            }
            var computed_class_type_params = ast.SubRange{ .start = 0, .end = 0 };
            var type_param_scope: ?u32 = null;
            errdefer if (type_param_scope) |scope_ev| self.resetEventsTo(scope_ev);
            if (self.is_ts and self.peek() == .less_than) {
                computed_class_type_params = if (is_getter or is_setter)
                    try typescript.parseTypeParameterList(self)
                else
                    try self.parseClassMethodTypeParameters(&type_param_scope);
            }

            if ((is_getter or is_setter or is_generator_method or (is_async_method and !self.is_ts)) and self.peek() != .l_paren) {
                try self.emitDiagnostic(self.currentSpan(), "'(' expected", .{});
            }

            if (self.peek() == .l_paren) {
                // Computed method — computed keys are never "constructor"
                const prev_in_function = self.in_function;
                const prev_in_constructor = self.in_constructor;
                const prev_in_method = self.in_method;
                const prev_in_generator = self.in_generator;
                const prev_in_async = self.in_async;
                const prev_in_cf = self.in_class_field;
                self.in_function = true;
                self.in_constructor = false;
                self.in_method = true;
                const _saved_nta_x = self.new_target_allowed;
                self.new_target_allowed = true;
                defer self.new_target_allowed = _saved_nta_x;
                self.in_generator = is_generator_method;
                self.in_class_field = false;
                if (is_async_method or self.is_ts) self.in_async = is_async_method;
                self.syncYieldLex();
                defer self.syncYieldLex();
                defer self.in_function = prev_in_function;
                defer self.in_constructor = prev_in_constructor;
                defer self.in_class_field = prev_in_cf;
                defer self.in_method = prev_in_method;
                defer self.in_generator = prev_in_generator;
                defer self.in_async = prev_in_async;
                const method_scope_ev = type_param_scope orelse try self.emitScopeOpen(.function, .none);
                const params = try self.parseFormalParameters();

                // TS return type annotation
                self.in_return_type = true;
                const computed_method_return_type = try self.parseOptionalTypeAnnotation();
                self.in_return_type = false;

                // TS abstract/declare computed methods may have no body
                if (self.is_ts and self.peek() != .l_brace) {
                    _ = self.eat(.semicolon);
                    const computed_no_body_extra = try self.addExtra(ast.MethodData, .{
                        .params_start = params.start,
                        .params_end = params.end,
                        .body = .none,
                        .return_type = computed_method_return_type,
                        .modifiers = packMemberModifiers(ts_mod_flags, is_static, is_async_method, is_generator_method),
                        .type_params = computed_class_type_params.start,
                        .type_params_end = computed_class_type_params.end,
                    });
                    const computed_no_body_tag: Node.Tag = if (is_getter)
                        .computed_getter_def
                    else if (is_setter)
                        .computed_setter_def
                    else
                        .computed_method_def;
                    try self.emitScopeClose(.none);
                    const no_body_node = try self.addNode(.{
                        .tag = computed_no_body_tag,
                        .main_token = computed_main_tok,
                        .data = .{ .lhs = key_expr, .rhs = NodeIndex.fromInt(computed_no_body_extra) },
                    });
                    self.patchScopeOpenNode(method_scope_ev, no_body_node);
                    return no_body_node;
                }

                try self.emitBodyStart();
                const body = try self.parseBlockStatement();
                try self.emitScopeClose(.none);

                // Methods always reject duplicate params.
                try self.checkUniqueParams(params);

                const method_extra = try self.addExtra(ast.MethodData, .{
                    .params_start = params.start,
                    .params_end = params.end,
                    .body = body,
                    .return_type = computed_method_return_type,
                    .modifiers = packMemberModifiers(ts_mod_flags, is_static, is_async_method, is_generator_method),
                    .type_params = computed_class_type_params.start,
                    .type_params_end = computed_class_type_params.end,
                });

                const node_tag: Node.Tag = if (is_getter)
                    .computed_getter_def
                else if (is_setter)
                    .computed_setter_def
                else
                    .computed_method_def;

                const method_node = try self.addNode(.{
                    .tag = node_tag,
                    .main_token = computed_main_tok,
                    .data = .{
                        .lhs = key_expr,
                        .rhs = NodeIndex.fromInt(method_extra),
                    },
                });
                self.patchScopeOpenNode(method_scope_ev, method_node);
                return method_node;
            }

            // TS1206: Decorators are not valid on computed class fields with experimental decorators.
            // (Computed methods and 'declare' computed fields are allowed decorators even in experimental mode.)
            if (self.is_ts and had_member_decorator and self.experimental_decorators and !ts_mod_flags.has_declare) {
                try self.emitDiagnostic(self.currentSpan(), "Decorators are not valid here", .{});
            }

            // TS optional marker and type annotation on computed field
            if (self.is_ts) {
                _ = self.eat(.question);
            }
            const computed_type_ann = try self.parseOptionalTypeAnnotation();

            // Computed property
            const comp_value: NodeIndex = if (self.eat(.equal) != null) blk: {
                const prev_in_class_field = self.in_class_field;
                const prev_nta_cf = self.new_target_allowed;
                const prev_in_async_cf2 = self.in_async;
                self.in_class_field = true;
                self.new_target_allowed = true;
                self.in_async = false;
                defer self.in_class_field = prev_in_class_field;
                defer self.new_target_allowed = prev_nta_cf;
                defer self.in_async = prev_in_async_cf2;
                break :blk try self.parseAssignmentExpression();
            } else .none;

            if (self.eat(.semicolon) == null and self.peek() != .r_brace and !self.isOnNewLine()) {
                try self.emitDiagnostic(self.currentSpan(), "Expected ';' after class field definition", .{});
                return error.ParseError;
            }

            const comp_prop_extra = try self.addExtra(ast.PropertyData, .{
                .value = comp_value,
                .type_annotation = computed_type_ann,
                .optional = computed_is_optional,
            });
            return self.addNode(.{
                .tag = .computed_property_def,
                .main_token = computed_main_tok,
                .data = .{
                    .lhs = key_expr,
                    .rhs = NodeIndex.fromInt(comp_prop_extra),
                },
            });
        }

        // Regular (non-computed) key
        const main_tok: u32 = self.tokIdx();
        const key = try self.parseClassPropertyKey();

        // TS1206: Decorators are not valid on private class members (#name) with experimental decorators.
        // With modern ES decorators, private member decoration is allowed.
        if (self.is_ts and had_member_decorator and self.experimental_decorators) {
            const key_main = self.node_main_token_ptr[key.toInt()];
            if (self.tokenTagAt(key_main) == .hash) {
                try self.emitDiagnostic(self.currentSpan(), "Decorators are not valid here", .{});
            }
        }

        // Skip optional `?` marker (TS optional member)
        const member_is_optional: u32 = if (self.is_ts and self.eat(.question) != null) 1 else 0;
        if (member_is_optional == 1 and (is_getter or is_setter)) {
            try self.emitDiagnostic(self.currentSpan(), "An accessor cannot be optional", .{});
        }

        // TS generic method: parse type parameters before `(`.
        var named_class_type_params = ast.SubRange{ .start = 0, .end = 0 };
        var type_param_scope: ?u32 = null;
        errdefer if (type_param_scope) |scope_ev| self.resetEventsTo(scope_ev);
        if (self.is_ts and self.peek() == .less_than) {
            // TS1092: Type parameters cannot appear on a constructor declaration.
            const key_tag_tp = self.node_tags_ptr[key.toInt()];
            const key_tok_tp = self.node_main_token_ptr[key.toInt()];
            const is_ctor_tp = !is_static and !is_getter and !is_setter and
                ((key_tag_tp == .identifier and self.tokenNameIs(key_tok_tp, "constructor")) or
                 (key_tag_tp == .string_literal and self.tokenNameIs(key_tok_tp, "constructor")));
            named_class_type_params = if (is_ctor_tp or is_getter or is_setter)
                try typescript.parseTypeParameterList(self)
            else
                try self.parseClassMethodTypeParameters(&type_param_scope);
            if (is_ctor_tp) {
                try self.emitDiagnostic(self.currentSpan(), "Type parameters cannot appear on a constructor declaration", .{});
            }
            // TS1094: An accessor cannot have type parameters.
            if (is_getter or is_setter) {
                try self.emitDiagnostic(self.currentSpan(), "An accessor cannot have type parameters", .{});
            }
        }

        // `get`, `set`, `async` and `*` make a method, which needs `(`.  In
        // TypeScript, `async` on a field is left to the type checker.
        if ((is_getter or is_setter or is_generator_method or (is_async_method and !self.is_ts)) and self.peek() != .l_paren) {
            try self.emitDiagnostic(self.currentSpan(), "'(' expected", .{});
        }

        // Accessor (getter/setter) methods cannot be named "constructor" (non-static).
        // Spec: ClassElement : MethodDefinition is a SyntaxError if PropName is "constructor"
        // and SpecialMethod is true (getter, setter, generator, or async).
        if ((is_getter or is_setter) and !is_static and key != .none and !self.is_ts) {
            const kt = self.node_tags_ptr[key.toInt()];
            const kk = self.node_main_token_ptr[key.toInt()];
            const is_ctor_name = (kt == .identifier and self.tokenNameIs(kk, "constructor")) or
                (kt == .string_literal and self.tokenNameIs(kk, "constructor"));
            if (is_ctor_name) {
                try self.emitError("Accessor method cannot be named 'constructor'");
                return error.ParseError;
            }
        }

        // TS: `constructor` in a class must always be followed by `(` — it cannot be a field.
        if (self.is_ts and !is_static and !is_getter and !is_setter and self.peek() != .l_paren) {
            const key_tag_ck = self.node_tags_ptr[key.toInt()];
            const key_tok_ck = self.node_main_token_ptr[key.toInt()];
            const is_ctor_key = key_tag_ck == .identifier and self.tokenNameIs(key_tok_ck, "constructor");
            if (is_ctor_key) {
                try self.emitDiagnostic(self.currentSpan(), "'(' expected", .{});
            }
        }

        // Method
        if (self.peek() == .l_paren) {
            // 'accessor' is only valid on fields, not methods.
            if (ts_mod_flags.has_accessor) {
                try self.emitDiagnostic(self.currentSpan(), "Unexpected token", .{});
                return error.ParseError;
            }
            // Early constructor detection so super() is valid in default params
            const early_is_ctor = blk: {
                if (is_static or is_getter or is_setter) break :blk false;
                const key_tag_e = self.node_tags_ptr[key.toInt()];
                const key_tok_e = self.node_main_token_ptr[key.toInt()];
                if (key_tag_e == .identifier) break :blk self.tokenNameIs(key_tok_e, "constructor");
                if (key_tag_e == .string_literal) break :blk self.tokenNameIs(key_tok_e, "constructor");
                break :blk false;
            };
            // TS1206: Decorators are not valid on constructor
            if (self.is_ts and had_member_decorator and early_is_ctor) {
                try self.emitDiagnostic(self.currentSpan(), "Decorators are not valid here", .{});
            }
            const prev_in_constructor_early = self.in_constructor;
            if (early_is_ctor) self.in_constructor = true;
            // Set async/generator context before parsing params so await/yield are
            // correctly recognized as reserved in async/generator method params.
            const prev_async_params = self.in_async;
            const prev_gen_params = self.in_generator;
            if (is_async_method or self.is_ts) self.in_async = is_async_method;
            if (is_generator_method) { self.in_generator = true; self.syncYieldLex(); }
            // Method params are a function scope — class-field restrictions (arguments, static-block)
            // don't apply inside method params. Temporarily clear in_class_field before params.
            const prev_cf_params = self.in_class_field;
            self.in_class_field = false;
            var method_scope_ev: u32 = undefined;
            const prev_nta_params = self.new_target_allowed;
            self.new_target_allowed = true;
            // Restore via defer so error recovery after a failed parameter list
            // does not leak method context into later code (#118).
            const params = params_blk: {
                defer {
                    self.new_target_allowed = prev_nta_params;
                    self.in_class_field = prev_cf_params;
                    self.in_async = prev_async_params;
                    if (is_generator_method) { self.in_generator = prev_gen_params; self.syncYieldLex(); }
                    self.in_constructor = prev_in_constructor_early;
                }
                // Open method's function scope before params so declares land in it.
                method_scope_ev = type_param_scope orelse try self.emitScopeOpen(.function, .none);
                break :params_blk try self.parseFormalParameters();
            };

            // Validate getter/setter parameter counts
            const param_count = params.end - params.start;
            // In TS mode, exclude `this` parameters from count (they're type annotations, not real params).
            const real_param_count = blk: {
                if (!self.is_ts) break :blk param_count;
                var count: usize = 0;
                var i = params.start;
                while (i < params.end) : (i += 1) {
                    const pidx = self.extra_data.items[i];
                    const ptag = self.node_tags_ptr[pidx];
                    if (ptag == .identifier) {
                        const ptok = self.node_main_token_ptr[pidx];
                        if (std.mem.eql(u8, self.tokenText(ptok), "this")) continue;
                    }
                    count += 1;
                }
                break :blk count;
            };
            if (is_getter and real_param_count > 0) {
                try self.emitDiagnostic(self.currentSpan(), "Getter must have zero parameters", .{});
                if (!self.is_ts) return error.ParseError;
            }
            if (is_setter and real_param_count != 1) {
                try self.emitDiagnostic(self.currentSpan(), "Setter must have exactly one parameter", .{});
                if (!self.is_ts) return error.ParseError;
            }
            // Setter param must not be a rest parameter
            if (is_setter and param_count == 1) {
                const param_tag = self.node_tags_ptr[@intCast(self.extra_data.items[params.start])];
                if (param_tag == .rest_element) {
                    try self.emitDiagnostic(self.currentSpan(), "Setter parameter must not be a rest parameter", .{});
                    return error.ParseError;
                }
            }
            // TS1051: A 'set' accessor cannot have an optional parameter.
            // TS1052: A 'set' accessor parameter cannot have an initializer.
            if (self.is_ts and is_setter and real_param_count == 1) {
                const pidx = blk: {
                    // Find the real (non-this) parameter
                    var i = params.start;
                    while (i < params.end) : (i += 1) {
                        const idx = self.extra_data.items[i];
                        const ptag = self.node_tags_ptr[idx];
                        if (ptag == .identifier) {
                            const ptok = self.node_main_token_ptr[idx];
                            if (std.mem.eql(u8, self.tokenText(ptok), "this")) continue;
                        }
                        break :blk idx;
                    }
                    break :blk @as(u32, 0);
                };
                if (pidx > 0) {
                    const ptag = self.node_tags_ptr[pidx];
                    if (ptag == .assignment_pattern) {
                        try self.emitDiagnostic(self.currentSpan(), "A 'set' accessor parameter cannot have an initializer", .{});
                    } else if (ptag == .identifier and self.node_data_ptr[pidx].lhs == .root) {
                        try self.emitDiagnostic(self.currentSpan(), "A 'set' accessor cannot have an optional parameter", .{});
                    }
                }
            }

            // Check for static constructor (invalid in TypeScript only)
            if (self.is_ts and is_static and !is_getter and !is_setter) {
                const key_tag = self.node_tags_ptr[key.toInt()];
                const key_tok = self.node_main_token_ptr[key.toInt()];
                const is_ctor_name = if (key_tag == .identifier)
                    self.tokenNameIs(key_tok, "constructor")
                else if (key_tag == .string_literal)
                    self.tokenNameIs(key_tok, "constructor")
                else
                    false;
                if (is_ctor_name) {
                    try self.emitDiagnostic(self.currentSpan(), "'static' modifier cannot appear on a constructor declaration", .{});
                }
            }
            // TS1341: Class constructor may not be an accessor.
            if (self.is_ts and (is_getter or is_setter)) {
                const key_tag = self.node_tags_ptr[key.toInt()];
                const key_tok = self.node_main_token_ptr[key.toInt()];
                const is_ctor_name = if (key_tag == .identifier)
                    self.tokenNameIs(key_tok, "constructor")
                else if (key_tag == .string_literal)
                    self.tokenNameIs(key_tok, "constructor")
                else
                    false;
                if (is_ctor_name) {
                    try self.emitDiagnostic(self.currentSpan(), "Class constructor may not be an accessor", .{});
                }
            }

            // Detect constructor: non-static method named "constructor" or "constructor"
            const is_ctor = blk: {
                if (is_static or is_getter or is_setter) break :blk false;
                const key_tag = self.node_tags_ptr[key.toInt()];
                const key_tok = self.node_main_token_ptr[key.toInt()];
                if (key_tag == .identifier) {
                    break :blk self.tokenNameIs(key_tok, "constructor");
                }
                // String literal key: "constructor" or 'constructor'
                if (key_tag == .string_literal) {
                    break :blk self.tokenNameIs(key_tok, "constructor");
                }
                break :blk false;
            };

            // Validate constructor restrictions
            if (is_ctor) {
                if (is_async_method) {
                    try self.emitDiagnostic(self.currentSpan(), "'async' modifier cannot appear on a constructor declaration", .{});
                }
                if (is_generator_method) {
                    try self.emitDiagnostic(self.currentSpan(), "A constructor cannot be a generator", .{});
                }
                if (self.is_ts and ts_mod_flags.has_abstract) {
                    try self.emitDiagnostic(self.currentSpan(), "'abstract' modifier cannot appear on a constructor declaration", .{});
                }
                // TS1031: 'declare' modifier cannot appear on class elements of this kind.
                if (self.is_ts and ts_mod_flags.has_declare) {
                    try self.emitDiagnostic(self.currentSpan(), "'declare' modifier cannot appear on class elements of this kind", .{});
                }
            } else if (self.is_ts and ts_mod_flags.has_declare and self.peek() == .l_paren) {
                // TS1031: 'declare' modifier cannot appear on method declarations.
                try self.emitDiagnostic(self.currentSpan(), "'declare' modifier cannot appear on class elements of this kind", .{});
            }

            const prev_in_function = self.in_function;
            const prev_in_constructor = self.in_constructor;
            const prev_in_method = self.in_method;
            const prev_in_generator_m = self.in_generator;
            const prev_in_async_m = self.in_async;
            const prev_in_cf_m = self.in_class_field;
            const prev_in_loop_m = self.in_loop;
            const prev_in_switch_m = self.in_switch;
            const prev_ts_fn_depth_m = self.ts_label_fn_depth;
            const prev_ts_label_count_m = self.ts_label_count;
            self.in_function = true;
            self.in_constructor = is_ctor;
            self.in_method = true;
            self.in_loop = false;
            self.in_switch = false;
            self.ts_label_count = 0;
            if (self.ts_label_fn_depth < std.math.maxInt(u16)) self.ts_label_fn_depth += 1;
            const _saved_nta_x = self.new_target_allowed;
            self.new_target_allowed = true;
            defer self.new_target_allowed = _saved_nta_x;
            self.in_generator = is_generator_method;
            self.in_class_field = false;
            self.in_async = is_async_method;
            self.syncYieldLex();
            defer self.syncYieldLex();
            defer self.in_function = prev_in_function;
            defer self.in_constructor = prev_in_constructor;
            defer self.in_method = prev_in_method;
            defer self.in_generator = prev_in_generator_m;
            defer self.in_async = prev_in_async_m;
            defer self.in_class_field = prev_in_cf_m;
            defer self.in_loop = prev_in_loop_m;
            defer self.in_switch = prev_in_switch_m;
            defer self.ts_label_fn_depth = prev_ts_fn_depth_m;
            defer self.ts_label_count = prev_ts_label_count_m;

            // TS return type annotation: `): Type {`
            self.in_return_type = true;
            const method_return_type = try self.parseOptionalTypeAnnotation();
            self.in_return_type = false;
            // TS1093: Type annotation cannot appear on a constructor declaration.
            if (self.is_ts and is_ctor and method_return_type != .none) {
                try self.emitDiagnostic(self.currentSpan(), "Type annotation cannot appear on a constructor declaration", .{});
            }
            // TS1095: A 'set' accessor cannot have a return type annotation.
            if (self.is_ts and is_setter and method_return_type != .none) {
                try self.emitDiagnostic(self.currentSpan(), "A 'set' accessor cannot have a return type annotation", .{});
            }

            // TS abstract/declare methods may have no body (semicolon instead).
            // Emit as method_def / constructor_def / getter_def / setter_def with body = .none.
            if (self.is_ts and self.peek() != .l_brace) {
                // TS1222: An overload signature cannot be declared as a generator.
                if (is_generator_method and !self.in_ts_ambient) {
                    try self.emitDiagnostic(self.currentSpan(), "An overload signature cannot be declared as a generator", .{});
                }
                // TS1249: A decorator can only decorate a method implementation, not an overload.
                if (had_member_decorator and !self.in_ts_ambient) {
                    try self.emitDiagnostic(self.currentSpan(), "A decorator can only decorate a method implementation, not an overload", .{});
                }
                _ = self.eat(.semicolon);
                const no_body_extra = try self.addExtra(ast.MethodData, .{
                    .params_start = params.start,
                    .params_end = params.end,
                    .body = .none,
                    .return_type = method_return_type,
                    .modifiers = packMemberModifiers(ts_mod_flags, is_static, is_async_method, is_generator_method),
                    .type_params = named_class_type_params.start,
                    .type_params_end = named_class_type_params.end,
                });
                const no_body_tag: Node.Tag = if (is_getter)
                    .getter_def
                else if (is_setter)
                    .setter_def
                else if (is_ctor)
                    .constructor_def
                else
                    .method_def;
                try self.emitScopeClose(.none); // close method scope (no body)
                const no_body_node = try self.addNode(.{
                    .tag = no_body_tag,
                    .main_token = main_tok,
                    .data = .{ .lhs = key, .rhs = NodeIndex.fromInt(no_body_extra) },
                });
                self.patchScopeOpenNode(method_scope_ev, no_body_node);
                return no_body_node;
            }

            if (self.peek() == .l_brace) {
                // 'use strict' directive in method body with non-simple params is SyntaxError in JS.
                // In TypeScript (TS1346/TS1347), this is target-dependent and semantic-only.
                if (!self.is_ts) {
                    const peek_pos: u32 = @intCast(self.tok_i + 1);
                    if (self.tokenExists(peek_pos) and self.tokenTagAt(peek_pos) == .string_literal) {
                        const ts_pos = self.tok_starts_ptr[peek_pos];
                        const text = self.getStringContent(ts_pos);
                        if (std.mem.eql(u8, text, "use strict") and hasNonSimpleParam(self, params)) {
                            try self.emitError("Illegal 'use strict' directive in method with non-simple parameter list");
                            return error.ParseError;
                        }
                    }
                }
                // TS1183: An implementation cannot be declared in ambient contexts.
                if (self.is_ts and (self.in_ts_ambient or ts_mod_flags.has_declare)) {
                    try self.emitDiagnostic(self.currentSpan(), "An implementation cannot be declared in ambient contexts", .{});
                }
                // TS1245: An abstract method cannot have an implementation body.
                if (self.is_ts and ts_mod_flags.has_abstract) {
                    try self.emitDiagnostic(self.currentSpan(), "Method cannot have an implementation because it is marked abstract", .{});
                }
            }

                try self.emitBodyStart();
                const body = try self.parseBlockStatement();
            try self.emitScopeClose(.none); // close method scope

            // Methods always reject duplicate params.
            try self.checkUniqueParams(params);

            // Static method named 'prototype' is invalid (any flavor).
            if (is_static and key != .none) {
                const key_tag = self.node_tags_ptr[key.toInt()];
                const key_tok = self.node_main_token_ptr[key.toInt()];
                const is_name = key_tag == .string_literal or
                    (key_tag == .identifier and self.tokenTagAt(key_tok) != .hash);
                if (!self.is_ts and is_name and self.tokenNameIs(key_tok, "prototype")) {
                    try self.emitError("Static class method cannot be named 'prototype'");
                    return error.ParseError;
                }
            }

            const method_extra = try self.addExtra(ast.MethodData, .{
                .params_start = params.start,
                .params_end = params.end,
                .body = body,
                .return_type = method_return_type,
                .modifiers = packMemberModifiers(ts_mod_flags, is_static, is_async_method, is_generator_method),
                .type_params = named_class_type_params.start,
                .type_params_end = named_class_type_params.end,
            });

            const node_tag: Node.Tag = if (is_getter)
                .getter_def
            else if (is_setter)
                .setter_def
            else
                .method_def;

            const method_node = try self.addNode(.{
                .tag = node_tag,
                .main_token = main_tok,
                .data = .{
                    .lhs = key,
                    .rhs = NodeIndex.fromInt(method_extra),
                },
            });
            self.patchScopeOpenNode(method_scope_ev, method_node);
            return method_node;
        }

        // TS type annotation on field: `name: Type` or `name!: Type`
        // Eat definite assignment assertion `!` first (standalone or before `:`).
        const had_definite_bang_cf = self.is_ts and !self.isOnNewLine() and self.eat(.bang) != null;
        // `x: typeof new.target` is valid in a field type, like the
        // initializer (#120).
        const type_ann = blk: {
            const prev_nta_ann = self.new_target_allowed;
            self.new_target_allowed = true;
            defer self.new_target_allowed = prev_nta_ann;
            break :blk try self.parseOptionalTypeAnnotation();
        };

        // TS1267: Abstract property cannot have an initializer.
        if (self.is_ts and ts_mod_flags.has_abstract and self.peek() == .equal) {
            try self.emitDiagnostic(self.currentSpan(), "Property cannot have an initializer because it is marked abstract", .{});
        }

        // TS1263: `field! = value` or `field!: Type = value` — definite assertion with initializer.
        if (had_definite_bang_cf and self.peek() == .equal) {
            try self.emitDiagnostic(self.currentSpan(), "Declarations with initializers cannot also have definite assignment assertions", .{});
        }

        // Property (field definition).  If there's an initializer, it runs in
        // its own class_field_initializer scope (ESLint model: `this`/closure).
        const field_scope_ev: u32 = if (self.peek() == .equal and self.emit_scope_events)
            try self.emitScopeOpen(.class_field_initializer, .none)
        else
            0;
        const field_has_init = self.peek() == .equal;
        const value: NodeIndex = if (self.eat(.equal) != null) blk: {
            const prev_in_class_field = self.in_class_field;
            const prev_nta_cf2 = self.new_target_allowed;
            const prev_in_async_cf = self.in_async;
            const prev_in_generator_cf = self.in_generator;
            self.in_class_field = true;
            self.new_target_allowed = true;
            // Class field initializers are not async contexts. TypeScript still
            // reads `await expr` there as an AwaitExpression (TS1308).
            self.in_async = false;
            self.in_generator = false;
            self.syncYieldLex();
            defer {
                self.in_class_field = prev_in_class_field;
                self.new_target_allowed = prev_nta_cf2;
                self.in_async = prev_in_async_cf;
                self.in_generator = prev_in_generator_cf;
                self.syncYieldLex();
            }
            break :blk try self.parseAssignmentExpression();
        } else .none;
        if (field_has_init) try self.emitScopeClose(.none);

        // Require ; or ASI after field definition
        if (self.eat(.semicolon) == null and self.peek() != .r_brace and !self.isOnNewLine()) {
            try self.emitDiagnostic(self.currentSpan(), "Expected ';' after class field definition", .{});
            return error.ParseError;
        }

        // Class field name early errors: cannot be named 'constructor'; static cannot be 'prototype'.
        if (key != .none and !self.is_ts) {
            const key_tag = self.node_tags_ptr[key.toInt()];
            const key_tok = self.node_main_token_ptr[key.toInt()];
            // A private name (#x) starts with a hash and never matches.
            if (key_tag == .string_literal or
                (key_tag == .identifier and self.tokenTagAt(key_tok) != .hash))
            {
                if (self.tokenNameIs(key_tok, "constructor")) {
                    try self.emitError("Class field cannot be named 'constructor'");
                    return error.ParseError;
                }
                if (is_static and self.tokenNameIs(key_tok, "prototype")) {
                    try self.emitError("Static class field cannot be named 'prototype'");
                    return error.ParseError;
                }
            }
        }

        const prop_extra = try self.addExtra(ast.PropertyData, .{
            .value = value,
            .type_annotation = type_ann,
            .optional = member_is_optional,
        });
        const prop_node = try self.addNode(.{
            .tag = .property_def,
            .main_token = main_tok,
            .data = .{
                .lhs = key,
                .rhs = NodeIndex.fromInt(prop_extra),
            },
        });
        // Scope.block for a class_field_initializer scope points at the VALUE
        // expression (matches tree walker: `scope_node = prop_data.value`).
        if (field_has_init and value != .none) self.patchScopeOpenNode(field_scope_ev, value);
        return prop_node;
    }

    /// Parse a class property key (identifier, string, number, keyword used as name).
    pub fn parseClassPropertyKey(self: *Parser) Error!NodeIndex {
        switch (self.peek()) {
            .identifier, .kw_static, .kw_get, .kw_set, .kw_async,
            .kw_from, .kw_as, .kw_of, .kw_let, .kw_target, .kw_meta,
            => return self.parseIdentifier(),
            .hash => {
                // Private field: #name (keywords are valid private names too: #await, #yield, etc.)
                const hash_tok = self.advance();
                const hash_start = self.tok_starts_ptr[hash_tok];
                if (self.peek() == .identifier or self.peek().isKeyword() or self.peek() == .escaped_keyword) {
                    const ident_tok: u32 = self.tokIdx();
                    const ident_start = self.tok_starts_ptr[ident_tok];
                    if (ident_start != hash_start + 1) {
                        try self.emitError("No whitespace allowed between `#` and identifier");
                    }
                    // #constructor is forbidden as private name (TS gives TS18012, not a parse error).
                    if (!self.is_ts and self.tokenNameIs(ident_tok, "constructor")) {
                        try self.emitError("'#constructor' is not a valid private name");
                    }
                    _ = self.advance();
                }
                return self.addNode(.{
                    .tag = .identifier,
                    .main_token = hash_tok,
                    .data = .{ .lhs = .none, .rhs = .none },
                });
            },
            .string_literal => {
                const tok = self.advance();
                return self.addNode(.{
                    .tag = .string_literal,
                    .main_token = tok,
                    .data = .{ .lhs = .none, .rhs = .none },
                });
            },
            .number_literal, .bigint_literal => {
                const tok = self.advance();
                const node_tag: Node.Tag = if (self.tokenTagAt(tok) == .bigint_literal) .bigint_literal else .number_literal;
                return self.addNode(.{
                    .tag = node_tag,
                    .main_token = tok,
                    .data = .{ .lhs = .none, .rhs = .none },
                });
            },
            .escaped_keyword => return self.parseIdentifier(),
            else => {
                if (self.peek().isKeyword()) {
                    return self.parseIdentifier();
                }
                try self.emitDiagnostic(self.currentSpan(), "expected class member name", .{});
                return error.ParseError;
            },
        }
    }

    /// Parse a class member's formal parameters.
    pub fn parseFormalParameters(self: *Parser) Error!SubRange {
        return self.parseFormalParametersInContext(true);
    }

    fn parseFormalParametersInContext(self: *Parser, comptime class_member: bool) Error!SubRange {
        _ = try self.expect(.l_paren);

        const prev_fp = self.in_fn_params;
        self.in_fn_params = true;
        defer self.in_fn_params = prev_fp;
        const prev_list = self.beginParamList();
        defer self.endParamList(prev_list);

        const scratch_top = self.scratch.items.len;
        defer self.scratch.shrinkRetainingCapacity(scratch_top);

        if (self.peek() != .r_paren) {
            const first = try self.parseFormalParameterInContext(class_member);
            try self.scratchPush(first);

            // Check: rest parameter cannot have trailing comma
            const first_tag = self.node_tags_ptr[@intFromEnum(first)];
            if (first_tag == .rest_element and self.peek() == .comma) {
                try self.emitDiagnostic(self.currentSpan(), "Rest parameter must not have a trailing comma", .{});
                return error.ParseError;
            }

            while (self.eat(.comma) != null) {
                if (self.peek() == .r_paren) break; // trailing comma
                const param = try self.parseFormalParameterInContext(class_member);
                try self.scratchPush(param);

                // Check: rest parameter cannot have trailing comma
                const ptag = self.node_tags_ptr[@intFromEnum(param)];
                if (ptag == .rest_element and self.peek() == .comma) {
                    try self.emitDiagnostic(self.currentSpan(), "Rest parameter must not have a trailing comma", .{});
                    return error.ParseError;
                }
                // TS1016: A required parameter cannot follow an optional parameter.
                // Treated as semantic/config-dependent (emitted by JSDoc checks, not purely syntactic).
            }
        }

        _ = try self.expect(.r_paren);
        try self.finishParamList();

        const params = self.scratch.items[scratch_top..];

        // Rest parameter must be last (skip in TS — semantic error)
        if (!self.is_ts and params.len > 1) {
            for (params[0 .. params.len - 1]) |param_raw| {
                const ptag = self.node_tags_ptr[@intCast(param_raw)];
                if (ptag == .rest_element) {
                    try self.emitDiagnostic(self.currentSpan(), "Rest parameter must be last formal parameter", .{});
                    return error.ParseError;
                }
            }
        }

        return self.listToSubRange(params);
    }

    /// Parse a single formal parameter (binding, possibly with type annotation and default or rest).
    pub fn parseFormalParameter(self: *Parser) Error!NodeIndex {
        return self.parseFormalParameterInContext(false);
    }

    fn parseFormalParameterInContext(self: *Parser, comptime class_member: bool) Error!NodeIndex {
        // TS parameter decorators: @dec before parameter
        var had_param_decorator = false;
        if (self.is_ts) {
            while (self.peek() == .at_sign) {
                had_param_decorator = true;
                // TS1206: parameter decorators are only valid with experimental decorators.
                if (!self.experimental_decorators) {
                    try self.emitDiagnostic(self.currentSpan(), "Decorators are not valid here.", .{});
                }
                _ = self.advance(); // skip '@'
                // Decorator arguments execute in the enclosing scope, so `await`
                // inside them is technically a TS1308 (semantic) error. TS's
                // parser accepts `@dec(await value)` syntactically and lets the
                // type-checker flag it; ez does the same by temporarily relaxing
                // `in_async` and `in_fn_params` while parsing decorator expressions.
                const _saved_in_async = self.in_async;
                const _saved_in_fn_params = self.in_fn_params;
                self.in_async = true;
                self.in_fn_params = false;
                defer self.in_async = _saved_in_async;
                defer self.in_fn_params = _saved_in_fn_params;
                if (class_member) {
                    _ = try expressions.parseDecoratorExpression(self);
                } else if (self.peek() == .l_paren) {
                    // @(expr) — parse the expression so await/yield errors surface.
                    _ = self.advance(); // eat '('
                    _ = try self.parseAssignmentExpression();
                    _ = try self.expect(.r_paren);
                } else {
                    if (self.peek() == .identifier or self.peek().isKeyword()) _ = self.advance();
                    while (self.peek() == .dot) {
                        _ = self.advance();
                        if (self.peek() == .identifier or self.peek().isKeyword()) _ = self.advance();
                    }
                    if (self.peek() == .l_paren) {
                        // @dec(args) — parse arguments to detect await/yield in wrong context.
                        _ = self.advance(); // eat '('
                        while (self.peek() != .r_paren and !self.isAtEnd()) {
                            _ = try self.parseAssignmentExpression();
                            if (self.peek() == .comma) _ = self.advance() else break;
                        }
                        _ = try self.expect(.r_paren);
                    }
                }
            }
        }

        // TS1433: decorator/modifier not allowed on `this` parameter
        if (had_param_decorator and self.peek() == .kw_this) {
            try self.emitDiagnostic(self.currentSpan(), "Neither decorators nor modifiers may be applied to 'this' parameters", .{});
        }

        // Rest parameter: `...binding`
        if (self.eat(.ellipsis)) |ellipsis_tok| {
            const binding = try self.parseBindingPattern();
            // Declare AFTER the type annotation: a parameter is not in scope for its
            // own type annotation, so its identifiers resolve in the enclosing scope (#53).
            const annotation_mark = self.eventMark();
            const rest_type_annotation = try self.parseOptionalTypeAnnotation();
            try self.declareParam(binding, annotation_mark);
            return self.addNode(.{
                .tag = .rest_element,
                .main_token = ellipsis_tok,
                .data = .{
                    .lhs = binding,
                    .rhs = rest_type_annotation,
                },
            });
        }

        // TS parameter modifiers: public, private, protected, readonly, override
        // If any access/readonly modifier is present, wrap the param in ts_parameter_property.
        var param_prop_main_tok: ?TokenIndex = null;
        if (self.is_ts) {
            const saved_tok = self.tok_i;
            var first_mod_tok: ?TokenIndex = null;
            // Track modifier ordering: access(1) → override(2) → readonly(3)
            var param_mod_last_phase: u8 = 0;
            while (self.peek() == .identifier or self.peek() == .kw_readonly or
                self.peek() == .kw_override)
            {
                const text = self.tokenText(self.tokIdx());
                const is_access = std.mem.eql(u8, text, "public") or
                    std.mem.eql(u8, text, "private") or
                    std.mem.eql(u8, text, "protected");
                const is_override = self.peek() == .kw_override or std.mem.eql(u8, text, "override");
                const is_readonly = self.peek() == .kw_readonly;
                const is_mod = is_access or is_override or is_readonly;
                if (!is_mod) break;
                const next = self.peekAt(1);
                if (next == .colon or next == .comma or next == .r_paren or
                    next == .equal or next == .question)
                    break;
                if (first_mod_tok == null) first_mod_tok = self.tokIdx();
                // TS1029: check modifier ordering; TS1028: check duplicate access modifiers
                const phase: u8 = if (is_access) 1 else if (is_override) 2 else 3;
                if (phase < param_mod_last_phase) {
                    try self.emitDiagnostic(self.currentSpan(), "Modifier order is incorrect", .{});
                } else if (phase == param_mod_last_phase and is_access) {
                    try self.emitDiagnostic(self.currentSpan(), "Accessibility modifier already seen", .{});
                }
                if (phase > param_mod_last_phase) param_mod_last_phase = phase;
                _ = self.advance();
            }
            // Detect parameter property: modifier consumed AND next token is a binding identifier
            // (not just a modifier used as a variable name like `readonly name`).
            if (first_mod_tok != null and self.tok_i > saved_tok) {
                param_prop_main_tok = first_mod_tok;
            }
        }

        // TS `this` parameter: `this: Type` or `this` (contextual typing)
        if (self.is_ts and self.peek() == .kw_this) {
            const next = self.peekAt(1);
            if (next == .colon or next == .comma or next == .r_paren) {
                const this_tok = self.advance(); // eat 'this'
                const this_type_ann = try self.parseOptionalTypeAnnotation();
                return self.addNode(.{
                    .tag = .identifier,
                    .main_token = this_tok,
                    .data = .{ .lhs = .none, .rhs = this_type_ann },
                });
            }
        }

        const main_tok: u32 = self.tokIdx();
        const binding = try self.parseBindingPattern();

        const is_optional_ts = if (self.is_ts) (self.eat(.question) != null) else false;
        // Parse the type annotation BEFORE declaring the parameter: in TypeScript a
        // parameter is not in scope for its own type annotation, so identifiers there
        // (e.g. `foo` in `foo: foo.Foo`) resolve in the enclosing scope. The default
        // value, parsed below, IS in the parameter scope — so the declare sits
        // between them (#53).
        const annotation_mark = self.eventMark();
        const param_type_annotation = try self.parseOptionalTypeAnnotation();
        try self.declareParam(binding, annotation_mark);

        // Attach type annotation and optional flag to identifier binding.
        const binding_tag = self.node_tags_ptr[binding.toInt()];
        if (binding_tag == .identifier) {
            if (param_type_annotation != .none) {
                self.node_data_ptr[binding.toInt()].rhs = param_type_annotation;
                // @typescript-eslint extends the parameter Identifier's range
                // through its typeAnnotation. Update end_tok so rules calling
                // sourceCode.getText(param) get `name: Type`, not just `name`.
                self.node_end_toks[binding.toInt()] = self.lastConsumedToken();
                // Annotation lives in the identifier's data.rhs → parent is
                // derivable by buildParentsOnly, no fixup needed.
            }
            // Encode optional `?` marker in lhs (lhs=root/0 means optional; lhs=none means not).
            if (is_optional_ts) {
                self.node_data_ptr[binding.toInt()].lhs = .root;
            }
        } else if (param_type_annotation != .none and
            (binding_tag == .object_pattern or binding_tag == .array_pattern))
        {
            // Patterns can't store the annotation inline (their data
            // slots hold a SubRange).  Wire parents[type_ann] = pattern
            // so downstream rules can discover the annotation by
            // scanning ts_type_annotation children whose parent matches.
            const ann_idx = param_type_annotation.toInt();
            try self.parent_fixups.append(self.gpa, ann_idx);
            try self.parent_fixups.append(self.gpa, @intCast(binding.toInt()));
            self.node_end_toks[binding.toInt()] = self.lastConsumedToken();
        }

        // TS1015: Parameter cannot have question mark and initializer.
        if (self.is_ts and is_optional_ts and self.peek() == .equal) {
            try self.emitDiagnostic(self.currentSpan(), "Parameter cannot have question mark and initializer", .{});
        }

        // Default value: `param = defaultExpr`
        const inner_param: NodeIndex = if (self.eat(.equal) != null) blk: {
            // Set decl_name_text so named fn/class exprs in the default get fn_expr_name binding.
            const saved_decl_name = self.decl_name_text;
            if (self.emit_scope_events and binding_tag == .identifier) {
                self.decl_name_text = self.tokenText(self.node_main_token_ptr[binding.toInt()]);
            }
            defer self.decl_name_text = saved_decl_name;
            const default_val = try self.parseAssignmentExpression();
            break :blk try self.addNode(.{
                .tag = .assignment_pattern,
                .main_token = main_tok,
                .data = .{
                    .lhs = binding,
                    .rhs = default_val,
                },
            });
        } else binding;

        // Wrap in TSParameterProperty if access/readonly modifiers were present.
        if (param_prop_main_tok) |mod_tok| {
            // TS1187: A parameter property may not be declared using a binding pattern.
            if (binding_tag == .object_pattern or binding_tag == .array_pattern) {
                try self.emitDiagnostic(self.currentSpan(), "A parameter property may not be declared using a binding pattern", .{});
            }
            return self.addNode(.{
                .tag = .ts_parameter_property,
                .main_token = mod_tok,
                .data = .{ .lhs = inner_param, .rhs = .none },
            });
        }

        return inner_param;
    }

    // ────────────────────────────────────────────────────────────
    // Module parsers
    // ────────────────────────────────────────────────────────────

    /// Parse `import ... from '...'` and `import '...'`.
    pub fn parseImportDeclaration(self: *Parser) Error!NodeIndex {
        const import_tok = self.advance(); // eat 'import'
        self.is_module = true;

        // TS import alias: `import X = Y.Z;` or `import X = require('...');`
        // Also: `import type X = Y.Z;`
        if (self.is_ts) {
            // Skip `type` keyword if present
            const start_tok = self.tok_i;
            const alias_p1 = self.peekAt(1);
            if (self.peek() == .kw_type and (alias_p1 == .identifier or alias_p1.isKeyword()) and self.peekAt(2) == .equal) {
                _ = self.advance(); // eat 'type'
            }
            const alias_cur = self.peek();
            if ((alias_cur == .identifier or alias_cur.isKeyword()) and self.peekAt(1) == .equal) {
                // TS1214: strict reserved words cannot be used as import alias names in strict mode.
                try self.checkStrictBinding(self.tokIdx());
                const name_tok = self.tokIdx(); // the binding identifier `X` (before `=`)
                _ = self.advance(); // eat name
                _ = self.advance(); // eat '='
                // TS1202 (`import X = require("mod")` requires module: commonjs) is a
                // semantic error keyed off the compiler's `module` setting, not a parse
                // error — it depends on tsconfig that the parser doesn't see. Files
                // annotated `// @module: commonjs` (e.g. TS conformance fixtures) parse
                // fine; let downstream type-aware tooling raise TS1202 when applicable.
                // TS1005: `import X = module(...)` — old TS syntax; module cannot be called here.
                // Only `require(...)` is valid as a call in import aliases.
                if (self.peekAt(1) == .l_paren and (self.peek() == .kw_module or
                    (self.peek() == .identifier and !std.mem.eql(u8, self.tokenText(self.tokIdx()), "require"))))
                {
                    try self.emitDiagnostic(self.currentSpan(), "';' expected", .{});
                }
                // TS1141: `import X = require(nonLiteral)` — argument must be a string literal.
                if (self.peek() == .identifier and
                    std.mem.eql(u8, self.tokenText(self.tokIdx()), "require") and
                    self.peekAt(1) == .l_paren and
                    self.peekAt(2) != .string_literal)
                {
                    try self.emitDiagnostic(self.currentSpan(), "A string literal is expected", .{});
                    return error.ParseError;
                }
                // TS1003/TS1359: import alias value must be a qualified identifier or require().
                // Check that the current token is an identifier (or keyword usable as namespace).
                const cur = self.peek();
                if (cur == .kw_null or cur == .kw_true or cur == .kw_false or
                    cur == .kw_this or cur == .kw_super)
                {
                    try self.emitDiagnostic(self.currentSpan(), "Identifier expected. '{s}' is a reserved word that cannot be used here", .{self.tokenText(self.tokIdx())});
                } else if (cur != .identifier and !cur.isKeyword() and cur != .kw_from and cur != .kw_of) {
                    try self.emitDiagnostic(self.currentSpan(), "Identifier expected", .{});
                }
                // Declare the local binding `X` so references resolve to it, mirroring
                // the namespace (`import * as X`) and default-import paths. Emitted
                // after the error guards above so a rejected `require(nonLiteral)`
                // leaves no orphaned symbol (#64).
                const local_node = try self.addNode(.{
                    .tag = .identifier,
                    .main_token = name_tok,
                    .data = .{ .lhs = .none, .rhs = .none },
                });
                try self.emitDeclare(.import_binding, local_node);
                // `require('...')` or qualified name `A.B.C`. A qualified name
                // may start with `await`, which is not an operator there.
                const saved_async_alias = self.in_async;
                if (cur == .kw_await) self.in_async = false;
                defer self.in_async = saved_async_alias;
                const module_ref = try self.parseAssignmentExpression();
                _ = self.eat(.semicolon);
                const decl = try self.addNode(.{
                    .tag = .import_decl,
                    .main_token = import_tok,
                    .data = .{ .lhs = .none, .rhs = module_ref },
                });
                // Anchor the binding under the declaration. `import_decl` uses lhs as
                // the import-equals discriminator (.none) and rhs as the module
                // reference, so the binding has no data slot — link it via
                // parent_fixups (child, parent) for parent-tree walks.
                try self.parent_fixups.append(self.gpa, @intFromEnum(local_node));
                try self.parent_fixups.append(self.gpa, @intFromEnum(decl));
                return decl;
            }
            // Not an import alias — reset position
            self.tok_i = start_tok;
        }

        // Bare import: `import 'module';` or `import 'module' with { ... };`
        if (self.peek() == .string_literal) {
            const source_tok = self.advance();
            // Create source_node BEFORE consuming attributes/semicolon so its
            // end_tok records only the string literal (rules report on node.source).
            const source_node = try self.addNode(.{
                .tag = .string_literal,
                .main_token = source_tok,
                .data = .{ .lhs = .none, .rhs = .none },
            });
            try self.skipImportAttributes();
            try self.expectSemicolon();
            const extra = try self.addExtra(ast.ImportData, .{
                .specifiers_start = 0,
                .specifiers_end = 0,
                .source = source_node,
            });

            return self.addNode(.{
                .tag = .import_decl,
                .main_token = import_tok,
                .data = .{
                    .lhs = NodeIndex.fromInt(extra),
                    .rhs = .none,
                },
            });
        }

        const scratch_top = self.scratch.items.len;
        defer self.scratch.shrinkRetainingCapacity(scratch_top);

        // `import defer * as ns from '...'` or `import source x from '...'`
        // TS18058: `import defer X from '...'` (default) is not allowed — only namespace form.
        const ds_p1 = self.peekAt(1);
        var had_defer = false;
        if (self.peek() == .identifier and
            (std.mem.eql(u8, self.tokenText(self.tokIdx()), "defer") or
            std.mem.eql(u8, self.tokenText(self.tokIdx()), "source")) and
            (ds_p1 == .asterisk or ds_p1 == .identifier))
        {
            had_defer = std.mem.eql(u8, self.tokenText(self.tokIdx()), "defer");
            _ = self.advance(); // skip modifier (defer/source)
            // `import defer X from '...'` is invalid (TS18058): deferred imports must be namespace.
            if (had_defer and self.peek() != .asterisk) {
                try self.emitDiagnostic(self.currentSpan(), "Default imports are not allowed in a deferred import", .{});
                return error.ParseError;
            }
        }

        // TS `import type { ... }` or `import type X from '...'` or `import type * as X from '...'`.
        // The binding-name slot accepts contextual keywords too (`type`, `from`, `as`),
        // so `import type from from '...'` is type-only import of `from`. Disambiguate
        // `import type X from ...` (modifier + default) from `import type from ...`
        // (default named `type`) by peeking at the third token: if it's `from`, the
        // second token is the binding name and the first `type` is the modifier.
        var is_type_import = false;
        const type_imp_p1 = self.peekAt(1);
        if (self.is_ts and self.peek() == .kw_type and
            (type_imp_p1 == .l_brace or type_imp_p1 == .identifier or type_imp_p1 == .asterisk or
                ((type_imp_p1.isTsContextualKeyword() or type_imp_p1 == .kw_as or type_imp_p1 == .kw_from) and
                 self.peekAt(2) == .kw_from)))
        {
            _ = self.advance(); // skip 'type'
            is_type_import = true;
        }

        // `async` can also be a default import binding in JavaScript.
        // In TypeScript, `import type from 'a';` binds `type` as a name,
        // distinct from the type-only import modifier handled above.
        const def_import_starts = (self.peek() == .identifier or self.peek() == .kw_async) or
            (self.is_ts and self.peek() == .kw_await) or
            (self.is_ts and (self.peek().isTsContextualKeyword() or
                self.peek() == .kw_as or self.peek() == .kw_from) and
                self.peekAt(1) == .kw_from);
        if (def_import_starts) {
            const local_tok: u32 = self.tokIdx();
            // TS1214: strict reserved words cannot be used as default import binding names.
            try self.checkStrictBinding(local_tok);
            _ = self.advance();

            // Create a real identifier node for the local binding.
            // (Used as a reference target, so use .identifier not .property_ident.)
            const local_node = try self.addNode(.{
                .tag = .identifier,
                .main_token = local_tok,
                .data = .{ .lhs = .none, .rhs = .none },
            });


            const spec = try self.addNode(.{
                .tag = .import_default_specifier,
                .main_token = local_tok,
                .data = .{
                    .lhs = local_node,
                    .rhs = .none,
                },
            });
            try self.scratchPush(spec);
            try self.emitDeclare(if (is_type_import) .type_import_binding else .import_binding, local_node);

            // May be followed by `, { ... }` or `, * as ns`
            if (self.eat(.comma) != null) {
                if (self.peek() == .l_brace) {
                    try self.parseNamedImportSpecifiers(is_type_import);
                } else if (self.peek() == .asterisk) {
                    const ns_spec = try self.parseNamespaceImportSpecifier(is_type_import);
                    try self.scratchPush(ns_spec);
                } else {
                    try self.emitDiagnostic(self.currentSpan(), "expected '{{' or '*' after default import name and ','", .{});
                    return error.ParseError;
                }
            }
        } else if (self.peek() == .l_brace) {
            try self.parseNamedImportSpecifiers(is_type_import);
        } else if (self.peek() == .asterisk) {
            const ns_spec = try self.parseNamespaceImportSpecifier(is_type_import);
            try self.scratchPush(ns_spec);
        } else {
            try self.emitDiagnostic(self.currentSpan(), "expected import specifiers", .{});
            return error.ParseError;
        }

        // `from 'source'`
        _ = try self.expect(.kw_from);
        const source_tok = try self.expect(.string_literal);
        // Create source_node BEFORE consuming attributes/semicolon so its
        // end_tok records only the string literal.
        const source_node = try self.addNode(.{
            .tag = .string_literal,
            .main_token = source_tok,
            .data = .{ .lhs = .none, .rhs = .none },
        });
        // Optional import attributes: `with { key: "value" }` or `assert { key: "value" }`
        try self.skipImportAttributes();
        try self.expectSemicolon();

        const specs = self.scratch.items[scratch_top..];
        const range = try self.listToSubRange(specs);
        const extra = try self.addExtra(ast.ImportData, .{
            .specifiers_start = range.start,
            .specifiers_end = range.end,
            .source = source_node,
        });

        return self.addNode(.{
            .tag = .import_decl,
            .main_token = import_tok,
            .data = .{
                .lhs = NodeIndex.fromInt(extra),
                .rhs = .none,
            },
        });
    }

    /// Parse `{ x, y as z }` import specifiers, appending to self.scratch.
    pub fn parseNamedImportSpecifiers(self: *Parser, force_type: bool) Error!void {
        _ = try self.expect(.l_brace);

        while (self.peek() != .r_brace and !self.isAtEnd()) {
            // TS inline type specifier: `import { type foo }` or `import { type foo as bar }`
            var specifier_is_type = force_type;
            if (self.is_ts and self.peek() == .kw_type) {
                const next = self.peekAt(1);
                if (next == .identifier or next == .escaped_keyword or next.isTsContextualKeyword() or
                    next == .kw_default or next == .string_literal)
                {
                    _ = self.advance(); // skip 'type' modifier
                    specifier_is_type = true;
                }
            }
            const imported_tok: u32 = self.tokIdx();
            const imported_is_string = self.peek() == .string_literal;
            if (imported_is_string) {
                try self.validateModuleExportName(imported_tok);
                _ = self.advance();
            } else {
                _ = try self.expectModuleIdentifierName();
            }

            // Create imported_node BEFORE consuming `as local` so its end_tok
            // records only the imported name (matches ESTree shape).
            const imported_node = if (imported_is_string)
                try self.addNode(.{
                    .tag = .property_literal,
                    .main_token = imported_tok,
                    .data = .{ .lhs = .none, .rhs = .none },
                })
            else
                try self.addNode(.{
                    .tag = .property_ident,
                    .main_token = imported_tok,
                    .data = .{ .lhs = .none, .rhs = .none },
                });

            // `as` alias — local binding can be identifier or contextual keyword
            var local_tok = imported_tok;
            var has_alias = false;
            if (self.eat(.kw_as) != null) {
                has_alias = true;
                const alias_t = self.peek();
                if (alias_t == .identifier or alias_t == .kw_as or alias_t == .kw_of or
                    alias_t == .kw_from or alias_t == .kw_let or alias_t == .kw_get or
                    alias_t == .kw_set or alias_t == .kw_static or alias_t == .kw_async or
                    alias_t == .kw_yield or alias_t == .kw_await or alias_t == .kw_default)
                {
                    local_tok = self.advance();
                } else {
                    local_tok = try self.expect(.identifier);
                }
            } else {
                // Without alias, the imported name is also the local binding —
                // must be a valid identifier, not a reserved keyword.
                const tag = self.tokenTagAt(imported_tok);
                if (tag != .identifier and !tag.isTsContextualKeyword() and tag != .kw_as and
                    tag != .kw_from and tag != .kw_of and tag != .kw_let and tag != .kw_async and
                    tag != .kw_get and tag != .kw_set and tag != .kw_static and tag != .kw_default and
                    !(self.is_ts and tag == .kw_await))
                {
                    try self.emitDiagnostic(self.currentSpan(), "reserved word cannot be used as local binding in import", .{});
                    return error.ParseError;
                }
            }

            // In strict mode (modules are always strict), eval/arguments cannot be
            // used as binding identifiers (including import local bindings).
            if (self.is_module and !self.is_ts) {
                const local_text = self.tokenText(local_tok);
                if (self.tokenNameIs(local_tok, "eval") or self.tokenNameIs(local_tok, "arguments")) {
                    try self.emitDiagnostic(self.currentSpan(),
                        "'{s}' cannot be used as a binding in strict mode", .{local_text});
                    return error.ParseError;
                }
            }
            // In module mode, `await` is reserved and cannot be used as a local import binding.
            if (self.is_module and !self.is_ts and self.tokenTagAt(local_tok) == .kw_await) {
                try self.emitDiagnostic(self.currentSpan(),
                    "'await' is a reserved word at the top-level of a module", .{});
                return error.ParseError;
            }

            // local binding: if no alias and imported was an identifier, reuse imported as local.
            // Otherwise, create a fresh identifier node for the local binding.
            const local_node = if (!has_alias and !imported_is_string)
                // `import { foo }` — imported and local are the same identifier. We still
                // need a distinct node since local is a binding (reference target) while
                // imported is a property name. Create a real identifier node.
                try self.addNode(.{
                    .tag = .identifier,
                    .main_token = local_tok,
                    .data = .{ .lhs = .none, .rhs = .none },
                })
            else
                try self.addNode(.{
                    .tag = .identifier,
                    .main_token = local_tok,
                    .data = .{ .lhs = .none, .rhs = .none },
                });

            const spec = try self.addNode(.{
                .tag = .import_specifier,
                .main_token = imported_tok,
                .data = .{
                    .lhs = imported_node,
                    .rhs = local_node,
                },
            });
            try self.scratchPush(spec);
            try self.emitDeclare(if (specifier_is_type) .type_import_binding else .import_binding, local_node);

            if (self.eat(.comma) == null) break;
        }

        _ = try self.expect(.r_brace);
    }

    /// Parse `* as ns`.
    pub fn parseNamespaceImportSpecifier(self: *Parser, is_type_import: bool) Error!NodeIndex {
        const star_tok = try self.expect(.asterisk);
        _ = try self.expect(.kw_as);
        // The binding name accepts identifiers, TS contextual keywords (`type`,
        // `namespace`, etc.), and `as`/`from` themselves — none are reserved at
        // value position in JS or TS. Examples that must parse:
        //   `import * as type from 'x';`
        //   `import * as as from 'x';`     (binding name `as`)
        //   `import * as from from 'x';`   (binding name `from`)
        const local_tok: u32 = blk: {
            const t = self.peek();
            if (t == .identifier) break :blk self.advance();
            if (self.is_ts and (t.isTsContextualKeyword() or t == .kw_await)) break :blk self.advance();
            if (t == .kw_as or t == .kw_from) break :blk self.advance();
            _ = try self.expect(.identifier); // produces the standard error
            unreachable;
        };

        // TS1214: Strict reserved words cannot be used as namespace import binding names.
        try self.checkStrictBinding(local_tok);

        const local_node = try self.addNode(.{
            .tag = .identifier,
            .main_token = local_tok,
            .data = .{ .lhs = .none, .rhs = .none },
        });


        const declare_ev = self.ev_len;
        try self.emitDeclare(.import_binding, local_node);
        // Declared as a value binding, but erased: mark it for the JSX factory lookup.
        if (is_type_import and self.ev_len > declare_ev) self.ev_ptr[declare_ev]._pad = 1;
        return self.addNode(.{
            .tag = .import_namespace_specifier,
            .main_token = star_tok,
            .data = .{
                .lhs = local_node,
                .rhs = .none,
            },
        });
    }

    /// Parse `export { ... }`, `export default ...`, `export * from '...'`,
    /// `export var/let/const/function/class`.
    pub fn parseExportDeclaration(self: *Parser) Error!NodeIndex {
        const export_tok = self.advance(); // eat 'export'
        self.is_module = true;

        switch (self.peek()) {
            .kw_default => {
                // TS1319: "A default export can only be used in an ECMAScript-style module"
                // — emitted in TS namespace bodies. Ambient module declarations
                // (`declare module 'x' { export default y; }`) are ECMAScript modules
                // and must be accepted, but they're nested inside `in_ts_namespace`
                // bookkeeping. Use `in_ts_ambient` as the carve-out: ambient module
                // bodies are real ES modules; only "real" namespaces (`namespace N {}`)
                // should reject `export default`.
                if (self.is_ts and self.in_ts_namespace and !self.in_ts_ambient) {
                    try self.emitDiagnostic(self.currentSpan(), "A default export can only be used in an ECMAScript-style module", .{});
                }
                return self.parseExportDefault(export_tok);
            },
            .l_brace => return self.parseExportNamed(export_tok, false),
            .asterisk => return self.parseExportAll(export_tok),
            .kw_var, .kw_let => {
                const decl = try self.parseVariableDeclaration();
                try self.registerExportBindings(decl);
                return self.addNode(.{
                    .tag = .export_named,
                    .main_token = export_tok,
                    .data = .{ .lhs = decl, .rhs = .none },
                });
            },
            .kw_const => {
                // TS `export const enum`
                if (self.is_ts and self.peekAt(1) == .kw_enum) {
                    _ = self.advance(); // eat 'const'
                    const decl = try typescript.parseEnumDeclaration(self);
                    return self.addNode(.{
                        .tag = .export_named,
                        .main_token = export_tok,
                        .data = .{ .lhs = decl, .rhs = .none },
                    });
                }
                const decl = try self.parseVariableDeclaration();
                try self.registerExportBindings(decl);
                return self.addNode(.{
                    .tag = .export_named,
                    .main_token = export_tok,
                    .data = .{ .lhs = decl, .rhs = .none },
                });
            },
            .kw_function => {
                const decl = try self.parseFunctionDeclaration();
                // fn_decl.data.lhs = extra index to FnData; FnData.name is the first field.
                if (decl != .none) {
                    const fd_idx = self.node_data_ptr[decl.toInt()].lhs.toInt();
                    if (fd_idx < self.extra_data.items.len) {
                        const name_node = NodeIndex.fromInt(self.extra_data.items[fd_idx]);
                        if (name_node != .none and self.node_tags_ptr[name_node.toInt()] == .identifier) {
                            const ntok = self.node_main_token_ptr[name_node.toInt()];
                            try self.addExportedName(try self.identifierName(ntok));
                        }
                    }
                }
                return self.addNode(.{
                    .tag = .export_named,
                    .main_token = export_tok,
                    .data = .{
                        .lhs = decl,
                        .rhs = .none,
                    },
                });
            },
            .kw_class => {
                const decl = try self.parseClassDeclaration();
                // class_decl.data.lhs = extra index to ClassData; ClassData.name is the first field.
                if (decl != .none) {
                    const cd_idx = self.node_data_ptr[decl.toInt()].lhs.toInt();
                    if (cd_idx < self.extra_data.items.len) {
                        const name_node = NodeIndex.fromInt(self.extra_data.items[cd_idx]);
                        if (name_node != .none and self.node_tags_ptr[name_node.toInt()] == .identifier) {
                            const ntok = self.node_main_token_ptr[name_node.toInt()];
                            try self.addExportedName(try self.identifierName(ntok));
                        }
                    }
                }
                return self.addNode(.{
                    .tag = .export_named,
                    .main_token = export_tok,
                    .data = .{
                        .lhs = decl,
                        .rhs = .none,
                    },
                });
            },
            .kw_async => {
                if (self.peekAt(1) == .kw_function and !self.hasNewLineBetween(self.tokIdx(), @intCast(self.tok_i + 1))) {
                    const decl = try self.parseFunctionDeclaration();
                    return self.addNode(.{
                        .tag = .export_named,
                        .main_token = export_tok,
                        .data = .{
                            .lhs = decl,
                            .rhs = .none,
                        },
                    });
                }
                try self.emitDiagnostic(self.currentSpan(), "unexpected token after 'export'", .{});
                return error.ParseError;
            },
            else => {
                if (self.is_ts) {
                    return self.parseExportTs(export_tok);
                }
                try self.emitDiagnostic(self.currentSpan(), "unexpected token after 'export'", .{});
                return error.ParseError;
            },
        }
    }

    /// Parse TypeScript-specific export forms:
    /// - `export = expr;`
    /// - `export as namespace Name;`
    /// - `export interface/type/enum/namespace/module/abstract class/declare`
    fn parseExportTs(self: *Parser, export_tok: TokenIndex) Error!NodeIndex {
        // export = expr; (TS CommonJS-style export)
        if (self.peek() == .equal) {
            // TS1063: An export assignment cannot be used in a namespace.
            if (self.in_ts_namespace and !self.in_ts_ambient) {
                try self.emitDiagnostic(self.currentSpan(), "An export assignment cannot be used in a namespace", .{});
            }
            // TS1203 (`export =` requires module: commonjs/amd/etc) is a SEMANTIC
            // error keyed off the compiler's `module` setting — same family as TS1202
            // for `import =`. The parser doesn't see tsconfig, so we can't reliably
            // raise it here; downstream type-aware tooling can.
            _ = self.advance(); // eat '='
            const expr = try self.parseAssignmentExpression();
            self.setReferencePad(expr, scope_events_mod.ref_pad.either_space);
            _ = self.eat(.semicolon);
            return self.addNode(.{
                .tag = .export_named,
                .main_token = export_tok,
                .data = .{ .lhs = expr, .rhs = .none },
            });
        }

        // export as namespace Name;
        // Only valid in declaration files (.d.ts). In regular .ts/.js files, TS1315 error.
        // Since .d.ts segments are skipped by the runner, any parsed `export as namespace`
        // is in a non-declaration file and must be rejected.
        if (self.peek() == .kw_as) {
            try self.emitDiagnostic(self.currentSpan(), "Global module exports may only appear in declaration files", .{});
            return error.ParseError;
        }

        // export declare ...
        if (self.peek() == .kw_declare) {
            // TS1120: `export declare export = x` — export assignment cannot have modifiers.
            if (self.peekAt(1) == .kw_export and self.peekAt(2) == .equal) {
                try self.emitDiagnostic(self.currentSpan(), "An export assignment cannot have modifiers", .{});
                return error.ParseError;
            }
            _ = self.advance(); // eat 'declare'
            const prev_ambient_ed = self.in_ts_ambient;
            self.in_ts_ambient = true;
            defer self.in_ts_ambient = prev_ambient_ed;
            const decl = try self.parseStatement();
            return self.addNode(.{
                .tag = .export_named,
                .main_token = export_tok,
                .data = .{ .lhs = decl, .rhs = .none },
            });
        }

        // export @dec class — decorator before class
        if (self.peek() == .at_sign) {
            while (self.peek() == .at_sign) {
                _ = self.advance();
                _ = try self.parseAssignmentExpression();
            }
            if (self.peek() == .kw_abstract) _ = self.advance();
            if (self.peek() == .kw_class) {
                const decl = try self.parseClassDeclaration();
                return self.addNode(.{
                    .tag = .export_named,
                    .main_token = export_tok,
                    .data = .{ .lhs = decl, .rhs = .none },
                });
            }
        }

        // export abstract class
        if (self.peek() == .kw_abstract and self.peekAt(1) == .kw_class) {
            _ = self.advance(); // eat 'abstract'
            const decl = try self.parseClassDeclaration();
            return self.addNode(.{
                .tag = .export_named,
                .main_token = export_tok,
                .data = .{ .lhs = decl, .rhs = .none },
            });
        }

        // export interface / type / enum / namespace / module
        if (self.peek() == .kw_interface) {
            const decl = try typescript.parseInterfaceDeclaration(self);
            return self.addNode(.{ .tag = .export_named, .main_token = export_tok, .data = .{ .lhs = decl, .rhs = .none } });
        }
        if (self.peek() == .kw_type) {
            // `export type { ... }` or `export type * ...` — type-only re-export
            if (self.peekAt(1) == .l_brace or self.peekAt(1) == .asterisk) {
                _ = self.advance(); // eat 'type'
                if (self.peek() == .l_brace) {
                    return self.parseExportNamed(export_tok, true);
                } else {
                    return self.parseExportAll(export_tok);
                }
            }
            const decl = try typescript.parseTypeAliasDeclaration(self);
            return self.addNode(.{ .tag = .export_named, .main_token = export_tok, .data = .{ .lhs = decl, .rhs = .none } });
        }
        if (self.peek() == .kw_enum) {
            const decl = try typescript.parseEnumDeclaration(self);
            return self.addNode(.{ .tag = .export_named, .main_token = export_tok, .data = .{ .lhs = decl, .rhs = .none } });
        }
        if (self.peek() == .kw_namespace) {
            const decl = try typescript.parseNamespaceDeclaration(self);
            return self.addNode(.{ .tag = .export_named, .main_token = export_tok, .data = .{ .lhs = decl, .rhs = .none } });
        }
        if (self.peek() == .kw_module) {
            const decl = try typescript.parseModuleDeclaration(self);
            return self.addNode(.{ .tag = .export_named, .main_token = export_tok, .data = .{ .lhs = decl, .rhs = .none } });
        }

        // `export import X = Y` — re-export alias (TS).
        // `export import A from 'mod'` is invalid (TS1191: import decl cannot have modifiers).
        if (self.peek() == .kw_import) {
            // Detect whether this is an ES import statement (not an import alias).
            // An import alias looks like: `import name =` or `import type name =`.
            // An ES import looks like: `import {`, `import *`, `import 'mod'`, `import name from`.
            const is_ts_import_alias = self.is_ts and blk: {
                var k: u32 = 1; // skip 'import'
                // skip optional 'type'
                if (self.peekAt(k) == .kw_type) k += 1;
                const cur = self.peekAt(k);
                const next = self.peekAt(k + 1);
                break :blk (cur == .identifier or cur.isKeyword()) and next == .equal;
            };
            if (!is_ts_import_alias) {
                // ES import with export modifier → TS1191
                try self.emitDiagnostic(self.currentSpan(), "An import declaration cannot have modifiers", .{});
            }
            const decl = try self.parseImportDeclaration();
            return self.addNode(.{ .tag = .export_named, .main_token = export_tok, .data = .{ .lhs = decl, .rhs = .none } });
        }

        try self.emitDiagnostic(self.currentSpan(), "unexpected token after 'export'", .{});
        return error.ParseError;
    }

    /// Parse `export default ...`.
    pub fn parseExportDefault(self: *Parser, export_tok: TokenIndex) Error!NodeIndex {
        _ = self.advance(); // eat 'default'
        try self.addExportedName("default");

        switch (self.peek()) {
            .kw_function => {
                self.in_export_default = true;
                const decl = try self.parseFunctionDeclaration();
                self.in_export_default = false;
                return self.addNode(.{
                    .tag = .export_default_fn,
                    .main_token = export_tok,
                    .data = .{
                        .lhs = decl,
                        .rhs = .none,
                    },
                });
            },
            .kw_class => {
                self.in_export_default = true;
                const decl = try self.parseClassDeclaration();
                self.in_export_default = false;
                return self.addNode(.{
                    .tag = .export_default_class,
                    .main_token = export_tok,
                    .data = .{
                        .lhs = decl,
                        .rhs = .none,
                    },
                });
            },
            .kw_async => {
                if (self.peekAt(1) == .kw_function and !self.hasNewLineBetween(self.tokIdx(), @intCast(self.tok_i + 1))) {
                    self.in_export_default = true;
                    const decl = try self.parseFunctionDeclaration();
                    self.in_export_default = false;
                    return self.addNode(.{
                        .tag = .export_default_fn,
                        .main_token = export_tok,
                        .data = .{
                            .lhs = decl,
                            .rhs = .none,
                        },
                    });
                }
                const expr = try self.parseAssignmentExpression();
                self.setReferencePad(expr, scope_events_mod.ref_pad.either_space);
                try self.expectSemicolon();
                return self.addNode(.{
                    .tag = .export_default_expr,
                    .main_token = export_tok,
                    .data = .{
                        .lhs = expr,
                        .rhs = .none,
                    },
                });
            },
            else => {
                if (self.is_ts) {
                    // `export default interface Foo { ... }` — TS interface as default export.
                    if (self.peek() == .kw_interface) {
                        const decl = try @import("typescript.zig").parseInterfaceDeclaration(self);
                        return self.addNode(.{
                            .tag = .export_default_expr,
                            .main_token = export_tok,
                            .data = .{ .lhs = decl, .rhs = .none },
                        });
                    }
                    // `export default enum Foo { ... }` — TS enum as default export.
                    if (self.peek() == .kw_enum) {
                        const decl = try @import("typescript.zig").parseEnumDeclaration(self);
                        return self.addNode(.{
                            .tag = .export_default_expr,
                            .main_token = export_tok,
                            .data = .{ .lhs = decl, .rhs = .none },
                        });
                    }
                    // `export default abstract class` — TS abstract class as default export.
                    if (self.peek() == .kw_abstract and self.peekAt(1) == .kw_class) {
                        _ = self.advance(); // skip 'abstract'
                        self.in_export_default = true;
                        const decl = try self.parseClassDeclaration();
                        self.in_export_default = false;
                        return self.addNode(.{
                            .tag = .export_default_class,
                            .main_token = export_tok,
                            .data = .{ .lhs = decl, .rhs = .none },
                        });
                    }
                }
                const expr = try self.parseAssignmentExpression();
                self.setReferencePad(expr, scope_events_mod.ref_pad.either_space);
                try self.expectSemicolon();
                return self.addNode(.{
                    .tag = .export_default_expr,
                    .main_token = export_tok,
                    .data = .{
                        .lhs = expr,
                        .rhs = .none,
                    },
                });
            },
        }
    }

    /// Parse `export { x, y as z } [from '...']`.
    pub fn parseExportNamed(self: *Parser, export_tok: TokenIndex, is_type_export: bool) Error!NodeIndex {
        _ = try self.expect(.l_brace);

        const scratch_top = self.scratch.items.len;
        defer self.scratch.shrinkRetainingCapacity(scratch_top);

        // Track raw tokens (for the reserved-word check below) separately from
        // the spec node indices, so we can still validate without traversing nodes.
        const local_toks_start = self.scratch.items.len;
        defer self.scratch.shrinkRetainingCapacity(local_toks_start);
        var local_token_list: std.ArrayList(TokenIndex) = .empty;
        defer local_token_list.deinit(self.gpa);
        var specifier_is_type: std.ArrayList(bool) = .empty;
        defer specifier_is_type.deinit(self.gpa);

        while (self.peek() != .r_brace and !self.isAtEnd()) {
            // TS inline type specifier: `export { type foo }` or `export { type foo as bar }`.
            // The TS grammar lets the binding name be any identifier-like token, including
            // contextual keywords `as`/`from`. So `export { type as }` exports the binding
            // `as` type-only, and `export { type as as bar }` exports `as` aliased to `bar`.
            var this_spec_is_type = is_type_export;
            if (self.is_ts and self.peek() == .kw_type) {
                const next = self.peekAt(1);
                if (next == .identifier or next == .escaped_keyword or next.isTsContextualKeyword() or
                    next == .kw_default or next == .string_literal or
                    next == .kw_as or next == .kw_from)
                {
                    // Distinguish `export { type }` (binding name `type`) from
                    // `export { type x }` (modifier + binding). The former has
                    // `type` followed by `,`/`}`/`as`+alias-name; the latter has
                    // `type` followed by another bindable token. We reach this
                    // branch only when the next token IS bindable, but for the
                    // `type as` case we still need to peek further: `type as ,`
                    // / `type as }` / `type as as <name>` → modifier; `type as <name>`
                    // (without trailing `as`) → ambiguous, prefer modifier (TS does).
                    _ = self.advance(); // skip 'type' modifier
                    this_spec_is_type = true;
                }
            }

            const local_tok: u32 = self.tokIdx();
            const local_is_string = self.peek() == .string_literal;
            if (local_is_string) {
                try self.validateModuleExportName(local_tok);
                _ = self.advance();
            } else {
                _ = try self.expectModuleIdentifierName();
            }
            try local_token_list.append(self.gpa, local_tok);
            try specifier_is_type.append(self.gpa, this_spec_is_type);

            // Create the local identifier node BEFORE consuming `as exported`
            // so its end_tok records only the local name. Otherwise rules like
            // no-useless-rename's sourceCode.getText(node.local) returns the
            // whole "foo as foo" instead of just "foo".
            const local_node = if (local_is_string)
                try self.addNode(.{
                    .tag = .property_literal,
                    .main_token = local_tok,
                    .data = .{ .lhs = .none, .rhs = .none },
                })
            else
                try self.addNode(.{
                    .tag = .property_ident,
                    .main_token = local_tok,
                    .data = .{ .lhs = .none, .rhs = .none },
                });

            var exported_tok = local_tok;
            var exported_is_string = local_is_string;
            if (self.eat(.kw_as) != null) {
                exported_tok = self.tokIdx();
                exported_is_string = self.peek() == .string_literal;
                if (exported_is_string) {
                    try self.validateModuleExportName(exported_tok);
                    _ = self.advance();
                } else {
                    _ = try self.expectModuleIdentifierName();
                }
            }

            const exported_node = if (exported_is_string)
                try self.addNode(.{
                    .tag = .property_literal,
                    .main_token = exported_tok,
                    .data = .{ .lhs = .none, .rhs = .none },
                })
            else
                try self.addNode(.{
                    .tag = .property_ident,
                    .main_token = exported_tok,
                    .data = .{ .lhs = .none, .rhs = .none },
                });

            const spec = try self.addNode(.{
                .tag = .export_specifier,
                .main_token = local_tok,
                .data = .{
                    .lhs = local_node,
                    .rhs = exported_node,
                },
            });
            try self.scratchPush(spec);

            if (self.eat(.comma) == null) break;
        }

        _ = try self.expect(.r_brace);

        // Optional `from 'source'` — if present, this is a re-export and
        // reserved keywords are allowed as specifier names.
        const has_from = self.eat(.kw_from) != null;
        var source_tok: TokenIndex = 0;
        var source_node: NodeIndex = .none;
        if (has_from) {
            source_tok = try self.expect(.string_literal);
            // Create source_node BEFORE consuming attributes/semicolon so its
            // end_tok records only the string literal.
            source_node = try self.addNode(.{
                .tag = .string_literal,
                .main_token = source_tok,
                .data = .{ .lhs = .none, .rhs = .none },
            });
            try self.skipImportAttributes();
        }

        try self.expectSemicolon();

        const specs = self.scratch.items[local_toks_start..];

        // Without `from`, local specifier names must be valid identifiers
        // (default is reserved and cannot be a binding without `from`).
        if (!has_from) {
            for (local_token_list.items) |local_token| {
                const tag = self.tokenTagAt(local_token);
                if (tag != .identifier and !tag.isTsContextualKeyword() and tag != .kw_as and
                    tag != .kw_from and tag != .kw_of and tag != .kw_let and tag != .kw_async and
                    tag != .kw_get and tag != .kw_set and tag != .kw_static and
                    !(self.is_ts and tag == .kw_await))
                {
                    const span = @import("span.zig").Span{ .start = self.tok_starts_ptr[local_token], .end = self.tok_starts_ptr[local_token] };
                    try self.emitDiagnostic(span, "reserved word cannot be used as local name in export", .{});
                    return error.ParseError;
                }
                // Track for end-of-program declaration check.
                try self.pending_export_local_toks.append(self.gpa, local_token);
            }
        }

        // Register exported names for duplicate-export detection. The exported
        // name is the spec node's rhs (the name after `as`, or the local name
        // when no alias), written as an identifier or a string literal.
        for (specs) |spec_raw| {
            const spec_data = self.nodeData(spec_raw);
            const exported_node = if (spec_data.rhs != .none) spec_data.rhs else spec_data.lhs;
            if (exported_node == .none) continue;
            const exp_tok = self.node_main_token_ptr[exported_node.toInt()];
            try self.addExportedName(try self.moduleExportName(exp_tok));
        }

        const range = try self.listToSubRange(specs);

        if (has_from) {
            // Re-export: store via ImportData (same layout: specifiers + source).
            // source_node is already created above (before semicolon consumption).
            const extra = try self.addExtra(ast.ImportData, .{
                .specifiers_start = range.start,
                .specifiers_end = range.end,
                .source = source_node,
            });
            return self.addNode(.{
                .tag = .export_named_from,
                .main_token = export_tok,
                .data = .{
                    .lhs = NodeIndex.fromInt(extra),
                    .rhs = .none,
                },
            });
        }

        // Direct export `export { foo, bar }` / `export type { foo }`: emit references
        // for local identifiers so the scope analysis knows these names are "used".
        // Type-only specifiers (export type { X } or export { type X }) emit type_read
        // so symbolIsTypeOnly() returns true for import-type consistency checks.
        for (specs, 0..) |spec_raw, i| {
            const spec_lhs = self.nodeData(spec_raw).lhs;
            if (spec_lhs != .none and self.nodeTag(@intFromEnum(spec_lhs)) == .property_ident) {
                const kind: ReferenceKindU8 = if (specifier_is_type.items[i]) .type_read else .read;
                try self.emitReference(kind, spec_lhs);
                self.setReferencePad(spec_lhs, scope_events_mod.ref_pad.either_space);
            }
        }
        return self.addNode(.{
            .tag = .export_named,
            .main_token = export_tok,
            .data = .{
                .lhs = NodeIndex.fromInt(range.start),
                .rhs = NodeIndex.fromInt(range.end),
            },
        });
    }

    /// Parse `export * from '...'` or `export * as ns from '...'`.
    pub fn parseExportAll(self: *Parser, export_tok: TokenIndex) Error!NodeIndex {
        _ = try self.expect(.asterisk);

        // Optional `as ns` or `as "string"` — store as exported node in rhs
        var exported_node: NodeIndex = .none;
        if (self.eat(.kw_as) != null) {
            const name_tok: u32 = self.tokIdx();
            if (self.peek() == .string_literal) {
                try self.validateModuleExportName(name_tok);
                _ = self.advance();
                try self.addExportedName(try self.moduleExportName(name_tok));
                exported_node = try self.addNode(.{
                    .tag = .property_literal,
                    .main_token = name_tok,
                    .data = .{ .lhs = .none, .rhs = .none },
                });
            } else {
                _ = try self.expectModuleIdentifierName();
                exported_node = try self.addNode(.{
                    .tag = .property_ident,
                    .main_token = name_tok,
                    .data = .{ .lhs = .none, .rhs = .none },
                });
                try self.addExportedName(try self.identifierName(name_tok));
            }
        }

        _ = try self.expect(.kw_from);
        const source_tok = try self.expect(.string_literal);
        try self.skipImportAttributes();
        try self.expectSemicolon();

        const source_node = try self.addNode(.{
            .tag = .string_literal,
            .main_token = source_tok,
            .data = .{ .lhs = .none, .rhs = .none },
        });
        return self.addNode(.{
            .tag = .export_all,
            .main_token = export_tok,
            .data = .{
                .lhs = source_node,
                .rhs = exported_node,
            },
        });
    }

    /// Parse `using x = expr` or `await using x = expr` (ES2025 Explicit Resource Management).
    fn parseUsingDeclaration(self: *Parser, is_await: bool) Error!NodeIndex {
        const main_tok: u32 = self.tokIdx();
        // Spec: in Script goal, UsingDeclaration must be contained in Block,
        // ForStatement, ForInOfStatement, FunctionBody, ClassStaticBlock, etc.
        // Note: TypeScript allows `using` at the top level even in script mode (non-module),
        // only emitting a type error (TS2853) for `await using` without module context.
        // Spec: both `using` and `await using` are disallowed at Script top-level.
        // TypeScript classifies BOTH as semantic errors (TS2852 for `await using`,
        // TS2853 for `using`) — its parser accepts them at script top level and
        // the type-checker rejects. Match TS in TS mode; keep the strict ES check
        // for plain JS where these are syntactic.
        const at_script_top_level = !self.is_module and !self.in_block and !self.in_function and !self.in_loop and !self.in_static_block;
        if (at_script_top_level and !self.is_ts) {
            const msg = if (is_await) "'await using' declaration not allowed at top level of a Script" else "'using' declaration not allowed at top level of a Script";
            try self.emitDiagnostic(self.currentSpan(), "{s}", .{msg});
            // Emit diagnostic but continue parsing so the binding is established.
            // This matches Espree's lenient behavior (error recovery without abort).
        }
        // using/await using not allowed directly in case/default clause (needs a block).
        if (self.in_case_clause) {
            if (is_await) {
                try self.emitDiagnostic(self.currentSpan(), "'await using' declarations are not allowed in 'case' or 'default' clauses unless contained within a block", .{});
            } else {
                try self.emitDiagnostic(self.currentSpan(), "'using' declarations are not allowed in 'case' or 'default' clauses unless contained within a block", .{});
            }
            if (!self.is_ts) return error.ParseError;
        }
        if (is_await) _ = self.advance(); // eat 'await'
        _ = self.advance(); // eat 'using'

        // `using` is a lexical declaration — `let` is not a valid binding name.
        const saved_lexical_decl = self.in_lexical_decl;
        self.in_lexical_decl = true;
        defer self.in_lexical_decl = saved_lexical_decl;

        const scratch_top = self.scratch.items.len;
        defer self.scratch.shrinkRetainingCapacity(scratch_top);

        while (true) {
            const decl_tok: u32 = self.tokIdx();
            const binding = try self.parseBindingPattern();
            // Using declarations require simple identifier binding, not destructuring.
            if (binding != .none) {
                const bt = self.node_tags_ptr[binding.toInt()];
                if (bt == .array_pattern or bt == .object_pattern) {
                    try self.emitError("'using' declaration requires an identifier binding");
                }
            }
            const using_type_annotation = try self.parseOptionalTypeAnnotation();
            if (using_type_annotation != .none) {
                if (self.node_tags_ptr[binding.toInt()] == .identifier) {
                    self.node_data_ptr[binding.toInt()].rhs = using_type_annotation;
                }
            }

            const init: NodeIndex = if (self.eat(.equal) != null)
                try self.parseOutsideLexicalDecl()
            else .none;
            // Using declarations require an initializer.
            if (init == .none) {
                try self.emitError("'using' declaration requires an initializer");
            }

            const decl = try self.addNode(.{
                .tag = .declarator,
                .main_token = decl_tok,
                .data = .{ .lhs = binding, .rhs = init },
            });
            try self.scratchPush(decl);
            try self.emitDeclareFromDeclarator(decl, .@"const");
            if (self.eat(.comma) == null) break;
        }

        try self.expectSemicolon();
        const decls = self.scratch.items[scratch_top..];
        const range = try self.listToSubRange(decls);

        return self.addNode(.{
            .tag = .const_decl,
            .main_token = main_tok,
            .data = .{ .lhs = NodeIndex.fromInt(range.start), .rhs = NodeIndex.fromInt(range.end) },
        });
    }

    /// Parse `using` declarator list without trailing semicolon (for for-loop init).
    fn parseUsingDeclaratorList(self: *Parser, main_tok: TokenIndex) Error!NodeIndex {
        const scratch_top = self.scratch.items.len;
        defer self.scratch.shrinkRetainingCapacity(scratch_top);

        while (true) {
            const binding = try self.parseBindingPattern();
            const using_list_type_annotation = try self.parseOptionalTypeAnnotation();
            if (using_list_type_annotation != .none) {
                if (self.node_tags_ptr[binding.toInt()] == .identifier) {
                    self.node_data_ptr[binding.toInt()].rhs = using_list_type_annotation;
                }
            }
            const init: NodeIndex = if (self.eat(.equal) != null) try self.parseOutsideLexicalDecl() else .none;
            const decl = try self.addNode(.{ .tag = .declarator, .main_token = main_tok, .data = .{ .lhs = binding, .rhs = init } });
            try self.scratchPush(decl);
            try self.emitDeclareFromDeclarator(decl, .@"const");
            if (self.eat(.comma) == null) break;
        }

        const decls = self.scratch.items[scratch_top..];
        const range = try self.listToSubRange(decls);
        return self.addNode(.{ .tag = .const_decl, .main_token = main_tok, .data = .{ .lhs = NodeIndex.fromInt(range.start), .rhs = NodeIndex.fromInt(range.end) } });
    }

    /// Fixed-capacity buffer used for decoding import-attribute keys.
    const KeyBuf = struct {
        data: [4096]u8 = undefined,
        len: usize = 0,
        fn append(self: *KeyBuf, b: u8) !void {
            if (self.len >= self.data.len) return error.OutOfMemory;
            self.data[self.len] = b;
            self.len += 1;
        }
        fn appendSlice(self: *KeyBuf, s: []const u8) !void {
            if (self.len + s.len > self.data.len) return error.OutOfMemory;
            @memcpy(self.data[self.len..][0..s.len], s);
            self.len += s.len;
        }
    };

    /// Decode a string literal body (without surrounding quotes) into out, resolving
    /// common JS escape sequences (\u, \uXXXX, \u{X}, \x, \n, \t, \r, etc.).
    fn decodeStringLiteralKey(out: *KeyBuf, body: []const u8) !void {
        var i: usize = 0;
        while (i < body.len) {
            const c = body[i];
            if (c != '\\') {
                try out.append(c);
                i += 1;
                continue;
            }
            i += 1;
            if (i >= body.len) break;
            const esc = body[i];
            i += 1;
            switch (esc) {
                'n' => try out.append('\n'),
                't' => try out.append('\t'),
                'r' => try out.append('\r'),
                'b' => try out.append(0x08),
                'f' => try out.append(0x0C),
                'v' => try out.append(0x0B),
                '0' => try out.append(0),
                '\'', '"', '\\', '/' => try out.append(esc),
                'x' => {
                    if (i + 2 <= body.len) {
                        const v = std.fmt.parseInt(u8, body[i .. i + 2], 16) catch 0;
                        try out.append(v);
                        i += 2;
                    }
                },
                'u' => {
                    if (i < body.len and body[i] == '{') {
                        i += 1;
                        const start = i;
                        while (i < body.len and body[i] != '}') : (i += 1) {}
                        const cp = std.fmt.parseInt(u21, body[start..i], 16) catch 0;
                        if (i < body.len) i += 1; // }
                        var buf: [4]u8 = undefined;
                        const n = std.unicode.utf8Encode(cp, &buf) catch 0;
                        try out.appendSlice(buf[0..n]);
                    } else if (i + 4 <= body.len) {
                        const cp = std.fmt.parseInt(u21, body[i .. i + 4], 16) catch 0;
                        i += 4;
                        var buf: [4]u8 = undefined;
                        const n = std.unicode.utf8Encode(cp, &buf) catch 0;
                        try out.appendSlice(buf[0..n]);
                    }
                },
                else => try out.append(esc),
            }
        }
    }

    /// Decode identifier text, resolving \uXXXX / \u{X} escapes.
    fn decodeIdentifierKey(out: *KeyBuf, text: []const u8) !void {
        var i: usize = 0;
        while (i < text.len) {
            const c = text[i];
            if (c != '\\') {
                try out.append(c);
                i += 1;
                continue;
            }
            i += 1;
            if (i >= text.len or text[i] != 'u') {
                try out.append('\\');
                continue;
            }
            i += 1;
            if (i < text.len and text[i] == '{') {
                i += 1;
                const start = i;
                while (i < text.len and text[i] != '}') : (i += 1) {}
                const cp = std.fmt.parseInt(u21, text[start..i], 16) catch 0;
                if (i < text.len) i += 1;
                var buf: [4]u8 = undefined;
                const n = std.unicode.utf8Encode(cp, &buf) catch 0;
                try out.appendSlice(buf[0..n]);
            } else if (i + 4 <= text.len) {
                const cp = std.fmt.parseInt(u21, text[i .. i + 4], 16) catch 0;
                i += 4;
                var buf: [4]u8 = undefined;
                const n = std.unicode.utf8Encode(cp, &buf) catch 0;
                try out.appendSlice(buf[0..n]);
            }
        }
    }

    /// Walk an expression tree and emit error if any object_literal or
    /// array_literal contains a CoverInitName (assignment_pattern shorthand).
    /// Such forms are only valid as destructuring patterns.
    fn validateNoCoverInitName(self: *Parser, node: NodeIndex) Error!void {
        if (node == .none) return;
        const tag = self.node_tags_ptr[node.toInt()];
        const data = self.node_data_ptr[node.toInt()];
        switch (tag) {
            .object_literal => {
                var i = data.lhs.toInt();
                while (i < data.rhs.toInt()) : (i += 1) {
                    const child = NodeIndex.fromInt(self.extra_data.items[i]);
                    if (child == .none) continue;
                    const ct = self.node_tags_ptr[child.toInt()];
                    if (ct == .assignment_pattern) {
                        try self.emitDiagnostic(self.currentSpan(), "Shorthand property with default is only allowed in destructuring patterns", .{});
                        if (!self.is_ts) return error.ParseError;
                    }
                    try self.validateNoCoverInitName(child);
                }
            },
            .array_literal => {
                var i = data.lhs.toInt();
                while (i < data.rhs.toInt()) : (i += 1) {
                    const child = NodeIndex.fromInt(self.extra_data.items[i]);
                    try self.validateNoCoverInitName(child);
                }
            },
            .property, .computed_property => try self.validateNoCoverInitName(data.rhs),
            .spread_element => try self.validateNoCoverInitName(data.lhs),
            .grouping_expr => try self.validateNoCoverInitName(data.lhs),
            else => {},
        }
    }

    pub fn decodeIdentForCompare(self: *Parser, text: []const u8, out: []u8) Error!usize {
        // Truncates to `out`; parameters pass a buffer sized to the full name.
        return decodeIdentifierEscapes(text, out, true) orelse {
            try self.emitError("Invalid Unicode escape in identifier");
            return error.ParseError;
        };
    }

    /// Add `name` to the list of exported names; emit error and return on dup.
    fn addExportedName(self: *Parser, name: []const u8) !void {
        // TypeScript allows duplicate exports (e.g. function overloads, namespace merging)
        if (self.is_ts) return;
        if ((try self.exported_names.getOrPut(self.gpa, name)).found_existing) {
            try self.emitDiagnostic(self.currentSpan(), "Duplicate export '{s}'", .{name});
            return error.ParseError;
        }
    }

    /// Walk a binding pattern (identifier / array_pattern / object_pattern /
    /// rest_element / assignment_pattern / property / shorthand_property) and
    /// register every binding identifier as an exported name.
    fn registerExportBindings(self: *Parser, node: NodeIndex) !void {
        if (node == .none) return;
        const tag = self.node_tags_ptr[node.toInt()];
        const data = self.node_data_ptr[node.toInt()];
        switch (tag) {
            .identifier => {
                const tok = self.node_main_token_ptr[node.toInt()];
                try self.addExportedName(try self.identifierName(tok));
            },
            .declarator => try self.registerExportBindings(data.lhs),
            .var_decl, .let_decl, .const_decl => {
                var i = data.lhs.toInt();
                while (i < data.rhs.toInt()) : (i += 1) {
                    const child = NodeIndex.fromInt(self.extra_data.items[i]);
                    try self.registerExportBindings(child);
                }
            },
            .assignment_pattern => try self.registerExportBindings(data.lhs),
            .rest_element => try self.registerExportBindings(data.lhs),
            .array_pattern => {
                var i = data.lhs.toInt();
                while (i < data.rhs.toInt()) : (i += 1) {
                    const child = NodeIndex.fromInt(self.extra_data.items[i]);
                    try self.registerExportBindings(child);
                }
            },
            .object_pattern => {
                var i = data.lhs.toInt();
                while (i < data.rhs.toInt()) : (i += 1) {
                    const child = NodeIndex.fromInt(self.extra_data.items[i]);
                    try self.registerExportBindings(child);
                }
            },
            .property, .computed_property => try self.registerExportBindings(data.rhs),
            .shorthand_property => try self.registerExportBindings(data.lhs),
            else => {},
        }
    }

    /// Validate that a string literal used as ModuleExportName has well-formed
    /// Unicode (no unpaired surrogates after escape resolution). Spec: it is a
    /// SyntaxError if IsStringWellFormedUnicode of StringValue is false.
    fn validateModuleExportName(self: *Parser, tok: TokenIndex) !void {
        const text = self.tokenText(tok);
        if (text.len < 2) return;
        const body = text[1 .. text.len - 1];
        var i: usize = 0;
        var pending_high: ?u21 = null;
        while (i < body.len) {
            var cp: u21 = 0;
            if (body[i] == '\\') {
                i += 1;
                if (i >= body.len) break;
                const esc = body[i];
                i += 1;
                switch (esc) {
                    'u' => {
                        if (i < body.len and body[i] == '{') {
                            i += 1;
                            const start = i;
                            while (i < body.len and body[i] != '}') : (i += 1) {}
                            cp = std.fmt.parseInt(u21, body[start..i], 16) catch 0;
                            if (i < body.len) i += 1;
                        } else if (i + 4 <= body.len) {
                            cp = std.fmt.parseInt(u21, body[i .. i + 4], 16) catch 0;
                            i += 4;
                        } else continue;
                    },
                    'x' => {
                        if (i + 2 <= body.len) {
                            cp = std.fmt.parseInt(u21, body[i .. i + 2], 16) catch 0;
                            i += 2;
                        } else continue;
                    },
                    else => continue,
                }
            } else {
                // UTF-8 byte → codepoint. UTF-8 cannot encode surrogates, so safe.
                const b = body[i];
                if (b < 0x80) {
                    cp = b;
                    i += 1;
                } else {
                    const len = std.unicode.utf8ByteSequenceLength(b) catch {
                        i += 1;
                        continue;
                    };
                    if (i + len > body.len) break;
                    cp = std.unicode.utf8Decode(body[i .. i + len]) catch 0;
                    i += len;
                }
            }
            if (cp >= 0xD800 and cp <= 0xDBFF) {
                if (pending_high != null) {
                    try self.emitDiagnostic(self.currentSpan(), "Module export name has unpaired surrogate", .{});
                    return error.ParseError;
                }
                pending_high = cp;
            } else if (cp >= 0xDC00 and cp <= 0xDFFF) {
                if (pending_high == null) {
                    try self.emitDiagnostic(self.currentSpan(), "Module export name has unpaired surrogate", .{});
                    return error.ParseError;
                }
                pending_high = null;
            } else {
                if (pending_high != null) {
                    try self.emitDiagnostic(self.currentSpan(), "Module export name has unpaired surrogate", .{});
                    return error.ParseError;
                }
            }
        }
        if (pending_high != null) {
            try self.emitDiagnostic(self.currentSpan(), "Module export name has unpaired surrogate", .{});
            return error.ParseError;
        }
    }

    /// Skip import attributes: `with { key: "value", ... }` or `assert { ... }`.
    /// ES2025 import attributes proposal. Just skip the tokens without building AST.
    fn skipImportAttributes(self: *Parser) !void {
        // `with` or `assert` keyword followed by `{`
        if ((self.peek() == .kw_with or
            (self.peek() == .identifier and std.mem.eql(u8, self.tokenText(self.tokIdx()), "with")) or
            (self.peek() == .identifier and std.mem.eql(u8, self.tokenText(self.tokIdx()), "assert"))) and
            self.peekAt(1) == .l_brace)
        {
            _ = self.advance(); // eat 'with' / 'assert'
            _ = self.advance(); // eat '{'
            // Track decoded keys to detect duplicates. Spec: WithClause may not have
            // duplicate keys. String keys decode escapes (e.g. 'type' == 'type').
            var key_storage: KeyBuf = .{};
            // Grow on demand so the duplicate-key check holds for any number of
            // attributes — a fixed cap silently stopped deduping past it (#19).
            var key_offsets: std.ArrayList(struct { start: u32, len: u32 }) = .empty;
            defer key_offsets.deinit(self.gpa);
            while (self.peek() != .r_brace and !self.isAtEnd()) {
                const key_tok: u32 = self.tokIdx();
                const key_tag = self.peek();
                const key_span_start = self.tok_starts_ptr[key_tok];
                if (key_tag == .string_literal or key_tag == .identifier or key_tag.isKeyword()) {
                    _ = self.advance();
                } else {
                    break;
                }
                const key_text = self.tokenText(key_tok);
                const ks = key_storage.len;
                if (key_tag == .string_literal and key_text.len >= 2) {
                    decodeStringLiteralKey(&key_storage, key_text[1 .. key_text.len - 1]) catch {};
                } else {
                    decodeIdentifierKey(&key_storage, key_text) catch {};
                }
                const kl = key_storage.len - ks;
                const decoded = key_storage.data[ks..][0..kl];
                for (key_offsets.items) |off| {
                    const prev = key_storage.data[off.start..][0..off.len];
                    if (std.mem.eql(u8, prev, decoded)) {
                        try self.emitDiagnostic(.{ .start = key_span_start, .end = key_span_start }, "Duplicate import attribute key", .{});
                        return error.ParseError;
                    }
                }
                try key_offsets.append(self.gpa, .{ .start = @intCast(ks), .len = @intCast(kl) });
                if (self.eat(.colon) == null) break;
                // Per ES spec, attribute values must be string literals — but TS
                // (and the conformance corpus) accepts arbitrary expressions for
                // attribute values. Be permissive: parse any AssignmentExpression.
                // Type-aware tooling can still flag non-string values where required.
                if (self.peek() == .string_literal) {
                    _ = self.advance();
                } else if (self.is_ts) {
                    _ = self.parseAssignmentExpression() catch break;
                } else {
                    break;
                }
                if (self.eat(.comma) == null) break;
            }
            _ = try self.expect(.r_brace);
        }
    }

    // ────────────────────────────────────────────────────────────
    // Expression parsing (delegated to parser/expressions.zig)
    // ────────────────────────────────────────────────────────────

    // Internal sibling modules. Kept private — sibling files reach typescript/
    // jsx via their own `@import`, and these are implementation detail, not part
    // of the parser's public surface.
    const expressions = @import("expressions.zig");
    const typescript = @import("typescript.zig");

    pub fn parseExpression(self: *Parser) Error!NodeIndex {
        return expressions.parseExpression(self);
    }

    pub fn parseAssignmentExpression(self: *Parser) Error!NodeIndex {
        return expressions.parseAssignmentExpression(self);
    }

    /// Parse an expression inside a declaration (initializer, default value,
    /// computed key). The declaration's ban on the name `let` covers its
    /// bindings, not the functions written in such an expression.
    fn parseOutsideLexicalDecl(self: *Parser) Error!NodeIndex {
        const saved = self.in_lexical_decl;
        self.in_lexical_decl = false;
        defer self.in_lexical_decl = saved;
        return self.parseAssignmentExpression();
    }

    /// Parse a binding pattern. For now, just parse identifiers, plus
    /// basic array/object destructuring.
    pub fn parseBindingPattern(self: *Parser) Error!NodeIndex {
        try self.enterRecursion();
        defer self.leaveRecursion();
        switch (self.peek()) {
            .identifier => {
                try self.checkStrictBinding(self.tokIdx());
                if (self.in_lexical_decl and self.tokenNameIs(self.tokIdx(), "let")) {
                    try self.emitDiagnostic(self.currentSpan(), "'let' is not allowed as a variable name in lexical declarations", .{});
                    return error.ParseError;
                }
                return self.parseIdentifier();
            },
            // await is reserved in async functions, modules and static blocks,
            // except in TypeScript, which accepts it as a name everywhere.
            .kw_await => {
                const await_reserved = self.inAsyncFunction() or
                    self.is_module or
                    (self.in_static_block and !self.in_function);
                if (!self.is_ts and await_reserved) {
                    try self.emitDiagnostic(self.currentSpan(), "'await' cannot be used as binding name in this context", .{});
                    return error.ParseError;
                }
                return self.parseIdentifier();
            },
            .escaped_keyword => {
                const text = self.tokenText(self.tokIdx());
                var resolved_buf: [256]u8 = undefined;
                if (resolveUnicodeEscapesParser(text, &resolved_buf)) |resolved| {
                    if (isAlwaysReservedStr(resolved)) {
                        try self.emitDiagnostic(self.currentSpan(), "escaped reserved word cannot be used as a binding name", .{});
                        return error.ParseError;
                    }
                    if (std.mem.eql(u8, resolved, "yield") and (self.in_generator or self.in_strict)) {
                        try self.emitDiagnostic(self.currentSpan(), "'yield' cannot be used as a binding name in this context", .{});
                        return error.ParseError;
                    }
                    if (!self.is_ts and std.mem.eql(u8, resolved, "await")) {
                        const await_res2 = self.inAsyncFunction() or
                            self.is_module or
                            (self.in_static_block and !self.in_function);
                        if (await_res2) {
                            try self.emitDiagnostic(self.currentSpan(), "'await' cannot be used as a binding name in this context", .{});
                            return error.ParseError;
                        }
                    }
                    if (self.in_strict and isStrictReservedStr(resolved)) {
                        try self.emitDiagnostic(self.currentSpan(), "escaped reserved word cannot be used as binding name in strict mode", .{});
                        return error.ParseError;
                    }
                    if (self.in_lexical_decl and std.mem.eql(u8, resolved, "let")) {
                        try self.emitDiagnostic(self.currentSpan(), "'let' is not allowed as a variable name in lexical declarations", .{});
                        return error.ParseError;
                    }
                }
                return self.parseIdentifier();
            },
            .l_bracket => {
                // Array destructuring pattern: [ ... ]
                const lbracket = self.advance();
                // `in` is always allowed inside `[...]` (even in for-in init)
                const saved_allow_in_bp = self.allow_in;
                self.allow_in = true;
                defer self.allow_in = saved_allow_in_bp;
                const scratch_top = self.scratch.items.len;
                defer self.scratch.shrinkRetainingCapacity(scratch_top);

                while (self.peek() != .r_bracket and !self.isAtEnd()) {
                    if (self.eat(.comma) != null) {
                        // Elision (hole)
                        try self.scratchPush(NodeIndex.none);
                        continue;
                    }
                    if (self.eat(.ellipsis)) |rest_tok| {
                        const rest_binding = try self.parseBindingPattern();
                        const rest = try self.addNode(.{
                            .tag = .rest_element,
                            .main_token = rest_tok,
                            .data = .{ .lhs = rest_binding, .rhs = .none },
                        });
                        try self.scratchPush(rest);
                        if (!self.is_ts) break;
                        if (self.peek() == .comma) {
                            _ = self.advance();
                            // TS1013: trailing comma after rest element is invalid.
                            // Only emit when truly trailing (next is `]`, not another element).
                            if (self.peek() == .r_bracket) {
                                try self.emitError("A rest element may not have a trailing comma");
                            }
                        } else break;
                        continue;
                    }
                    const elem = try self.parseBindingElement();
                    try self.scratchPush(elem);
                    if (self.peek() != .r_bracket) {
                        _ = try self.expect(.comma);
                    }
                }

                _ = try self.expect(.r_bracket);
                const elements = self.scratch.items[scratch_top..];
                const range = try self.listToSubRange(elements);

                return self.addNode(.{
                    .tag = .array_pattern,
                    .main_token = lbracket,
                    .data = .{
                        .lhs = NodeIndex.fromInt(range.start),
                        .rhs = NodeIndex.fromInt(range.end),
                    },
                });
            },
            .l_brace => {
                // Object destructuring pattern: { ... }
                const lbrace = self.advance();
                const scratch_top = self.scratch.items.len;
                defer self.scratch.shrinkRetainingCapacity(scratch_top);

                // Allow `in` inside object binding patterns
                const saved_allow_in_ob = self.allow_in;
                self.allow_in = true;
                defer self.allow_in = saved_allow_in_ob;

                while (self.peek() != .r_brace and !self.isAtEnd()) {
                    if (self.eat(.ellipsis)) |rest_tok| {
                        const rest_binding = try self.parseBindingPattern();
                        // Object binding rest target must be a single identifier (BindingIdentifier).
                        if (rest_binding != .none and !self.is_ts) {
                            const rb_tag = self.node_tags_ptr[rest_binding.toInt()];
                            if (rb_tag != .identifier) {
                                try self.emitError("Object rest binding must be a simple identifier");
                                return error.ParseError;
                            }
                        }
                        // TS accepts `...a: b` (rest with property name) syntactically — TS2566
                        // is the semantic error. Consume `: binding` so we don't error.
                        const rest_value: NodeIndex = if (self.is_ts and self.eat(.colon) != null)
                            try self.parseBindingElement()
                        else
                            .none;
                        _ = rest_value;
                        const rest = try self.addNode(.{
                            .tag = .rest_element,
                            .main_token = rest_tok,
                            .data = .{ .lhs = rest_binding, .rhs = .none },
                        });
                        try self.scratchPush(rest);
                        if (!self.is_ts) break;
                        if (self.peek() == .comma) {
                            _ = self.advance();
                            // TS1013: trailing comma after rest element is invalid.
                            // Only emit when truly trailing (next is `}`, not another property).
                            if (self.peek() == .r_brace) {
                                try self.emitError("A rest element may not have a trailing comma");
                            }
                        } else break;
                        continue;
                    }

                    const key_tok: u32 = self.tokIdx();

                    // Computed property: [expr]: binding
                    if (self.peek() == .l_bracket) {
                        _ = self.advance(); // eat [
                        const key_expr = try self.parseOutsideLexicalDecl();
                        _ = try self.expect(.r_bracket);
                        _ = try self.expect(.colon);
                        const value = try self.parseBindingElement();
                        const prop = try self.addNode(.{
                            .tag = .computed_property,
                            .main_token = key_tok,
                            .data = .{ .lhs = key_expr, .rhs = value },
                        });
                        try self.scratchPush(prop);
                        if (self.eat(.comma) == null) break;
                        continue;
                    }

                    const key = try self.parsePropertyKey();

                    if (self.eat(.colon) != null) {
                        // key: binding
                        const value = try self.parseBindingElement();
                        const prop = try self.addNode(.{
                            .tag = .property,
                            .main_token = key_tok,
                            .data = .{ .lhs = key, .rhs = value },
                        });
                        try self.scratchPush(prop);
                    } else {
                        // Shorthand: { x } or { x = default }
                        // In shorthand form, the key IS the binding — apply strict-mode checks.
                        if (self.tokenTag(key_tok) == .identifier) {
                            try self.checkStrictBinding(key_tok);
                        }
                        // yield/await can't be binding names in generator/async/module context
                        const key_tag = self.tokenTag(key_tok);
                        if (key_tag == .kw_yield and self.in_generator) {
                            try self.emitDiagnostic(self.currentSpan(), "'yield' is not allowed as a binding name in generator", .{});
                        }
                        if (key_tag == .kw_await) {
                            if (!self.is_ts and (self.inAsyncFunction() or self.is_module or (self.in_static_block and !self.in_function))) {
                                try self.emitDiagnostic(self.currentSpan(), "'await' is not allowed as a binding name in async/module", .{});
                                return error.ParseError;
                            }
                        }
                        // 'enum' is a future-reserved word in any mode — never valid as a binding.
                        if (key_tag == .kw_enum) {
                            try self.emitDiagnostic(self.currentSpan(), "'enum' is not allowed as a binding name", .{});
                            return error.ParseError;
                        }
                        // 'let' is forbidden as binding name in let/const decl patterns.
                        if (self.in_lexical_decl and key_tag == .kw_let) {
                            try self.emitDiagnostic(self.currentSpan(), "'let' is not allowed as a variable name in lexical declarations", .{});
                            return error.ParseError;
                        }
                        // Strict reserved words rejected in strict-mode bindings.
                        if (self.in_strict and self.isStrictReservedWord(key_tok)) {
                            try self.emitDiagnostic(self.currentSpan(), "'{s}' is not allowed as a binding name in strict mode", .{self.tokenText(key_tok)});
                            return error.ParseError;
                        }
                        // String/number literals and always-reserved keywords cannot be
                        // shorthand binding names — a `:` rename is required.
                        // e.g. `var { "while" }` or `var { while }` are errors;
                        // the correct form is `var { while: w }` or `var { "while": w }`.
                        if (key_tag == .string_literal or key_tag == .number_literal or key_tag == .bigint_literal or
                            self.isAlwaysReservedKeyword(key_tag))
                        {
                            try self.emitDiagnostic(self.currentSpan(), "expected ':'", .{});
                        }
                        if (self.eat(.equal) != null) {
                            // Set decl_name_text so named fn/class expressions in the
                            // default get fn_expr_name binding (ESLint fn_expr_exceptions).
                            const saved_decl_name = self.decl_name_text;
                            if (self.emit_scope_events) self.decl_name_text = self.tokenText(key_tok);
                            defer self.decl_name_text = saved_decl_name;
                            const default_val = try self.parseOutsideLexicalDecl();
                            const pattern = try self.addNode(.{
                                .tag = .assignment_pattern,
                                .main_token = key_tok,
                                .data = .{ .lhs = key, .rhs = default_val },
                            });
                            const prop = try self.addNode(.{
                                .tag = .shorthand_property,
                                .main_token = key_tok,
                                .data = .{ .lhs = pattern, .rhs = .none },
                            });
                            try self.scratchPush(prop);
                        } else {
                            const prop = try self.addNode(.{
                                .tag = .shorthand_property,
                                .main_token = key_tok,
                                .data = .{ .lhs = key, .rhs = .none },
                            });
                            try self.scratchPush(prop);
                        }
                    }

                    if (self.eat(.comma) == null) break;
                }

                _ = try self.expect(.r_brace);
                const props = self.scratch.items[scratch_top..];
                const range = try self.listToSubRange(props);

                return self.addNode(.{
                    .tag = .object_pattern,
                    .main_token = lbrace,
                    .data = .{
                        .lhs = NodeIndex.fromInt(range.start),
                        .rhs = NodeIndex.fromInt(range.end),
                    },
                });
            },
            // Contextual keywords that are valid binding identifiers
            .kw_async, .kw_from, .kw_as, .kw_of, .kw_get, .kw_set,
            .kw_target, .kw_meta,
            => return self.parseIdentifier(),
            // TS contextual keywords that can be used as binding names
            .kw_type, .kw_declare, .kw_namespace, .kw_module,
            .kw_abstract, .kw_readonly, .kw_override,
            .kw_keyof, .kw_infer, .kw_is, .kw_asserts, .kw_satisfies,
            .kw_unique,
            => {
                if (self.is_ts) return self.parseIdentifier();
                try self.emitDiagnostic(self.currentSpan(), "expected binding name or pattern", .{});
                return error.ParseError;
            },
            .kw_static => {
                if ((self.in_strict or self.is_ts) and !(self.is_ts and self.in_ts_ambient)) {
                    try self.emitDiagnostic(self.currentSpan(), "'static' is not allowed as a binding name in strict mode", .{});
                    return error.ParseError;
                }
                return self.parseIdentifier();
            },
            .kw_let => {
                if (self.in_strict or self.is_ts) {
                    try self.emitDiagnostic(self.currentSpan(), "'let' is not allowed as a binding name in strict mode", .{});
                    return error.ParseError;
                }
                if (self.in_lexical_decl) {
                    try self.emitDiagnostic(self.currentSpan(), "'let' is not allowed as a variable name in lexical declarations", .{});
                    return error.ParseError;
                }
                return self.parseIdentifier();
            },
            .kw_yield => {
                if (self.in_strict or self.in_generator or self.is_ts) {
                    try self.emitDiagnostic(self.currentSpan(), "'yield' is not allowed as a binding name in this context", .{});
                    return error.ParseError;
                }
                return self.parseIdentifier();
            },
            .kw_implements, .kw_interface => {
                // In TS mode, `interface` is always reserved (TypeScript keyword).
                // In JS strict mode, `implements`/`interface` are future reserved words.
                if (self.is_ts or self.in_strict) {
                    try self.emitDiagnostic(self.currentSpan(), "'{s}' is not allowed as a binding name in strict mode", .{self.tokenText(self.tokIdx())});
                    return error.ParseError;
                }
                return self.parseIdentifier();
            },
            .hash => {
                // TypeScript allows private names (#foo) in binding positions (param, const, etc.)
                // These are semantic errors (TS18002 etc.), not parse errors.
                if (self.is_ts) {
                    const hash_tok = self.advance(); // consume '#'
                    if (self.peek() == .identifier or self.peek().isKeyword() or self.peek() == .escaped_keyword) {
                        _ = self.advance(); // consume identifier
                    }
                    return self.addNode(.{
                        .tag = .identifier,
                        .main_token = hash_tok,
                        .data = .{ .lhs = .none, .rhs = .none },
                    });
                }
                try self.emitDiagnostic(self.currentSpan(), "expected binding name or pattern", .{});
                return error.ParseError;
            },
            else => {
                if (self.peek().isTsContextualKeyword()) {
                    return self.parseIdentifier();
                }
                try self.emitDiagnostic(self.currentSpan(), "expected binding name or pattern", .{});
                return error.ParseError;
            },
        }
    }

    /// Parse a binding element: binding pattern with optional default.
    pub fn parseBindingElement(self: *Parser) Error!NodeIndex {
        const main_tok: u32 = self.tokIdx();
        const binding = try self.parseBindingPattern();

        if (self.eat(.equal) != null) {
            const default_val = try self.parseOutsideLexicalDecl();
            return self.addNode(.{
                .tag = .assignment_pattern,
                .main_token = main_tok,
                .data = .{ .lhs = binding, .rhs = default_val },
            });
        }

        return binding;
    }

    /// Parse a property key (identifier, keyword-as-identifier, string literal, number literal, bigint).
    pub fn parsePropertyKey(self: *Parser) Error!NodeIndex {
        switch (self.peek()) {
            .identifier => return self.parseIdentifier(),
            .string_literal => {
                const tok = self.advance();
                return self.addNode(.{
                    .tag = .string_literal,
                    .main_token = tok,
                    .data = .{ .lhs = .none, .rhs = .none },
                });
            },
            .number_literal, .bigint_literal => {
                const tok = self.advance();
                const node_tag: Node.Tag = if (self.tokenTagAt(tok) == .bigint_literal) .bigint_literal else .number_literal;
                return self.addNode(.{
                    .tag = node_tag,
                    .main_token = tok,
                    .data = .{ .lhs = .none, .rhs = .none },
                });
            },
            else => {
                if (self.peek().isKeyword()) {
                    return self.parseIdentifier();
                }
                try self.emitDiagnostic(self.currentSpan(), "expected property name", .{});
                return error.ParseError;
            },
        }
    }

    // ────────────────────────────────────────────────────────────
    // Shared helpers
    // ────────────────────────────────────────────────────────────

    /// Parse an identifier token (or keyword usable as identifier) into an
    /// identifier node.
    /// Create an `.identifier` AST node WITHOUT emitting a semantic event.
    /// Used when the caller knows the identifier is a declaration name or
    /// will emit the event itself.
    pub fn parseIdentifier(self: *Parser) !NodeIndex {
        const tok = self.advance();
        return self.addNode(.{
            .tag = .identifier,
            .main_token = tok,
            .data = .{ .lhs = .none, .rhs = .none },
        });
    }

    pub fn enclosingNameAwaitReserved(self: *const Parser) bool {
        // Modules are handled in parseDeclarationName, which reserves await
        // for every kind of name there.
        return !self.is_ts and ((self.in_static_block and !self.in_function) or self.in_async);
    }

    /// True inside the body or parameter list of an async function, including
    /// a TypeScript namespace body nested in one.
    pub fn inAsyncFunction(self: *const Parser) bool {
        return self.in_async and (self.in_function or self.in_fn_params or self.in_ts_namespace);
    }

    /// Called with `await` current and about to be read as a name: a regular
    /// expression lexed right after it is really a division. Returns whether
    /// there is one, for the caller to skip: this pass's tree is discarded.
    pub fn requireDivisionAfterAwait(self: *Parser) !bool {
        if (self.peekAt(1) != .regex_literal) return false;
        try self.divisions.append(self.gpa, self.tokenStart(self.tokIdx() + 1));
        return true;
    }

    /// Directly in a class static block, outside any function nested in it.
    pub fn inStaticBlockScope(self: *const Parser) bool {
        return self.in_static_block and !self.in_function and !self.in_fn_params;
    }

    /// TypeScript only: whether `await` is always an operator here. Elsewhere it
    /// is an identifier unless an operand follows it. TypeScript never reserves
    /// it as a declared name.
    pub fn tsAwaitContext(self: *const Parser) bool {
        if (self.inStaticBlockScope()) return true;
        return self.in_async and (self.in_function or self.in_fn_params or self.is_module);
    }

    /// Whether the parenthesized list starting at the current token names
    /// `await` and is followed by `=>`, or by `:` when `or_colon` is set (a
    /// return type). The scan is bounded so that nested parentheses stay linear.
    pub fn looksLikeAwaitArrowParams(self: *Parser, or_colon: bool) bool {
        var depth: u32 = 0;
        var saw_await = false;
        var i: u32 = 0;
        while (i < 256) : (i += 1) {
            switch (self.peekAt(i)) {
                .kw_await => saw_await = true,
                .l_paren => depth += 1,
                .r_paren => {
                    if (depth == 0) {
                        const next = self.peekAt(i + 1);
                        return saw_await and (next == .arrow or (or_colon and next == .colon));
                    }
                    depth -= 1;
                },
                .eof => return false,
                else => {},
            }
        }
        return false;
    }

    const DeclarationNameKind = enum { function_declaration, function_expression, class };

    /// A BindingIdentifier in a function or class header. Declaration names
    /// inherit Yield/Await from their enclosing production, whereas function
    /// expression names use the flags for the expression's own function kind.
    pub fn parseDeclarationName(
        self: *Parser,
        yield_reserved: bool,
        await_reserved: bool,
        kind: DeclarationNameKind,
    ) Error!NodeIndex {
        const tok = self.tokIdx();
        const tag = self.peek();
        const name_tag = if (tag == .escaped_keyword) blk: {
            var buffer: [256]u8 = undefined;
            const text = resolveUnicodeEscapesParser(self.tokenText(tok), &buffer) orelse return .none;
            break :blk Token.keywords.get(text) orelse .identifier;
        } else tag;

        if (self.is_ts) {
            // Keep the TypeScript declaration restrictions and leave the
            // implements clause available to an anonymous class.
            if (kind == .function_declaration and
                (name_tag == .kw_yield or name_tag == .kw_let or name_tag == .kw_static)) return .none;
            if (kind == .class and tag == .kw_implements) return .none;
        }

        // Class code is always strict. TypeScript does not apply the strict name
        // rules in ambient contexts.
        const ambient = self.is_ts and self.in_ts_ambient;
        const strict_name = !ambient and (kind == .class or self.in_strict);

        switch (name_tag) {
            .identifier,
            .kw_get, .kw_set, .kw_from, .kw_of, .kw_as, .kw_async,
            .kw_target, .kw_meta,
            .kw_let, .kw_static, .kw_interface, .kw_implements,
            => {},
            // A strict class name gets the more specific diagnostic below.
            .kw_yield => if (yield_reserved and !(strict_name and kind == .class)) return .none,
            .kw_await => if (!self.is_ts and (await_reserved or self.is_module)) return .none,
            else => if (!name_tag.isTsContextualKeyword()) return .none,
        }

        if (strict_name) try self.checkStrictDeclarationNameToken(tok, kind);
        return self.parseIdentifier();
    }

    /// Recheck a function name after its body turned out to be strict.
    pub fn checkStrictDeclarationName(self: *Parser, name: NodeIndex) Error!void {
        if (name != .none) try self.checkStrictDeclarationNameToken(self.node_main_token_ptr[name.toInt()], .function_declaration);
    }

    fn checkStrictDeclarationNameToken(self: *Parser, tok: TokenIndex, kind: DeclarationNameKind) Error!void {
        const text = self.tokenText(tok);
        var buffer: [256]u8 = undefined;
        const decoded = if (self.has_escape_ptr[tok])
            resolveUnicodeEscapesParser(text, &buffer) orelse text
        else
            text;
        if (isStrictReservedStr(decoded) or std.mem.eql(u8, decoded, "eval") or
            std.mem.eql(u8, decoded, "arguments"))
        {
            if (kind == .class) {
                try self.emitDiagnostic(self.currentSpan(), "'{s}' is not a valid class name in strict mode", .{text});
            } else {
                try self.emitDiagnostic(self.currentSpan(), "'{s}' is not allowed as a binding name in strict mode", .{text});
            }
            return error.ParseError;
        }
    }

    /// Private names are lexically scoped to the class body, including functions
    /// that introduce their own super binding rules.
    pub fn recordPrivateReference(self: *Parser, hash: TokenIndex) Error!void {
        if (self.class_body_depth != 0) {
            try self.private_refs.append(self.gpa, hash);
        } else if (!self.is_ts) {
            try self.emitError("Private name is only allowed inside a class body");
        }
    }

    /// Check if a keyword tag is one of the "always reserved" keywords in JavaScript —
    /// words that can never be used as identifiers regardless of strict mode.
    /// These require an explicit `:` rename when used as keys in object binding patterns.
    pub fn isAlwaysReservedKeyword(self: *const Parser, tag: TokenTag) bool {
        _ = self;
        return switch (tag) {
            .kw_break, .kw_case, .kw_catch, .kw_continue, .kw_debugger,
            .kw_default, .kw_delete, .kw_do, .kw_else, .kw_export,
            .kw_extends, .kw_finally, .kw_for, .kw_function, .kw_if,
            .kw_import, .kw_in, .kw_instanceof, .kw_new, .kw_return,
            .kw_super, .kw_switch, .kw_this, .kw_throw, .kw_try,
            .kw_typeof, .kw_var, .kw_void, .kw_while, .kw_with,
            .kw_class, .kw_const,
            .kw_null, .kw_true, .kw_false,
            => true,
            else => false,
        };
    }

    /// Check if the identifier at `tok` is a strict-mode future reserved word.
    /// Returns true if it IS a strict reserved word (and thus invalid in strict mode).
    /// Strict reserved: implements, interface, let, package, private, protected, public, static, yield
    /// Also handles unicode-escaped forms like `pu\u0062lic`.
    pub fn isStrictReservedWord(self: *const Parser, tok: TokenIndex) bool {
        const tag = self.tokenTagAt(tok);
        // Some of these are already separate keyword tokens
        if (tag == .kw_yield or tag == .kw_let or tag == .kw_static or
            tag == .kw_interface or tag == .kw_implements)
        {
            return true;
        }
        if (tag == .identifier) {
            const text = self.tokenText(tok);
            // In JS mode (is_ts = false), `interface` and `implements` are lexed as .identifier
            // (they are only keyword tokens in TypeScript mode). Check them explicitly.
            if (text.len >= 6) {
                if (text[0] == 'p' and isStrictReservedAccessModifier(text)) return true;
                if (!self.is_ts and text[0] == 'i') {
                    if (text.len == 9 and std.mem.eql(u8, text, "interface")) return true;
                    if (text.len == 10 and std.mem.eql(u8, text, "implements")) return true;
                }
            }
            // Plain .identifier with \u escapes: decoded text might be a strict reserved word
            // not in Token.keywords. The lexer sets has_unicode_escape for identifiers that
            // contain backslash sequences — skip the O(n) indexOfScalar scan for plain identifiers.
            if (text.len >= 10 and self.has_escape_ptr[tok]) {
                const c0 = text[0];
                if (c0 == 'p' or c0 == '\\' or (!self.is_ts and c0 == 'i')) {
                    var resolved_buf: [256]u8 = undefined;
                    if (resolveUnicodeEscapesParser(text, &resolved_buf)) |resolved| {
                        return isStrictReservedStr(resolved);
                    }
                }
            }
            return false;
        }
        if (tag == .escaped_keyword) {
            // .escaped_keyword always has \u escapes; raw text always fails isStrictReservedStr
            // so skip the raw check and go directly to resolution.
            const text = self.tokenText(tok);
            var resolved_buf: [256]u8 = undefined;
            if (resolveUnicodeEscapesParser(text, &resolved_buf)) |resolved| {
                return isStrictReservedStr(resolved);
            }
        }
        return false;
    }

    /// Subset of strict-reserved words that appear as .identifier tokens (not keyword-tagged):
    /// public, package, private, protected. All start with 'p' — callers must gate on that.
    pub fn isStrictReservedAccessModifier(text: []const u8) callconv(hot_inline) bool {
        return switch (text.len) {
            6 => std.mem.eql(u8, text, "public"),
            7 => std.mem.eql(u8, text, "package") or std.mem.eql(u8, text, "private"),
            9 => std.mem.eql(u8, text, "protected"),
            else => false,
        };
    }

    pub fn isStrictReservedStr(text: []const u8) bool {
        return switch (text.len) {
            3 => std.mem.eql(u8, text, "let"),
            5 => std.mem.eql(u8, text, "yield"),
            6 => std.mem.eql(u8, text, "public") or std.mem.eql(u8, text, "static"),
            7 => std.mem.eql(u8, text, "package") or std.mem.eql(u8, text, "private"),
            9 => std.mem.eql(u8, text, "interface") or std.mem.eql(u8, text, "protected"),
            10 => std.mem.eql(u8, text, "implements"),
            else => false,
        };
    }

    /// Check strict-mode binding restrictions: no eval/arguments as binding names,
    /// and no future reserved words as binding names.
    pub fn checkStrictBinding(self: *Parser, tok: TokenIndex) callconv(hot_inline) !void {
        if (!self.in_strict) return;
        // In TypeScript ambient declaration contexts, keywords like `static` are
        // allowed as binding names (TypeScript permits `declare var static: any`).
        if (self.is_ts and self.in_ts_ambient) return;
        // Future reserved words are invalid as binding names in strict mode.
        // TypeScript still enforces this (TS1212) for public/private/protected/etc.
        if (self.isStrictReservedWord(tok)) {
            try self.emitDiagnostic(self.currentSpan(), "'{s}' is not allowed as a binding name in strict mode", .{self.tokenText(tok)});
            return error.ParseError;
        }
        // eval and arguments — invalid in strict mode
        const tag = self.tokenTagAt(tok);
        if (tag == .identifier) {
            const text = self.tokenText(tok);
            if (self.tokenNameIs(tok, "eval") or self.tokenNameIs(tok, "arguments")) {
                try self.emitDiagnostic(self.currentSpan(), "'{s}' is not allowed as a binding name in strict mode", .{text});
                return error.ParseError;
            }
        }
    }

    /// Check strict-mode assignment target: no eval/arguments as assignment targets.
    /// TS does NOT make this restriction stricter than ES — TS1100 fires only in
    /// strict mode (per `"use strict"` directive, module file, class body, or
    /// `alwaysStrict` config). Earlier code treated all TS as strict here, which
    /// rejected legitimate non-strict TS like a bare `eval++;` statement.
    pub fn checkStrictAssignTarget(self: *Parser, tok: TokenIndex) !void {
        if (!self.in_strict) return;
        const tag = self.tokenTagAt(tok);
        if (tag == .identifier) {
            const text = self.tokenText(tok);
            if (self.tokenNameIs(tok, "eval") or self.tokenNameIs(tok, "arguments")) {
                try self.emitDiagnostic(self.currentSpan(), "'{s}' cannot be assigned to in strict mode", .{text});
                return error.ParseError;
            }
        }
    }

    /// Consume a name in an import/export specifier where any IdentifierName
    /// is allowed. Callers check local bindings and references separately.
    fn expectModuleIdentifierName(self: *Parser) Error!TokenIndex {
        if (self.peek() == .escaped_keyword) return self.advance();
        return self.expectIdentifierOrKeyword();
    }

    /// Consume a name for a declaration that validates its keyword set.
    pub fn expectIdentifierOrKeyword(self: *Parser) Error!TokenIndex {
        const tag = self.peek();
        if (tag == .identifier or tag.isKeyword() or tag == .string_literal) {
            return self.advance();
        }
        try self.emitDiagnostic(self.currentSpan(), "expected identifier", .{});
        return error.ParseError;
    }

    /// Check whether there is a line terminator between two token positions.
    /// Uses the has_newline_before flag stored per token at lex time — O(1) for
    /// adjacent tokens, O(k) for non-adjacent (k = tokens between a and b).
    pub fn hasNewLineBetween(self: *const Parser, tok_a: u32, tok_b: u32) bool {
        if (tok_a >= self.parsed_len or tok_b >= self.parsed_len) return false;
        const nl = self.newlines_ptr;
        // Common case: adjacent tokens — single array read.
        if (tok_b == tok_a + 1) return nl[tok_b];
        // General case: any token in (tok_a, tok_b] has a preceding newline.
        for (nl[tok_a + 1 .. tok_b + 1]) |f| {
            if (f) return true;
        }
        return false;
    }

    /// Check if `let\n{...}` is followed by `=` (destructuring declaration, not block).
    /// Scans from tok_i+1 (`{`) forward, counting braces to find the matching `}`,
    /// then checks if `=` follows.
    fn looksLikeLetDestructuring(self: *const Parser) bool {
        var i: u32 = @intCast(self.tok_i + 1); // should be `{`
        if (i >= self.parsed_len or self.tokenTagAt(i) != .l_brace) return false;
        i += 1;
        var depth: u32 = 1;
        while (i < self.parsed_len and depth > 0) : (i += 1) {
            const tag = self.tokenTagAt(i);
            if (tag == .l_brace) depth += 1 else if (tag == .r_brace) depth -= 1;
        }
        // i now points to the token after the matching `}`
        return i < self.parsed_len and self.tokenTagAt(i) == .equal;
    }

    // ────────────────────────────────────────────────────────────
    // Strict mode helpers for function declarations
    // ────────────────────────────────────────────────────────────

    /// Check if a parameter list contains non-simple parameters
    /// (destructuring, default values, rest elements).
    pub fn hasNonSimpleParams(self: *const Parser, params: SubRange) bool {
        var i = params.start;
        while (i < params.end) : (i += 1) {
            const param = NodeIndex.fromInt(self.extra_data.items[i]);
            if (param == .none) continue;
            const param_tag = self.node_tags_ptr[param.toInt()];
            switch (param_tag) {
                .identifier => {},
                else => return true, // destructuring, default, rest, etc.
            }
        }
        return false;
    }

    /// Check parameters for strict-mode eval/arguments restrictions.
    /// Returns true if any parameter is non-simple (destructuring, default
    /// value, rest). Used to gate ES2016+ 'use strict' directive validation.
    pub fn hasNonSimpleParam(self: *Parser, params: SubRange) bool {
        var i = params.start;
        while (i < params.end) : (i += 1) {
            const param = NodeIndex.fromInt(self.extra_data.items[i]);
            if (param == .none) continue;
            const param_tag = self.node_tags_ptr[param.toInt()];
            switch (param_tag) {
                .identifier => {},
                else => return true,
            }
        }
        return false;
    }

    /// Check no duplicate identifier names in top-level simple params.
    /// Spec: methods, arrows, strict, or non-simple params reject duplicates.
    /// Recursively collect binding identifier names from a parameter node
    /// (handles patterns: object_pattern/array_pattern, defaults via assignment_pattern,
    /// rest_element, property/shorthand_property, grouping_expr).
    fn collectParamNames(self: *Parser, node: NodeIndex, names: *std.ArrayList([]const u8)) !void {
        if (node == .none) return;
        const tag = self.node_tags_ptr[node.toInt()];
        const data = self.node_data_ptr[node.toInt()];
        switch (tag) {
            .identifier => {
                const tok = self.node_main_token_ptr[node.toInt()];
                try names.append(self.gpa, self.tokenText(tok));
            },
            .assignment_pattern, .assign => try self.collectParamNames(data.lhs, names),
            .rest_element => try self.collectParamNames(data.lhs, names),
            .grouping_expr => try self.collectParamNames(data.lhs, names),
            .array_pattern, .array_literal => {
                var i = data.lhs.toInt();
                while (i < data.rhs.toInt()) : (i += 1) {
                    const child = NodeIndex.fromInt(self.extra_data.items[i]);
                    try self.collectParamNames(child, names);
                }
            },
            .object_pattern, .object_literal => {
                var i = data.lhs.toInt();
                while (i < data.rhs.toInt()) : (i += 1) {
                    const child = NodeIndex.fromInt(self.extra_data.items[i]);
                    try self.collectParamNames(child, names);
                }
            },
            .property, .computed_property => try self.collectParamNames(data.rhs, names),
            .shorthand_property => try self.collectParamNames(data.lhs, names),
            else => {},
        }
    }

    pub fn checkUniqueParams(self: *Parser, params: SubRange) !void {
        // TypeScript reports duplicate params as type errors (TS2440), not parse errors.
        if (self.is_ts) return;
        // Reuse parser-level scratch buffer to avoid a malloc/free per function call.
        const names = &self.param_names_scratch;
        names.clearRetainingCapacity();
        var i = params.start;
        while (i < params.end) : (i += 1) {
            const p = NodeIndex.fromInt(self.extra_data.items[i]);
            try self.collectParamNames(p, names);
        }
        // Plain names already borrow their full token text. Keep decoded names
        // alive through both the pairwise scan and the hash-set check.
        var decoded_names = std.heap.ArenaAllocator.init(self.gpa);
        defer decoded_names.deinit();
        for (names.items) |*name| {
            if (std.mem.indexOfScalar(u8, name.*, '\\') != null) {
                const decoded = try decoded_names.allocator().alloc(u8, name.len);
                const len = try self.decodeIdentForCompare(name.*, decoded);
                name.* = decoded[0..len];
            }
        }
        if (names.items.len > unique_params_scan_max) {
            // Long lists: one hash-set pass instead of comparing every pair,
            // which is quadratic in the number of parameter names.
            var seen: std.StringHashMapUnmanaged(void) = .empty;
            defer seen.deinit(self.gpa);
            try seen.ensureTotalCapacity(self.gpa, @intCast(names.items.len));
            for (names.items) |name| {
                if (seen.getOrPutAssumeCapacity(name).found_existing) {
                    try self.emitError("Duplicate parameter name not allowed in this context");
                    return error.ParseError;
                }
            }
            return;
        }
        var a: usize = 0;
        while (a < names.items.len) : (a += 1) {
            var b: usize = a + 1;
            while (b < names.items.len) : (b += 1) {
                if (std.mem.eql(u8, names.items[a], names.items[b])) {
                    try self.emitError("Duplicate parameter name not allowed in this context");
                    return error.ParseError;
                }
            }
        }
    }

    /// `checkUniqueParams` compares every pair of names up to this many, and
    /// uses a hash set above it.
    const unique_params_scan_max = 16;


    pub fn checkParamsStrictMode(self: *Parser, params: SubRange) !void {
        var i = params.start;
        while (i < params.end) : (i += 1) {
            const param = NodeIndex.fromInt(self.extra_data.items[i]);
            if (param == .none) continue;
            const param_tag = self.node_tags_ptr[param.toInt()];
            if (param_tag == .identifier) {
                const ptok = self.node_main_token_ptr[param.toInt()];
                const ptext = self.tokenText(ptok);
                if (self.tokenNameIs(ptok, "eval") or self.tokenNameIs(ptok, "arguments")) {
                    try self.emitDiagnostic(self.currentSpan(), "'{s}' is not allowed as a parameter name in strict mode", .{ptext});
                    return error.ParseError;
                }
                if (!self.is_ts and self.isStrictReservedWord(ptok)) {
                    try self.emitDiagnostic(self.currentSpan(), "'{s}' is not allowed as a parameter name in strict mode", .{ptext});
                    return error.ParseError;
                }
            }
        }
    }

    // ────────────────────────────────────────────────────────────
    // Convenience methods for expressions.zig
    // ────────────────────────────────────────────────────────────

    /// Alias for tokenTagAt — used by expressions.zig as `p.tokenTag(idx)`.
    pub fn tokenTag(self: *const Parser, index: TokenIndex) TokenTag {
        return self.tokenTagAt(index);
    }

    /// Check if there is a newline between tok_i and tok_i + offset.
    pub fn isOnNewLineAt(self: *const Parser, offset: u32) bool {
        return self.hasNewLineBetween(self.tokIdx(), @intCast(self.tok_i + offset));
    }

    /// Put a token back by rewinding tok_i to the given position.
    pub fn putBack(self: *Parser, tok: TokenIndex) void {
        self.tok_i = tok;
    }

    /// Emit a simple error diagnostic at the current position (no format args).
    pub fn emitError(self: *Parser, message: []const u8) !void {
        try self.emitDiagnostic(self.currentSpan(), "{s}", .{message});
    }

    /// Consume the leading angle byte, leaving the suffix at the cursor.
    pub fn splitAngleToken(self: *Parser, remainder: TokenTag) Error!void {
        const idx = self.tok_i;
        // The expanded token indices and the temporary indices counting
        // backwards from maxInt(u32) must both fit.
        if (self.parsed_len + self.token_splits.items.len >= std.math.maxInt(u32)) return error.OutOfMemory;
        try self.token_splits.append(self.gpa, .{
            .idx = @intCast(idx),
            .tag = self.tags_ptr[idx],
            .start = self.tok_starts_ptr[idx],
            .len = self.tok_lens_ptr[idx],
            .newline = self.newlines_ptr[idx],
        });
        self.tok_mut_end = @max(self.tok_mut_end, @as(u32, @intCast(idx + 1)));
        self.tags_ptr[idx] = remainder;
        self.tok_starts_ptr[idx] += 1;
        self.tok_lens_ptr[idx] = @intCast(remainder.lexeme().?.len);
        self.newlines_ptr[idx] = false;
    }

    pub fn lastConsumedToken(self: *const Parser) callconv(hot_inline) TokenIndex {
        const splits = self.token_splits.items;
        if (splits.len != 0 and splits[splits.len - 1].idx == self.tok_i) {
            // The cursor still points to the suffix. Refer to the consumed
            // prefix until expandTokenSplits assigns it a real token index.
            return ~@as(u32, @intCast(splits.len - 1));
        }
        return if (self.tok_i > 0) @intCast(self.tok_i - 1) else 0;
    }

    /// Inside brackets or a function body a `:` can no longer be taken for the
    /// enclosing conditional's: clear `in_conditional_consequent` and return
    /// its old value, to be restored by the caller.
    pub fn leaveConsequent(self: *Parser) bool {
        defer self.in_conditional_consequent = false;
        return self.in_conditional_consequent;
    }

    /// The parser flags that can steer a speculative parse, packed into one
    /// word for the failure-memo keys (`ts_failed_type_args`). Flags that only
    /// gate what gets emitted (e.g. `emit_fn_type_params`) are left out.
    pub fn speculationContext(self: *const Parser) u32 {
        const flags = [_]bool{
            // Bits 0 and 1: `spec_infer_flags`.
            self.in_conditional_extends,  self.infer_allowed,
            self.in_function,             self.in_async,
            self.in_generator,            self.in_class,
            self.in_static_block,         self.new_target_allowed,
            self.in_loop,                 self.in_switch,
            // Bit 11 (`allow_arrow`): `spec_allow_arrow_flag`.
            self.allow_in,                self.allow_arrow,
            self.is_module,               self.in_export_default,
            self.in_strict,               self.in_block,
            self.in_class_field,          self.in_constructor,
            self.class_has_heritage,      self.in_lexical_decl,
            self.in_fn_params,            self.in_method,
            self.in_return_type,          self.in_conditional_consequent,
            self.in_with,                 self.in_ts_ambient,
            self.in_abstract_class,       self.in_ts_namespace,
            self.in_try_body,             self.in_case_clause,
            self.private_in_lhs_allowed,  self.in_annexb_fn_position,
        };
        comptime std.debug.assert(flags.len <= 32);
        var ctx: u32 = 0;
        for (flags, 0..) |f, i| ctx |= @as(u32, @intFromBool(f)) << @intCast(i);
        return ctx;
    }

    /// Memo key for a speculative parse starting at token `idx` (a `<`), or
    /// null when no memo applies: tokens from `idx` on were rewritten, so the
    /// parse would not see the tokens a recorded result was computed from.
    pub fn speculationKey(self: *const Parser, idx: usize) ?u64 {
        if (self.tok_mut_end > idx) return null;
        return (@as(u64, self.tok_starts_ptr[idx]) << 32) | self.speculationContext();
    }

    /// `speculationContext` bits for `in_conditional_extends` and
    /// `infer_allowed`, which only the `infer` branch of the type parser reads.
    pub const spec_infer_flags: u64 = 0b11;

    /// `speculationContext` bit for `allow_arrow`. The operand of a binary
    /// operator clears it, so an operator loop and the one enclosing it see
    /// different values; a type-argument list does not read it (types reach
    /// expressions only through `parseExpressionInType` and its siblings in
    /// typescript.zig, which set it), so `ts_type_args_retry_key` leaves it out.
    pub const spec_allow_arrow_flag: u64 = 1 << 11;

    /// Memo value for a failure that did not run into the nesting cap.
    pub const spec_budget_any: u16 = std.math.maxInt(u16);

    /// Nesting levels left before `enterRecursion` refuses.
    pub fn nestingBudget(self: *const Parser) u16 {
        return max_recursion_depth -| self.recursion_depth;
    }

    /// State captured when a memoized speculative parse starts at a `<`.
    pub const SpecFrame = struct {
        /// Memo key, or null when nothing is to be recorded.
        key: ?u64,
        budget: u16,
        cap_hits: u32,
        infer_types: u32,

        /// True when the attempt parsed an `infer` type.
        pub fn parsedInfer(f: SpecFrame, p: *const Parser) bool {
            return p.ts_infer_types_parsed != f.infer_types;
        }
    };

    pub fn beginSpecFrame(self: *const Parser, key: ?u64) SpecFrame {
        return .{
            .key = key,
            .budget = self.nestingBudget(),
            .cap_hits = self.depth_cap_hits,
            .infer_types = self.ts_infer_types_parsed,
        };
    }

    /// Record a failed speculative parse that started at `frame`, under
    /// `frame.key` with the bits in `drop_flags` cleared. Best effort: on OOM
    /// nothing is recorded.
    pub fn noteSpeculationFailed(self: *Parser, memo: *std.AutoHashMapUnmanaged(u64, u16), frame: SpecFrame, drop_flags: u64) void {
        const key = (frame.key orelse return) & ~drop_flags;
        const budget = if (self.depth_cap_hits != frame.cap_hits) frame.budget else spec_budget_any;
        const gop = memo.getOrPut(self.gpa, key) catch return;
        if (!gop.found_existing or gop.value_ptr.* < budget) gop.value_ptr.* = budget;
    }

    /// True when a speculative parse starting at token `idx` in the current
    /// context is already known to fail at the current nesting budget (see
    /// `failedWithBudget`).
    pub fn speculationKnownToFail(self: *Parser, memo: *const std.AutoHashMapUnmanaged(u64, u16), idx: usize) bool {
        if (memo.count() == 0) return false;
        const key = self.speculationKey(idx) orelse return false;
        return self.reuseFailure(memo.get(key), idx);
    }

    /// `failedWithBudget` for the attempt starting at token `idx`, and when
    /// the entry that applies ran into the nesting cap, count the reuse as a
    /// cap hit (`depth_cap_hits`): the decision depends on the budget like
    /// one, so an enclosing speculation that fails records its own budget,
    /// and an operator loop can tell its type-argument failure was
    /// cap-limited (`ts_type_args_retry_capped`).
    ///
    /// Outside any speculation (`spec_depth == 0`) the decision is final,
    /// and reusing a cap-limited failure with more budget than it had can
    /// read valid code that nests deep after a long `a < a < …` chain
    /// (`f<[[…]]>(y)`) as comparisons without an error. There the failure
    /// is reused only when that cannot happen silently: an error has
    /// already been reported, or no closing `>` after `idx` could end the
    /// list (`angleListCanClose`). Otherwise the attempt runs again, up to
    /// `ts_exact_reruns_left` times per parse; past that the parser reports
    /// `maximum nesting depth exceeded` and reuses the failure.
    pub fn reuseFailure(self: *Parser, recorded: ?u16, idx: usize) bool {
        if (!self.failedWithBudget(recorded)) return false;
        const b = recorded.?;
        if (b == spec_budget_any) return true;
        if (self.spec_depth == 0 and b < self.nestingBudget() and
            self.diagnostics.items.len == 0 and self.angleListCanClose(idx))
        {
            if (self.ts_exact_reruns_left > 0) {
                self.ts_exact_reruns_left -= 1;
                return false;
            }
            self.emitDiagnosticAtToken(@intCast(idx), "maximum nesting depth ({d}) exceeded", .{max_recursion_depth}) catch {};
        }
        self.depth_cap_hits +%= 1;
        return true;
    }

    /// Whether a `<` list opening at token `idx` could be closed by a later
    /// `>`, `>>`, … token, counting angle brackets only: the running count
    /// of `<` minus `>` after `idx` must come back to its value before
    /// `idx`. Computed once per parse, on first use. Token splits made later
    /// only lower the count of closers it saw, so a stale answer errs
    /// towards "could close". True when the table cannot be allocated.
    fn angleListCanClose(self: *Parser, idx: usize) bool {
        if (self.angle_balance.len == 0) {
            const n = self.parsed_len;
            const tab = self.gpa.alloc(i32, 2 * (n + 1)) catch return true;
            const bal = tab[0 .. n + 1];
            const sufmin = tab[n + 1 ..];
            var run: i32 = 0;
            for (0..n) |t| {
                bal[t] = run;
                run += switch (self.tags_ptr[t]) {
                    .less_than => 1,
                    .less_less => 2,
                    .greater_than, .greater_equal => -1,
                    .greater_greater, .greater_greater_equal => -2,
                    .greater_greater_greater, .greater_greater_greater_equal => -3,
                    else => 0,
                };
            }
            bal[n] = run;
            var m: i32 = run;
            var t = n + 1;
            while (t > 0) {
                t -= 1;
                m = @min(m, bal[t]);
                sufmin[t] = m;
            }
            self.angle_balance = tab;
        }
        const n = self.parsed_len;
        if (idx >= n) return false;
        const bal = self.angle_balance[0 .. n + 1];
        const sufmin = self.angle_balance[n + 1 ..];
        return sufmin[idx + 1] <= bal[idx];
    }

    /// True when the `extends` clause at token `idx` is already known to be
    /// rejected in the current context (`ts_failed_infer_constraints`,
    /// `ts_failed_conditional_extends`), with the budget window of
    /// `failedWithBudget`. The parser goes on to read a rejected `extends`
    /// another way, so reusing a failure that ran into the nesting cap with
    /// more budget than it had could turn a clause that would now fit into a
    /// different tree. Such a reuse counts as running into the cap itself:
    /// it reports `maximum nesting depth exceeded`, so the input errors
    /// rather than misparses. Only input nested more than half the cap
    /// below this point gets there.
    pub fn extendsKnownToFail(self: *Parser, memo: *const std.AutoHashMapUnmanaged(u64, u16), idx: usize) Error!bool {
        if (memo.count() == 0) return false;
        const key = self.speculationKey(idx) orelse return false;
        const recorded = memo.get(key);
        if (!self.failedWithBudget(recorded)) return false;
        if (self.nestingBudget() > recorded.?) {
            self.depth_cap_hits +%= 1;
            try self.emitDiagnosticAtToken(@intCast(idx), "maximum nesting depth ({d}) exceeded", .{max_recursion_depth});
        }
        return true;
    }

    /// True when a type-argument list starting at token `idx` in the current
    /// context is already known to fail (either memo, see `failedWithBudget`).
    pub fn typeArgsKnownToFail(self: *Parser, idx: usize) bool {
        if (self.ts_failed_type_args.count() == 0 and self.ts_failed_type_args_no_infer.count() == 0) return false;
        const key = self.speculationKey(idx) orelse return false;
        const a = self.ts_failed_type_args.get(key);
        const b = self.ts_failed_type_args_no_infer.get(key & ~spec_infer_flags);
        // The larger budget covers more; `spec_budget_any` is the largest.
        const best: ?u16 = if (a == null) b else if (b == null) a else @max(a.?, b.?);
        return self.reuseFailure(best, idx);
    }

    /// True when a memo entry `recorded` covers an attempt at the current
    /// nesting budget. A failure that ran into the nesting cap with a budget
    /// of `b` levels counts when this attempt's budget is at most `2b`:
    /// reparsing could then succeed only on valid code nesting more than `b`
    /// levels (at least half the budget) from this `<`. A larger budget
    /// reparses, so a `<` that failed only because it started deep inside an
    /// enclosing attempt (`f<B>` at the end of a long `a < a < …` chain)
    /// still parses in expression position. Reusing failures from the first
    /// half of an enclosing attempt's budget is what keeps a `<` chain that
    /// runs into the cap linear.
    pub fn failedWithBudget(self: *const Parser, recorded: ?u16) bool {
        const b: u32 = recorded orelse return false;
        return 2 * b >= @as(u32, self.nestingBudget());
    }

    pub const TokenSplitMark = struct { len: usize, end: u32 };

    pub fn markTokenSplits(self: *const Parser) TokenSplitMark {
        return .{ .len = self.token_splits.items.len, .end = self.tok_mut_end };
    }

    pub fn restoreTokenSplits(self: *Parser, mark: TokenSplitMark) void {
        var i = self.token_splits.items.len;
        while (i > mark.len) {
            i -= 1;
            const m = self.token_splits.items[i];
            self.tags_ptr[m.idx] = m.tag;
            self.tok_starts_ptr[m.idx] = m.start;
            self.tok_lens_ptr[m.idx] = m.len;
            self.newlines_ptr[m.idx] = m.newline;
        }
        self.token_splits.shrinkRetainingCapacity(mark.len);
        self.tok_mut_end = mark.end;
    }

    /// Give committed prefixes their own tokens in source order. During parsing
    /// the original token indices stayed fixed, so only this pass remaps them.
    fn expandTokenSplits(self: *Parser) !bool {
        const splits = self.token_splits.items;
        if (splits.len == 0) return false;

        const gpa = self.gpa;
        const map = try gpa.alloc(u32, self.parsed_len);
        defer gpa.free(map);
        @memset(map, 0);
        for (splits) |split| map[split.idx] += 1;

        const prefixes = try gpa.alloc(u32, splits.len);
        defer gpa.free(prefixes);
        const spare = if (self.has_jsx_text) self.tokens.capacity - self.parsed_len else 0;
        var expanded = try TokenList.initCapacity(gpa, self.parsed_len + splits.len + spare);
        errdefer expanded.deinit(gpa);
        expanded.len = self.parsed_len + splits.len;
        var out = expanded.slice();
        var next: u32 = 0;
        for (map, 0..) |*mapped, i| {
            next += mapped.*;
            mapped.* = next;
            out.set(next, self.tokens.get(i));
            next += 1;
        }
        for (splits, prefixes) |split, *prefix| {
            // Each split advanced the suffix by one byte. The distance to its
            // final start is also the distance in the expanded token array.
            const idx = map[split.idx] - (self.tok_starts_ptr[split.idx] - split.start);
            prefix.* = idx;
            out.set(idx, .{
                .tag = if (split.tag == .less_less) .less_than else .greater_than,
                .start = split.start,
                .len = 1,
                .has_newline_before = split.newline,
            });
        }
        self.remapTokenReferences(map, prefixes);

        self.restoreTokenSplits(.{ .len = 0, .end = 0 });
        self.tokens = expanded.toOwnedSlice();
        self.parsed_len = self.tokens.len;
        self.tags_ptr = self.tokens.items(.tag).ptr;
        self.tok_starts_ptr = self.tokens.items(.start).ptr;
        self.tok_lens_ptr = self.tokens.items(.len).ptr;
        self.newlines_ptr = self.tokens.items(.has_newline_before).ptr;
        self.has_escape_ptr = self.tokens.items(.has_unicode_escape).ptr;
        return true;
    }

    /// One rewrite of the TSX token stream derived from a JSX text/gap node (#70):
    /// a `collapse` turns the run `[pos, pos+removed]` into one jsx_text token; an
    /// `insert` materializes a whitespace gap as a jsx_text token before `pos`.
    const JsxTokenEdit = struct { pos: u32, removed: u32, is_insert: bool, start: u32, len: u32 };

    fn jsxEditLess(_: void, a: JsxTokenEdit, b: JsxTokenEdit) bool {
        if (a.pos != b.pos) return a.pos < b.pos;
        return @intFromBool(!a.is_insert) < @intFromBool(!b.is_insert); // inserts before collapses at the same pos
    }

    /// Post-parse, O(n): rewrite the TSX token stream so each JSX text child is one
    /// `jsx_text` token (matching .jsx) — the context-free lexer can't do it in TSX
    /// due to the `<T>` JSX-vs-generic ambiguity (#70). Driven by the FINAL
    /// `jsx_text_node`/`jsx_gap_node`s (speculative ones were rolled back via
    /// `nodes.len`, so no stale edits). Two in-place cursor passes — forward to
    /// collapse runs (shrink), backward to insert gap tokens (grow, within the
    /// token buffer's spare capacity) — build an old→new token-index map, then
    /// every token-index reference in the AST is remapped.
    pub fn rewriteTsxJsxTextTokens(self: *Parser) !void {
        if (!self.has_jsx_text) return;
        const gpa = self.gpa;

        // 1. Collect collapse (text-run) and insert (gap) edits from the final nodes.
        var collapses: std.ArrayList(JsxTokenEdit) = .empty;
        defer collapses.deinit(gpa);
        var inserts: std.ArrayList(JsxTokenEdit) = .empty;
        defer inserts.deinit(gpa);
        const node_tags = self.nodes.items(.tag);
        const node_main = self.nodes.items(.main_token);
        const node_data = self.nodes.items(.data);
        const starts0 = self.tok_starts_ptr;
        for (node_tags, 0..) |tag, ni| {
            switch (tag) {
                .jsx_text_node => {
                    const first = node_main[ni];
                    const next_tok = @intFromEnum(node_data[ni].lhs); // token index after the run
                    const tstart = if (node_data[ni].rhs == .none) starts0[first] else @intFromEnum(node_data[ni].rhs);
                    try collapses.append(gpa, .{ .pos = first, .removed = next_tok - first - 1, .is_insert = false, .start = tstart, .len = starts0[next_tok] - tstart });
                },
                .jsx_gap_node => {
                    const prev_end = @intFromEnum(node_data[ni].lhs); // byte
                    const cur_start = @intFromEnum(node_data[ni].rhs); // byte
                    try inserts.append(gpa, .{ .pos = node_main[ni] + 1, .removed = 0, .is_insert = true, .start = prev_end, .len = cur_start - prev_end });
                },
                else => {},
            }
        }
        if (collapses.items.len == 0 and inserts.items.len == 0) return;
        std.mem.sort(JsxTokenEdit, collapses.items, {}, jsxEditLess);
        std.mem.sort(JsxTokenEdit, inserts.items, {}, jsxEditLess);

        const tags = self.tokens.items(.tag);
        const tstarts = self.tokens.items(.start);
        const tlens = self.tokens.items(.len);
        const tnl = self.tokens.items(.has_newline_before);
        const tesc = self.tokens.items(.has_unicode_escape);

        // old token index -> index after pass 1 (collapses). Composed with pass 2 below.
        const map = try gpa.alloc(u32, self.parsed_len);
        defer gpa.free(map);

        // 2. Forward pass: collapse runs in place (always shrinks → write <= read).
        var r: u32 = 0;
        var w: u32 = 0;
        var ci: usize = 0;
        while (r < self.parsed_len) {
            if (ci < collapses.items.len and collapses.items[ci].pos == r) {
                const e = collapses.items[ci];
                tags[w] = .jsx_text;
                tstarts[w] = e.start;
                tlens[w] = e.len;
                tnl[w] = tnl[r]; // newline-before from the run's first token (matches .jsx)
                tesc[w] = false;
                map[r] = w;
                var k: u32 = 1;
                while (k <= e.removed) : (k += 1) map[r + k] = w; // removed tokens fold into the jsx_text token
                w += 1;
                r += 1 + e.removed;
                ci += 1;
                continue;
            }
            if (w != r) {
                tags[w] = tags[r];
                tstarts[w] = tstarts[r];
                tlens[w] = tlens[r];
                tnl[w] = tnl[r];
                tesc[w] = tesc[r];
            }
            map[r] = w;
            w += 1;
            r += 1;
        }
        const len1 = w;

        // 3. Backward pass: insert gap tokens (grows). Bounded by spare capacity;
        // any gaps that don't fit keep their (AST-correct) token-less gap node.
        const cap: u32 = @intCast(self.tokens.capacity);
        const eff_ins: u32 = @min(@as(u32, @intCast(inserts.items.len)), cap - len1);
        const map2 = try gpa.alloc(u32, len1);
        defer gpa.free(map2);
        if (eff_ins > 0) {
            // Insert positions in the post-collapse index space, ascending.
            const qpos = try gpa.alloc(u32, eff_ins);
            defer gpa.free(qpos);
            for (0..eff_ins) |i| qpos[i] = map[inserts.items[i].pos];
            const final_len = len1 + eff_ins;
            self.tokens.len = final_len;
            self.parsed_len = final_len;
            // Re-capture the columns at the grown length so writes into the spare
            // capacity (final_len > the original len) are in bounds.
            const g_tags = self.tokens.items(.tag);
            const g_starts = self.tokens.items(.start);
            const g_lens = self.tokens.items(.len);
            const g_nl = self.tokens.items(.has_newline_before);
            const g_esc = self.tokens.items(.has_unicode_escape);
            var rr: i64 = @as(i64, len1) - 1;
            var ww: i64 = @as(i64, final_len) - 1;
            var ii: i64 = @as(i64, eff_ins) - 1;
            while (ww >= 0) {
                while (ii >= 0 and rr < qpos[@intCast(ii)]) {
                    const e = inserts.items[@intCast(ii)];
                    const u: usize = @intCast(ww);
                    g_tags[u] = .jsx_text;
                    g_starts[u] = e.start;
                    g_lens[u] = e.len;
                    g_nl[u] = false;
                    g_esc[u] = false;
                    ww -= 1;
                    ii -= 1;
                }
                if (rr >= 0) {
                    const du: usize = @intCast(ww);
                    const su: usize = @intCast(rr);
                    if (du != su) {
                        g_tags[du] = g_tags[su];
                        g_starts[du] = g_starts[su];
                        g_lens[du] = g_lens[su];
                        g_nl[du] = g_nl[su];
                        g_esc[du] = g_esc[su];
                    }
                    map2[su] = @intCast(ww);
                    ww -= 1;
                    rr -= 1;
                }
            }
            // Compose: map[old] = map2[map1[old]].
            for (map) |*m| m.* = map2[m.*];
        } else {
            self.tokens.len = len1;
            self.parsed_len = len1;
        }

        self.remapTokenReferences(map, &.{});
    }

    fn remapTokenReferences(self: *Parser, map: []const u32, prefixes: []const u32) void {
        const node_tags = self.nodes.items(.tag);
        for (self.nodes.items(.main_token), node_tags) |*mt, tag| {
            const old = mt.*;
            mt.* = map[old];
            // An instantiation headed by `<<` owns the first opener; the
            // generic function type inside it starts at the second.
            if (prefixes.len != 0 and tag == .ts_instantiation_expr and
                self.tags_ptr[old] == .less_than and
                mt.* > (if (old == 0) @as(u32, 0) else map[old - 1] + 1))
            {
                mt.* -= 1;
            }
        }
        for (self.node_end_toks[0..self.nodes.len]) |*et| {
            if (et.* < map.len) {
                et.* = map[et.*];
            } else if (prefixes.len != 0) {
                et.* = prefixes[~et.*];
            }
        }
        // The token-index references that live OUTSIDE main_token/node_end_toks.
        // Everything not listed here (break/continue labels, import/export
        // specifiers, interface/alias `rhs` name idents, …) stores NODE indices
        // despite some ast.zig "…token" wording, and must NOT be remapped.
        const datas = self.nodes.items(.data);
        for (node_tags, 0..) |tag, ni| {
            switch (tag) {
                // data.lhs is a token index: jsx_text_node = token after the run;
                // jsx_identifier = end token of a hyphenated name (`aria-foo`), or .none.
                .jsx_text_node, .jsx_identifier => {
                    if (datas[ni].lhs != .none) datas[ni].lhs = @enumFromInt(map[@intFromEnum(datas[ni].lhs)]);
                },
                // {Enum,Interface,TypeAlias}Data.name is a token index at extra_data
                // offset 0 (it's each struct's first field). Read by ast.nodeName /
                // the AST-buffer consumer, so a stale index gives the wrong name.
                .ts_enum_decl, .ts_interface_decl, .ts_type_alias_decl => {
                    const ex = @intFromEnum(datas[ni].lhs); // extra index; name is field 0
                    self.extra_data.items[ex] = map[self.extra_data.items[ex]];
                },
                // ClassData is a flat run of u32 fields, so impls_start sits at its
                // field index and impls_end is the next field; each entry in between
                // is a TokenIndex (the main_token of an implemented type reference).
                .class_decl, .class_expr => {
                    const off = comptime @offsetOf(ast.ClassData, "impls_start") / @sizeOf(u32);
                    const cd_extra = @intFromEnum(datas[ni].lhs); // extra index of ClassData
                    var j = self.extra_data.items[cd_extra + off]; // impls_start
                    const impls_end = self.extra_data.items[cd_extra + off + 1]; // impls_end
                    while (j < impls_end) : (j += 1) {
                        self.extra_data.items[j] = map[self.extra_data.items[j]];
                    }
                },
                else => {},
            }
        }
    }

    /// Return the current length of the scratch buffer.
    pub fn scratchLen(self: *const Parser) usize {
        return self.scratch.items.len;
    }

    /// Push a node index into the scratch buffer.
    pub fn scratchPush(self: *Parser, node: anytype) callconv(hot_inline) !void {
        const val: u32 = switch (@TypeOf(node)) {
            NodeIndex => @intFromEnum(node),
            u32 => node,
            else => @compileError("scratchPush: expected NodeIndex or u32"),
        };
        if (self.scratch.items.len >= self.scratch.capacity) {
            @branchHint(.cold);
            try self.scratch.ensureTotalCapacity(self.gpa, self.scratch.capacity * 2 + 16);
        }
        self.scratch.appendAssumeCapacity(val);
    }

    /// Return a slice of the scratch buffer from `top` to the current end.
    /// @returns borrowed_from(self)
    pub fn scratchSlice(self: *const Parser, top: usize) []const u32 {
        return self.scratch.items[top..];
    }

    /// Shrink the scratch buffer back to `top`.
    pub fn scratchPop(self: *Parser, top: usize) void {
        self.scratch.shrinkRetainingCapacity(top);
    }

    /// Write a slice of u32 values to extra_data and return a SubRange.
    pub fn addSlice(self: *Parser, items: []const u32) !SubRange {
        return self.listToSubRange(items);
    }

    /// Get the AST node tag at a given raw u32 index.
    pub fn nodeTag(self: *const Parser, idx: u32) callconv(hot_inline) Node.Tag {
        return self.node_tags_ptr[idx];
    }

    /// Set the AST node tag at a given raw u32 index.
    pub fn setNodeTag(self: *Parser, idx: u32, tag: Node.Tag) callconv(hot_inline) void {
        self.node_tags_ptr[idx] = tag;
    }

    /// Get the AST node data at a given raw u32 index.
    pub fn nodeData(self: *const Parser, idx: u32) callconv(hot_inline) Node.Data {
        return self.node_data_ptr[idx];
    }

    /// Get a single u32 from extra_data at the given index.
    pub fn getExtraData(self: *const Parser, idx: u32) u32 {
        return self.extra_data.items[idx];
    }

    /// Parse a block statement (alias for parseBlockStatement).
    /// Used by expressions.zig for function/arrow/class bodies.
    pub fn parseBlock(self: *Parser) Error!NodeIndex {
        return self.parseBlockStatement();
    }

    // ────────────────────────────────────────────────────────────
    // TypeScript helpers
    // ────────────────────────────────────────────────────────────

    /// Parse an optional type annotation `: Type` in TS mode.
    /// Returns the type annotation node, or .none if no annotation present.
    pub fn parseOptionalTypeAnnotation(self: *Parser) Error!NodeIndex {
        if (!self.is_ts) return .none;
        // TS definite assignment assertion: `x!: Type` — only eat `!` if followed by `:`
        // Not valid on function parameters (TS1005), only on class fields and variable declarations.
        if (self.peek() == .bang and self.peekAt(1) == .colon and !self.isOnNewLine()) {
            if (self.in_fn_params) {
                try self.emitDiagnostic(self.currentSpan(), "A definite assignment assertion '!' is not allowed in this context", .{});
            }
            _ = self.advance();
        }
        if (self.peek() != .colon) return .none;
        const colon_tok = self.advance(); // eat ':'
        const type_node = try typescript.parseType(self);
        // JSDoc postfix `?` or `!` after type (e.g. `number?`, `string!`).
        // These are semantic errors in TS but should parse without failing.
        _ = self.eat(.question);
        _ = self.eat(.bang);
        return self.addNode(.{
            .tag = .ts_type_annotation,
            .main_token = colon_tok,
            .data = .{ .lhs = type_node, .rhs = .none },
        });
    }

    /// Parse optional type parameters <T, U> in TS mode.
    pub fn parseOptionalTypeParameters(self: *Parser) Error!ast.SubRange {
        if (!self.is_ts) return .{ .start = 0, .end = 0 };
        if (self.peek() != .less_than) return .{ .start = 0, .end = 0 };
        return typescript.parseTypeParameterList(self);
    }

    pub const parseFunctionTypeParameters = parseBindingTypeParameters;

    /// Parse optional type parameters and declare them in the current scope.
    pub fn parseBindingTypeParameters(self: *Parser) Error!ast.SubRange {
        const prev_eftp = self.emit_fn_type_params;
        self.emit_fn_type_params = true;
        defer self.emit_fn_type_params = prev_eftp;
        return self.parseOptionalTypeParameters();
    }

    /// Checkpoint: save current parser position for speculative parsing.
    pub fn checkpoint(self: *const Parser) u32 {
        return self.tokIdx();
    }

    /// Snapshot of the mutable parse state that speculative parsing must be
    /// able to undo: token cursor, token splits, and the high-water marks of
    /// the diagnostic, node, extra_data, and scope event buffers.
    pub const SpeculativeState = struct {
        tok_i: usize,
        diag_len: usize,
        nodes_len: usize,
        extra_len: usize,
        ev_mark: u32,
        split_mark: TokenSplitMark,
        division_len: usize,
    };

    pub fn saveSpeculative(self: *const Parser) SpeculativeState {
        return .{
            .tok_i = self.tok_i,
            .diag_len = self.diagnostics.items.len,
            .nodes_len = self.nodes.len,
            .extra_len = self.extra_data.items.len,
            .ev_mark = self.eventMark(),
            .split_mark = self.markTokenSplits(),
            .division_len = self.divisions.items.len,
        };
    }

    pub fn restoreSpeculative(self: *Parser, s: SpeculativeState) void {
        self.restoreTokenSplits(s.split_mark);
        self.divisions.shrinkRetainingCapacity(s.division_len);
        self.tok_i = s.tok_i;
        self.truncateDiagnostics(s.diag_len);
        self.truncateNodes(@intCast(s.nodes_len));
        self.extra_data.shrinkRetainingCapacity(s.extra_len);
        self.resetEventsTo(s.ev_mark);
    }

    /// Go back to `len` nodes, dropping the parent links of the discarded ones.
    /// A link is recorded right after the later of its two nodes was added, so
    /// the links to drop are the last ones.
    pub fn truncateNodes(self: *Parser, len: u32) void {
        self.nodes.len = len;
        const flagged = &self.comma_after_spread;
        while (flagged.items.len > 0 and flagged.items[flagged.items.len - 1] >= len) flagged.items.len -= 1;
        const links = &self.parent_fixups;
        while (links.items.len >= 2) {
            const child, const parent = links.items[links.items.len - 2 ..][0..2].*;
            if (@max(child, parent) < len) break;
            links.shrinkRetainingCapacity(links.items.len - 2);
        }
    }

    pub fn hasCommaAfterSpread(self: *const Parser, node: NodeIndex) bool {
        const order = struct {
            fn order(key: u32, item: u32) std.math.Order {
                return std.math.order(key, item);
            }
        }.order;
        return std.sort.binarySearch(u32, self.comma_after_spread.items, node.toInt(), order) != null;
    }

    /// Truncate the diagnostics list to `len`, freeing the message strings of the
    /// discarded entries. emitDiagnostic allocPrints messages with `gpa` and the
    /// tree's deinit frees them — but only those still in the list, so a plain
    /// `shrinkRetainingCapacity` after a speculative parse would leak the dropped
    /// messages. Use this when backtracking a speculation that may have diagnosed.
    pub fn truncateDiagnostics(self: *Parser, len: usize) void {
        var i = self.diagnostics.items.len;
        while (i > len) {
            i -= 1;
            self.gpa.free(self.diagnostics.items[i].message);
        }
        self.diagnostics.shrinkRetainingCapacity(len);
    }

    /// Restore parser position from a checkpoint.
    pub fn restore(self: *Parser, saved: u32) void {
        self.tok_i = saved;
    }

    /// Check if an identifier-like token can be treated as an identifier.
    /// Includes TS contextual keywords that can be used as identifiers.
    pub fn isIdentifierLike(self: *Parser) bool {
        const tag = self.peek();
        if (tag == .identifier) return true;
        if (tag.isKeyword()) return true;
        return false;
    }
};

// ────────────────────────────────────────────────────────────────
// Tests
// ────────────────────────────────────────────────────────────────

const testing = std.testing;

test "parse empty program" {
    const allocator = testing.allocator;
    var list = TokenList{};
    defer list.deinit(allocator);
    try list.append(allocator, .{ .tag = .eof, .start = 0 });
    var result = try Parser.parse(allocator, "", list.slice());
    defer result.deinit(allocator);

    try testing.expectEqual(Node.Tag.root, result.nodeTag(.root));
    try testing.expectEqual(@as(usize, 0), result.errors.len);
}

test "parse empty statement" {
    const allocator = testing.allocator;
    const source = ";";
    var list = TokenList{};
    defer list.deinit(allocator);
    try list.append(allocator, .{ .tag = .semicolon, .start = 0 });
    try list.append(allocator, .{ .tag = .eof, .start = 1 });

    var result = try Parser.parse(allocator, source, list.slice());
    defer result.deinit(allocator);

    try testing.expectEqual(Node.Tag.root, result.nodeTag(.root));
    try testing.expectEqual(@as(usize, 0), result.errors.len);
    // root + empty_stmt = 2 nodes
    try testing.expectEqual(@as(usize, 2), result.nodes.len);
    try testing.expectEqual(Node.Tag.empty_stmt, result.nodeTag(NodeIndex.fromInt(1)));
}

test "parse debugger statement" {
    const allocator = testing.allocator;
    const source = "debugger;";
    var list = TokenList{};
    defer list.deinit(allocator);
    try list.append(allocator, .{ .tag = .kw_debugger, .start = 0 });
    try list.append(allocator, .{ .tag = .semicolon, .start = 8 });
    try list.append(allocator, .{ .tag = .eof, .start = 9 });

    var result = try Parser.parse(allocator, source, list.slice());
    defer result.deinit(allocator);

    try testing.expectEqual(@as(usize, 0), result.errors.len);
    try testing.expectEqual(@as(usize, 2), result.nodes.len);
    try testing.expectEqual(Node.Tag.debugger_stmt, result.nodeTag(NodeIndex.fromInt(1)));
}

test "parse variable declaration" {
    const allocator = testing.allocator;
    const source = "let x;";
    var list = TokenList{};
    defer list.deinit(allocator);
    try list.append(allocator, .{ .tag = .kw_let, .start = 0 });
    try list.append(allocator, .{ .tag = .identifier, .start = 4 });
    try list.append(allocator, .{ .tag = .semicolon, .start = 5 });
    try list.append(allocator, .{ .tag = .eof, .start = 6 });

    var result = try Parser.parse(allocator, source, list.slice());
    defer result.deinit(allocator);

    try testing.expectEqual(@as(usize, 0), result.errors.len);
    // root + identifier + declarator + let_decl = 4 nodes
    try testing.expectEqual(@as(usize, 4), result.nodes.len);
    try testing.expectEqual(Node.Tag.identifier, result.nodeTag(NodeIndex.fromInt(1)));
    try testing.expectEqual(Node.Tag.declarator, result.nodeTag(NodeIndex.fromInt(2)));
    try testing.expectEqual(Node.Tag.let_decl, result.nodeTag(NodeIndex.fromInt(3)));
}

test "parse if statement" {
    const allocator = testing.allocator;
    const source = "if (x) ;";
    var list = TokenList{};
    defer list.deinit(allocator);
    try list.append(allocator, .{ .tag = .kw_if, .start = 0 });
    try list.append(allocator, .{ .tag = .l_paren, .start = 3 });
    try list.append(allocator, .{ .tag = .identifier, .start = 4 });
    try list.append(allocator, .{ .tag = .r_paren, .start = 5 });
    try list.append(allocator, .{ .tag = .semicolon, .start = 7 });
    try list.append(allocator, .{ .tag = .eof, .start = 8 });

    var result = try Parser.parse(allocator, source, list.slice());
    defer result.deinit(allocator);

    try testing.expectEqual(@as(usize, 0), result.errors.len);
    // root + identifier(cond) + empty_stmt(consequent) + if_stmt = 4 nodes
    try testing.expectEqual(@as(usize, 4), result.nodes.len);
    try testing.expectEqual(Node.Tag.if_stmt, result.nodeTag(NodeIndex.fromInt(3)));
}

test "parse return statement with ASI" {
    const allocator = testing.allocator;
    // "return\n42" — ASI should insert semicolon after return
    const source = "return\n42";
    var list = TokenList{};
    defer list.deinit(allocator);
    try list.append(allocator, .{ .tag = .kw_return, .start = 0 });
    try list.append(allocator, .{ .tag = .number_literal, .start = 7, .has_newline_before = true });
    try list.append(allocator, .{ .tag = .eof, .start = 9 });

    var result = try Parser.parse(allocator, source, list.slice());
    defer result.deinit(allocator);

    // return with no value due to ASI, then 42 as expression statement.
    // We get a diagnostic about return outside function.
    // root + return_stmt + number_literal + expression_stmt = 4 nodes
    try testing.expectEqual(@as(usize, 4), result.nodes.len);
    try testing.expectEqual(Node.Tag.return_stmt, result.nodeTag(NodeIndex.fromInt(1)));
    // return_stmt lhs should be .none (no value due to ASI)
    try testing.expectEqual(NodeIndex.none, result.nodeData(NodeIndex.fromInt(1)).lhs);
}

test "parse block statement" {
    const allocator = testing.allocator;
    const source = "{ ; }";
    var list = TokenList{};
    defer list.deinit(allocator);
    try list.append(allocator, .{ .tag = .l_brace, .start = 0 });
    try list.append(allocator, .{ .tag = .semicolon, .start = 2 });
    try list.append(allocator, .{ .tag = .r_brace, .start = 4 });
    try list.append(allocator, .{ .tag = .eof, .start = 5 });

    var result = try Parser.parse(allocator, source, list.slice());
    defer result.deinit(allocator);

    try testing.expectEqual(@as(usize, 0), result.errors.len);
    // root + empty_stmt + block_stmt = 3 nodes
    try testing.expectEqual(@as(usize, 3), result.nodes.len);
    try testing.expectEqual(Node.Tag.block_stmt, result.nodeTag(NodeIndex.fromInt(2)));
}

test "parse while statement" {
    const allocator = testing.allocator;
    const source = "while (x) ;";
    var list = TokenList{};
    defer list.deinit(allocator);
    try list.append(allocator, .{ .tag = .kw_while, .start = 0 });
    try list.append(allocator, .{ .tag = .l_paren, .start = 6 });
    try list.append(allocator, .{ .tag = .identifier, .start = 7 });
    try list.append(allocator, .{ .tag = .r_paren, .start = 8 });
    try list.append(allocator, .{ .tag = .semicolon, .start = 10 });
    try list.append(allocator, .{ .tag = .eof, .start = 11 });

    var result = try Parser.parse(allocator, source, list.slice());
    defer result.deinit(allocator);

    try testing.expectEqual(@as(usize, 0), result.errors.len);
    // root + identifier + empty_stmt + while_stmt = 4 nodes
    try testing.expectEqual(@as(usize, 4), result.nodes.len);
    try testing.expectEqual(Node.Tag.while_stmt, result.nodeTag(NodeIndex.fromInt(3)));
}

test "parse labeled statement" {
    const allocator = testing.allocator;
    const source = "loop: ;";
    var list = TokenList{};
    defer list.deinit(allocator);
    try list.append(allocator, .{ .tag = .identifier, .start = 0 });
    try list.append(allocator, .{ .tag = .colon, .start = 4 });
    try list.append(allocator, .{ .tag = .semicolon, .start = 6 });
    try list.append(allocator, .{ .tag = .eof, .start = 7 });

    var result = try Parser.parse(allocator, source, list.slice());
    defer result.deinit(allocator);

    try testing.expectEqual(@as(usize, 0), result.errors.len);
    // root + property_ident (label) + empty_stmt + labeled_stmt = 4 nodes
    try testing.expectEqual(@as(usize, 4), result.nodes.len);
    try testing.expectEqual(Node.Tag.labeled_stmt, result.nodeTag(NodeIndex.fromInt(3)));
}

test "parse expression statement" {
    const allocator = testing.allocator;
    const source = "42;";
    var list = TokenList{};
    defer list.deinit(allocator);
    try list.append(allocator, .{ .tag = .number_literal, .start = 0 });
    try list.append(allocator, .{ .tag = .semicolon, .start = 2 });
    try list.append(allocator, .{ .tag = .eof, .start = 3 });

    var result = try Parser.parse(allocator, source, list.slice());
    defer result.deinit(allocator);

    try testing.expectEqual(@as(usize, 0), result.errors.len);
    // root + number_literal + expression_stmt = 3 nodes
    try testing.expectEqual(@as(usize, 3), result.nodes.len);
    try testing.expectEqual(Node.Tag.expression_stmt, result.nodeTag(NodeIndex.fromInt(2)));
    try testing.expectEqual(Node.Tag.number_literal, result.nodeTag(NodeIndex.fromInt(1)));
}
