//! Intl.DateTimeFormat.prototype.formatRange and formatRangeToParts, as V8 drives ICU's
//! interval formats: find the greatest field that differs between the two dates, take the
//! locale's interval pattern for the format's fields at that field, or the fallback that
//! formats both dates in one pattern joined by the range separator, and format each half.
//! When no field the pattern shows differs, the start formats alone.
//!
//! A locale with range tables (`datedata.ids.range_*`) holds its patterns and interval
//! entries in rows of 16, by date key, time key, zone name kind and style. Ported from djs's
//! `crates/djs-core/src/builtins/intl/date/range.rs` (nanocode 3696f9d0, MIT or Apache-2.0,
//! Copyright Earendil Inc).

const std = @import("std");
const assert = std.debug.assert;
const data = @import("data.zig");
const date = @import("date.zig");
const datefmt = @import("datefmt.zig");
const dd = @import("datedata.zig");
const parts_mod = @import("parts.zig");
const tz = @import("tz.zig");

const Pat = date.Pat;
const Parts = parts_mod.Parts;

// Row offsets of each region of a locale's range keys: ICU's date patterns (864 date keys),
// its time patterns (7 zone kinds x 3024 time keys), date interval entries (864 x levels G y
// M d), time interval entries (7 zone kinds x 252 time keys x levels G d a h m), style
// entries, then the whole-skeleton time patterns (TPF), the normalized date patterns (DPN),
// date entries with a zone name (DZ), the time-only fallback patterns (TPS) and the date
// patterns of a fallback at a level the key lacks (DPI, with an hour and no minute DPIH, and
// on a 12-hour cycle DPIH12).
const DP: u32 = 0;
const TP: u32 = DP + 864 / 16;
const DATE: u32 = TP + 7 * 3024 / 16;
const TIME: u32 = DATE + 864 * 4 / 16;
const STYLE: u32 = TIME + (7 * 252 * 5 + 15) / 16;
const TPF: u32 = STYLE + (16 + 224 + 896 + 15) / 16;
const DPN: u32 = TPF + 7 * 3024 / 16;
const DZ: u32 = DPN + 864 / 16;
const TPS: u32 = DZ + 6 * 864 * 4 / 16;
const DPI: u32 = TPS + 7 * 3024 / 16;
const DPIH: u32 = DPI + 864 * 4 / 16;
const DPIH12: u32 = DPIH + 864 * 4 / 16;

comptime {
    assert(DPIH12 + 864 * 4 / 16 == 6860);
}

const Key = struct { f: date.Fields, fsd: u32, cy: u32, z: u32, ds: ?u32, ts: ?u32 };

fn decode(s: []const u8) ?Key {
    if (s.len != 14) return null;
    for (s) |b| if (b < '0' or b > '9') return null;
    var k: Key = .{ .f = undefined, .fsd = s[9] - '0', .cy = s[10] - '0', .z = s[11] - '0', .ds = null, .ts = null };
    for (&k.f, 0..) |*v, i| v.* = s[i] - '0';
    if (s[12] != '9') k.ds = s[12] - '0';
    if (s[13] != '9') k.ts = s[13] - '0';
    assert(k.cy < 10);
    return k;
}

const Range = struct {
    file: data.File,
    info: data.Table,
    keys: data.Table,
    rows: data.Table,
    pairs: data.Table,

    fn open(f: data.File) ?Range {
        return .{
            .file = f,
            .info = f.table(dd.ids.range_info) orelse return null,
            .keys = f.table(dd.ids.range_keys) orelse return null,
            .rows = f.table(dd.ids.range_rows) orelse return null,
            .pairs = f.table(dd.ids.range_pairs) orelse return null,
        };
    }

    fn cell(r: Range, row: u32, i: u32) u16 {
        const k = row + i / 16;
        if (k >= r.keys.columns) return dd.none;
        const at = r.keys.cell(0, @intCast(k));
        if (at >= r.rows.rows) return dd.none;
        return r.rows.cell(at, @intCast(i % 16));
    }

    fn sep(r: Range) []const u8 {
        return r.info.text(0, 0);
    }

    fn glue(r: Range, i: u16) []const u8 {
        return r.info.text(0, 1 + i);
    }

    fn gm(r: Range) []const u8 {
        return r.info.text(0, 5);
    }

    /// The pattern of a pattern-region cell, or `or` for none.
    fn patOr(r: Range, row: u32, i: u32, @"or": []const u8) []const u8 {
        const c = r.cell(row, i);
        if (c == dd.none) return @"or";
        return r.file.string(c);
    }

    fn entryOf(r: Range, c: u16, e: *Entry) bool {
        if (c == dd.none) return false;
        e.* = .{};
        if (c == dd.same) return true;
        e.same = false;
        if (c >= r.pairs.rows) return true;
        e.a.add(r.pairs.text(c, 0));
        e.b.add(r.pairs.text(c, 1));
        return true;
    }

    fn get(r: Range, row: u32, i: u32, e: *Entry) void {
        if (!r.entryOf(r.cell(row, i), e)) e.* = .{};
    }
};

