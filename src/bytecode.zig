//! The engine's bytecode: one byte of opcode, then little-endian operands of fixed width. Each
//! opcode's operand bytes and stack effect live in one table here, which the compiler, the
//! interpreter, and the verifier share.
//!
//! The `ref_*` opcodes name a declaration, not a slot. The compiler emits them while it parses
//! and rewrites each one in place once the function ends and it knows which declarations
//! closures capture (`src/compiler.zig`). No `ref_*` opcode survives compilation.

const std = @import("std");
const assert = std.debug.assert;

/// The operand layout of an opcode.
pub const Format = enum(u8) {
    none,
    u8,
    u16,
    i32,
    /// A u16 then a u8, such as a call's method name and its argument count.
    u16_u8,
};

pub fn width(layout: Format) u32 {
    return switch (layout) {
        .none => 0,
        .u8 => 1,
        .u16 => 2,
        .i32 => 4,
        .u16_u8 => 3,
    };
}

/// Stack effect: `pop` values taken, `push` values left. `dynamic` means the operand counts the
/// popped values: `n` plus `pop`.
pub const Effect = struct { pop: u8, push: u8, dynamic: bool = false };

pub const Op = enum(u8) {
    nop,
    push_undefined,
    /// An elision of an array literal, which `make_array` and `array_append` keep as a hole.
    push_hole,
    push_null,
    push_true,
    push_false,
    push_i8,
    push_const,
    pop,
    dup,
    dup2,
    swap,
    /// `a b c` to `c a b`: the value under a member reference for postfix updates.
    rot3,
    /// `a b c d` to `d a b c`.
    rot4,
    get_loc,
    set_loc,
    get_box,
    set_box,
    init_box,
    get_cap,
    set_cap,
    new_box,
    copy_box,
    box_slot,
    hole_slot,
    ref_get,
    ref_set,
    ref_init,
    ref_entry,
    ref_copy,
    ref_param,
    ref_this,
    /// A placeholder that does nothing, the width of a slot operation.
    skip2,
    init_this,
    jump_not_undefined,
    object_rest,
    get_global,
    set_global,
    typeof_global,
    get_field,
    set_field,
    get_elem,
    set_elem,
    get_method,
    get_method_elem,
    delete_field,
    delete_elem,
    call,
    call_method,
    call_spread,
    new,
    new_spread,
    ret,
    jump,
    jump_false,
    jump_true,
    jump_false_keep,
    jump_true_keep,
    jump_nullish_keep,
    jump_not_nullish_keep,
    /// Optional chaining: when the top is null or undefined, replace it with undefined and jump.
    jump_nullish_undefined,
    neg,
    plus,
    not,
    bnot,
    typeof,
    inc,
    dec,
    to_numeric,
    to_string,
    add,
    sub,
    mul,
    div,
    mod,
    pow,
    eq,
    ne,
    seq,
    sne,
    lt,
    gt,
    le,
    ge,
    band,
    bor,
    bxor,
    shl,
    sar,
    shr,
    in,
    instanceof,
    make_array,
    array_append,
    array_spread,
    make_object,
    define_field,
    define_elem,
    define_method,
    copy_props,
    /// `[cooked, raw]` to a tagged template's frozen strings array, with `raw` on it.
    make_template,
    /// Pushes its target's address as a number, where a `finally_end` resumes a jump that
    /// left a finally block's try.
    push_resume,
    /// One step of a `for await` loop, named by its `u8` operand (`compiler.async_open` and
    /// the rest): each replaces the value on top of the stack.
    async_iter,
    /// `[obj, v]` to `[obj]`, with `v` as the prototype when it is an object or null.
    set_proto,
    make_closure,
    make_regexp,
    throw,
    throw_const_assign,
    try_begin,
    try_finally,
    try_end,
    /// The value a finally block rethrows or the completion it resumes, kept on the stack.
    finally_end,
    get_iter,
    iter_next,
    iter_close,
    for_in,
    await,
    rest_args,
    get_args,
    this_check,
    debugger,
    /// `[heritage?] -> [ctor, proto]`: a class from constructor code constant `u16`. Flag 1 in
    /// the `u8` means the parent and its prototype are on the stack.
    make_class,
    /// `[obj, fn] -> [obj]`: defines member `u16` of a class or object literal. The `u8` is the
    /// kind (0 method, 1 getter, 2 setter) plus 4 when the member is enumerable.
    define_member,
    /// `[obj, key, fn] -> [obj]`: `define_member` with a computed key.
    define_member_elem,
    /// `[ctor, proto]`: makes the field initializer from code constant `u16`.
    set_fields,
    /// `[args] -> [obj]`: `super(args)` with `u8` arguments.
    super_call,
    /// `[list] -> [obj]`: `super(...list)`.
    super_call_spread,
    /// `[obj] -> [obj]`: binds `this` after `super(...)` and runs the field initializer.
    super_done,
    /// `[key, base, this] -> [value]`: read through the saved base with a lexical receiver.
    get_super,
    /// `[key, base, value, this] -> [value]`: write through the saved base.
    set_super,
    /// `[key, base] -> abrupt`: deletion of a super property always throws.
    delete_super,
    /// Push the home object's current prototype.
    super_base,
    /// `[parent] -> [parent, prototype]`: validate the constructor before the property read.
    heritage,
    /// `[receiver, key, value] -> [receiver]`: CreateDataPropertyOrThrow for a field.
    define_public,
    /// Name an anonymous function from the key below it, leaving both on the stack.
    name_property,
    /// `[obj, key] -> [value]`: `obj.#name`, where `key` is the private name's symbol.
    get_private,
    /// `[obj, v, key] -> [v]`.
    set_private,
    /// `[obj, v, key] -> [obj]`.
    define_private,
    /// `[obj, key] -> [bool]`: `#name in obj`.
    has_private,
    /// `[source, position] -> [source, position, value]`: the next value of an array pattern,
    /// or undefined once the source is done.
    iter_value,
    /// `[source, position] -> [source, position, array]`: the rest of an array pattern.
    iter_rest,
    /// `[v] -> [v]`: throws for null or undefined, as an object pattern does first.
    to_object,
    /// Saves a generator's frame once its parameters ran, and returns the generator.
    gen_start,
    /// `[v] -> [sent]`: yields `v` and resumes with the value `next` sends.
    yield,
    /// `[v] -> [record, slot]`: `get_iter` through the iteration protocol for any iterable, as
    /// `yield*` needs the iterator's own methods.
    get_iter_all,
    /// `[record, slot] -> [value]`: one step of `yield*`, which runs again until the inner
    /// iterator is done and leaves the value it finished with.
    delegate,
    /// `[] -> [list]`: the resources of a block's `using` declarations.
    /// `[obj, fn, key] -> [obj]`: defines a private method or accessor of kind `u8` (0 method,
    /// 1 getter, 2 setter), which an assignment cannot replace.
    define_private_accessor,
    using_new,
    /// `[list, v] -> [v]`: adds `v` and its dispose method to the list, the async one when the
    /// `u8` is 1 (`builtins.js` `usingAdd`).
    using_add,
    /// `[list, value, kind] -> [undefined or promise]`: disposes of the list's resources last
    /// first, given a finally block's completion (`builtins.js` `usingDispose`).
    using_dispose,
    /// `[] -> [key]`: a new private name, a symbol described by string `u16`, which a class
    /// makes once per evaluation (ECMA-262 15.7.14, ClassDefinitionEvaluation step 7).
    new_private,
    /// `[ctor, proto, fn] -> [ctor, proto, fn]`: makes `proto`, or `ctor` with `u8` 1, the
    /// home object of method `fn`, which `super.name` starts from.
    set_home,
    /// Copies the frame's `new.target` into slot `u16`, as `init_this` copies `this`.
    init_new_target,
    /// Creates global `var` binding `u16`, a name constant, as `undefined` when the global
    /// object has no such property (ECMA-262 9.1.1.4.17, CreateGlobalVarBinding).
    declare_global,
    /// `[v] -> []`: binds global function `u16`, a name constant, to `v`
    /// (ECMA-262 9.1.1.4.18, CreateGlobalFunctionBinding).
    define_global,
    /// `[v] -> [key]`: ToPropertyKey, a string or a symbol, for a computed class field's name.
    to_property_key,
    /// `[args] -> [r]`: calls the decorator step `u8` in `builtins.js` with the array `args`:
    /// 0 starts a class's decoration, 1 applies a list, 2 runs a field's initializers, and 3
    /// runs extra initializers.
    decorate,
    /// Copies capture `u16` of a linked module's closure, a box the linker made, into slot
    /// `u16`, so the module's top-level bindings live in its environment.
    env_box,
    /// `[specifier, options, referrer] -> [promise]`: `import()`, which `modules.js` serves.
    import_call,
    /// Two frame indices and an arithmetic opcode. The result occupies the next temporary.
    /// A following set_loc names its destination when a conversion must return through JS.
    reg_math,
    /// A register pair with separate source positions. Keep the second read and operator
    /// as continuations for uninitialized bindings and calls into JavaScript.
    reg_pair,
    /// A literal's next distinct data key, with space in the inline table.
    init_field,
    /// Capture `next` before an assignment target can suspend or throw.
    iter_open,
    /// Duplicate a computed reference after converting an object key once.
    dup_ref,
    /// Validate every declaration before a script creates any bindings.
    check_var,
    check_function,
    check_lexical,
    declare_let,
    declare_const,
    init_lexical,
    /// Remember resolution across a right-hand side that may create a global.
    has_global,
    resolved_write,
    strict_eval,
    delete_global,
    import_source,
    import_defer,
    with_object,
    with_has,
    eval_environment,
    mapped_args,
    with_set,
    throw_call_target,
    with_get,
    push_unit,
    super_constructor,
    strict_set,
};

