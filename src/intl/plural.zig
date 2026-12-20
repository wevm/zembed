//! Plural categories (ECMA-402 17, Intl.PluralRules) from CLDR 48's rules, which ICU 78
//! evaluates. `locale.zint` holds every language's rules as text, and this module evaluates
//! them in place with CLDR's operands (UTS #35 part 3, Plural Operand Meanings).
//!
//! ICU evaluates the rules on doubles: n is the whole value as a double, and i keeps the
//! integer's lowest 18 digits, rounded through a double past 2^53. The operand e is the
//! exponent of a compact or scientific number.

const std = @import("std");
const assert = std.debug.assert;
const decimal = @import("decimal.zig");
const locale = @import("locale.zig");

pub const Category = enum(u3) { zero, one, two, few, many, other };

pub const names = [_][]const u8{ "zero", "one", "two", "few", "many", "other" };

pub fn categoryOf(name: []const u8) ?Category {
    for (names, 0..) |n, i| if (std.mem.eql(u8, n, name)) return @fromBackingInt(@intCast(i));
    return null;
}

pub const Operands = struct { n: f64, i: f64, v: f64, w: f64, f: f64, t: f64, e: f64 };

/// The operands of a rounded value times 10^e (the exponent ICU passes as e and c).
pub fn operands(r: *const decimal.Rounded, e: i32) Operands {
    const d = &r.dec;
    const visible = r.visible();
    var int: u64 = 0;
    var k: i64 = @max(@as(i64, d.exp) - 18, 0);
    while (k < d.exp) : (k += 1) int = int * 10 + d.digit(k);
    var f: u64 = 0;
    var t: u64 = 0;
    var w: u32 = 0;
    var j: u32 = 0;
    while (j < @min(visible, 18)) : (j += 1) {
        const c = d.digit(@as(i64, d.exp) + j);
        f = f * 10 + c;
        if (c != 0) {
            t = f;
            w = j + 1;
        }
    }
    const int_f: f64 = @floatFromInt(int);
    assert(w <= visible);
    assert(f >= t);
    return .{ .n = wholeValue(d), .i = int_f, .v = @floatFromInt(visible), .w = @floatFromInt(w), .f = @floatFromInt(f), .t = @floatFromInt(t), .e = @floatFromInt(e) };
}

/// The absolute value as the nearest double.
fn wholeValue(d: *const decimal.Dec) f64 {
    if (d.isZero()) return 0;
    var buf: [80]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    w.writeAll("0.") catch return 0;
    var k: u32 = 0;
    while (k < d.len and k < 40) : (k += 1) w.writeByte('0' + d.d[k]) catch return 0;
    w.print("e{d}", .{d.exp}) catch return 0;
    const v = std.fmt.parseFloat(f64, w.buffered()) catch 0;
    assert(v >= 0);
    return v;
}

/// The category of `ops` by the rules of `lang` (cardinal, or ordinal). A language without
/// rules has only other.
/// ICU tests the rules in its resource order, which sorts the keywords, so fr's many (e != 0..5)
/// wins over one (i = 0,1) for 5E-1. CLDR's own order lists one first.
pub fn select(lang: []const u8, ordinal: bool, ops: Operands) Category {
    const rules = rulesOf(lang, ordinal) orelse return .other;
    const order = [_]Category{ .few, .many, .one, .two, .zero };
    for (order) |want| {
        var it = std.mem.splitScalar(u8, rules, ';');
        while (it.next()) |rule| {
            const colon = std.mem.indexOfScalar(u8, rule, ':') orelse continue;
            if (categoryOf(rule[0..colon]) != want) continue;
            if (holds(rule[colon + 1 ..], ops)) return want;
        }
    }
    assert(rules.len < 4096);
    return .other;
}

