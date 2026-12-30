//! The Python machine's heap: one caller-supplied byte arena addressed by `u32` offsets, as the
//! engine's heap is. Every object, from strings and lists to frames and bytecode, lives in it,
//! so the arena bytes and the machine's roots are the whole state of a run. Offset 0 denotes
//! no object.
//!
//! A cell starts with a 16-byte `Header` holding its kind, its class and its size, so the heap
//! can be walked from the first cell to `top`. Allocation bumps `top`. When the arena is full,
//! `alloc` returns `error.NeedGc`. The machine collects at its next safepoint and retries the
//! instruction (`gc.zig`), so an instruction mutates machine state only after its last
//! allocation.
//!
//! A cell is raw or traced. A raw cell (a string, bytes, an integer's limbs, bytecode, a hash
//! index) holds no references. A traced cell holds only `Value`s after its header, so the
//! collector reads every traced cell the same way.
//!
//! Values are NaN-boxed in a `u64`: a float, or a tagged word whose top 16 bits are `0xFFF9`
//! with a tag in bits 44 to 47 and a 44-bit payload. A NaN keeps its sign and payload unless its
//! top 16 bits are `0xFFF9`, where bit 48 clears, so no float collides with a tagged word.
const std = @import("std");
const assert = std.debug.assert;

pub const Tag = enum(u4) { special, boolean, int, ref };

const prefix: u64 = 0xFFF9 << 48;
const payload_bits = 44;
const payload_mask: u64 = (1 << payload_bits) - 1;

fn tagged(tag: Tag, payload: u64) u64 {
    assert(payload <= payload_mask);
    return prefix | (@as(u64, @backingInt(tag)) << payload_bits) | payload;
}

/// The smallest and largest integers a `Value` holds without a heap cell.
pub const min_small: i64 = -(1 << (payload_bits - 1));
pub const max_small: i64 = (1 << (payload_bits - 1)) - 1;

/// A Python value. `empty` marks an unbound local, a missing argument and a free table slot.
/// `dummy` marks a deleted set slot, as CPython's set marks it.
pub const Value = enum(u64) {
    none = tagged(.special, 0),
    not_implemented = tagged(.special, 1),
    ellipsis = tagged(.special, 2),
    empty = tagged(.special, 3),
    dummy = tagged(.special, 4),
    false = tagged(.boolean, 0),
    true = tagged(.boolean, 1),
    _,

    pub fn float(x: f64) Value {
        const raw: u64 = @bitCast(x);
        const bits = if (raw >> 48 == 0xFFF9) raw & ~(@as(u64, 1) << 48) else raw;
        assert(bits >> 48 != 0xFFF9);
        assert(std.math.isNan(x) or bits == raw);
        return @fromBackingInt(bits);
    }

    pub fn boolean(b: bool) Value {
        return if (b) .true else .false;
    }

    /// The integer as an immediate, or null when it needs a heap cell.
    pub fn small(n: anytype) ?Value {
        const i = std.math.cast(i64, n) orelse return null;
        if (i < min_small or i > max_small) return null;
        const bits: u64 = @bitCast(i);
        return @fromBackingInt(tagged(.int, bits & payload_mask));
    }

    pub fn ref(offset: u32) Value {
        assert(offset != 0);
        assert(offset % 8 == 0);
        return @fromBackingInt(tagged(.ref, offset));
    }

    pub fn isFloat(v: Value) bool {
        return @backingInt(v) >> 48 != 0xFFF9;
    }

    pub fn asFloat(v: Value) f64 {
        assert(v.isFloat());
        return @bitCast(@backingInt(v));
    }

    pub fn tag(v: Value) ?Tag {
        if (v.isFloat()) return null;
        const t: u4 = @truncate(@backingInt(v) >> payload_bits);
        assert(t <= @backingInt(Tag.ref));
        return @fromBackingInt(t);
    }

    pub fn isSmall(v: Value) bool {
        return v.tag() == .int;
    }

    pub fn asSmall(v: Value) i64 {
        assert(v.isSmall());
        const raw: u64 = @backingInt(v) & payload_mask;
        const shifted: i64 = @bitCast(raw << (64 - payload_bits));
        return shifted >> (64 - payload_bits);
    }

    pub fn isRef(v: Value) bool {
        return v.tag() == .ref;
    }

    pub fn asRef(v: Value) u32 {
        assert(v.isRef());
        return @truncate(@backingInt(v));
    }

    pub fn isBool(v: Value) bool {
        return v == .true or v == .false;
    }
};

comptime {
    assert(Value.small(max_small).?.asSmall() == max_small);
    assert(Value.small(min_small).?.asSmall() == min_small);
    assert(Value.small(max_small + 1) == null);
}

