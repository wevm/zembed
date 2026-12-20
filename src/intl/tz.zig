//! Time zones for DateTimeFormat: canonical names, the UTC offset of a zone at an instant, and
//! the names of its historical periods. `data/zones.zint` holds the shared tables, which
//! `src/intl/gen/dates.mjs` writes: every zone with its current POSIX rule, the aliases ICU
//! resolves, and a history of offsets and metazone names since 1800, varint coded.
//!
//! Ported from djs's `builtins/intl/date.rs` and `tzdata.rs` (nanocode 3696f9d0, MIT or
//! Apache-2.0, Copyright Earendil Inc). A history walks periods until the instant: each period
//! holds a delta in hours, minutes or seconds, and a type index, which repeats with the cycle.

const std = @import("std");
const assert = std.debug.assert;
const data = @import("data.zig");
const ids = @import("datedata.zig").ids;

const Writer = std.Io.Writer;

/// The shared tables, read in place from the build's read-only data.
pub fn file() data.File {
    return data.File.open(data.zones, .zones) catch unreachable;
}

/// The zone table: name and POSIX rule per row.
pub fn zones() data.Table {
    return file().table(ids.tz_zones).?;
}

/// The row of a zone's exact canonical name.
pub fn zoneIndex(name: []const u8) ?u32 {
    const t = zones();
    var r: u32 = 0;
    while (r < t.rows) : (r += 1) if (std.mem.eql(u8, t.text(r, 0), name)) return r;
    return null;
}

/// tzdata's POSIX-style US zones, which ICU keeps as their own IDs and names only by offset.
const us_posix = [_][2][]const u8{
    .{ "CST6CDT", "CST6CDT,M3.2.0,M11.1.0" }, .{ "EST5EDT", "EST5EDT,M3.2.0,M11.1.0" },
    .{ "MST7MDT", "MST7MDT,M3.2.0,M11.1.0" }, .{ "PST8PDT", "PST8PDT,M3.2.0,M11.1.0" },
};

/// The hours east of UTC of an Etc/GMT±N zone, case-insensitive, with POSIX signs: Etc/GMT+5
/// is UTC-5. N runs to 12 west and 14 east. Etc/GMT±0 is an alias of UTC instead.
pub fn etcGmtHours(name: []const u8) ?i64 {
    if (name.len < 9 or !std.ascii.eqlIgnoreCase(name[0..7], "Etc/GMT")) return null;
    const digits = name[8..];
    if (digits.len == 0 or digits.len > 2 or digits[0] == '0') return null;
    for (digits) |d| if (!std.ascii.isDigit(d)) return null;
    const n = std.fmt.parseInt(i64, digits, 10) catch return null;
    assert(n > 0);
    if (name[7] == '+' and n <= 12) return -n;
    if (name[7] == '-' and n <= 14) return n;
    return null;
}

/// Names ICU resolves to UTC but formats with the Greenwich Mean Time names of Africa/Abidjan.
pub fn greenwichAlias(name: []const u8) bool {
    const list = [_][]const u8{ "ETC/GMT0", "ETC/GMT+0", "ETC/GMT-0", "ETC/GREENWICH", "GREENWICH" };
    for (list) |a| if (std.ascii.eqlIgnoreCase(a, name)) return true;
    return false;
}

/// Writes the canonical name of a zone named case-insensitively by IANA name, alias or
/// offset, or returns false.
pub fn canonical(name: []const u8, w: *Writer) Writer.Error!bool {
    if (name.len > 0 and (name[0] == '+' or name[0] == '-')) return offsetName(name, w);
    const f = file();
    const aliases = f.table(ids.tz_aliases).?;
    var r: u32 = 0;
    while (r < aliases.rows) : (r += 1) if (std.ascii.eqlIgnoreCase(aliases.text(r, 0), name)) {
        try w.writeAll(aliases.text(r, 1));
        return true;
    };
    const t = zones();
    r = 0;
    while (r < t.rows) : (r += 1) if (std.ascii.eqlIgnoreCase(t.text(r, 0), name)) {
        try w.writeAll(t.text(r, 0));
        return true;
    };
    for (us_posix) |z| if (std.ascii.eqlIgnoreCase(z[0], name)) {
        try w.writeAll(z[0]);
        return true;
    };
    if (etcGmtHours(name)) |h| {
        try w.print("Etc/GMT{c}{d}", .{ @as(u8, if (h < 0) '+' else '-'), @abs(h) });
        return true;
    }
    var upper: [32]u8 = undefined;
    if (name.len > upper.len) return false;
    const u = std.ascii.upperString(&upper, name);
    const etc = if (std.mem.startsWith(u8, u, "ETC/")) u[4..] else u;
    const utc = [_][]const u8{ "UTC", "GMT", "UCT", "ZULU", "UNIVERSAL", "GREENWICH", "GMT0", "GMT+0", "GMT-0" };
    for (utc) |x| if (std.mem.eql(u8, x, etc)) {
        try w.writeAll("UTC");
        return true;
    };
    return false;
}

