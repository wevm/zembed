//! The machine's instruction set. Every instruction is one fixed-width word of `inst_size`
//! bytes: the opcode byte, three spare bytes, and a little-endian `u32` operand at offset 4,
//! zero when `hasArg` fails. The loop decodes a word with one aligned load. Jump operands are
//! absolute byte offsets into the code's bytecode, so each is a multiple of `inst_size`.
//!
//! `co_code` exposes these words, not CPython's bytecode, and code objects have no
//! `co_exceptiontable` or `_varname_from_oparg`, so `dis` cannot read them. `test_dis` and
//! `test_peepholer` assert CPython's compiler output (specialized and borrowed loads,
//! superinstructions, inline caches, its exception table), which this compiler never emits.
//! A view translated into CPython's opcodes would describe code that does not run, so both
//! suites stay a reported gap.
const std = @import("std");
const assert = std.debug.assert;

pub const Op = enum(u8) {
    nop,
    pop_top,
    /// Push a copy of the item `arg` places down, 1 being the top.
    copy,
    /// Swap the top with the item `arg` places down.
    swap,
    load_const,
    /// The local and cell variable instructions name the variable by its index in the frame's
    /// values, which `bindSlots` sets when the code object is built.
    load_fast,
    store_fast,
    delete_fast,
    load_deref,
    store_deref,
    delete_deref,
    /// Push local `arg` and leave it unbound, which an inlined comprehension does to save a
    /// variable it binds. The value may be unbound.
    load_fast_and_clear,
    /// Push the cell in slot `arg` and store a new empty cell there, which an inlined
    /// comprehension does to give its cell variable a fresh cell.
    swap_cell,
    /// Pop the top into cell slot `arg`, which restores what `swap_cell` saved.
    store_cell,
    /// Push the cell itself, for a closure.
    load_closure,
    load_global,
    store_global,
    delete_global,
    load_name,
    store_name,
    delete_name,
    /// A class body's read of a free variable: the namespace first, then the cell.
    load_classderef,
    /// An annotation scope's read of a name: the class namespace in the `__classdict__` cell
    /// (`arg >> 16`), then the globals and builtins (name `arg & 0xFFFF`).
    load_from_classdict,
    /// An annotation scope's read of a free variable: the class namespace in the
    /// `__classdict__` cell (`arg >> 16`), then the variable's own cell (`arg & 0xFFFF`).
    load_from_classdict_or_deref,
    /// Store the class body's namespace in its `__classdict__` cell `arg`.
    store_classdict,
    load_attr,
    store_attr,
    delete_attr,
    /// Push the method and its receiver, or the attribute and `empty`, for `call_method`.
    load_method,
    binary_op,
    inplace_op,
    unary_op,
    compare_op,
    is_op,
    contains_op,
    binary_subscr,
    store_subscr,
    delete_subscr,
    build_slice,
    build_tuple,
    build_list,
    build_set,
    build_map,
    build_string,
    /// Append the top to the list `arg` places below it.
    list_append,
    set_add,
    map_add,
    list_extend,
    set_update,
    dict_update,
    /// Merge a mapping into call keywords, refusing a repeated name.
    dict_merge,
    list_to_tuple,
    /// Format the top: `arg` bit 0 says a spec is above the value, bits 1 to 2 the conversion.
    format_value,
    unpack_sequence,
    /// Unpack with a star: `arg` holds the count before it and, shifted by 8, after it.
    unpack_ex,
    jump,
    pop_jump_if_false,
    pop_jump_if_true,
    /// Pop and jump when the top is None, as `match` compiles a failed capture.
    pop_jump_if_none,
    pop_jump_if_not_none,
    get_iter,
    for_iter,
    /// Call with `arg` positional arguments above the callable.
    call,
    /// Call with `arg` arguments, the last ones named by the tuple on top.
    call_kw,
    /// Call with an argument tuple and, when `arg` is 1, a keyword dict above it.
    call_ex,
    /// Call a method pushed by `load_method` with `arg` arguments.
    call_method,
    /// `arg` bit 0: defaults tuple, 1: keyword defaults dict, 2: annotations, 3: closure.
    make_function,
    load_build_class,
    return_value,
    yield_value,
    /// Wrap the top value as the result of a `yield` in an async generator.
    async_gen_wrap,
    get_yield_from_iter,
    get_awaitable,
    get_aiter,
    get_anext,
    /// Send the top into the iterator below it, or jump to `arg` with its return value.
    send,
    /// Raise with `arg` operands: 0 reraises, 1 raises the top, 2 raises with a cause.
    raise,
    reraise,
    /// Enter a handler: save the handled exception under the new one.
    push_exc_info,
    pop_except,
    check_exc_match,
    /// `except*`: with `arg` 0, split the rest under the clause's type into a (match, rest)
    /// pair, and with `arg` 1, join the caught exception and the list on top into the one to
    /// raise again, or None.
    check_eg_match,
    /// Push the exception's type, value and traceback from `arg` places down.
    exc_args,
    before_with,
    before_async_with,
    setup_finally,
    pop_block,
    import_name,
    import_from,
    import_star,
    load_assertion_error,
    /// Push the length of the top, for `match`.
    get_len,
    match_mapping,
    match_sequence,
    /// Push the values of the keys tuple on top, or None, from the subject below it.
    match_keys,
    /// Match a class pattern with `arg` positional patterns and the keyword names on top.
    match_class,
    /// Raise StopIteration as a RuntimeError, as a generator's body ends with.
    generator_check,
    /// Pop the top and push the function's return of a value: `return_value` after cleanup.
    return_const,
    /// Store the top in the annotations dict under the name `arg`.
    /// Call `__init_subclass__` and `__set_name__` hooks after a class is built.
    setup_class,
    /// A `with` block's normal exit: call `__exit__(None, None, None)` and drop the result.
    with_exit,
    /// Delete the subscript in place for `del a[i]` with an augmented target.
    print_expr,

    pub fn hasArg(op: Op) bool {
        return arg_table[@backingInt(op)];
    }

    const arg_table: [256]bool = blk: {
        var table: [256]bool = @splat(false);
        for (std.enums.values(Op)) |op| table[@backingInt(op)] = op.argOf();
        break :blk table;
    };

    fn argOf(op: Op) bool {
        return switch (op) {
            .nop, .pop_top, .binary_subscr, .store_subscr, .delete_subscr, .list_to_tuple, .get_iter, .load_build_class, .return_value, .yield_value, .async_gen_wrap, .get_yield_from_iter, .get_awaitable, .get_aiter, .get_anext, .reraise, .push_exc_info, .pop_except, .check_exc_match, .before_with, .before_async_with, .pop_block, .import_star, .load_assertion_error, .get_len, .match_mapping, .match_sequence, .match_keys, .generator_check, .setup_class, .with_exit, .print_expr, .dict_merge => false,
            else => true,
        };
    }

    pub fn size(op: Op) u32 {
        _ = op;
        return inst_size;
    }

    pub fn isJump(op: Op) bool {
        return switch (op) {
            .jump, .pop_jump_if_false, .pop_jump_if_true, .pop_jump_if_none, .pop_jump_if_not_none, .for_iter, .send, .setup_finally => true,
            else => false,
        };
    }
};