const Entry = struct {
    same: bool = true,
    a: Pat = .{},
    b: Pat = .{},
};

/// The calendar unit a pattern letter shows, coarsest first (ICU's field levels). Flexible day
/// periods (b, B) have no level: a range never differs by them alone.
fn unit(c: u8) ?u8 {
    return switch (c) {
        'G' => 0,
        'y', 'u', 'U' => 10,
        'M', 'L' => 20,
        'd', 'E', 'c' => 30,
        'a' => 40,
        'h', 'H', 'k', 'K' => 50,
        'm' => 60,
        's' => 70,
        'S' => 80,
        else => null,
    };
}

const max_tokens = 96;

/// A pattern's tokens: runs of one letter, quoted literals with their quotes, other text.
const Tokens = struct {
    list: [max_tokens][]const u8 = undefined,
    n: u32 = 0,

    fn of(p: []const u8) Tokens {
        var t: Tokens = .{};
        var i: u32 = 0;
        while (i < p.len and t.n < max_tokens) {
            const start = i;
            const c = p[i];
            if (c == '\'') {
                i += 1;
                while (i < p.len) {
                    if (p[i] == '\'') {
                        if (i + 1 < p.len and p[i + 1] == '\'') {
                            i += 2;
                            continue;
                        }
                        i += 1;
                        break;
                    }
                    i += 1;
                }
            } else if (std.ascii.isAlphabetic(c)) {
                while (i < p.len and p[i] == c) i += 1;
            } else {
                while (i < p.len and p[i] != '\'' and !std.ascii.isAlphabetic(p[i])) i += 1;
            }
            t.list[t.n] = p[start..i];
            t.n += 1;
        }
        assert(t.n <= max_tokens);
        return t;
    }

    fn slice(t: *const Tokens) []const []const u8 {
        return t.list[0..t.n];
    }
};

fn letter(t: []const u8) ?u8 {
    if (t.len > 0 and std.ascii.isAlphabetic(t[0])) return t[0];
    return null;
}

/// ICU's isFieldUnitIgnored: the pattern shows nothing at the level's unit or finer.
fn ignored(level: u32, p: []const u8) bool {
    const t = Tokens.of(p);
    for (t.slice()) |tok| if (letter(tok)) |c| if (unit(c)) |u| if (u >= level * 10) return false;
    return true;
}

fn addQuoted(out: *Pat, s: []const u8) void {
    var needs = false;
    for (s) |b| needs = needs or std.ascii.isAlphabetic(b) or b == '\'';
    if (!needs) return out.add(s);
    out.add("'");
    for (s) |b| if (b == '\'') out.add("''") else out.add(&.{b});
    out.add("'");
}

fn fallback(e: *Entry, p: []const u8, sep: []const u8) void {
    e.* = .{ .same = false };
    e.a.add(p);
    addQuoted(&e.a, sep);
    e.b.add(p);
}

fn isFallback(e: *const Entry, sep: []const u8) bool {
    if (e.same) return false;
    var want: Pat = .{};
    want.add(e.b.slice());
    addQuoted(&want, sep);
    return std.mem.eql(u8, want.slice(), e.a.slice());
}