/// An offset zone (+hh, +hhmm or +hh:mm) as +hh:mm.
fn offsetName(name: []const u8, w: *Writer) Writer.Error!bool {
    var digits: [8]u8 = undefined;
    var n: u32 = 0;
    for (name[1..]) |c| {
        if (c == ':') continue;
        if (!std.ascii.isDigit(c) or n == digits.len) return false;
        digits[n] = c;
        n += 1;
    }
    if (n != 2 and n != 4) return false;
    const has_colon = std.mem.indexOfScalar(u8, name, ':') != null;
    if (has_colon and !(name.len == 6 and name[3] == ':')) return false;
    const h = digits[0..2];
    const m: []const u8 = if (n == 4) digits[2..4] else "00";
    if (std.mem.order(u8, h, "23") == .gt or std.mem.order(u8, m, "59") == .gt) return false;
    assert(h.len == 2);
    // A zero offset reads +00:00, whatever its sign (ECMA-402's FormatOffsetTimeZoneIdentifier).
    const zero = std.mem.eql(u8, h, "00") and std.mem.eql(u8, m, "00");
    try w.print("{c}{s}:{s}", .{ if (zero) '+' else name[0], h, m });
    return true;
}

const Day = union(enum) { month: [3]u32, julian: u32, zero: u32 };
const Trans = struct { day: Day, secs: i64 };
const Rule = struct { std: i64, dst: ?struct { off: i64, a: Trans, b: Trans } };

fn parseOffset(s: []const u8, i: *u32) ?i64 {
    var sign: i64 = 1;
    if (i.* < s.len and (s[i.*] == '+' or s[i.*] == '-')) {
        if (s[i.*] == '-') sign = -1;
        i.* += 1;
    }
    var parts = [3]i64{ 0, 0, 0 };
    for (&parts, 0..) |*part, k| {
        if (k > 0) {
            if (i.* >= s.len or s[i.*] != ':') break;
            i.* += 1;
        }
        const start = i.*;
        while (i.* < s.len and std.ascii.isDigit(s[i.*])) : (i.* += 1) part.* = part.* * 10 + (s[i.*] - '0');
        if (i.* == start) return null;
    }
    assert(i.* <= s.len);
    return sign * (parts[0] * 3600 + parts[1] * 60 + parts[2]);
}

fn skipName(s: []const u8, i: *u32) void {
    if (i.* < s.len and s[i.*] == '<') {
        while (i.* < s.len and s[i.*] != '>') i.* += 1;
        i.* += 1;
    } else {
        while (i.* < s.len and std.ascii.isAlphabetic(s[i.*])) i.* += 1;
    }
}

fn number(s: []const u8, i: *u32) u32 {
    var v: u32 = 0;
    while (i.* < s.len and std.ascii.isDigit(s[i.*])) : (i.* += 1) v = v *% 10 +% (s[i.*] - '0');
    return v;
}

fn parseTrans(s: []const u8, i: *u32) ?Trans {
    const day: Day = if (i.* < s.len and s[i.*] == 'M') blk: {
        i.* += 1;
        const m = number(s, i);
        i.* += 1;
        const w = number(s, i);
        i.* += 1;
        break :blk .{ .month = .{ m, w, number(s, i) } };
    } else if (i.* < s.len and s[i.*] == 'J') blk: {
        i.* += 1;
        break :blk .{ .julian = number(s, i) };
    } else .{ .zero = number(s, i) };
    var secs: i64 = 7200;
    if (i.* < s.len and s[i.*] == '/') {
        i.* += 1;
        secs = parseOffset(s, i) orelse return null;
    }
    return .{ .day = day, .secs = secs };
}