/// Calls and jumps cost one unit of fuel, even when a conditional jump falls through.
/// `polls`, `format`, and `size` of every op, built at compile time so dispatch reads a table.
const Info = struct { polls: bool, format: Format, size: u8 };
const infos = blk: {
    const n = @typeInfo(Op).@"enum".field_names.len;
    var table: [n]Info = undefined;
    for (&table, 0..) |*t, i| {
        const op: Op = @fromBackingInt(i);
        t.* = .{ .polls = pollsOf(op), .format = formatOf(op), .size = 1 + width(formatOf(op)) };
    }
    break :blk table;
};

pub inline fn polls(op: Op) bool {
    return infos[@backingInt(op)].polls;
}

pub inline fn format(op: Op) Format {
    return infos[@backingInt(op)].format;
}

fn pollsOf(op: Op) bool {
    return switch (op) {
        .call, .call_method, .call_spread, .new, .new_spread => true,
        .super_call, .super_call_spread => true,
        .jump, .jump_false, .jump_true, .jump_false_keep, .jump_true_keep => true,
        .jump_nullish_keep, .jump_not_nullish_keep, .jump_nullish_undefined => true,
        .jump_not_undefined => true,
        else => false,
    };
}

fn formatOf(op: Op) Format {
    return switch (op) {
        .push_i8 => .u8,
        .push_unit => .u16,
        .push_const, .get_loc, .reg_pair, .set_loc, .get_box, .set_box, .init_box, .get_cap => .u16,
        .set_cap, .new_box, .copy_box, .box_slot, .hole_slot, .env_box => .u16,
        .ref_get, .ref_set, .ref_init, .ref_entry, .ref_copy, .ref_param => .u16,
        .ref_this, .init_this, .init_new_target, .object_rest, .skip2 => .u16,
        .get_global, .set_global, .typeof_global, .delete_global, .get_field, .set_field => .u16,
        .get_method,
        .delete_field,
        .define_field,
        .init_field,
        .define_method,
        .make_closure,
        .strict_eval,
        => .u16,
        .make_regexp, .throw_const_assign, .rest_args, .declare_global, .define_global => .u16,
        .check_var, .check_function, .check_lexical, .declare_let, .declare_const, .init_lexical, .has_global => .u16,
        .call, .call_method, .new, .super_call, .define_member_elem, .async_iter => .u8,
        .using_add, .using_dispose, .decorate => .u8,
        .make_class, .define_member, .reg_math => .u16_u8,
        .define_private_accessor, .set_home, .make_object => .u8,
        .set_fields, .new_private => .u16,
        .make_array => .u16,
        .jump, .jump_false, .jump_true, .jump_false_keep, .jump_true_keep => .i32,
        .jump_nullish_keep, .jump_not_nullish_keep, .jump_nullish_undefined => .i32,
        .try_begin, .try_finally, .iter_next, .jump_not_undefined, .push_resume => .i32,
        else => .none,
    };
}