/// The layout of a cell. The kinds up to `raw` hold bytes, and the rest hold `Value`s.
pub const Kind = enum(u8) {
    str,
    bytes,
    bigint,
    raw,
    /// The backing store of a list or a table: `Value`s with no class.
    array,
    tuple,
    list,
    dict,
    set,
    frozenset,
    function,
    code,
    cell,
    class,
    instance,
    method,
    native,
    module,
    frame,
    generator,
    range,
    slice,
    iterator,
    property,
    staticmethod,
    classmethod,
    super,
    complex,
    exception,
    bytearray,
    /// An instance of a class that derives from `int`, `float` or `str`: the value and a dict.
    boxed,
    memoryview,
    /// A dict view: the dict and which of keys, values or items it shows.
    view,
    /// A weak reference: one value the collector does not mark, cleared to None when nothing
    /// else keeps its referent alive.
    weakcell,

    pub fn traced(k: Kind) bool {
        return @backingInt(k) > @backingInt(Kind.raw);
    }
};

/// The first 24 bytes of every cell. `size` counts the header and is a multiple of 8. `cls`
/// is the offset of the cell's class, or 0 for a backing store. `forward` belongs to the
/// collector. `id` is the cell's identity, assigned on first use, which survives the moves
/// of a collection. `link` is 0 except in a string view, where it names the buffer cell
/// that holds the view's bytes, and the collector traces and moves it.
pub const Header = extern struct {
    kind: Kind,
    mark: u8,
    flags: u16,
    size: u32,
    cls: u32,
    forward: u32,
    id: u32,
    link: u32,
};

comptime {
    assert(@sizeOf(Header) == 24);
}

/// A string: UTF-8 bytes, their count, the count of code points and the cached hash. The
/// bytes follow the cell, except in a view, whose `header.link` names a raw buffer cell.
/// A view holds the first `len` bytes of its buffer. Repeated concatenation appends to the
/// buffer's free tail and makes a new view, so no view's bytes ever change.
pub const Str = extern struct {
    header: Header,
    len: u32,
    chars: u32,
    hash: i64,
};

/// Bytes, or a raw buffer such as bytecode: `len` bytes follow the cell.
pub const Raw = extern struct {
    header: Header,
    len: u32,
    pad: u32,
    hash: i64,
};

/// An integer outside the immediate range: `len` little-endian `u64` limbs with no high zero.
pub const Big = extern struct {
    header: Header,
    len: u32,
    negative: u32,
};

comptime {
    assert(@sizeOf(Str) == 40);
    assert(@sizeOf(Raw) == 40);
    // A view reads its buffer's bytes at the offset where a string's own bytes start.
    assert(@sizeOf(Raw) == @sizeOf(Str));
    assert(@sizeOf(Big) == 32);
}

/// A string's flag: its hash is cached.
pub const hashed: u16 = 1;
/// A string's flag: it is interned, so equal interned strings share one cell.
pub const interned: u16 = 2;
/// A class's flag: its instances keep attributes in a dict, the last field of their cell.
pub const has_dict: u16 = 4;
/// A cell's flag: the cell is immutable after creation (a frozen set, a bytes cell).
pub const frozen: u16 = 8;
/// A frame's flag: a traceback or a Python value refers to it, so it outlives its return.
pub const escaped: u16 = 16;
/// A dict's flag: it is a class's dict, so a change to it clears the attribute cache.
pub const class_dict: u16 = 32;
/// A frame's flag: it is the innermost frame of a stopped thread, which only a thread switch
/// may run again. A switch clears it, so no two threads run one frame chain.
pub const parked: u16 = 64;
/// A function's flag: it stays unbound on a class, as a builtin function of a C module does.
pub const unbound: u16 = 128;
/// A cell's flag: a collection queued its finalizer, which runs once.
pub const finalized: u16 = 256;
/// An async generator's flag: it ran the firstiter hook, so the finalizer hook closes it.
pub const hooked: u16 = 512;
/// A frame's flags under tracing: its call was reported, its return was reported, and the
/// exception unwinding through it was reported.
pub const traced_call: u16 = 1024;
pub const traced_ret: u16 = 2048;
pub const traced_exc: u16 = 4096;
/// A frame's flags under tracing: `f_trace_opcodes` is set, and the current instruction's
/// 'opcode' event was reported.
pub const trace_opcodes: u16 = 8192;
pub const traced_op: u16 = 16384;
/// A set's flag: it may hold a key whose equality runs in Python, so native set algebra,
/// membership and inserts defer to the prelude. The flag stays set until the set dies.
pub const python_keys: u16 = 32768;