fn rule(posix: []const u8) Rule {
    var i: u32 = 0;
    skipName(posix, &i);
    const std_off = -(parseOffset(posix, &i) orelse 0);
    if (i >= posix.len) return .{ .std = std_off, .dst = null };
    skipName(posix, &i);
    const dst = if (i < posix.len and posix[i] == ',') std_off + 3600 else -(parseOffset(posix, &i) orelse -(std_off + 3600));
    i += 1;
    const a = parseTrans(posix, &i) orelse return .{ .std = std_off, .dst = null };
    if (i >= posix.len or posix[i] != ',') return .{ .std = std_off, .dst = null };
    i += 1;
    const b = parseTrans(posix, &i) orelse return .{ .std = std_off, .dst = null };
    return .{ .std = std_off, .dst = .{ .off = dst, .a = a, .b = b } };
}

pub fn daysFromCivil(y: i64, m: u32, d: u32) i64 {
    assert(m >= 1 and m <= 12);
    const yy = if (m <= 2) y - 1 else y;
    const era = @divFloor(yy, 400);
    const yoe = yy - era * 400;
    const mp: i64 = (m + 9) % 12;
    const doy = @divTrunc(153 * mp + 2, 5) + d - 1;
    const doe = yoe * 365 + @divTrunc(yoe, 4) - @divTrunc(yoe, 100) + doy;
    return era * 146_097 + doe - 719_468;
}

pub const Civil = struct { y: i64, m: u32, d: u32 };

pub fn civil(days: i64) Civil {
    const z = days + 719_468;
    const era = @divFloor(z, 146_097);
    const doe = z - era * 146_097;
    const yoe = @divTrunc(doe - @divTrunc(doe, 1460) + @divTrunc(doe, 36_524) - @divTrunc(doe, 146_096), 365);
    const doy = doe - (365 * yoe + @divTrunc(yoe, 4) - @divTrunc(yoe, 100));
    const mp = @divTrunc(5 * doy + 2, 153);
    const d: u32 = @intCast(doy - @divTrunc(153 * mp + 2, 5) + 1);
    const m: u32 = @intCast(if (mp < 10) mp + 3 else mp - 9);
    assert(d >= 1 and d <= 31);
    return .{ .y = if (m <= 2) yoe + era * 400 + 1 else yoe + era * 400, .m = m, .d = d };
}

pub fn leap(y: i64) bool {
    return (@mod(y, 4) == 0 and @mod(y, 100) != 0) or @mod(y, 400) == 0;
}

/// Seconds since the epoch, in local wall time, of a transition in year `y`.
fn transLocal(t: Trans, y: i64) i64 {
    const day: i64 = switch (t.day) {
        .month => |mwd| blk: {
            const m = std.math.clamp(mwd[0], 1, 12);
            const first = daysFromCivil(y, m, 1);
            const first_wd: u32 = @intCast(@mod(first + 4, 7));
            var d: u32 = (mwd[2] + 7 - first_wd % 7) % 7 + 1 + (@max(mwd[1], 1) - 1) * 7;
            const lens = [12]u32{ 31, if (leap(y)) 29 else 28, 31, 30, 31, 30, 31, 31, 30, 31, 30, 31 };
            while (d > lens[m - 1]) d -= 7;
            break :blk first + d - 1;
        },
        .julian => |n| daysFromCivil(y, 1, 1) + n - 1 + @intFromBool(leap(y) and n >= 60),
        .zero => |n| daysFromCivil(y, 1, 1) + n,
    };
    return day * 86_400 + t.secs;
}

/// The offset of a zone at an instant: seconds east of UTC, whether daylight time holds, the
/// zone's row, its historical name tuple (0 for the current names), and whether the instant
/// falls in the hour that repeats when the offset next falls.
pub const At = struct { off: i64, dst: bool = false, zone: ?u32 = null, tuple: u16 = 0, overlap: bool = false };

fn ruleOffset(r: Rule, t: i64) struct { i64, bool } {
    const d = r.dst orelse return .{ r.std, false };
    const y = civil(@divFloor(t + r.std, 86_400)).y;
    const start = transLocal(d.a, y) - r.std;
    const end = transLocal(d.b, y) - d.off;
    const in_dst = if (start < end) t >= start and t < end else !(t >= end and t < start);
    return .{ if (in_dst) d.off else r.std, in_dst };
}