/// A date pattern joined to a time interval pattern by a glue.
fn glueDate(e: *Entry, g: []const u8, d: []const u8, a: []const u8, b: []const u8) void {
    var out: Entry = .{ .same = false };
    const at0 = std.mem.indexOf(u8, g, "{0}");
    if (std.mem.indexOfScalar(u8, g, '{') == null or at0 == null) {
        out.a.add(d);
        out.a.add(g);
        out.a.add(a);
        out.b.add(b);
        e.* = out;
        return;
    }
    const z = at0.?;
    const at1 = std.mem.indexOf(u8, g, "{1}") orelse 0;
    if (at1 < z) {
        replaceOnce(&out.a, g[0..z], d);
        out.a.add(a);
        out.b.add(b);
        out.b.add(g[z + 3 ..]);
    } else {
        out.a.add(g[0..z]);
        out.a.add(a);
        out.b.add(b);
        replaceOnce(&out.b, g[z + 3 ..], d);
    }
    e.* = out;
}

fn replaceOnce(out: *Pat, s: []const u8, d: []const u8) void {
    if (std.mem.indexOf(u8, s, "{1}")) |i| {
        out.add(s[0..i]);
        out.add(d);
        out.add(s[i + 3 ..]);
    } else out.add(s);
}

fn dkey(f: [5]u8) u32 {
    return (((@as(u32, f[0]) * 4 + f[1]) * 3 + f[2]) * 6 + f[3]) * 3 + f[4];
}

fn glueBy(r: Range, fd: [5]u8) []const u8 {
    if (fd[3] == 3 and fd[0] != 0) return r.glue(0);
    if (fd[3] == 3) return r.glue(1);
    if (fd[3] == 4) return r.glue(2);
    return r.glue(3);
}

/// The interval pattern for a key at a level (0 era to 8 millisecond), from the tables.
fn entry(r: Range, k: Key, single: []const u8, level: u32, e: *Entry) void {
    const sep = r.sep();
    const f = k.f;
    if (k.ds != null or k.ts != null) {
        e.* = .{};
        if (level == 8) return;
        if (k.ds != null and k.ts == null) {
            if (level < 4) r.get(STYLE, k.ds.? * 4 + level, e);
        } else if (k.ds == null) {
            r.get(STYLE, 16 + (k.cy * 4 + k.ts.?) * 8 + level, e);
        } else r.get(STYLE, 16 + 224 + ((k.ds.? * 7 + k.cy) * 4 + k.ts.?) * 8 + level, e);
        return;
    }
    const fd: [5]u8 = f[0..5].*;
    var has_date = false;
    for (fd) |v| has_date = has_date or v != 0;
    var has_time = k.fsd != 0;
    for (f[5..]) |v| has_time = has_time or v != 0;
    if (!has_time and k.z == 0) {
        e.* = .{};
        if (level < 4) r.get(DATE, dkey(fd) * 4 + level, e);
        return;
    }
    if (!has_time) {
        if (level < 4 and r.entryOf(r.cell(DZ, ((k.z - 1) * 864 + dkey(fd)) * 4 + level), e)) return;
        if (ignored(level, single)) e.* = .{} else fallback(e, single, sep);
        return;
    }
    timeEntry(r, k, single, level, e, has_date);
}

