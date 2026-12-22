//! CPython 3.13's object layouts and constants, as the headers in `include/` declare them.
//! Extensions read these structs through macros, so each field sits where CPython puts it.
//! `c/layout.c` reports the offsets the C compiler computes, and the bridge checks them
//! against these declarations when it starts.
const std = @import("std");
const assert = std.debug.assert;

pub const Ssize = isize;

/// The reference count of an immortal object, which `Py_INCREF` and `Py_DECREF` skip.
pub const immortal: Ssize = if (@sizeOf(usize) == 8) 0xFFFF_FFFF else 0x3FFF_FFFF;

pub const Object = extern struct {
    refcnt: Ssize,
    ty: ?*Type,
};

pub const VarObject = extern struct {
    base: Object,
    size: Ssize,
};

pub const Destructor = ?*const fn (*Object) callconv(.c) void;
pub const Unary = ?*const fn (*Object) callconv(.c) ?*Object;
pub const Binary = ?*const fn (*Object, *Object) callconv(.c) ?*Object;
pub const Ternary = ?*const fn (*Object, *Object, ?*Object) callconv(.c) ?*Object;
pub const Inquiry = ?*const fn (*Object) callconv(.c) c_int;
pub const Length = ?*const fn (*Object) callconv(.c) Ssize;
pub const SizeArg = ?*const fn (*Object, Ssize) callconv(.c) ?*Object;
pub const SizeObjArg = ?*const fn (*Object, Ssize, ?*Object) callconv(.c) c_int;
pub const ObjObjArg = ?*const fn (*Object, *Object, ?*Object) callconv(.c) c_int;
pub const ObjObj = ?*const fn (*Object, *Object) callconv(.c) c_int;
pub const Hash = ?*const fn (*Object) callconv(.c) Ssize;
pub const RichCompare = ?*const fn (*Object, *Object, c_int) callconv(.c) ?*Object;
pub const Init = ?*const fn (*Object, ?*Object, ?*Object) callconv(.c) c_int;
pub const Alloc = ?*const fn (*Type, Ssize) callconv(.c) ?*Object;
pub const New = ?*const fn (*Type, ?*Object, ?*Object) callconv(.c) ?*Object;
pub const Free = ?*const fn (?*anyopaque) callconv(.c) void;
pub const Getter = ?*const fn (*Object, ?*anyopaque) callconv(.c) ?*Object;
pub const Setter = ?*const fn (*Object, ?*Object, ?*anyopaque) callconv(.c) c_int;
pub const DescrGet = ?*const fn (*Object, ?*Object, ?*Object) callconv(.c) ?*Object;
pub const DescrSet = ?*const fn (*Object, *Object, ?*Object) callconv(.c) c_int;
pub const Opaque = ?*const anyopaque;

pub const Type = extern struct {
    base: VarObject,
    name: [*:0]const u8,
    basicsize: Ssize,
    itemsize: Ssize,
    dealloc: Destructor,
    vectorcall_offset: Ssize,
    getattr: Opaque,
    setattr: Opaque,
    as_async: ?*AsyncMethods,
    repr: Unary,
    as_number: ?*NumberMethods,
    as_sequence: ?*SequenceMethods,
    as_mapping: ?*MappingMethods,
    hash: Hash,
    call: Ternary,
    str: Unary,
    getattro: Binary,
    setattro: ObjObjArg,
    as_buffer: ?*BufferProcs,
    flags: c_ulong,
    doc: ?[*:0]const u8,
    traverse: Opaque,
    clear: Opaque,
    richcompare: RichCompare,
    weaklistoffset: Ssize,
    iter: Unary,
    iternext: Unary,
    methods: ?[*]MethodDef,
    members: ?[*]MemberDef,
    getset: ?[*]GetSetDef,
    base_type: ?*Type,
    dict: ?*Object,
    descr_get: DescrGet,
    descr_set: DescrSet,
    dictoffset: Ssize,
    init: Init,
    alloc: Alloc,
    new: New,
    free: Free,
    is_gc: Opaque,
    bases: ?*Object,
    mro: ?*Object,
    cache: ?*Object,
    subclasses: ?*anyopaque,
    weaklist: ?*Object,
    del: Destructor,
    version_tag: c_uint,
    finalize: Destructor,
    vectorcall: Opaque,
    watched: u8,
    versions_used: u16,
};

pub const AsyncMethods = extern struct {
    await_: Unary = null,
    aiter: Unary = null,
    anext: Unary = null,
    send: Opaque = null,
};