pub fn effect(op: Op) Effect {
    return switch (op) {
        .nop, .ref_entry, .ref_copy, .ref_param, .new_box, .copy_box, .box_slot, .env_box => .{
            .pop = 0,
            .push = 0,
        },
        .hole_slot, .jump, .try_end, .debugger, .this_check => .{ .pop = 0, .push = 0 },
        .ref_this, .init_this, .init_new_target, .skip2 => .{ .pop = 0, .push = 0 },
        .declare_global, .check_var, .check_function, .check_lexical, .declare_let, .declare_const => .{ .pop = 0, .push = 0 },
        .has_global => .{ .pop = 0, .push = 1 },
        .resolved_write => .{ .pop = 2, .push = 2 },
        .push_undefined,
        .push_hole,
        .push_null,
        .push_true,
        .push_false,
        .push_i8,
        .push_const,
        .push_unit,
        => .{
            .pop = 0,
            .push = 1,
        },
        .get_loc, .reg_pair, .get_box, .get_cap, .ref_get, .get_global, .typeof_global, .delete_global => .{
            .pop = 0,
            .push = 1,
        },
        .make_object, .make_closure, .make_regexp, .get_args, .mapped_args, .rest_args => .{
            .pop = 0,
            .push = 1,
        },
        .push_resume, .reg_math => .{ .pop = 0, .push = 1 },
        .pop, .set_loc, .set_box, .init_box, .set_cap, .ref_set, .ref_init => .{
            .pop = 1,
            .push = 0,
        },
        .set_global, .jump_false, .jump_true, .throw, .ret => .{ .pop = 1, .push = 0 },
        .define_global, .init_lexical => .{ .pop = 1, .push = 0 },
        .eval_environment => .{ .pop = 0, .push = 1 },
        .dup => .{ .pop = 1, .push = 2 },
        .dup2, .dup_ref => .{ .pop = 2, .push = 4 },
        .swap => .{ .pop = 2, .push = 2 },
        .rot3 => .{ .pop = 3, .push = 3 },
        .rot4 => .{ .pop = 4, .push = 4 },
        .jump_not_undefined => .{ .pop = 1, .push = 1 },
        .object_rest => .{ .pop = 1, .push = 1, .dynamic = true },
        .jump_false_keep, .jump_true_keep, .jump_nullish_keep => .{ .pop = 1, .push = 1 },
        .jump_not_nullish_keep, .jump_nullish_undefined => .{ .pop = 1, .push = 1 },
        .get_field, .delete_field, .neg, .plus, .not, .bnot, .typeof, .strict_eval => .{ .pop = 1, .push = 1 },
        .inc, .dec, .to_numeric, .to_string, .await, .throw_const_assign, .throw_call_target => .{
            .pop = 1,
            .push = 1,
        },
        .async_iter, .decorate => .{ .pop = 1, .push = 1 },
        .get_method => .{ .pop = 1, .push = 2 },
        .get_method_elem => .{ .pop = 2, .push = 2 },
        .set_field => .{ .pop = 2, .push = 1 },
        .with_set, .strict_set => .{ .pop = 3, .push = 1 },
        .with_get => .{ .pop = 2, .push = 1 },
        .get_elem, .delete_elem, .in, .instanceof, .with_has => .{ .pop = 2, .push = 1 },
        .add, .sub, .mul, .div, .mod, .pow, .eq, .ne, .seq, .sne => .{ .pop = 2, .push = 1 },
        .lt, .gt, .le, .ge, .band, .bor, .bxor, .shl, .sar, .shr => .{ .pop = 2, .push = 1 },
        .array_append, .array_spread, .define_field, .init_field, .define_method, .copy_props => .{
            .pop = 2,
            .push = 1,
        },
        .make_template, .set_proto => .{ .pop = 2, .push = 1 },
        .set_elem, .define_elem, .import_call, .import_source, .import_defer => .{ .pop = 3, .push = 1 },
        .call => .{ .pop = 1, .push = 1, .dynamic = true },
        .call_method => .{ .pop = 2, .push = 1, .dynamic = true },
        .new => .{ .pop = 1, .push = 1, .dynamic = true },
        .call_spread => .{ .pop = 3, .push = 1 },
        .new_spread => .{ .pop = 2, .push = 1 },
        .make_array => .{ .pop = 0, .push = 1, .dynamic = true },
        .try_begin, .try_finally => .{ .pop = 0, .push = 0 },
        .finally_end => .{ .pop = 2, .push = 0 },
        .get_iter => .{ .pop = 1, .push = 2 },
        .iter_open => .{ .pop = 2, .push = 2 },
        .iter_next => .{ .pop = 0, .push = 1 },
        .iter_close => .{ .pop = 2, .push = 0 },
        .for_in => .{ .pop = 1, .push = 1 },
        .make_class => .{ .pop = 0, .push = 2 },
        .define_member => .{ .pop = 2, .push = 1 },
        .set_private => .{ .pop = 3, .push = 1 },
        .define_member_elem => .{ .pop = 3, .push = 1 },
        .set_fields => .{ .pop = 0, .push = 0 },
        .super_call => .{ .pop = 0, .push = 1, .dynamic = true },
        .super_call_spread, .super_done => .{ .pop = 1, .push = 1 },
        .get_private, .has_private => .{ .pop = 2, .push = 1 },
        .get_super, .define_public => .{ .pop = 3, .push = 1 },
        .set_super => .{ .pop = 4, .push = 1 },
        .delete_super => .{ .pop = 2, .push = 1 },
        .super_base, .super_constructor => .{ .pop = 0, .push = 1 },
        .heritage => .{ .pop = 1, .push = 2 },
        .name_property => .{ .pop = 2, .push = 2 },
        .define_private => .{ .pop = 3, .push = 1 },
        .iter_value, .iter_rest => .{ .pop = 0, .push = 1 },
        .to_object, .yield, .to_property_key, .with_object => .{ .pop = 1, .push = 1 },
        .gen_start => .{ .pop = 0, .push = 0 },
        .get_iter_all => .{ .pop = 1, .push = 2 },
        .delegate => .{ .pop = 2, .push = 1 },
        .define_private_accessor => .{ .pop = 3, .push = 1 },
        .new_private => .{ .pop = 0, .push = 1 },
        .set_home => .{ .pop = 1, .push = 1 },
        .using_new => .{ .pop = 0, .push = 1 },
        .using_add => .{ .pop = 2, .push = 1 },
        .using_dispose => .{ .pop = 3, .push = 1 },
    };
}

pub inline fn size(op: Op) u32 {
    return infos[@backingInt(op)].size;
}

pub fn readU16(code: []const u8, at: u32) u16 {
    assert(at + 2 <= code.len);
    return std.mem.readInt(u16, code[at..][0..2], .little);
}

pub fn readI32(code: []const u8, at: u32) i32 {
    assert(at + 4 <= code.len);
    return std.mem.readInt(i32, code[at..][0..4], .little);
}

comptime {
    assert(@typeInfo(Op).@"enum".field_names.len < 256);
    assert(size(.jump) == 5);
}