/// The zone at instant `t` (seconds). `gmt` reads Africa/Abidjan's history for a Greenwich
/// alias.
pub fn at(zone: []const u8, t: i64, gmt: bool) At {
    if (zone.len == 6 and (zone[0] == '+' or zone[0] == '-')) {
        const h = std.fmt.parseInt(i64, zone[1..3], 10) catch 0;
        const m = std.fmt.parseInt(i64, zone[4..6], 10) catch 0;
        const sign: i64 = if (zone[0] == '-') -1 else 1;
        return .{ .off = (h * 3600 + m * 60) * sign };
    }
    if (etcGmtHours(zone)) |h| return .{ .off = h * 3600 };
    const t_zones = zones();
    var index: u32 = undefined;
    var posix: []const u8 = undefined;
    var row: ?u32 = null;
    if (zoneIndex(zone)) |i| {
        index = i;
        posix = t_zones.text(i, 1);
        row = i;
    } else {
        var found = false;
        for (us_posix, 0..) |z, k| if (std.mem.eql(u8, z[0], zone)) {
            index = t_zones.rows + @as(u32, @intCast(k));
            posix = z[1];
            found = true;
        };
        if (!found) return .{ .off = 0 };
    }
    const r = rule(posix);
    const history: u32 = if (gmt) t_zones.rows + @as(u32, us_posix.len) else index;
    return switch (period(history, t)) {
        .period => |p| blk: {
            var overlap = false;
            if (p.next) |n| {
                const noff = if (n.kind) |k| k.off else ruleOffset(r, n.t)[0];
                overlap = noff < p.kind.off and n.t - t <= p.kind.off - noff;
            }
            break :blk .{ .off = p.kind.off, .dst = p.kind.dst, .zone = row, .tuple = p.kind.tuple, .overlap = overlap };
        },
        .rule => blk: {
            const o = ruleOffset(r, t);
            var overlap = false;
            if (r.dst) |d| {
                const y = civil(@divFloor(t + d.off, 86_400)).y;
                const end = transLocal(d.b, y) - d.off;
                overlap = t < end and end - t <= d.off - r.std;
            }
            break :blk .{ .off = o[0], .dst = o[1], .zone = row, .overlap = overlap };
        },
    };
}

const start_secs: i64 = -5_364_662_400;
const max_types = 64;

const Kind = struct { off: i64 = 0, dst: bool = false, tuple: u16 = 0 };
const Period = union(enum) { period: struct { kind: Kind, next: ?struct { t: i64, kind: ?Kind } }, rule };

fn bytesOf(id: u16, len_col: u16) []const u8 {
    const f = file();
    const t = f.table(id).?;
    const meta = f.table(ids.tz_meta).?;
    const len = @as(u32, meta.cell(0, len_col)) | @as(u32, meta.cell(0, len_col + 1)) << 16;
    assert(len <= t.rows * 2);
    return f.bytes[t.at..][0..len];
}

fn word(id: u16, i: u32) u32 {
    const t = file().table(id).?;
    return @as(u32, t.cell(i, 0)) | @as(u32, t.cell(i, 1)) << 16;
}

const Reader = struct {
    b: []const u8,
    i: u32,

    fn varint(r: *Reader) u64 {
        var v: u64 = 0;
        var s: u6 = 0;
        while (r.i < r.b.len) {
            const x = r.b[r.i];
            r.i += 1;
            v |= @as(u64, x & 0x7f) << s;
            if (x < 0x80 or s >= 56) return v;
            s += 7;
        }
        return v;
    }
};

fn unzz(v: u64) i64 {
    return @as(i64, @intCast(v >> 1)) ^ -@as(i64, @intCast(v & 1));
}

/// The period of zone `zone` (a row of TZ_INDEX) holding instant `t`.
fn period(zone: u32, t: i64) Period {
    var r: Reader = .{ .b = bytesOf(ids.tz_history, 1), .i = word(ids.tz_index, zone) };
    const n: u32 = @intCast(@min(r.varint(), max_types));
    var types: [max_types]Kind = @splat(.{});
    for (types[0..n]) |*k| {
        const o = r.varint();
        const off = if (o & 1 == 0) unzz(o >> 1) * 60 else unzz(o >> 1);
        const x = r.varint();
        k.* = .{ .off = off, .dst = x & 1 == 1, .tuple = @truncate(x >> 1) };
    }
    const c: u32 = @intCast(@max(@min(r.varint(), 8), 1));
    const np = r.varint();
    var ds: [8]i64 = @splat(0);
    var tys: [8]u32 = @splat(0);
    var prev = start_secs;
    var cur: u32 = 0;
    var p: u64 = 0;
    while (p < np and r.i < r.b.len) : (p += 1) {
        const v = r.varint();
        const k: u32 = @intCast(p % c);
        const units = [4]i64{ 3600, 60, 1, 1 };
        const d = unzz(v >> 3) * units[@intCast((v >> 1) & 3)] + if (p >= c) ds[k] else 0;
        const ty: u32 = if (v & 1 == 1) tys[k] else @intCast(@min(r.varint(), max_types));
        ds[k] = d;
        tys[k] = ty;
        const tp = prev + d;
        if (tp > t) return .{ .period = .{ .kind = types[@min(cur, max_types - 1)], .next = .{ .t = tp, .kind = if (ty < n) types[ty] else null } } };
        if (ty == n) return .rule;
        prev = tp;
        cur = ty;
    }
    assert(cur <= max_types);
    return .{ .period = .{ .kind = types[@min(cur, max_types - 1)], .next = null } };
}