pub const NumberMethods = extern struct {
    add: Binary = null,
    subtract: Binary = null,
    multiply: Binary = null,
    remainder: Binary = null,
    divmod: Binary = null,
    power: Ternary = null,
    negative: Unary = null,
    positive: Unary = null,
    absolute: Unary = null,
    bool: Inquiry = null,
    invert: Unary = null,
    lshift: Binary = null,
    rshift: Binary = null,
    and_: Binary = null,
    xor: Binary = null,
    or_: Binary = null,
    int: Unary = null,
    reserved: Opaque = null,
    float: Unary = null,
    inplace_add: Binary = null,
    inplace_subtract: Binary = null,
    inplace_multiply: Binary = null,
    inplace_remainder: Binary = null,
    inplace_power: Ternary = null,
    inplace_lshift: Binary = null,
    inplace_rshift: Binary = null,
    inplace_and: Binary = null,
    inplace_xor: Binary = null,
    inplace_or: Binary = null,
    floor_divide: Binary = null,
    true_divide: Binary = null,
    inplace_floor_divide: Binary = null,
    inplace_true_divide: Binary = null,
    index: Unary = null,
    matrix_multiply: Binary = null,
    inplace_matrix_multiply: Binary = null,
};

pub const SequenceMethods = extern struct {
    length: Length = null,
    concat: Binary = null,
    repeat: SizeArg = null,
    item: SizeArg = null,
    was_slice: Opaque = null,
    ass_item: SizeObjArg = null,
    was_ass_slice: Opaque = null,
    contains: ObjObj = null,
    inplace_concat: Binary = null,
    inplace_repeat: SizeArg = null,
};

pub const MappingMethods = extern struct {
    length: Length = null,
    subscript: Binary = null,
    ass_subscript: ObjObjArg = null,
};

pub const BufferProcs = extern struct {
    get: Opaque = null,
    release: Opaque = null,
};

pub const MethodDef = extern struct {
    name: ?[*:0]const u8,
    meth: ?*const anyopaque,
    flags: c_int,
    doc: ?[*:0]const u8,
};

pub const MemberDef = extern struct {
    name: ?[*:0]const u8,
    kind: c_int,
    offset: Ssize,
    flags: c_int,
    doc: ?[*:0]const u8,
};

pub const GetSetDef = extern struct {
    name: ?[*:0]const u8,
    get: Getter,
    set: Setter,
    doc: ?[*:0]const u8,
    closure: ?*anyopaque,
};

pub const ModuleDefBase = extern struct {
    base: Object,
    init: Opaque,
    index: Ssize,
    copy: ?*Object,
};

pub const ModuleDefSlot = extern struct {
    slot: c_int,
    value: ?*anyopaque,
};

pub const ModuleDef = extern struct {
    base: ModuleDefBase,
    name: [*:0]const u8,
    doc: ?[*:0]const u8,
    size: Ssize,
    methods: ?[*]MethodDef,
    slots: ?[*]ModuleDefSlot,
    traverse: Opaque,
    clear: Opaque,
    free: Free,
};

/// `PyLongObject`: 30-bit digits, the count and sign in `tag`.
pub const Long = extern struct {
    base: Object,
    tag: usize,
    digits: [1]u32,
};

pub const Float = extern struct {
    base: Object,
    value: f64,
};

pub const Complex = extern struct {
    base: Object,
    real: f64,
    imag: f64,
};

pub const Bytes = extern struct {
    base: VarObject,
    hash: Ssize,
    data: [1]u8,
};

/// `PyByteArrayObject`, whose `ob_start` the `PyByteArray_AS_STRING` macro reads.
pub const ByteArray = extern struct {
    base: VarObject,
    alloc: Ssize,
    bytes: ?[*]u8,
    start: ?[*]u8,
    exports: Ssize,
};

pub const Tuple = extern struct {
    base: VarObject,
    items: [1]?*Object,
};

pub const List = extern struct {
    base: VarObject,
    items: ?[*]?*Object,
    allocated: Ssize,
};

pub const Dict = extern struct {
    base: Object,
    used: Ssize,
    watcher_tag: u64,
    keys: ?*anyopaque,
    values: ?*anyopaque,
};

pub const Slice = extern struct {
    base: Object,
    start: ?*Object,
    stop: ?*Object,
    step: ?*Object,
};

/// `PyASCIIObject`, the head of every compact string.
pub const Ascii = extern struct {
    base: Object,
    length: Ssize,
    hash: Ssize,
    state: u32,
};

