//! The engine's heap: one caller-supplied byte arena addressed by `u32` offsets. Every value the
//! VM holds, from strings and objects to bytecode, lives in it, so the arena bytes are the
//! heap state of a run. Offset 0 denotes the absence of a cell.
//!
//! A cell starts with a 16-byte `Header` holding its kind and its size, so the heap can be walked
//! from the first cell to `top`. Allocation bumps `top`. When the arena is full, `alloc` returns
//! `error.NeedGc`, and the VM collects at its next safepoint and retries the instruction
//! (`src/gc.zig`), so an instruction mutates VM state only after its last allocation.
//!
//! Values are NaN-boxed in a `u64`: a double, or a tagged word whose top 16 bits are `0xFFF9`
//! with a tag in bits 32 to 47 and a payload in the low 32 bits. Arithmetic canonicalizes NaN,
//! so no double collides with a tagged word.

const std = @import("std");
const builtin = @import("builtin");
const assert = std.debug.assert;
const is_wasm = builtin.cpu.arch.isWasm();

/// Inlines the hot accessors in speed builds. A size build lets the optimizer decide, since
/// each of them has hundreds of call sites.
pub const hot: std.lang.CallingConvention = if (builtin.mode == .small) .auto else .@"inline";

pub const Tag = enum(u16) { undefined, null, boolean, hole, string, object, symbol, bigint };

const tagged_prefix: u64 = 0xFFF9 << 48;
const canonical_nan: u64 = 0x7FF8_0000_0000_0000;

fn tagged(tag: Tag, payload: u32) u64 {
    return tagged_prefix | (@as(u64, @backingInt(tag)) << 32) | payload;
}

/// A JavaScript value. `hole` marks a binding before its declaration runs (the TDZ).
pub const Value = enum(u64) {
    undefined = tagged(.undefined, 0),
    null = tagged(.null, 0),
    false = tagged(.boolean, 0),
    true = tagged(.boolean, 1),
    hole = tagged(.hole, 0),
    _,

    pub fn number(x: f64) Value {
        if (std.math.isNan(x)) return @fromBackingInt(canonical_nan);
        const raw: u64 = @bitCast(x);
        assert(raw >> 48 != 0xFFF9);
        return @fromBackingInt(raw);
    }

    pub fn boolean(b: bool) Value {
        return if (b) .true else .false;
    }

    pub fn string(offset: u32) Value {
        assert(offset != 0);
        return @fromBackingInt(tagged(.string, offset));
    }

    pub fn object(offset: u32) Value {
        assert(offset != 0);
        return @fromBackingInt(tagged(.object, offset));
    }

    /// A symbol: a string cell flagged `symbol` that holds its description.
    pub fn symbol(offset: u32) Value {
        assert(offset != 0);
        return @fromBackingInt(tagged(.symbol, offset));
    }

    /// A BigInt: a raw bytes cell of limbs (`src/bigint.zig`).
    pub fn bigint(offset: u32) Value {
        assert(offset != 0);
        return @fromBackingInt(tagged(.bigint, offset));
    }

    pub fn isBigInt(v: Value) bool {
        return v.tag() == .bigint;
    }

    pub fn isNumber(v: Value) bool {
        return @backingInt(v) >> 48 != 0xFFF9;
    }

    pub fn asNumber(v: Value) f64 {
        assert(v.isNumber());
        return @bitCast(@backingInt(v));
    }

    pub fn tag(v: Value) ?Tag {
        if (v.isNumber()) return null;
        const t: u16 = @truncate(@backingInt(v) >> 32);
        assert(t <= @backingInt(Tag.bigint));
        return @fromBackingInt(t);
    }

    pub fn payload(v: Value) u32 {
        assert(!v.isNumber());
        return @truncate(@backingInt(v));
    }

    pub fn isString(v: Value) bool {
        return v.tag() == .string;
    }

    pub fn isObject(v: Value) bool {
        return v.tag() == .object;
    }

    pub fn isSymbol(v: Value) bool {
        return v.tag() == .symbol;
    }

    pub fn isNullish(v: Value) bool {
        return v == .undefined or v == .null;
    }
};

pub const Kind = enum(u8) { string = 1, object, raw, code };

/// The first 16 bytes of every cell. `size` counts the header and is a multiple of 16.
/// `forward` belongs to the collector. `len` is a string's code units or a raw cell's used
/// bytes.
pub const Header = extern struct {
    kind: Kind,
    flags: u8,
    mark: u8,
    pad: u8,
    size: u32,
    forward: u32,
    len: u32,
};

comptime {
    assert(@sizeOf(Header) == 16);
}

