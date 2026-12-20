//! formatRange and formatRangeToParts (ECMA-402 16.5.8, PartitionNumberRangePattern), the
//! way ICU's range formatter with its default collapse (auto) and identity fallback
//! (approximately) builds them. A formatted number splits into ICU's modifiers: the outer one
//! (a unit's or currency name's text), the middle one (sign, symbol, percent sign, compact
//! affix) and the number with its exponent.
//!
//! Ported from djs's `format_range_parts` in `number.rs` (nanocode 3696f9d0, MIT or
//! Apache-2.0, Copyright Earendil Inc).

const std = @import("std");
const assert = std.debug.assert;
const decimal = @import("decimal.zig");
const numfmt = @import("numfmt.zig");
const parts_mod = @import("parts.zig");
const plural = @import("plural.zig");
const spec_mod = @import("spec.zig");

const Parts = parts_mod.Parts;
const Type = parts_mod.Type;
const Ctx = spec_mod.Ctx;
const Fault = spec_mod.Fault;

fn eql(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, a, b);
}

fn isNumber(t: Type) bool {
    return switch (t) {
        .integer, .group, .decimal, .fraction, .nan, .infinity, .exponentSeparator, .exponentMinusSign, .exponentInteger => true,
        else => false,
    };
}

/// Part indexes: outer prefix [0, a), middle prefix [a, b), number [b, c), middle suffix
/// [c, d), outer suffix [d, n). `inner` counts the exponent's characters.
const Layers = struct { a: u32, b: u32, c: u32, d: u32, n: u32, inner: u32 };

fn layers(p: *const Parts, has_outer: bool) Layers {
    var first: u32 = 0;
    var last: u32 = 0;
    var found = false;
    var inner: u32 = 0;
    var i: u32 = 0;
    while (i < p.n) : (i += 1) if (isNumber(p.items[i].ty)) {
        if (!found) first = i;
        found = true;
        last = i + 1;
        const ty = p.items[i].ty;
        if (ty == .exponentSeparator or ty == .exponentMinusSign or ty == .exponentInteger)
            inner += @intCast(std.unicode.utf8CountCodepoints(p.value(i)) catch 0);
    };
    var l: Layers = .{ .a = 0, .b = first, .c = last, .d = p.n, .n = p.n, .inner = inner };
    const outer = struct {
        fn is(q: *const Parts, k: u32, on: bool) bool {
            return on and (q.items[k].ty == .unit or q.items[k].ty == .currency);
        }
    };
    i = first;
    while (i > 0) {
        i -= 1;
        if (!outer.is(p, i, has_outer)) continue;
        l.a = i + 1;
        while (l.a < first and p.items[l.a].ty == .literal) l.a += 1;
        break;
    }
    i = last;
    while (i < p.n) : (i += 1) if (outer.is(p, i, has_outer)) {
        l.d = i;
        while (l.d > last and p.items[l.d - 1].ty == .literal) l.d -= 1;
        break;
    };
    assert(l.a <= l.b);
    assert(l.c <= l.d);
    return l;
}

fn textOf(p: *const Parts, from: u32, to: u32, buf: []u8) []const u8 {
    var w: std.Io.Writer = .fixed(buf);
    var i = from;
    while (i < to) : (i += 1) w.writeAll(p.value(i)) catch break;
    return w.buffered();
}

/// Whether two values with unlike decimals are the same nonzero double.
fn hasNumber(p: *const Parts) bool {
    return p.has(.integer) or p.has(.nan) or p.has(.infinity);
}

/// The range of `x` to `y` as parts with their sources.
/// The ends of a range: their exact values and the texts their RangeError shows.
pub const Ends = struct { x: *const decimal.Num, y: *const decimal.Num, xs: []const u8, ys: []const u8 };

pub fn format(c: *Ctx, f: *const numfmt.Fmt, ends: Ends, out: *Parts) Fault!void {
    const x = ends.x;
    const y = ends.y;
    const xs = ends.xs;
    const ys = ends.ys;
    // PartitionNumberRangePattern step 1: either end NaN is a RangeError, named as V8 shows it.
    if (x.* == .nan) return c.range("Invalid start : {s}", .{xs});
    if (y.* == .nan) return c.range("Invalid end : {s}", .{ys});
    var a: Parts = .{};
    var b: Parts = .{};
    const pa = numfmt.format(f, x, false, null, &a);
    const pb = numfmt.format(f, y, false, null, &b);
    // Strings stay exact (Test262 formatRange/en-US), so only equal texts collapse.
    if (a.textEql(&b)) {
        var p: Parts = .{};
        _ = numfmt.format(f, x, true, null, &p);
        out.extendRange(&p, 0, p.n, .shared);
        return;
    }
    // A plural form without the number shows the number in a range, as other's.
    if (!hasNumber(&a)) {
        a = .{};
        _ = numfmt.format(f, x, false, .other, &a);
    }
    if (!hasNumber(&b)) {
        b = .{};
        _ = numfmt.format(f, y, false, .other, &b);
    }
    // A start whose plural form leads with its unit takes the end's layout.
    if (a.n > 0 and a.items[0].ty == .unit and !(b.n > 0 and b.items[0].ty == .unit)) {
        a = .{};
        _ = numfmt.format(f, x, false, .other, &a);
    }
    const pl = plural.range(f.lang, pa, pb);
    var bo: Parts = .{};
    _ = numfmt.format(f, y, false, pl, &bo);
    assemble(f, &a, &b, &bo, out);
}