const Tuple = struct { names: [6]u16, end: u32 };

fn tupleAt(n: u16) Tuple {
    assert(n >= 1);
    var r: Reader = .{ .b = bytesOf(ids.tz_tuples, 3), .i = word(ids.tz_tuple_at, n - 1) };
    const h = r.b[r.i];
    r.i += 1;
    var x: [6]u16 = @splat(0);
    x[0] = if (h & 1 != 0) 0 else @truncate(r.varint());
    x[1] = if (h & 2 != 0) 1 else @truncate(r.varint());
    x[2] = @truncate(r.varint());
    x[3] = if (h & 4 != 0) x[2] else @truncate(r.varint());
    if (h & 8 != 0) {
        x[4] = x[2];
        x[5] = x[3];
    } else {
        x[4] = @truncate(r.varint());
        x[5] = @truncate(r.varint());
    }
    return .{ .names = x, .end = r.i };
}

/// The English names of tuple `n`: short, long, shortGeneric, longGeneric, then the generic
/// pair for the repeated hour.
pub fn tuple(n: u16) [6]u16 {
    return tupleAt(n).names;
}

/// Where a locale reads element `e` (short, long, shortGeneric, longGeneric, the repeated-hour
/// pair) of tuple `n`'s names from.
pub const Src = union(enum) { slot: [2]u32, gmt, own, str: u16 };

/// The index of a locale in the history's locale list.
pub fn localeIndex(tag: []const u8) ?u32 {
    const t = file().table(ids.tz_locales).?;
    var r: u32 = 0;
    while (r < t.rows) : (r += 1) if (std.mem.eql(u8, t.text(r, 0), tag)) return r;
    return null;
}

/// The source of element `e` of tuple `n`'s names in locale `locale`, and the name id of a
/// suffix to append (a partial location such as " (Tunesien)").
pub fn localeSrc(n: u16, locale: u32, e: u32) struct { Src, ?u16 } {
    assert(e < 6);
    const t = tupleAt(n);
    var r: Reader = .{ .b = bytesOf(ids.tz_tuples, 3), .i = t.end };
    const row: u32 = @intCast(r.varint());
    const dflt: u64 = (r.b[r.i + e / 2] >> @intCast(4 * (e % 2))) & 15;
    var code = dflt;
    r.i += 3;
    const count = r.varint();
    var i: u64 = 0;
    while (i < count and r.i < r.b.len) : (i += 1) {
        const k = r.varint();
        const c = r.varint();
        if (k == locale * 6 + e) code = c;
    }
    var suffix: ?u16 = null;
    if (code >= 11 and (code - 11) % 2 == 1) {
        suffix = @intCast((code - 11) / 2);
        code = dflt;
    }
    const src: Src = switch (code) {
        0...7 => if (row > 0) .{ .slot = .{ row - 1, @intCast(code) } } else .gmt,
        8 => .gmt,
        9 => .own,
        10 => .{ .str = t.names[e] },
        else => .{ .str = @intCast((code - 11) / 2) },
    };
    return .{ src, suffix };
}

/// Writes the localized GMT format in English: GMT+5, GMT+05:30 long.
pub fn writeGmt(w: *Writer, off: i64, long: bool) Writer.Error!void {
    const sign: u8 = if (off < 0) '-' else '+';
    const a = @abs(off);
    const h = a / 3600;
    const m = a / 60 % 60;
    const s = a % 60;
    if (long) try w.print("GMT{c}{d:0>2}:{d:0>2}", .{ sign, h, m }) else if (m != 0 or s != 0) try w.print("GMT{c}{d}:{d:0>2}", .{ sign, h, m }) else try w.print("GMT{c}{d}", .{ sign, h });
    if (s != 0) try w.print(":{d:0>2}", .{s});
}

/// Writes name `id` of the history: 0 and 1 are the GMT formats.
pub fn writeName(w: *Writer, id: u16, off: i64) Writer.Error!void {
    if (id < 2) return writeGmt(w, off, id == 1);
    const t = file().table(ids.tz_names).?;
    if (id - 2 >= t.rows) return;
    try w.writeAll(t.text(id - 2, 0));
}
