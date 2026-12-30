//! The LZMA decoder behind the packed standard library (`imports.zig`) and `_lzma`
//! (`nat_lzma.zig`): LZMA1 symbols and the LZMA2 chunks that carry them.
//!
//! The input comes from the guest. The output list is the dictionary, so a match copies from
//! bytes the list holds and there is no window to wrap. The decoder checks each distance
//! against the bytes since the dictionary's start and against the dictionary's size, each
//! input read against the input's end, and each output byte against `cap` before it grows
//! the list. Bad bytes return an error and never reach an assertion.
//!
//! The range decoder renormalizes after each bit rather than before it, so a finished stream
//! has read exactly its own bytes.
const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;

/// Why a decode stopped early: the input ended, the bytes are invalid, or the output passed
/// `cap` or could not grow.
pub const Error = error{ More, Corrupt, OutOfMemory };

/// The literal coder's properties. `lc + lp` is at most 4 in LZMA2 and in liblzma's LZMA1.
pub const Props = struct {
    lc: u4,
    lp: u3,
    pb: u3,

    /// The properties a stream's byte packs as `(pb * 5 + lp) * 9 + lc`, or null.
    pub fn unpack(byte: u8) ?Props {
        if (byte >= 9 * 5 * 5) return null;
        const p: Props = .{
            .lc = @intCast(byte % 9),
            .lp = @intCast(byte / 9 % 5),
            .pb = @intCast(byte / 45),
        };
        assert(p.lc <= 8);
        assert(p.pb <= 4);
        return if (@as(u8, p.lc) + p.lp > max_literal_bits) null else p;
    }
};

const max_literal_bits = 4;
const states = 12;
const max_pos_states = 16;
const prob_init: u16 = 1024;
/// Distances from this slot on take direct bits and four aligned bits.
const direct_slot = 14;
/// The distance that marks the end of a stream.
const end_distance = std.math.maxInt(u32);

/// The range decoder over a slice of the input.
const Range = struct {
    src: []const u8,
    at: usize,
    range: u32 = 0xFFFF_FFFF,
    code: u32,

    fn init(src: []const u8) Error!Range {
        if (src.len == 0) return error.More;
        if (src[0] != 0) return error.Corrupt;
        if (src.len < 5) return error.More;
        return .{ .src = src, .at = 5, .code = std.mem.readInt(u32, src[1..5], .big) };
    }

    inline fn normalize(r: *Range) Error!void {
        if (r.range >= 1 << 24) return;
        if (r.at >= r.src.len) return error.More;
        r.range <<= 8;
        r.code = r.code << 8 | r.src[r.at];
        r.at += 1;
    }

    inline fn bit(r: *Range, prob: *u16) Error!u1 {
        const bound = (r.range >> 11) * prob.*;
        const one = r.code >= bound;
        if (one) {
            prob.* -= prob.* >> 5;
            r.code -= bound;
            r.range -= bound;
        } else {
            prob.* += (2048 - prob.*) >> 5;
            r.range = bound;
        }
        try r.normalize();
        return @intFromBool(one);
    }

    /// `count` bits of equal probability, the highest first.
    fn direct(r: *Range, count: u32) Error!u32 {
        assert(count <= 26);
        var out: u32 = 0;
        for (0..count) |_| {
            r.range >>= 1;
            const one = r.code >= r.range;
            if (one) r.code -= r.range;
            out = out << 1 | @intFromBool(one);
            try r.normalize();
        }
        assert(out >> @intCast(count) == 0);
        return out;
    }

    /// A number from the bit tree `probs`, whose length is two to the count of its bits.
    fn tree(r: *Range, probs: []u16) Error!u32 {
        assert(std.math.isPowerOfTwo(probs.len));
        var m: u32 = 1;
        while (m < probs.len) m = m << 1 | try r.bit(&probs[m]);
        assert(m < 2 * probs.len);
        return m - @as(u32, @intCast(probs.len));
    }

    /// A number of `bits` bits from the tree at `probs[1..]`, the lowest bit first.
    fn reverse(r: *Range, probs: []u16, bits: u5) Error!u32 {
        assert(probs.len >= @as(usize, 1) << bits);
        var m: u32 = 1;
        var out: u32 = 0;
        for (0..bits) |i| {
            const b: u32 = try r.bit(&probs[m]);
            m = m << 1 | b;
            out |= b << @intCast(i);
        }
        assert(out >> bits == 0);
        return out;
    }
};

