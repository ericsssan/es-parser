//! Bit-packed types, for Zig 0.18 and later.
//!
//! Zig 0.18 spells this layout `bitpack struct` and 0.17 spells it
//! `packed struct`; neither parses the other's keyword. build.zig imports the
//! matching file as the `layout` module. Keep bit_layout/packed.zig and
//! bit_layout/bitpack.zig identical apart from that keyword.

pub const ScopeFlags = bitpack struct(u16) {
    strict_mode: bool = false,
    is_var_scope: bool = false,
    has_use_strict: bool = false,
    is_async: bool = false,
    is_generator: bool = false,
    has_arguments: bool = false,
    has_this_binding: bool = false,
    /// Body of a TypeScript `namespace`/`module` declaration. Set automatically
    /// for `ScopeKind.ts_namespace` scopes (see addScope). Used by no-shadow to
    /// suppress reports when the outer symbol is declared inside a
    /// namespace/module body (declare namespace).
    is_namespace_body: bool = false,
    _padding: u8 = 0,
};

pub const SymbolFlags = bitpack struct(u16) {
    is_var: bool = false,
    is_let: bool = false,
    is_const: bool = false,
    is_function: bool = false,
    is_class: bool = false,
    is_parameter: bool = false,
    is_catch_param: bool = false,
    is_import: bool = false,
    is_export: bool = false,
    is_hoisted: bool = false,
    is_written: bool = false,
    is_read: bool = false,
    is_type_of: bool = false,
    is_implicit_global: bool = false,
    is_member_written: bool = false, // a member of this symbol was written (e.g. ns.prop = 0)
    /// True for named function-expression and named class-expression name bindings.
    /// These names live inside the expression's own scope (self-reference only) and
    /// must not be treated as shadows of an outer variable with the same name.
    is_expr_name: bool = false,

    pub const EMPTY: SymbolFlags = .{};
};

/// `Kind` is scope_events.EventKind.
pub fn Event(comptime Kind: type) type {
    return bitpack struct(u64) {
        kind: Kind,
        aux: u8,
        _pad: u16 = 0,
        node: u32,
    };
}