fn hasOuter(f: *const numfmt.Fmt) bool {
    const unit = f.s.str("unit", "");
    const style = f.style;
    if (eql(style, "unit") and (!std.mem.startsWith(u8, unit, "percent") or eql(f.s.str("unitDisplay", ""), "long"))) return true;
    if (eql(style, "currency") and eql(f.s.str("currencyDisplay", ""), "name")) return true;
    return (eql(style, "percent") or eql(unit, "percent")) and eql(f.notation, "compact");
}

/// The length the range formatter sees of a middle modifier: a space currency spacing put
/// next to the symbol is not in it, but one in the pattern is.
fn middleLen(m: []const u8, f: *const numfmt.Fmt) u32 {
    var n: u32 = 0;
    var spaces: u32 = 0;
    var it = (std.unicode.Utf8View.init(m) catch return @intCast(m.len)).iterator();
    while (it.nextCodepoint()) |cp| {
        n += 1;
        if (cp == ' ' or cp == 0xa0 or cp == 0x202f) spaces += 1;
    }
    const cur = f.sym.text(@backingInt(@import("numdata.zig").Sym.cur));
    const spaced = std.mem.indexOf(u8, cur, "\u{a0}") != null or std.mem.indexOf(u8, cur, " ") != null;
    if (eql(f.style, "currency") and !spaced) return n - spaces;
    return n;
}

fn assemble(f: *const numfmt.Fmt, a: *const Parts, b: *const Parts, bo: *const Parts, out: *Parts) void {
    const outer = hasOuter(f);
    const l1 = layers(a, outer);
    const l2 = layers(b, outer);
    const lo = layers(bo, outer);
    var b1: [512]u8 = undefined;
    var b2: [512]u8 = undefined;
    var b3: [512]u8 = undefined;
    var b4: [512]u8 = undefined;
    const pre1 = textOf(a, l1.a, l1.b, &b1);
    const post1 = textOf(a, l1.c, l1.d, &b2);
    const collapse = eql(pre1, textOf(b, l2.a, l2.b, &b3)) and eql(post1, textOf(b, l2.c, l2.d, &b4));
    var mb: [1024]u8 = undefined;
    const m1 = std.fmt.bufPrint(&mb, "{s}{s}", .{ pre1, post1 }) catch "";
    const collapse_middle = collapse and middleLen(m1, f) > 1;
    const repeat = l1.inner > 0 or (!collapse_middle and m1.len > 0);
    var sep_buf: [64]u8 = undefined;
    const raw_sep = f.chain.info(.range_sep);
    const sep = if (repeat) std.fmt.bufPrint(&sep_buf, "{s}{s}{s}", .{
        if (raw_sep.len > 0 and raw_sep[0] == ' ') "" else " ", raw_sep, if (raw_sep.len > 0 and raw_sep[raw_sep.len - 1] == ' ') "" else " ",
    }) catch raw_sep else raw_sep;
    out.extendRange(bo, 0, lo.a, .shared);
    if (collapse_middle) out.extendRange(a, l1.a, l1.b, .shared);
    if (!collapse_middle) out.extendRange(a, l1.a, l1.b, .startRange);
    out.extendRange(a, l1.b, l1.c, .startRange);
    if (!collapse_middle) out.extendRange(a, l1.c, l1.d, .startRange);
    out.pushFrom(.literal, sep, .shared);
    if (!collapse_middle) out.extendRange(b, l2.a, l2.b, .endRange);
    out.extendRange(b, l2.b, l2.c, .endRange);
    if (!collapse_middle) out.extendRange(b, l2.c, l2.d, .endRange);
    if (collapse_middle) out.extendRange(a, l1.c, l1.d, .shared);
    out.extendRange(bo, lo.d, lo.n, .shared);
    assert(out.n <= parts_mod.max_items);
}