/// The rules text of a language, "-" for one with only other, or null for one CLDR lacks.
pub fn rulesOf(lang: []const u8, ordinal: bool) ?[]const u8 {
    var buf: [16]u8 = undefined;
    if (lang.len > 12) return null;
    const key = std.fmt.bufPrint(&buf, "{s}-{s}", .{ lang, if (ordinal) "o" else "c" }) catch return null;
    const text = locale.lookup(.plurals, key) orelse return null;
    assert(text.len > 0);
    return if (std.mem.eql(u8, text, "-")) "" else text;
}

/// The categories of a language in CLDR's order, other last, as a mask by `Category`.
pub fn categories(lang: []const u8, ordinal: bool) u8 {
    var mask: u8 = 1 << @backingInt(Category.other);
    const rules = rulesOf(lang, ordinal) orelse return mask;
    var it = std.mem.splitScalar(u8, rules, ';');
    while (it.next()) |rule| {
        const colon = std.mem.indexOfScalar(u8, rule, ':') orelse continue;
        if (categoryOf(rule[0..colon])) |c| mask |= @as(u8, 1) << @backingInt(c);
    }
    assert(mask != 0);
    return mask;
}

/// condition = and_condition ('or' and_condition)*
fn holds(condition: []const u8, ops: Operands) bool {
    var ors = std.mem.splitSequence(u8, condition, " or ");
    while (ors.next()) |alt| {
        var all = true;
        var ands = std.mem.splitSequence(u8, alt, " and ");
        while (ands.next()) |relation| all = all and relationHolds(std.mem.trim(u8, relation, " "), ops);
        if (all) return true;
    }
    return false;
}

/// relation = operand ('%' value)? ('=' | '!=') range_list
fn relationHolds(relation: []const u8, ops: Operands) bool {
    const neq = std.mem.indexOf(u8, relation, "!=");
    const eq_at = neq orelse std.mem.indexOfScalar(u8, relation, '=') orelse return false;
    const lhs = std.mem.trim(u8, relation[0..eq_at], " ");
    const rhs = std.mem.trim(u8, relation[eq_at + @as(u32, if (neq != null) 2 else 1) ..], " ");
    if (lhs.len == 0) return false;
    var x: f64 = switch (lhs[0]) {
        'n' => ops.n,
        'i' => ops.i,
        'v' => ops.v,
        'w' => ops.w,
        'f' => ops.f,
        't' => ops.t,
        'e', 'c' => ops.e,
        else => return false,
    };
    if (std.mem.indexOfScalar(u8, lhs, '%')) |m| {
        const modulus = std.fmt.parseFloat(f64, std.mem.trim(u8, lhs[m + 1 ..], " ")) catch return false;
        x = @mod(x, modulus);
    }
    const in = inList(rhs, x);
    return if (neq != null) !in else in;
}

fn inList(list: []const u8, x: f64) bool {
    var it = std.mem.splitScalar(u8, list, ',');
    while (it.next()) |item| {
        if (std.mem.indexOf(u8, item, "..")) |dots| {
            const lo = std.fmt.parseFloat(f64, item[0..dots]) catch continue;
            const hi = std.fmt.parseFloat(f64, item[dots + 2 ..]) catch continue;
            if (x == @floor(x) and x >= lo and x <= hi) return true;
        } else {
            const v = std.fmt.parseFloat(f64, item) catch continue;
            if (x == v) return true;
        }
    }
    return false;
}

/// The category of a range by CLDR's plural ranges: a pair a language lacks is other.
pub fn range(lang: []const u8, start: Category, end: Category) Category {
    const pairs = locale.lookup(.plural_ranges, lang) orelse return .other;
    var buf: [24]u8 = undefined;
    const key = std.fmt.bufPrint(&buf, "{s}-{s}:", .{ names[@backingInt(start)], names[@backingInt(end)] }) catch return .other;
    var it = std.mem.splitScalar(u8, pairs, ';');
    while (it.next()) |p| if (std.mem.startsWith(u8, p, key)) return categoryOf(p[key.len..]) orelse .other;
    return .other;
}
