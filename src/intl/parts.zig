//! The parts of a formatted value (ECMA-402 15.5.4, PartitionNumberPattern), in fixed
//! buffers: a part is a type and a span of the text. A formatter that runs out of room
//! reports `full`, and the caller refuses the value instead of writing a cut result.

const std = @import("std");
const assert = std.debug.assert;

pub const Type = enum(u8) {
    literal,
    integer,
    group,
    decimal,
    fraction,
    minusSign,
    plusSign,
    percentSign,
    currency,
    unit,
    compact,
    exponentSeparator,
    exponentMinusSign,
    exponentInteger,
    nan,
    infinity,
    approximatelySign,
    // PluralRules and the formatters ported later name their own types after these.
    element,
    day,
    month,
    year,
    weekday,
    era,
    dayPeriod,
    hour,
    minute,
    second,
    fractionalSecond,
    timeZoneName,
    relatedYear,
    yearName,
};

/// Where a part of a range comes from (formatRangeToParts' `source`).
pub const Source = enum(u2) { none, startRange, endRange, shared };

pub const Part = struct { ty: Type, start: u16, len: u16, src: Source = .none };

pub const max_text = 8192;
pub const max_items = 768;

pub const Parts = struct {
    text: [max_text]u8 = undefined,
    used: u16 = 0,
    items: [max_items]Part = undefined,
    n: u16 = 0,
    full: bool = false,

    pub fn value(p: *const Parts, i: u32) []const u8 {
        assert(i < p.n);
        const it = p.items[i];
        assert(it.start + it.len <= p.used);
        return p.text[it.start..][0..it.len];
    }

    /// Appends a part. An empty value adds nothing, and a literal joins a literal before it.
    pub fn push(p: *Parts, ty: Type, v: []const u8) void {
        p.pushFrom(ty, v, .none);
    }

    pub fn pushFrom(p: *Parts, ty: Type, v: []const u8, src: Source) void {
        if (v.len == 0) return;
        if (v.len > max_text - p.used or p.n == max_items) {
            p.full = true;
            return;
        }
        @memcpy(p.text[p.used..][0..v.len], v);
        const joins = ty == .literal and p.n > 0 and p.items[p.n - 1].ty == .literal and
            p.items[p.n - 1].src == src and p.items[p.n - 1].start + p.items[p.n - 1].len == p.used;
        if (joins) {
            p.items[p.n - 1].len += @intCast(v.len);
        } else {
            p.items[p.n] = .{ .ty = ty, .start = p.used, .len = @intCast(v.len), .src = src };
            p.n += 1;
        }
        p.used += @intCast(v.len);
        assert(p.used <= max_text);
    }

    pub fn extend(p: *Parts, other: *const Parts) void {
        var i: u32 = 0;
        while (i < other.n) : (i += 1) p.pushFrom(other.items[i].ty, other.value(i), other.items[i].src);
        if (other.full) p.full = true;
    }

    /// Appends parts `from` up to `to` of `other`, each marked with `src`.
    pub fn extendRange(p: *Parts, other: *const Parts, from: u32, to: u32, src: Source) void {
        assert(from <= to);
        assert(to <= other.n);
        var i = from;
        while (i < to) : (i += 1) p.pushFrom(other.items[i].ty, other.value(i), src);
    }

    pub fn has(p: *const Parts, ty: Type) bool {
        for (p.items[0..p.n]) |it| if (it.ty == ty) return true;
        return false;
    }

    pub fn index(p: *const Parts, ty: Type) ?u32 {
        for (p.items[0..p.n], 0..) |it, i| if (it.ty == ty) return @intCast(i);
        return null;
    }

    /// Removes part `i`.
    pub fn remove(p: *Parts, i: u32) void {
        assert(i < p.n);
        std.mem.copyForwards(Part, p.items[i .. p.n - 1], p.items[i + 1 .. p.n]);
        p.n -= 1;
    }

    /// Inserts a part at `i` whose text goes to the end of the buffer.
    pub fn insert(p: *Parts, i: u32, ty: Type, v: []const u8) void {
        assert(i <= p.n);
        if (v.len > max_text - p.used or p.n == max_items) {
            p.full = true;
            return;
        }
        @memcpy(p.text[p.used..][0..v.len], v);
        std.mem.copyBackwards(Part, p.items[i + 1 .. p.n + 1], p.items[i..p.n]);
        p.items[i] = .{ .ty = ty, .start = p.used, .len = @intCast(v.len) };
        p.n += 1;
        p.used += @intCast(v.len);
    }

    /// Replaces the value of part `i`.
    pub fn set(p: *Parts, i: u32, v: []const u8) void {
        assert(i < p.n);
        if (v.len > max_text - p.used) {
            p.full = true;
            return;
        }
        @memcpy(p.text[p.used..][0..v.len], v);
        p.items[i].start = p.used;
        p.items[i].len = @intCast(v.len);
        p.used += @intCast(v.len);
    }

    pub fn writeText(p: *const Parts, w: *std.Io.Writer) std.Io.Writer.Error!void {
        var i: u32 = 0;
        while (i < p.n) : (i += 1) try w.writeAll(p.value(i));
    }

    /// The parts as `type U+0002 value` joined by U+0001, with `type U+0003 source` for a range.
    pub fn writeEncoded(p: *const Parts, w: *std.Io.Writer) std.Io.Writer.Error!void {
        var i: u32 = 0;
        while (i < p.n) : (i += 1) {
            if (i > 0) try w.writeByte(1);
            try w.writeAll(@tagName(p.items[i].ty));
            if (p.items[i].src != .none) try w.print("\x03{s}", .{@tagName(p.items[i].src)});
            try w.writeByte(2);
            try w.writeAll(p.value(i));
        }
    }

    pub fn textEql(a: *const Parts, b: *const Parts) bool {
        var wa: [max_text]u8 = undefined;
        var wb: [max_text]u8 = undefined;
        var x: std.Io.Writer = .fixed(&wa);
        var y: std.Io.Writer = .fixed(&wb);
        a.writeText(&x) catch return false;
        b.writeText(&y) catch return false;
        return std.mem.eql(u8, x.buffered(), y.buffered());
    }
};