pub const Error = error{NeedGc};

pub const Heap = struct {
    /// The arena. Offsets index it, and the cells above `top` are free.
    bytes: []align(8) u8,
    top: u32,
    /// Allocation past this offset asks for a collection first, so a run touches about twice
    /// its live bytes of the arena instead of all of it. `relimit` moves it after each
    /// collection, and it never passes the arena's end.
    limit: u32,
    /// The size of the allocation that last met the limit, which the next limit makes room for.
    wanted: u32 = 0,
    /// The last identity handed out.
    ids: u32 = 0,
    /// The cells below `old` survived two collections, so a minor collection reads them as
    /// roots and leaves them in place (`gc.zig`). The cells between `old` and `aged` survived
    /// one. Cells above `aged` are newer than the last collection.
    old: u32 = first,
    aged: u32 = first,
    /// The free bytes the last full collection left, and whether old cells have filled half
    /// of them, so the next collection is a full one.
    room: u32 = 0,
    full_due: bool = false,
    /// The last collection was a minor one.
    minor: bool = false,
    /// Frames that returned with cells above them, so `top` could not drop below them, kept
    /// by size for the next frame of that size. Nothing refers to them, and a collection,
    /// which frees them, empties the table.
    frames: [frame_slots]u32 = @splat(0),
    /// The bytes of the kept frames that `allocUninit` gave again and of the frames that
    /// `dropFrame` took from the top, for `written`.
    reused: u64 = 0,

    pub const frame_slots = 16;

    /// The cell's identity, assigned on first use.
    pub fn identity(h: *Heap, offset: u32) u32 {
        const hd = h.header(offset);
        if (hd.id == 0) {
            h.ids +%= 1;
            if (h.ids == 0) h.ids = 1;
            hd.id = h.ids;
        }
        return hd.id;
    }

    pub const first: u32 = 8;

    pub fn init(buffer: []align(8) u8) Heap {
        assert(buffer.len >= 4096);
        assert(buffer.len <= std.math.maxInt(u32));
        return .{ .bytes = buffer, .top = first, .limit = @intCast(@min(buffer.len, initial_limit)) };
    }

    /// The first limit, and the least room a collection leaves above the live cells. The
    /// prelude leaves about 2 MB live, so a small script touches about 6 MB of the arena. A
    /// collection's cost follows its live cells and the cells allocated since the last one,
    /// so a smaller room adds collections of small heaps at little cost.
    const initial_limit = 4 << 20;
    const least_room = 4 << 20;

    /// After a collection, allow growth to twice the live bytes, with at least `least_room`
    /// and the last refused allocation's size of room above them.
    pub fn relimit(h: *Heap) void {
        const live: u64 = h.top;
        const room = @max(live, least_room, @as(u64, h.wanted) * 2);
        h.limit = @intCast(@min(h.bytes.len, live + room));
        h.wanted = 0;
        assert(h.limit >= h.top);
        assert(h.limit <= h.bytes.len);
    }

    /// Allocates a cell of `size` bytes, header included, rounded up to 8. The payload is
    /// zeroed, so a traced cell starts with every field as float zero, which callers then
    /// set before any collection reads them. A string's text is the caller's to write before
    /// the next allocation, so only its fields and its last word, which holds the padding,
    /// start zeroed.
    pub fn alloc(h: *Heap, kind_: Kind, cls: u32, size: u32) Error!u32 {
        const offset = try h.bump(kind_, cls, size);
        const hd = h.header(offset);
        assert(hd.size >= size);
        if (kind_ == .str) {
            @memset(h.bytes[offset + hd.size - 8 ..][0..8], 0);
            @memset(h.bytes[offset + @sizeOf(Header) ..][0 .. @sizeOf(Str) - @sizeOf(Header)], 0);
            return offset;
        }
        @memset(h.bytes[offset + @sizeOf(Header) ..][0 .. hd.size - @sizeOf(Header)], 0);
        return offset;
    }

    /// Allocates a cell of `size` bytes with its header set and its payload as the arena
    /// left it, for a caller that writes every payload byte before the next allocation.
    fn bump(h: *Heap, kind_: Kind, cls: u32, size: u32) Error!u32 {
        assert(size >= @sizeOf(Header));
        const rounded = std.mem.alignForward(u32, size, 8);
        if (h.top > h.limit or rounded > h.limit - h.top) {
            h.wanted = rounded;
            return error.NeedGc;
        }
        const offset = h.top;
        h.top += rounded;
        h.header(offset).* = .{ .kind = kind_, .mark = 0, .flags = 0, .size = rounded, .cls = cls, .forward = 0, .id = 0, .link = 0 };
        assert(h.top <= h.bytes.len);
        return offset;
    }

    /// `bump` for the machine's quick instructions, which take the slow path instead of
    /// asking for a collection: null leaves the heap as it was.
    pub inline fn tryBump(h: *Heap, kind_: Kind, cls: u32, size: u32) ?u32 {
        assert(size % 8 == 0);
        if (h.top > h.limit or size > h.limit - h.top) return null;
        const offset = h.top;
        h.top += size;
        h.header(offset).* = .{ .kind = kind_, .mark = 0, .flags = 0, .size = size, .cls = cls, .forward = 0, .id = 0, .link = 0 };
        assert(h.top <= h.bytes.len);
        return offset;
    }

    /// Allocates a traced cell of `count` values without writing them. The caller sets every
    /// value a collection reads before the next allocation: a frame sets those below its stack
    /// pointer, and the collector reads no value above it.
    pub fn allocUninit(h: *Heap, kind_: Kind, cls: u32, count: u32) Error!u32 {
        assert(kind_ == .frame);
        assert(count <= (std.math.maxInt(u32) - 64) / 8);
        const rounded: u32 = @sizeOf(Header) + count * 8;
        if (h.takeFrame(rounded, cls)) |offset| {
            h.reused += rounded;
            return offset;
        }
        if (h.top > h.limit or rounded > h.limit - h.top) {
            h.wanted = rounded;
            return error.NeedGc;
        }
        const offset = h.top;
        h.top += rounded;
        h.header(offset).* = .{ .kind = kind_, .mark = 0, .flags = 0, .size = rounded, .cls = cls, .forward = 0, .id = 0, .link = 0 };
        assert(h.top <= h.bytes.len);
        return offset;
    }

    /// A count that an instruction raises by the size of each cell it allocates. `top` alone
    /// follows where collections fell, since they decide which frames are kept or dropped.
    pub fn written(h: *const Heap) u64 {
        return h.top + h.reused;
    }

    /// Gives the frame at `offset`, the newest cell, back to the heap.
    pub fn dropFrame(h: *Heap, offset: u32) void {
        assert(h.kind(offset) == .frame);
        assert(offset + h.header(offset).size == h.top);
        h.reused += h.top - offset;
        h.top = offset;
    }

    /// Keeps the frame at `offset`, which returned and which nothing refers to, for the next
    /// frame of its size. It lies below `top`, so no later drop of `top` passes it.
    pub fn keepFrame(h: *Heap, offset: u32) void {
        const hd = h.header(offset);
        assert(hd.kind == .frame);
        assert(offset + hd.size < h.top);
        h.frames[(hd.size >> 3) % frame_slots] = offset;
    }

    /// A kept frame of `size` bytes with its header reset as `allocUninit` sets it, or null.
    pub inline fn takeFrame(h: *Heap, size: u32, cls: u32) ?u32 {
        const slot = &h.frames[(size >> 3) % frame_slots];
        const offset = slot.*;
        if (offset == 0) return null;
        const hd = h.header(offset);
        assert(hd.kind == .frame);
        if (hd.size != size) return null;
        slot.* = 0;
        hd.* = .{ .kind = .frame, .mark = 0, .flags = 0, .size = size, .cls = cls, .forward = 0, .id = 0, .link = 0 };
        return offset;
    }

    /// Shrinks the last cell allocated, a raw one at `offset`, to `size` bytes with its
    /// header, and gives the rest back to the heap. The bytes past `size` in the new last
    /// word become zero, as `alloc` leaves them.
    pub fn shrinkLast(h: *Heap, offset: u32, size: u32) void {
        const hd = h.header(offset);
        assert(!hd.kind.traced());
        assert(offset + hd.size == h.top);
        const rounded = std.mem.alignForward(u32, size, 8);
        assert(rounded <= hd.size);
        @memset(h.bytes[offset + size .. offset + rounded], 0);
        hd.size = rounded;
        h.top = offset + rounded;
    }

    /// Allocates a traced cell of `count` values, each set to `fill`.
    pub fn allocValues(h: *Heap, kind_: Kind, cls: u32, count: u32, fill: Value) Error!u32 {
        assert(kind_.traced());
        if (count > (std.math.maxInt(u32) - 64) / 8) return error.NeedGc;
        const offset = try h.bump(kind_, cls, @sizeOf(Header) + count * 8);
        @memset(h.values(offset), fill);
        return offset;
    }

    pub inline fn header(h: *const Heap, offset: u32) *Header {
        assert(offset >= first);
        assert(offset < h.top);
        return @ptrCast(@alignCast(&h.bytes[offset]));
    }

    pub inline fn kind(h: *const Heap, offset: u32) Kind {
        return h.header(offset).kind;
    }

    /// The values of a traced cell.
    pub inline fn values(h: *const Heap, offset: u32) []Value {
        const hd = h.header(offset);
        assert(hd.kind.traced());
        const count = (hd.size - @sizeOf(Header)) / 8;
        // A cell without values may end at the heap's last byte, which no index names.
        const base: [*]Value = @ptrCast(@alignCast(h.bytes[offset + @sizeOf(Header) ..].ptr));
        return base[0..count];
    }

    pub inline fn field(h: *const Heap, offset: u32, index: u32) *Value {
        const all = h.values(offset);
        assert(index < all.len);
        return &all[index];
    }

    pub inline fn str(h: *const Heap, offset: u32) *Str {
        assert(h.kind(offset) == .str);
        return @ptrCast(@alignCast(&h.bytes[offset]));
    }

    /// The UTF-8 text of a string cell. It moves at the next collection.
    pub inline fn text(h: *const Heap, offset: u32) []u8 {
        const s = h.str(offset);
        const base = if (s.header.link == 0) offset else s.header.link;
        return h.bytes[base + @sizeOf(Str) ..][0..s.len];
    }

    pub inline fn raw(h: *const Heap, offset: u32) *Raw {
        const k = h.kind(offset);
        assert(k == .bytes or k == .raw);
        return @ptrCast(@alignCast(&h.bytes[offset]));
    }

    /// The bytes of a bytes or raw cell. They move at the next collection.
    pub inline fn data(h: *const Heap, offset: u32) []u8 {
        const r = h.raw(offset);
        return h.bytes[offset + @sizeOf(Raw) ..][0..r.len];
    }

    pub fn big(h: *const Heap, offset: u32) *Big {
        assert(h.kind(offset) == .bigint);
        return @ptrCast(@alignCast(&h.bytes[offset]));
    }

    pub fn limbs(h: *const Heap, offset: u32) []u64 {
        const b = h.big(offset);
        const base: [*]u64 = @ptrCast(@alignCast(&h.bytes[offset + @sizeOf(Big)]));
        return base[0..b.len];
    }

    /// Allocates a string cell holding `bytes`, which must be valid UTF-8.
    pub fn newStr(h: *Heap, cls: u32, bytes: []const u8, chars: u32) Error!u32 {
        assert(bytes.len <= std.math.maxInt(u32) - 64);
        const offset = try h.alloc(.str, cls, @intCast(@sizeOf(Str) + bytes.len));
        const s = h.str(offset);
        s.len = @intCast(bytes.len);
        s.chars = chars;
        s.hash = 0;
        @memcpy(h.text(offset), bytes);
        return offset;
    }

    /// Allocates a bytes or raw cell of `len` bytes, zeroed.
    pub fn newRaw(h: *Heap, kind_: Kind, cls: u32, len: u32) Error!u32 {
        assert(kind_ == .bytes or kind_ == .raw);
        assert(len <= std.math.maxInt(u32) - 64);
        const offset = try h.alloc(kind_, cls, @sizeOf(Raw) + len);
        h.raw(offset).len = len;
        return offset;
    }

    /// Allocates an integer cell of `count` limbs, zeroed, for the caller to fill and trim.
    pub fn newBig(h: *Heap, cls: u32, count: u32, negative: bool) Error!u32 {
        assert(count <= std.math.maxInt(u32) / 16);
        const offset = try h.alloc(.bigint, cls, @sizeOf(Big) + count * 8);
        const b = h.big(offset);
        b.len = count;
        b.negative = @intFromBool(negative);
        return offset;
    }

    /// Allocates an integer cell of `count` limbs without zeroing them, for a caller that
    /// writes every limb before the next allocation. A collection never reads the limbs.
    pub fn newBigUninit(h: *Heap, cls: u32, count: u32, negative: bool) Error!u32 {
        assert(count <= std.math.maxInt(u32) / 16);
        const offset = try h.bump(.bigint, cls, @sizeOf(Big) + count * 8);
        assert(h.header(offset).size == @sizeOf(Big) + count * 8);
        const b = h.big(offset);
        b.len = count;
        b.negative = @intFromBool(negative);
        return offset;
    }

    /// Bytes still free above `top`.
    /// The bytes that can be allocated before the next collection.
    pub fn free(h: *const Heap) u32 {
        assert(h.top <= h.bytes.len);
        assert(h.limit <= h.bytes.len);
        return h.limit -| h.top;
    }
};