/// `PyCompactUnicodeObject`: a string with a character above U+007F.
pub const Compact = extern struct {
    base: Ascii,
    utf8_length: Ssize,
    utf8: ?[*:0]u8,
};

/// `PyUnicodeObject`: a string whose characters live apart from it, as an instance of a C
/// subclass of str holds them.
pub const Unicode = extern struct {
    base: Compact,
    data: ?[*]u8,
};

/// The bits of `Ascii.state`: interned (2), kind (3), compact, ascii, statically allocated.
pub fn stringState(kind: u32, ascii: bool) u32 {
    assert(kind == 1 or kind == 2 or kind == 4);
    assert(!ascii or kind == 1);
    return (kind << 2) | (1 << 5) | (@as(u32, @intFromBool(ascii)) << 6);
}

/// The digits of a `Long` hold 30 bits each.
pub const digit_bits = 30;
pub const digit_mask: u32 = (1 << digit_bits) - 1;
/// `lv_tag`: the digit count above bit 3, and the sign in its low two bits.
pub const non_size_bits = 3;
pub const sign_zero: usize = 1;
pub const sign_negative: usize = 2;

// Type flags.
pub const tpflags_managed_dict: c_ulong = 1 << 4;
pub const tpflags_sequence: c_ulong = 1 << 5;
pub const tpflags_mapping: c_ulong = 1 << 6;
pub const tpflags_disallow_instantiation: c_ulong = 1 << 7;
pub const tpflags_immutabletype: c_ulong = 1 << 8;
pub const tpflags_heaptype: c_ulong = 1 << 9;
pub const tpflags_basetype: c_ulong = 1 << 10;
pub const tpflags_have_vectorcall: c_ulong = 1 << 11;
pub const tpflags_ready: c_ulong = 1 << 12;
pub const tpflags_readying: c_ulong = 1 << 13;
pub const tpflags_have_gc: c_ulong = 1 << 14;
pub const tpflags_default: c_ulong = 0;
pub const tpflags_long_subclass: c_ulong = 1 << 24;
pub const tpflags_list_subclass: c_ulong = 1 << 25;
pub const tpflags_tuple_subclass: c_ulong = 1 << 26;
pub const tpflags_bytes_subclass: c_ulong = 1 << 27;
pub const tpflags_unicode_subclass: c_ulong = 1 << 28;
pub const tpflags_dict_subclass: c_ulong = 1 << 29;
pub const tpflags_base_exc_subclass: c_ulong = 1 << 30;
pub const tpflags_type_subclass: c_ulong = 1 << 31;

// Method flags.
pub const meth_varargs: c_int = 0x0001;
pub const meth_keywords: c_int = 0x0002;
pub const meth_noargs: c_int = 0x0004;
pub const meth_o: c_int = 0x0008;
pub const meth_class: c_int = 0x0010;
pub const meth_static: c_int = 0x0020;
pub const meth_coexist: c_int = 0x0040;
pub const meth_fastcall: c_int = 0x0080;
pub const meth_method: c_int = 0x0200;

// Member types and flags.
pub const t_short: c_int = 0;
pub const t_int: c_int = 1;
pub const t_long: c_int = 2;
pub const t_float: c_int = 3;
pub const t_double: c_int = 4;
pub const t_string: c_int = 5;
pub const t_object: c_int = 6;
pub const t_char: c_int = 7;
pub const t_byte: c_int = 8;
pub const t_ubyte: c_int = 9;
pub const t_uint: c_int = 10;
pub const t_ushort: c_int = 11;
pub const t_ulong: c_int = 12;
pub const t_string_inplace: c_int = 13;
pub const t_bool: c_int = 14;
pub const t_object_ex: c_int = 16;
pub const t_longlong: c_int = 17;
pub const t_ulonglong: c_int = 18;
pub const t_pyssizet: c_int = 19;
pub const t_none: c_int = 20;
pub const readonly: c_int = 1;

// Module definition slots.
pub const mod_create: c_int = 1;
pub const mod_exec: c_int = 2;

// Rich comparison operators.
pub const cmp_lt: c_int = 0;
pub const cmp_le: c_int = 1;
pub const cmp_eq: c_int = 2;
pub const cmp_ne: c_int = 3;
pub const cmp_gt: c_int = 4;
pub const cmp_ge: c_int = 5;

comptime {
    assert(@sizeOf(Object) == 2 * @sizeOf(usize));
    assert(@offsetOf(Long, "digits") == 3 * @sizeOf(usize));
    assert(@sizeOf(MethodDef) == 4 * @sizeOf(usize));
}