/// An object's `bits` flag: some own property is an accessor, so natives that read every
/// property take their JavaScript path.
pub const has_accessor: u16 = 1;
/// The object is a function's `arguments`, which `Object.prototype.toString` names.
pub const is_arguments: u16 = 2;
/// The object is a `JSON.rawJSON` result, whose `rawJSON` text `JSON.stringify` writes as is.
pub const is_raw_json: u16 = 4;
/// A function's virtual `name` or `length` was deleted, so the key reads through its prototype.
pub const name_deleted: u16 = 8;
pub const length_deleted: u16 = 16;
/// An array's elements may hold a hole, `Value.hole`, where no element exists, as after
/// `delete a[i]`, `new Array(n)`, or an elision. Reads of a hole go through the prototype chain.
pub const holey: u16 = 32;
/// Sparse and attributed elements live in the property table. Any matching buffer slot is a hole.
pub const indexed: u16 = 64;
/// An array's `length` is not writable.
pub const length_readonly: u16 = 128;
/// An iterator record's `b` holds a cell: the result object whose `done` or `value` getter runs
/// (`protocol.zig`), so a collection traces it.
pub const b_cell: u16 = 256;
/// The bits that send an array's natives to their JavaScript paths, which follow ECMA-262 on
/// holes, attributes, and a fixed length.
pub const not_dense: u16 = holey | indexed | length_readonly;

/// A string's `flags` bit: its code units are 16 bits wide. Narrow strings hold Latin-1 bytes.
pub const wide: u8 = 1;
/// A string cell flagged `symbol` is a symbol, and its text is the description. As a property
/// key it equals only itself. `no_description` marks `Symbol()` without one.
pub const symbol_flag: u8 = 2;
pub const no_description: u8 = 4;

/// What a raw cell holds: bytes with no references, `Value`s, or `Prop`s.
pub const RawKind = enum(u8) { bytes, values, props };

pub const Class = enum(u8) {
    plain,
    array,
    closure,
    native,
    box,
    err,
    promise,
    map,
    set,
    proxy,
    iter,
    activation,
    regexp,
    date,
    accessor,
    generator,
    weakmap,
    weakset,
    weakref,
    registry,
    dom_exception,
    /// A DisposableStack or AsyncDisposableStack: its kind in `b` (1 for async) and the record
    /// `builtins.js` keeps its resources in, in `value`.
    disposable,
    /// An ArrayBuffer, a typed array, or a DataView, with the fields `src/typed.zig` names.
    array_buffer,
    typed,
    data_view,
};

/// Every object. `props` is a raw cell of `Prop`, `count` of them used and room for `cap`.
/// The class fields: an array keeps its elements raw cell in `a`, its length in `b`, and its
/// capacity in `c`. A closure keeps its code cell in `a` and its captures raw cell (boxes) in
/// `b`, with `c` of them. A native function keeps its builtin index in `a`. A box keeps its
/// value in `value`. An accessor keeps its getter in `value` and its setter in `a`, or 0. A
/// closure keeps its home object, for `super`, in `value`, and a class constructor keeps its
/// field initializer in `d`. `bits` holds `has_accessor`.
/// `Object.lock` bits. A closed object takes no new properties. A sealed or frozen array's
/// elements are not configurable, and a frozen array's are not writable either.
pub const lock_closed: u8 = 1;
pub const lock_sealed: u8 = 2;
pub const lock_frozen: u8 = 4;

pub const Object = extern struct {
    header: Header,
    class: Class,
    /// Extensibility: `lock_closed`, `lock_sealed`, and `lock_frozen`.
    lock: u8,
    bits: u16,
    proto: u32,
    props: u32,
    count: u32,
    cap: u32,
    a: u32,
    b: u32,
    c: u32,
    value: Value,
    d: u32,
    pad2: u32,

    /// The logical length can exceed capacity. The rest of the indices have no buffer slot.
    pub fn buffered(o: *const Object) u32 {
        assert(o.class == .array);
        return @min(o.b, o.c);
    }
};

comptime {
    assert(@sizeOf(Object) == 64);
    // An inline property table starts at `cap`, after the fields a plain object uses.
    assert(@offsetOf(Object, "cap") == inline_props + 16);
}

/// An object whose `props` is its own offset plus `inline_props` holds its property table in
/// its own cell, from byte 32, over `cap`, `a`, `b`, `c`, `value`, `d`, and the bytes past them,
/// which a plain object leaves unused. The cell's size sets the table's capacity
/// (`Heap.capacity`). An object literal and a parsed JSON object get one sized to their keys, so
/// a small object is one cell, not two. Adding past the capacity moves the table to a props cell.
pub const inline_props: u32 = 16;
/// The most entries an inline table holds: 160 bytes of object, where a props cell would add its
/// own header.
pub const max_inline: u32 = 8;

pub const Prop = extern struct {
    key: u32,
    flags: u32,
    value: Value,
};