/// `import_name` operand flags above the name index: the statement is a `lazy` import.
pub const import_lazy: u32 = 1 << 24;
/// The import is at module level outside a `try`, so the lazy imports mode may apply.
pub const import_eligible: u32 = 1 << 25;
/// The bits of an `import_name` operand that index its name.
pub const import_name_mask: u32 = (1 << 24) - 1;

/// A code object's frame layout, computed once when the code is built. Offsets index a
/// frame's values.
pub const Layout = extern struct {
    locals_base: u32,
    cells_base: u32,
    stack_base: u32,
    frame_size: u32,
    argcount: u32,
    kwonly: u32,
    flags: u32,
    ncells: u32,
};

/// The binary operators, in the order `operator` names their dunders.
pub const BinOp = enum(u8) { add, sub, mul, matmul, truediv, floordiv, mod, pow, lshift, rshift, @"or", xor, @"and" };

pub const UnaryOp = enum(u8) { neg, pos, invert, not };

pub const CmpOp = enum(u8) { lt, le, eq, ne, gt, ge };

/// The flags of a code object.
pub const flags = struct {
    pub const optimized: u32 = 1;
    pub const newlocals: u32 = 2;
    pub const varargs: u32 = 4;
    pub const varkeywords: u32 = 8;
    pub const nested: u32 = 16;
    pub const generator: u32 = 32;
    pub const coroutine: u32 = 128;
    pub const async_generator: u32 = 512;
    /// The first constant is the docstring, as CPython's `CO_HAS_DOCSTRING`.
    pub const has_docstring: u32 = 0x4000000;
    /// A class body, which returns its `__class__` cell.
    pub const class_body: u32 = 1 << 16;
    /// A module or exec body, whose names live in a dict.
    pub const module: u32 = 1 << 17;
};

/// Rewrites the operand of each local and cell variable instruction from the variable's
/// index to its index in the frame's values, past `locals_base` or `cells_base`, as a code
/// object is built. The loop then reads the slot with one index and no base. Returns the
/// instructions bound.
pub fn bindSlots(bytes: []u8, locals_base: u32, cells_base: u32) u32 {
    assert(bytes.len % inst_size == 0);
    assert(locals_base <= cells_base);
    var bound: u32 = 0;
    var pc: u32 = 0;
    while (pc < bytes.len) : (pc += inst_size) {
        const op: Op = @fromBackingInt(bytes[pc]);
        const base = switch (op) {
            .load_fast, .store_fast, .delete_fast, .load_fast_and_clear => locals_base,
            .load_deref, .store_deref, .delete_deref, .load_closure => cells_base,
            .swap_cell, .store_cell => cells_base,
            else => continue,
        };
        const at = bytes[pc + arg_offset ..][0..4];
        std.mem.writeInt(u32, at, std.mem.readInt(u32, at, .little) + base, .little);
        bound += 1;
    }
    assert(pc == bytes.len);
    return bound;
}

/// The bytes of one instruction word.
pub const inst_size: u32 = 8;

/// The byte offset of an instruction's operand within its word.
pub const arg_offset: u32 = 4;

pub fn readArg(bytes: []const u8, pc: u32) u32 {
    assert(pc % inst_size == 0);
    assert(pc + inst_size <= bytes.len);
    return std.mem.readInt(u32, bytes[pc + arg_offset ..][0..4], .little);
}