fn timeEntry(r: Range, k: Key, single: []const u8, level: u32, e: *Entry, has_date: bool) void {
    const sep = r.sep();
    const f = k.f;
    const fd: [5]u8 = f[0..5].*;
    const tk = date.timeKey(f, k.cy, k.fsd);
    const tpat = r.patOr(TP, k.z * 3024 + tk, single);
    var tab: [5]Entry = undefined;
    var tab_has = @as([5]bool, @splat(false));
    const has_tab = k.fsd == 0 and f[8] == 0;
    if (has_tab) {
        const base = (k.z * 252 + ((@as(u32, f[6]) * 3 + f[7]) * 7 + k.cy) * 4 + f[5]) * 5;
        for (&tab, &tab_has, 0..) |*t, *h, i| h.* = r.entryOf(r.cell(TIME, base + @as(u32, @intCast(i))), t);
    }
    // ICU has interval patterns for every hour skeleton. With a day period (B) it can miss:
    // en-US with a zone has none, and its hour entry reads as one.
    const real = struct {
        fn check(t: *const Entry, h: bool, s: []const u8) bool {
            return h and !t.same and !isFallback(t, s);
        }
    }.check;
    // A 24-hour cycle drops the day period from the skeleton, so it cannot miss for that.
    var h24 = false;
    const tt = Tokens.of(tpat);
    for (tt.slice()) |tok| if (letter(tok)) |c| if (c == 'H' or c == 'k') {
        h24 = true;
    };
    var found = false;
    if (has_tab) {
        found = f[6] != 0 and (f[5] == 0 or h24 or k.z == 0 or real(&tab[3], tab_has[3], sep));
        for (2..5) |i| found = found or real(&tab[i], tab_has[i], sep);
    }
    const tpatf = r.patOr(TPF, k.z * 3024 + tk, tpat);
    if (!has_date) {
        if (level < 4) {
            const w: [5]u8 = if (level == 0) .{ 0, 2, 1, 1, 1 } else .{ 0, 0, 1, 1, 1 };
            var p: Pat = .{};
            date.join(&p, r.glue(3), r.patOr(DPI, level, r.patOr(DP, dkey(w), "")), tpat);
            return fallback(e, p.slice(), sep);
        }
        if (found and level <= 6) {
            if (tab_has[level - 2]) e.* = tab[level - 2] else e.* = .{};
            return;
        }
        const own = r.patOr(TPS, k.z * 3024 + tk, tpat);
        if (ignored(level, own)) e.* = .{} else fallback(e, own, sep);
        return;
    }
    if (level < 4) {
        var g = fd;
        // ICU looks for the field's letter in the skeleton V8 reads off the pattern, so a
        // stand-alone month (L, as en-US picks for a month without a day) counts as missing.
        var stand_alone = false;
        const st = Tokens.of(single);
        for (st.slice()) |tok| stand_alone = stand_alone or letter(tok) == 'L';
        const missing = fd[level + 1] == 0 or (level == 2 and stand_alone);
        var w = g;
        const widen = [_][3]u8{ .{ 3, 4, 1 }, .{ 2, 3, 1 }, .{ 1, 2, 1 }, .{ 0, 1, 2 } };
        for (widen) |x| if (level <= x[0] and w[x[1]] == 0) {
            w[x[1]] = x[2];
        };
        if (found and missing) g = w;
        const table: u32 = if (f[7] == 0 and h24) DPIH else if (f[7] == 0) DPIH12 else DPI;
        const c = r.cell(table, dkey(fd) * 4 + level);
        var p: Pat = .{};
        if (c != dd.none and missing and found) {
            date.join(&p, glueBy(r, w), r.file.string(c), tpatf);
        } else date.join(&p, glueBy(r, g), r.patOr(DP, dkey(g), ""), tpatf);
        if (ignored(level, p.slice())) e.* = .{} else fallback(e, p.slice(), sep);
        return;
    }
    if (found and level <= 6) {
        const t = &tab[level - 2];
        if (tab_has[level - 2] and !t.same) {
            var a: Pat = .{};
            var b: Pat = .{};
            a.add(t.a.slice());
            b.add(t.b.slice());
            glueDate(e, r.gm(), r.patOr(DP, dkey(fd), ""), a.slice(), b.slice());
        } else e.* = .{};
        return;
    }
    if (ignored(level, single)) {
        e.* = .{};
        return;
    }
    const dpn = r.patOr(DPN, dkey(fd), r.patOr(DP, dkey(fd), ""));
    // ICU's time pattern here comes from the normalized time skeleton: one z or v, and no O.
    const zn: u32 = switch (k.z) {
        2 => 1,
        6 => 5,
        3, 4 => 0,
        else => k.z,
    };
    const tpn = r.patOr(TP, zn * 3024 + tk, tpat);
    var a: Pat = .{};
    a.add(tpn);
    addQuoted(&a, sep);
    glueDate(e, r.gm(), dpn, a.slice(), tpn);
}