comptime {
    assert(@sizeOf(Prop) == 16);
}

/// A compiled function. `code` and `consts` are raw cells of bytecode and of `Value`. `caps`
/// is a raw cell of `u32` capture descriptors: `local << 1` takes the parent frame's boxed
/// slot, `index << 1 | 1` the parent closure's capture. `lines` is a raw cell of `u32` pairs,
/// a code offset and its source position.
pub const Code = extern struct {
    header: Header,
    code: u32,
    consts: u32,
    caps: u32,
    lines: u32,
    name: u32,
    nparams: u16,
    nslots: u16,
    ncaps: u16,
    flags: u16,
    stack: u32,
    /// Which source the function came from, an index into the VM's `sources`.
    source: u32,
    /// A raw cell of `Value` strings: each slot's name, then each capture's, for error texts.
    names: u32,
    /// The function's `length`: its parameters before the first default or rest parameter.
    length: u16,
    pad: u16 = 0,
    /// The source offset an error reports before the function's first recorded location.
    pos: u32,
    /// The function's source text, as `Function.prototype.toString` returns it: byte offsets
    /// into its source.
    text_start: u32 = 0,
    text_end: u32 = 0,
    /// A bytes cell that holds the source of code compiled at run time, or 0 for code whose
    /// source is in the VM's `sources`.
    text: u32 = 0,
    pad2: u32 = 0,
};

comptime {
    assert(@sizeOf(Code) == 80);
}

pub const Error = error{NeedGc};

/// Bytes held back from ordinary allocation, so an out-of-memory error and its stack still
/// fit when the heap is full.
pub const reserve = 64 << 10;

/// A commit rounds the heap top up to a 64 KiB boundary to bound unused resident pages.
pub const populate_chunk = 64 << 10;

/// A recycle tracks the realm's writes in 4 KiB pages, up to 4 MiB past the frozen image.
pub const write_shift = 12;
pub const write_words = 16;

/// Each step of a growable heap adds at least half its private bytes, so a heap that reaches
/// its ceiling moves its cells a logarithmic number of times. Steps end on 64 KiB pages.
pub const grow_page = 64 << 10;

/// How a host lets the heap grow. A collection that finds no room past `top` asks `grow` for a
/// longer `bytes`, up to `ceiling`. The host keeps the bytes below `skip` unallocated, since
/// the frozen image's offsets resolve against the template there.
pub const Growth = struct {
    /// Moves the heap to `len` bytes, keeping its cells, and returns whether it did. It updates
    /// `bytes`, `limit` and `size`. Only a collection calls it, between two instructions, so no
    /// borrowed slice of the old bytes survives the move.
    grow: ?*const fn (heap: *Heap, len: u32) bool = null,
    /// The heap's bytes, of which `bytes` is a prefix while a tree lends part of them.
    size: u32 = 0,
    /// The most bytes the heap may grow to.
    ceiling: u32 = 0,
    /// The bytes below the private region, which a host leaves unallocated.
    skip: u32 = 0,
};