/// The models of a match's length, less the shortest one.
const Length = struct {
    choice: [2]u16 = @splat(prob_init),
    low: [max_pos_states][8]u16 = @splat(@splat(prob_init)),
    mid: [max_pos_states][8]u16 = @splat(@splat(prob_init)),
    high: [256]u16 = @splat(prob_init),

    fn decode(l: *Length, r: *Range, pos_state: u32) Error!u32 {
        assert(pos_state < max_pos_states);
        if (try r.bit(&l.choice[0]) == 0) return r.tree(&l.low[pos_state]);
        if (try r.bit(&l.choice[1]) == 0) return 8 + try r.tree(&l.mid[pos_state]);
        return 16 + try r.tree(&l.high);
    }
};

/// The adaptive probabilities, the last distances and the state of the last symbols.
const Model = struct {
    literal: [1 << max_literal_bits][0x300]u16 = @splat(@splat(prob_init)),
    is_match: [states][max_pos_states]u16 = @splat(@splat(prob_init)),
    is_rep: [states]u16 = @splat(prob_init),
    is_rep0: [states]u16 = @splat(prob_init),
    is_rep1: [states]u16 = @splat(prob_init),
    is_rep2: [states]u16 = @splat(prob_init),
    is_long: [states][max_pos_states]u16 = @splat(@splat(prob_init)),
    slot: [4][64]u16 = @splat(@splat(prob_init)),
    /// The reverse trees of the distance slots below `direct_slot`, one after another.
    distance: [128]u16 = @splat(prob_init),
    alignment: [16]u16 = @splat(prob_init),
    len: Length = .{},
    rep_len: Length = .{},
    state: u8 = 0,
    reps: [4]u32 = @splat(0),
};

const Step = enum { more, end };