/// A part's type for a pattern letter, to tell which fields both halves show.
fn fieldType(c: u8) u4 {
    return switch (c) {
        'G' => 0,
        'y', 'u', 'U' => 1,
        'M', 'L' => 2,
        'd' => 3,
        'E', 'c' => 4,
        'a', 'b', 'B' => 5,
        'h', 'H', 'k', 'K' => 6,
        'm' => 7,
        's' => 8,
        'S' => 9,
        else => 10,
    };
}

/// The local fields ICU compares: era, year, month, day, am/pm, hour, minute, second, ms.
fn fieldsAt(env: *const datefmt.Env, t: f64) [9]i64 {
    const lt = datefmt.Local.at(env, t);
    return .{ @intFromBool(lt.g.y > 0), lt.g.y, lt.g.m, lt.g.d, @intFromBool(lt.h >= 12), @mod(lt.h, 12), lt.mi, lt.s, lt.frac };
}

/// The range tables a format reads: its date locale's, en-US's for an en-US format, or none.
fn rangeOf(env: *const datefmt.Env) ?Range {
    if (env.dl) |l| return Range.open(l.file);
    const loc = env.spec.str("locale", "");
    if (std.mem.eql(u8, loc, "en-US") or std.mem.startsWith(u8, loc, "en-US-")) return Range.open(date.fileOf(env.source, ""));
    return null;
}

/// Whether a pattern shows a related or cyclic year, as the Chinese and Korean calendars do.
/// Range tables hold Gregorian patterns, so such a range falls back, as ICU does.
fn lunisolar(p: []const u8) bool {
    const toks = Tokens.of(p);
    for (toks.slice()) |tok| if (letter(tok)) |c| if (c == 'r' or c == 'U') return true;
    return false;
}

/// Formats the range from `x` to `y` into `out` with each part's source, and returns whether
/// the start formatted alone.
pub fn format(env: *const datefmt.Env, x: f64, y: f64, out: *Parts) bool {
    assert(datefmt.valid(x));
    assert(datefmt.valid(y));
    const single = env.spec.str("@pattern", "");
    const fa = fieldsAt(env, x);
    const fb = fieldsAt(env, y);
    var level: ?u32 = null;
    for (fa, fb, 0..) |a, b, i| if (a != b and level == null) {
        level = @intCast(i);
    };
    var e: Entry = .{};
    if (level) |lv| {
        const key = decode(env.spec.str("@rk", ""));
        if (key != null and rangeOf(env) != null and !lunisolar(single)) {
            entry(rangeOf(env).?, key.?, single, lv, &e);
        } else if (!ignored(lv, single)) fallback(&e, single, "\u{2009}\u{2013}\u{2009}");
    }
    if (e.same or e.a.full or e.b.full) {
        datefmt.formatPattern(env, x, single, single, out, .shared);
        return true;
    }
    const halves = [2]Tokens{ Tokens.of(e.a.slice()), Tokens.of(e.b.slice()) };
    var types = [2]u16{ 0, 0 };
    for (halves, &types) |h, *m| for (h.slice()) |tok| if (letter(tok)) |c| {
        m.* |= @as(u16, 1) << fieldType(c);
    };
    const rep = types[0] & types[1];
    const wholes = [2][]const u8{ e.a.slice(), e.b.slice() };
    for (halves, wholes, 0..) |h, whole, hi| {
        const t = if (hi == 0) x else y;
        var first: ?u32 = null;
        var last: ?u32 = null;
        for (h.slice(), 0..) |tok, j| if (letter(tok)) |c| if (rep & (@as(u16, 1) << fieldType(c)) != 0) {
            if (first == null) first = @intCast(j);
            last = @intCast(j);
        };
        var i: u32 = 0;
        while (i < h.n) {
            const s = srcOf(i, first, last, hi);
            var j = i;
            var seg: Pat = .{};
            while (j < h.n and srcOf(j, first, last, hi) == s) : (j += 1) seg.add(h.list[j]);
            datefmt.formatPattern(env, t, seg.slice(), whole, out, s);
            i = j;
        }
    }
    return false;
}

fn srcOf(j: u32, first: ?u32, last: ?u32, half: usize) parts_mod.Source {
    if (first != null and last != null and j >= first.? and j <= last.?) return if (half == 0) .startRange else .endRange;
    return .shared;
}