pub const Heap = struct {
    bytes: []align(16) u8,
    growth: Growth = .{},
    /// The size of the last allocation that found no room, which the next collection makes
    /// room for, or 0.
    need: u32 = 0,
    /// Code and strings in the image form a closed graph with stable offsets.
    frozen: u32 = 0,
    template: []const u8 = &.{},
    /// The end of the realm a recycle restores, or 0 while no restore tracks writes. A write
    /// through a mutable accessor to a cell in `frozen..pinned` marks the pages it spans in
    /// `written`, so a recycle copies back only those pages.
    pinned: u32 = 0,
    written: [write_words]u64 = @splat(0),
    /// A write reached past the pages `written` covers, so a recycle copies the whole realm.
    written_all: bool = false,
    top: u32,
    /// Where ordinary allocation stops: `reserve` short of the end, or the end while the VM
    /// builds an out-of-memory error.
    limit: u32,
    /// The state of a test's seeded failures, 0 for none: with it, an ordinary allocation
    /// fails with `NeedGc` `inject_odds` times in 4096 though the heap has room, so a
    /// simulation reaches every collect-and-retry path (`tests/sim/zembed.zig`). A cell never sets it.
    inject: u64 = 0,
    inject_odds: u32 = 0,
    /// Injected failures left before `inject` stops. Each one costs a full collection, so a cell
    /// that allocates millions of cells at high odds stays bounded.
    inject_left: u32 = 0,
    /// Set by a collection and cleared by the next instruction that completes, so the retry a
    /// collection serves meets no injected failure and runs out of memory only on a full heap.
    inject_hold: bool = false,
    /// The end of the bytes the host's `populate` has committed, or the maximum when the host
    /// has none. Past it, `alloc` asks the host to commit the next `populate_chunk` bytes in one
    /// call, where touching them would fault one page at a time.
    /// A wasm build holds neither, as its host has nothing to commit.
    populated: if (is_wasm) void else u32 = if (is_wasm) {} else std.math.maxInt(u32),
    populate: if (is_wasm) void else ?*const fn (bytes: []u8) void = if (is_wasm) {} else null,

    pub fn init(bytes: []align(16) u8) Heap {
        assert(bytes.len >= 4 * reserve);
        assert(bytes.len <= std.math.maxInt(u32));
        return .{ .bytes = bytes, .top = 16, .limit = @intCast(bytes.len - reserve) };
    }

    /// A heap over `bytes` that grows through `growth` when it has a `grow` function.
    pub fn initGrowable(bytes: []align(16) u8, growth: Growth) Heap {
        var heap = init(bytes);
        if (growth.grow != null) {
            assert(growth.size == bytes.len);
            assert(growth.ceiling >= bytes.len);
        }
        heap.growth = growth;
        return heap;
    }

    /// Grows a growable heap so cells up to `want` and the reserve fit, and returns whether
    /// they fit. A collection or a host calls it between instructions, where no slice of the
    /// bytes survives.
    pub fn expand(heap: *Heap, want: u64) bool {
        const end = want +| reserve;
        if (end <= heap.bytes.len) return true;
        const grow = heap.growth.grow orelse return false;
        const len = heap.bytes.len;
        if (len >= heap.growth.ceiling) return false;
        assert(len == heap.growth.size);
        assert(heap.growth.skip < len);
        const private = len - heap.growth.skip;
        const step = std.mem.alignForward(u64, @max(end, len + private / 2), grow_page);
        const next: u32 = @intCast(@min(step, heap.growth.ceiling));
        if (!grow(heap, next)) return false;
        assert(heap.bytes.len == next);
        assert(heap.limit == next - reserve);
        return end <= next;
    }

    /// Whether a collection can still lengthen `bytes`.
    pub fn growable(heap: *const Heap) bool {
        return heap.growth.grow != null and heap.bytes.len < heap.growth.ceiling;
    }

    /// A new cell of `kind` with `payload` bytes after its header, zeroed.
    pub fn alloc(heap: *Heap, kind: Kind, payload: u32) callconv(hot) Error!u32 {
        return heap.allocate(kind, payload, true);
    }

    fn allocate(heap: *Heap, kind: Kind, payload: u32, clear: bool) callconv(hot) Error!u32 {
        assert(heap.top % 16 == 0);
        const size = std.mem.alignForward(u64, @as(u64, payload) + 16, 16);
        if (heap.top + size > heap.limit) {
            heap.need = @intCast(@min(size, std.math.maxInt(u32)));
            return error.NeedGc;
        }
        if (heap.inject != 0 and !heap.inject_hold and heap.limit < heap.bytes.len) {
            var x = heap.inject;
            x ^= x << 13;
            x ^= x >> 7;
            x ^= x << 17;
            heap.inject = x;
            if (x % 4096 < heap.inject_odds) {
                assert(heap.inject_left > 0);
                heap.inject_left -= 1;
                if (heap.inject_left == 0) heap.inject = 0;
                return error.NeedGc;
            }
        }
        const at = heap.top;
        heap.top += @intCast(size);
        // A wasm host grows linear memory and has no `populate`, so its build leaves the check out.
        if (comptime !is_wasm) {
            if (heap.top > heap.populated) heap.commit();
        }
        // Keep the zero fill constant width for short strings and small inline objects,
        // including the padding that snapshots write.
        if (builtin.mode != .small and size == 32) {
            @memset(heap.bytes[at..][0..32], 0);
        } else if (!clear) {
            @memset(heap.bytes[at..][0..16], 0);
            @memset(heap.bytes[at + 16 + payload .. heap.top], 0);
        } else if (builtin.mode != .small) {
            switch (size) {
                inline 48, 64, 80, 96 => |width| @memset(heap.bytes[at..][0..width], 0),
                else => zero(heap.bytes[at..heap.top]),
            }
        } else @memset(heap.bytes[at..heap.top], 0);
        const h = heap.headerMut(at);
        h.kind = kind;
        h.size = @intCast(size);
        return at;
    }

    /// Clear large stores in batches of four cache lines on the native host.
    pub fn zero(bytes: []u8) void {
        var rest = bytes;
        if (builtin.mode != .small) {
            while (rest.len >= 256) : (rest = rest[256..]) {
                @memset(rest[0..256], 0);
            }
        }
        @memset(rest, 0);
    }

    /// Commit through the last chunk the allocation touches, or to the end.
    noinline fn commit(heap: *Heap) void {
        const populate = heap.populate orelse unreachable;
        assert(heap.top > heap.populated);
        const want = std.mem.alignForward(u64, heap.top, populate_chunk);
        const end: u32 = @intCast(@min(want, heap.bytes.len));
        populate(heap.bytes[heap.populated..end]);
        heap.populated = end;
        assert(heap.populated >= heap.top);
    }

    /// Linux maps the image at its heap offsets. Other targets resolve those same IDs
    /// against the template. No collector pass writes the immutable region.
    pub fn bind(heap: *Heap, template: []const u8, pinned: u32) error{BadImage}!u32 {
        if (template.len == 0) return 0;
        if (template.len != pinned or pinned < 16) return error.BadImage;
        // Frozen cells resolve in place, so a template off the heap's alignment is refused.
        if (!std.mem.isAligned(@intFromPtr(template.ptr), 16)) return error.BadImage;
        heap.frozen = std.mem.readInt(u32, template[0..4], .little);
        if (heap.frozen > pinned or heap.frozen % 16 != 0) return error.BadImage;
        heap.template = template;
        return if (builtin.os.tag == .linux) 0 else heap.frozen;
    }

    /// Borrow a read view. Mutable accessors also construct new cells in the private suffix.
    pub fn region(heap: *Heap, at: u32) callconv(hot) []const u8 {
        if (builtin.os.tag != .linux and at < heap.frozen) return heap.template;
        return heap.bytes;
    }

    /// Marks the realm pages cell `at` spans before a write through a mutable accessor. Cells
    /// past the realm, which a recycle discards, need no mark.
    inline fn wrote(heap: *Heap, at: u32) void {
        if (at >= heap.pinned or at < heap.frozen) return;
        heap.markCell(at);
    }

    noinline fn markCell(heap: *Heap, at: u32) void {
        const h: *const Header = @ptrCast(@alignCast(&heap.bytes[at]));
        assert(h.size >= 16);
        heap.mark(at, h.size);
    }

    /// Marks the realm pages that `len` bytes at `at` span, for a write that reaches the heap's
    /// bytes without a mutable accessor.
    pub fn mark(heap: *Heap, at: u32, len: u32) void {
        if (at < heap.frozen or at >= heap.pinned or len == 0) return;
        const first = (at - heap.frozen) >> write_shift;
        const last = (@min(at + len, heap.pinned) - 1 - heap.frozen) >> write_shift;
        assert(first <= last);
        if (last >= write_words * 64) {
            heap.written_all = true;
            return;
        }
        var page = first;
        while (page <= last) : (page += 1) {
            heap.written[page >> 6] |= @as(u64, 1) << @intCast(page & 63);
        }
    }

    /// Starts tracking writes to the realm below `pinned`, which a restore just copied.
    pub fn track(heap: *Heap, pinned: u32) void {
        assert(pinned >= heap.frozen);
        assert(pinned <= heap.top);
        heap.pinned = pinned;
        heap.written = @splat(0);
        heap.written_all = false;
    }

    pub fn header(heap: *Heap, at: u32) callconv(hot) *const Header {
        assert(at != 0);
        assert(at % 16 == 0);
        return @ptrCast(@alignCast(&heap.region(at)[at]));
    }

    /// The header of cell `at`, for a write. Marks the cell's realm pages.
    pub fn headerMut(heap: *Heap, at: u32) callconv(hot) *Header {
        heap.wrote(at);
        return @constCast(heap.header(at));
    }

    /// The entries the property table of object `at` holds: the cell's room for an inline
    /// table, or `cap` for a props cell.
    pub fn capacity(heap: *Heap, at: u32) callconv(hot) u32 {
        const o = heap.obj(at);
        if (o.props != at + inline_props) return o.cap;
        return (heap.header(at).size - 32) / @sizeOf(Prop);
    }

    pub fn obj(heap: *Heap, at: u32) callconv(hot) *const Object {
        const h = heap.header(at);
        assert(h.kind == .object);
        return @ptrCast(@alignCast(h));
    }

    /// Object `at`, for a write. Marks the object's realm pages.
    pub fn objMut(heap: *Heap, at: u32) callconv(hot) *Object {
        heap.wrote(at);
        return @constCast(heap.obj(at));
    }

    pub fn code(heap: *Heap, at: u32) *const Code {
        const h = heap.header(at);
        assert(h.kind == .code);
        return @ptrCast(@alignCast(h));
    }

    /// Code cell `at`, for a write. Marks the cell's realm pages.
    pub fn codeMut(heap: *Heap, at: u32) *Code {
        heap.wrote(at);
        return @constCast(heap.code(at));
    }

    /// The payload of a raw cell as a slice of `T`, its whole capacity.
    pub fn raw(heap: *Heap, comptime T: type, at: u32) callconv(hot) []const T {
        const h = heap.header(at);
        assert(h.kind == .raw);
        const n = (h.size - 16) / @sizeOf(T);
        const base: [*]const T = @ptrCast(@alignCast(heap.region(at).ptr + at + 16));
        return base[0..n];
    }

    /// The payload of raw cell `at`, for a write. Marks the cell's realm pages.
    pub fn rawMut(heap: *Heap, comptime T: type, at: u32) callconv(hot) []T {
        heap.wrote(at);
        return @constCast(heap.raw(T, at));
    }

    /// A raw cell of `bytes` bytes holding `kind`, which tells the collector what to trace.
    pub fn rawCell(heap: *Heap, kind: RawKind, bytes: u32) Error!u32 {
        const at = try heap.alloc(.raw, bytes);
        heap.headerMut(at).flags = @backingInt(kind);
        return at;
    }

    /// Fill all slots before returning to the interpreter. Only the padding needs zeroes.
    pub fn valueBuffer(heap: *Heap, count: u32) Error!u32 {
        const at = try heap.allocate(.raw, count * 8, false);
        heap.headerMut(at).flags = @backingInt(RawKind.values);
        return at;
    }

    /// Keep a gap walkable as unreferenced bytes until a store claims it or the next slide.
    pub fn gap(heap: *Heap, at: u32, size: u32) void {
        assert(size >= 16);
        assert(at + size <= heap.top);
        heap.headerMut(at).* = .{
            .kind = .raw,
            .flags = @backingInt(RawKind.bytes),
            .mark = 0,
            .pad = 0,
            .size = size,
            .forward = 0,
            .len = 0,
        };
    }

    /// A string of `len` code units, narrow or wide, its units left zero.
    pub fn newString(heap: *Heap, len: u32, is_wide: bool) Error!u32 {
        assert(len <= std.math.maxInt(u32) / 2);
        const at = try heap.alloc(.string, if (is_wide) len * 2 else len);
        const h = heap.headerMut(at);
        h.len = len;
        h.flags = if (is_wide) wide else 0;
        return at;
    }

    /// The caller fills every unit before another allocation or safepoint. Only the
    /// header and padding need clearing, including for a snapshot after this instruction.
    pub fn stringBuffer(heap: *Heap, len: u32, is_wide: bool) callconv(hot) Error!u32 {
        assert(len <= std.math.maxInt(u32) / 2);
        const at = try heap.allocate(.string, if (is_wide) len * 2 else len, false);
        const h = heap.headerMut(at);
        h.len = len;
        h.flags = if (is_wide) wide else 0;
        assert(at + h.size == heap.top);
        return at;
    }

    /// Makes a narrow string cell of the `len` bytes a caller wrote 16 bytes past `top`, where
    /// no allocation reached since, and zeroes its padding as `alloc` zeroes a cell. The
    /// caller kept the bytes short of `limit`.
    pub fn claimNarrow(heap: *Heap, len: u32) u32 {
        const at = heap.top;
        const size: u32 = @intCast(std.mem.alignForward(u64, @as(u64, len) + 16, 16));
        assert(at % 16 == 0);
        assert(at + size <= heap.limit);
        @memset(heap.bytes[at + 16 + len .. at + size], 0);
        heap.headerMut(at).* = .{
            .kind = .string,
            .flags = 0,
            .mark = 0,
            .pad = 0,
            .size = size,
            .forward = 0,
            .len = len,
        };
        heap.top += size;
        return at;
    }

    pub fn strLen(heap: *Heap, at: u32) callconv(hot) u32 {
        const h = heap.header(at);
        assert(h.kind == .string);
        return h.len;
    }

    pub fn strWide(heap: *Heap, at: u32) callconv(hot) bool {
        const h = heap.header(at);
        assert(h.kind == .string);
        return h.flags & wide != 0;
    }

    pub fn narrow(heap: *Heap, at: u32) callconv(hot) []const u8 {
        assert(!heap.strWide(at));
        const len = heap.strLen(at);
        return heap.region(at)[at + 16 ..][0..len];
    }

    /// The bytes of narrow string `at`, for a write. Marks the string's realm pages.
    pub fn narrowMut(heap: *Heap, at: u32) callconv(hot) []u8 {
        heap.wrote(at);
        return @constCast(heap.narrow(at));
    }

    pub fn wideUnits(heap: *Heap, at: u32) callconv(hot) []const u16 {
        assert(heap.strWide(at));
        const len = heap.strLen(at);
        const base: [*]const u16 = @ptrCast(@alignCast(heap.region(at).ptr + at + 16));
        return base[0..len];
    }

    /// The units of wide string `at`, for a write. Marks the string's realm pages.
    pub fn wideUnitsMut(heap: *Heap, at: u32) callconv(hot) []u16 {
        heap.wrote(at);
        return @constCast(heap.wideUnits(at));
    }

    pub fn unit(heap: *Heap, at: u32, i: u32) callconv(hot) u16 {
        assert(i < heap.strLen(at));
        if (heap.strWide(at)) return heap.wideUnits(at)[i];
        return heap.narrow(at)[i];
    }

    /// A string from ASCII or Latin-1 bytes.
    pub fn latin1(heap: *Heap, text: []const u8) Error!u32 {
        assert(text.len <= std.math.maxInt(u32));
        const at = try heap.newString(@intCast(text.len), false);
        @memcpy(heap.narrowMut(at), text);
        return at;
    }

    /// A string from UTF-16 code units, stored narrow when every unit fits a byte.
    pub fn utf16(heap: *Heap, units: []const u16) Error!u32 {
        assert(units.len <= std.math.maxInt(u32) / 2);
        var all_narrow = true;
        for (units) |u| all_narrow = all_narrow and u < 0x100;
        const at = try heap.newString(@intCast(units.len), !all_narrow);
        if (all_narrow) {
            for (units, heap.narrowMut(at)) |u, *b| b.* = @intCast(u);
        } else @memcpy(heap.wideUnitsMut(at), units);
        return at;
    }

    /// A string from UTF-8 bytes. Invalid sequences decode as U+FFFD.
    pub fn utf8(heap: *Heap, text: []const u8) Error!u32 {
        // ASCII input needs neither code point counting nor transcoding.
        for (text) |b| {
            if (!std.ascii.isAscii(b)) break;
        } else return heap.latin1(text);
        var n: u32 = 0;
        var is_wide = false;
        var it: Utf8 = .{ .bytes = text };
        while (it.next()) |cp| {
            n += if (cp >= 0x10000) 2 else 1;
            is_wide = is_wide or cp >= 0x100;
        }
        const at = try heap.newString(n, is_wide);
        it = .{ .bytes = text };
        var i: u32 = 0;
        while (it.next()) |cp| {
            if (cp >= 0x10000) {
                const c = cp - 0x10000;
                heap.wideUnitsMut(at)[i] = @intCast(0xD800 + (c >> 10));
                heap.wideUnitsMut(at)[i + 1] = @intCast(0xDC00 + (c & 0x3FF));
                i += 2;
            } else {
                if (is_wide) {
                    heap.wideUnitsMut(at)[i] = @intCast(cp);
                } else {
                    heap.narrowMut(at)[i] = @intCast(cp);
                }
                i += 1;
            }
        }
        assert(i == n);
        return at;
    }

    pub fn strEql(heap: *Heap, a: u32, b: u32) bool {
        if (a == b) return true;
        // Property lookups compare keys of other lengths most of the time, so each header is
        // read once and the lengths first.
        const ha = heap.header(a);
        const hb = heap.header(b);
        assert(ha.kind == .string);
        assert(hb.kind == .string);
        const n = ha.len;
        if (n != hb.len) return false;
        if ((ha.flags | hb.flags) & symbol_flag != 0) return false;
        if ((ha.flags | hb.flags) & wide == 0) {
            return std.mem.eql(
                u8,
                heap.region(a)[a + 16 ..][0..n],
                heap.region(b)[b + 16 ..][0..n],
            );
        }
        var i: u32 = 0;
        while (i < n) : (i += 1) if (heap.unit(a, i) != heap.unit(b, i)) return false;
        return true;
    }

    /// Whether string cell `at` is a symbol.
    pub fn isSym(heap: *Heap, at: u32) bool {
        const h = heap.header(at);
        assert(h.kind == .string);
        return h.flags & symbol_flag != 0;
    }

    /// Whether string `at` equals the ASCII `text`. A symbol equals no text.
    pub fn strIs(heap: *Heap, at: u32, text: []const u8) bool {
        if (heap.isSym(at)) return false;
        if (heap.strLen(at) != text.len) return false;
        if (!heap.strWide(at)) return std.mem.eql(u8, heap.narrow(at), text);
        for (heap.wideUnits(at), text) |u, c| if (u != c) return false;
        return true;
    }

    /// Orders two strings by code units, as `<` does.
    pub fn strOrder(heap: *Heap, a: u32, b: u32) std.math.Order {
        const na = heap.strLen(a);
        const nb = heap.strLen(b);
        var i: u32 = 0;
        while (i < @min(na, nb)) : (i += 1) {
            const x = heap.unit(a, i);
            const y = heap.unit(b, i);
            if (x != y) return std.math.order(x, y);
        }
        return std.math.order(na, nb);
    }

    pub fn concat(heap: *Heap, a: u32, b: u32) Error!u32 {
        const na = heap.strLen(a);
        const nb = heap.strLen(b);
        const is_wide = heap.strWide(a) or heap.strWide(b);
        const at = try heap.newString(na + nb, is_wide);
        heap.copyUnits(at, 0, a, 0, na);
        heap.copyUnits(at, na, b, 0, nb);
        return at;
    }

    /// Copies `n` units of `src` from `from` into `dst` at `to`. `dst` is wide when `src` is.
    pub fn copyUnits(heap: *Heap, dst: u32, to: u32, src: u32, from: u32, n: u32) void {
        assert(to + n <= heap.strLen(dst));
        assert(from + n <= heap.strLen(src));
        if (heap.strWide(dst)) {
            const d = heap.wideUnitsMut(dst)[to..][0..n];
            if (heap.strWide(src)) @memcpy(d, heap.wideUnits(src)[from..][0..n]) else {
                for (d, heap.narrow(src)[from..][0..n]) |*x, y| x.* = y;
            }
        } else {
            assert(!heap.strWide(src));
            @memcpy(heap.narrowMut(dst)[to..][0..n], heap.narrow(src)[from..][0..n]);
        }
    }

    pub fn substring(heap: *Heap, s: u32, from: u32, to: u32) Error!u32 {
        assert(from <= to);
        assert(to <= heap.strLen(s));
        var is_wide = false;
        if (heap.strWide(s)) {
            for (heap.wideUnits(s)[from..to]) |u| is_wide = is_wide or u >= 0x100;
        }
        const at = try heap.newString(to - from, is_wide);
        if (is_wide or !heap.strWide(s)) {
            heap.copyUnits(at, 0, s, from, to - from);
        } else {
            for (heap.narrowMut(at), heap.wideUnits(s)[from..to]) |*d, u| d.* = @intCast(u);
        }
        return at;
    }

    /// Writes string `at` as UTF-8, with each lone surrogate as U+FFFD.
    pub fn writeUtf8(heap: *Heap, at: u32, out: *std.Io.Writer) std.Io.Writer.Error!void {
        return heap.writeText(at, out, false);
    }

    /// Dynamic JavaScript source must preserve lone UTF-16 code units on its way to the lexer.
    pub fn writeSource(heap: *Heap, at: u32, out: *std.Io.Writer) std.Io.Writer.Error!void {
        return heap.writeText(at, out, true);
    }

    fn writeText(heap: *Heap, at: u32, out: *std.Io.Writer, source: bool) std.Io.Writer.Error!void {
        const n = heap.strLen(at);
        if (!heap.strWide(at)) {
            const bytes = heap.narrow(at);
            var start: u32 = 0;
            for (bytes, 0..) |b, i| {
                if (b < 0x80) continue;
                try out.writeAll(bytes[start..i]);
                try writeCodePoint(out, b);
                start = @intCast(i + 1);
            }
            return out.writeAll(bytes[start..]);
        }
        const units = heap.wideUnits(at);
        var i: u32 = 0;
        while (i < n) : (i += 1) {
            const u = units[i];
            if (u >= 0xD800 and u < 0xDC00 and i + 1 < n and units[i + 1] >= 0xDC00 and
                units[i + 1] < 0xE000)
            {
                const cp = 0x10000 + ((@as(u21, u) - 0xD800) << 10) + (units[i + 1] - 0xDC00);
                try writeCodePoint(out, cp);
                i += 1;
            } else if (u >= 0xD800 and u < 0xE000) {
                var buf: [3]u8 = undefined;
                const len = std.unicode.wtf8Encode(if (source) u else 0xFFFD, &buf) catch unreachable;
                try out.writeAll(buf[0..len]);
            } else try writeCodePoint(out, u);
        }
    }
};

pub fn writeCodePoint(out: *std.Io.Writer, cp: u21) std.Io.Writer.Error!void {
    var buf: [4]u8 = undefined;
    const n = std.unicode.utf8Encode(cp, &buf) catch unreachable;
    assert(n >= 1);
    try out.writeAll(buf[0..n]);
}

/// A lenient UTF-8 decoder: each invalid byte decodes as U+FFFD.
pub const Utf8 = struct {
    bytes: []const u8,
    source: bool = false,
    at: usize = 0,

    pub fn next(it: *Utf8) ?u21 {
        if (it.at >= it.bytes.len) return null;
        const b = it.bytes[it.at];
        const n = std.unicode.utf8ByteSequenceLength(b) catch {
            it.at += 1;
            return 0xFFFD;
        };
        if (it.at + n > it.bytes.len) {
            it.at += 1;
            return 0xFFFD;
        }
        const bytes = it.bytes[it.at..][0..n];
        const cp = (if (it.source) std.unicode.wtf8Decode(bytes) else std.unicode.utf8Decode(bytes)) catch {
            it.at += 1;
            return 0xFFFD;
        };
        it.at += n;
        return cp;
    }
};