/// A decoder that appends to `out`. The caller sets `cap`, the most bytes `out` may hold.
pub const Decoder = struct {
    gpa: Allocator,
    out: *std.ArrayList(u8),
    cap: usize,
    props: Props,
    /// The farthest distance a match may reach.
    dict_size: u32,
    /// The index in `out` where the dictionary starts.
    base: usize,
    model: *Model,

    /// A decoder whose dictionary starts at the end of `out`. `deinit` frees its model.
    pub fn init(
        gpa: Allocator,
        out: *std.ArrayList(u8),
        options: struct { props: Props, dict_size: u32, cap: usize },
    ) error{OutOfMemory}!Decoder {
        assert(out.items.len <= options.cap);
        assert(@as(u8, options.props.lc) + options.props.lp <= max_literal_bits);
        const model = try gpa.create(Model);
        model.* = .{};
        return .{
            .gpa = gpa,
            .out = out,
            .cap = options.cap,
            .props = options.props,
            .dict_size = options.dict_size,
            .base = out.items.len,
            .model = model,
        };
    }

    pub fn deinit(d: *Decoder) void {
        d.gpa.destroy(d.model);
        d.* = undefined;
    }

    /// Decodes an LZMA1 stream at the start of `src` and returns the bytes it took. The
    /// stream ends after `size` bytes, which an end marker may follow, or without a size at
    /// its end marker. On an error, `out` keeps the bytes decoded so far.
    pub fn lzma1(d: *Decoder, src: []const u8, size: ?u64) Error!usize {
        var r = try Range.init(src);
        if (size) |n| {
            try d.symbols(&r, n);
            // A finished range coder holds 0, as liblzma's `rc_is_finished` checks.
            if (r.code != 0 and try d.step(&r) == .more) return error.Corrupt;
        } else {
            // Each turn appends a byte, or ends the stream.
            while (try d.step(&r) == .more) {}
        }
        assert(r.at <= src.len);
        return r.at;
    }

    /// Decodes literals and matches of `size` bytes in all.
    fn symbols(d: *Decoder, r: *Range, size: u64) Error!void {
        const start = d.out.items.len;
        // Each turn appends a byte, or returns.
        while (d.out.items.len - start < size) {
            if (try d.step(r) == .end) return error.Corrupt;
        }
        if (d.out.items.len - start > size) return error.Corrupt;
        assert(d.out.items.len >= start);
    }

    /// Decodes LZMA2 chunks at the start of `src` up to their end marker and returns the
    /// bytes they took. On an error, `out` keeps the bytes decoded so far.
    pub fn lzma2(d: *Decoder, src: []const u8) Error!usize {
        var at: usize = 0;
        // The first chunk starts a dictionary, and the first coded one of each dictionary sets
        // the properties.
        var fresh = true;
        var bare = true;
        // Each turn takes at least one byte of `src`, or returns.
        while (at < src.len) {
            const control = src[at];
            at += 1;
            if (control == 0) return at;
            if (control > 2 and control < 0x80) return error.Corrupt;
            const resets = control == 1 or control >= 0xE0;
            if (fresh and !resets) return error.Corrupt;
            if (resets) {
                d.base = d.out.items.len;
                bare = true;
            }
            fresh = false;
            if (control < 0x80) {
                at += try d.stored(src[at..]);
                continue;
            }
            const head: usize = if (control >= 0xC0) 5 else 4;
            if (src.len - at < head) return error.More;
            const size = (@as(u32, control & 0x1F) << 16) + readBig(src[at..]) + 1;
            const coded = readBig(src[at + 2 ..]) + 1;
            if (control >= 0xC0) d.props = Props.unpack(src[at + 4]) orelse return error.Corrupt;
            if (bare and control < 0xC0) return error.Corrupt;
            bare = false;
            if (control >= 0xA0) d.model.* = .{};
            at += head;
            const whole = src.len - at >= coded;
            const chunk = src[at..][0..if (whole) coded else src.len - at];
            var r = Range.init(chunk) catch |e| return if (whole) error.Corrupt else e;
            d.symbols(&r, size) catch |e|
                return if (e == error.More and whole) error.Corrupt else e;
            if (r.at != coded or r.code != 0) return error.Corrupt;
            at += r.at;
        }
        assert(at == src.len);
        return error.More;
    }

    /// Copies a chunk stored without compression and returns the bytes it took.
    fn stored(d: *Decoder, src: []const u8) Error!usize {
        if (src.len < 2) return error.More;
        const size: usize = readBig(src) + 1;
        const n = @min(size, src.len - 2);
        try d.reserve(n);
        d.out.appendSliceAssumeCapacity(src[2..][0..n]);
        if (n < size) return error.More;
        return 2 + size;
    }

    fn readBig(src: []const u8) u32 {
        assert(src.len >= 2);
        return std.mem.readInt(u16, src[0..2], .big);
    }

    /// Makes room for `n` more bytes, which `cap` must allow.
    inline fn reserve(d: *Decoder, n: usize) Error!void {
        assert(d.out.items.len <= d.cap);
        if (n > d.cap - d.out.items.len) return error.OutOfMemory;
        try d.out.ensureUnusedCapacity(d.gpa, n);
    }

    /// Decodes one literal or match.
    fn step(d: *Decoder, r: *Range) Error!Step {
        const m = d.model;
        const pos = d.out.items.len - d.base;
        const pos_state: u32 = @intCast(pos & ((@as(u32, 1) << d.props.pb) - 1));
        const s = m.state;
        assert(s < states);
        if (try r.bit(&m.is_match[s][pos_state]) == 0) {
            try d.literal(r, pos);
            m.state = if (s < 4) 0 else if (s < 10) s - 3 else s - 6;
            return .more;
        }
        if (try r.bit(&m.is_rep[s]) == 0) {
            const len = try m.len.decode(r, pos_state);
            const far = try d.distance(r, len);
            if (far == end_distance) return if (r.code == 0) .end else error.Corrupt;
            // The literal writes in place, so it must not read the array it fills.
            const last = m.reps;
            m.reps = .{ far, last[0], last[1], last[2] };
            m.state = if (s < 7) 7 else 10;
            try d.copy(len + 2);
            return .more;
        }
        if (try r.bit(&m.is_rep0[s]) == 0) {
            if (try r.bit(&m.is_long[s][pos_state]) == 0) {
                m.state = if (s < 7) 9 else 11;
                try d.copy(1);
                return .more;
            }
        } else {
            const at: u8 = if (try r.bit(&m.is_rep1[s]) == 0) 1 else 2 + @as(u8, try r.bit(&m.is_rep2[s]));
            const far = m.reps[at];
            var i = at;
            while (i > 0) : (i -= 1) m.reps[i] = m.reps[i - 1];
            m.reps[0] = far;
        }
        const len = try m.rep_len.decode(r, pos_state);
        m.state = if (s < 7) 8 else 11;
        try d.copy(len + 2);
        return .more;
    }

    fn literal(d: *Decoder, r: *Range, pos: usize) Error!void {
        const m = d.model;
        const items = d.out.items;
        const before: u32 = if (pos == 0) 0 else items[items.len - 1];
        const low: u32 = @intCast(pos & ((@as(u32, 1) << d.props.lp) - 1));
        const row = (low << d.props.lc) + (before >> @intCast(8 - @as(u8, d.props.lc)));
        const probs = &m.literal[row];
        var symbol: u32 = 1;
        if (m.state >= 7) {
            // After a match, the byte at the last distance predicts this one, up to the
            // first bit that differs.
            const back = try d.reach(m.reps[0]);
            var guess: u32 = items[items.len - back];
            while (symbol < 0x100) {
                const g = guess >> 7 & 1;
                guess <<= 1;
                const b = try r.bit(&probs[((1 + g) << 8) + symbol]);
                symbol = symbol << 1 | b;
                if (g != b) break;
            }
        }
        while (symbol < 0x100) symbol = symbol << 1 | try r.bit(&probs[symbol]);
        try d.reserve(1);
        d.out.appendAssumeCapacity(@truncate(symbol));
    }

    /// The distance of a new match of length `len + 2`, less one.
    fn distance(d: *Decoder, r: *Range, len: u32) Error!u32 {
        const m = d.model;
        const slot = try r.tree(&m.slot[@min(len, 3)]);
        assert(slot < 64);
        if (slot < 4) return slot;
        const bits: u5 = @intCast((slot >> 1) - 1);
        const high = (2 | (slot & 1)) << bits;
        // The tree of a slot starts one index before its first model, which index 1 names.
        if (slot < direct_slot) return high + try r.reverse(m.distance[high - slot ..], bits);
        const mid = try r.direct(bits - 4) << 4;
        return high + mid + try r.reverse(&m.alignment, 4);
    }

    /// The distance that `far` names, checked against the dictionary.
    inline fn reach(d: *const Decoder, far: u32) Error!usize {
        if (far >= d.dict_size or far >= d.out.items.len - d.base) return error.Corrupt;
        return @as(usize, far) + 1;
    }

    /// Appends `len` bytes from the last distance back. A copy may read bytes it wrote.
    fn copy(d: *Decoder, len: u32) Error!void {
        assert(len >= 1);
        assert(len <= 273);
        const back = try d.reach(d.model.reps[0]);
        try d.reserve(len);
        const from = d.out.items.len - back;
        const to = d.out.addManyAsSliceAssumeCapacity(len);
        const all = d.out.items;
        if (back >= len) {
            @memcpy(to, all[from..][0..len]);
        } else for (to, from..) |*b, i| b.* = all[i];
        assert(all.len <= d.cap);
    }
};
