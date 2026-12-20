//! FormatDateTimePattern (ECMA-402 11.5.5): an instant formatted with a resolved pattern, in
//! the resolved time zone, calendar and numbering system, as parts. Names come from the date
//! locale's file, or from English's tables. Zone names follow a zone's history: a period
//! before its current rule takes the names its metazone had then.
//!
//! Ported from djs's `crates/djs-core/src/builtins/intl/date.rs` (nanocode 3696f9d0, MIT or
//! Apache-2.0, Copyright Earendil Inc).

const std = @import("std");
const assert = std.debug.assert;
const calendar = @import("calendar.zig");
const data = @import("data.zig");
const date = @import("date.zig");
const dd = @import("datedata.zig");
const numdata = @import("numdata.zig");
const parts_mod = @import("parts.zig");
const spec_mod = @import("spec.zig");
const tz = @import("tz.zig");

const Writer = std.Io.Writer;
const Parts = parts_mod.Parts;
const Spec = spec_mod.Spec;
const Locale = dd.Locale;

const day_names = [_][]const u8{ "Sunday", "Monday", "Tuesday", "Wednesday", "Thursday", "Friday", "Saturday" };
const month_names = [_][]const u8{ "January", "February", "March", "April", "May", "June", "July", "August", "September", "October", "November", "December" };

/// Whether `t` is a time value the formatter takes: TimeClip's range, widened by 31 days each
/// way for Temporal's plain values, which ECMA-402 formats without TimeClip. The earliest,
/// PlainYearMonth -271821-04, starts 18 days before TimeClip's. The JS surface clips a Date's
/// value before it calls the formatter.
pub fn valid(t: f64) bool {
    return std.math.isFinite(t) and @abs(t) <= 8.64e15 + 31 * 8.64e7;
}

/// What a pattern formats with: the zone, date locale, calendar and numbering system.
pub const Env = struct {
    source: data.Source,
    spec: Spec,
    zone: []const u8,
    gmt: bool,
    dl: ?Locale,
    cal: ?calendar.Cal,
    nu: []const u8,

    pub fn init(source: data.Source, spec: Spec) Env {
        const dl_tag = spec.str("@dl", "");
        const dl = if (dl_tag.len > 0) Locale.open(date.fileOf(source, dl_tag)) else null;
        const cal_id = std.fmt.parseInt(u8, spec.str("@cal", "0"), 10) catch 0;
        const cal_file = if (dl) |l| l.file else date.fileOf(source, "");
        return .{
            .source = source,
            .spec = spec,
            .zone = spec.get("@zone") orelse spec.str("timeZone", "UTC"),
            .gmt = spec.has("@gmt"),
            .dl = dl,
            .cal = if (cal_id != 0) calendar.localeFor(cal_file, cal_id) else null,
            .nu = spec.str("numberingSystem", "latn"),
        };
    }
};

/// The local fields of an instant in a zone.
pub const Local = struct {
    za: tz.At,
    days: i64,
    g: tz.Civil,
    wd: u32,
    h: i64,
    mi: i64,
    s: i64,
    frac: i64,

    pub fn at(env: *const Env, t: f64) Local {
        assert(valid(t));
        const ms: i64 = @intFromFloat(t);
        const za = tz.at(env.zone, @divFloor(ms, 1000), env.gmt);
        const local = ms + za.off * 1000;
        const days = @divFloor(local, 86_400_000);
        const in_day = @mod(local, 86_400_000);
        return .{
            .za = za,
            .days = days,
            .g = tz.civil(days),
            .wd = @intCast(@mod(days + 4, 7)),
            .h = @divTrunc(in_day, 3_600_000),
            .mi = @mod(@divTrunc(in_day, 60_000), 60),
            .s = @mod(@divTrunc(in_day, 1000), 60),
            .frac = @mod(in_day, 1000),
        };
    }
};

fn width(n: u32) u16 {
    return if (n == 4) 0 else if (n == 5) 2 else 1;
}

fn zoneKind(letter: u8, n: u32, gmt: bool) u8 {
    return switch (letter) {
        'z' => if (n == 4) 1 else 0,
        'O' => if (n == 4) 3 else 2,
        else => if (gmt) (if (n == 4) 1 else 0) else if (n == 4) 5 else 4,
    };
}

fn num(w: *Writer, v: i64, n: u32) Writer.Error!void {
    if (n >= 2) return w.print("{d:0>2}", .{@as(u64, @intCast(@mod(v, 100)))});
    try w.print("{d}", .{v});
}

/// Formats instant `t` with `pattern`, appending to `out` marked `src`. `whole` is the
/// pattern this one is cut from (a range's half), which decides whether noon and midnight
/// show as such.
pub fn formatPattern(env: *const Env, t: f64, pattern: []const u8, whole: []const u8, out: *Parts, src: parts_mod.Source) void {
    const lt = Local.at(env, t);
    var p: Parts = .{};
    const cf: ?calendar.Date = if (env.cal) |c| calendar.fields(c.id(), lt.days, lt.g) else null;
    const exact = (date.fieldWidth(whole, 'm') == 0 or lt.mi == 0) and (date.fieldWidth(whole, 's') == 0 or lt.s == 0);
    var mark: ?u8 = null;
    var i: u32 = 0;
    while (i < pattern.len) {
        const c = pattern[i];
        if (c == '\'') {
            var j = i + 1;
            var lit: [256]u8 = undefined;
            var lw: Writer = .fixed(&lit);
            while (j < pattern.len) {
                if (pattern[j] == '\'') {
                    if (j + 1 < pattern.len and pattern[j + 1] == '\'') {
                        lw.writeByte('\'') catch {};
                        j += 2;
                        continue;
                    }
                    break;
                }
                lw.writeByte(pattern[j]) catch {};
                j += 1;
            }
            if (lw.end == 0 and j == i + 1) lw.writeByte('\'') catch {};
            p.push(.literal, lw.buffered());
            i = j + 1;
            continue;
        }
        if (calendar.mark(pattern[i..])) |m| {
            mark = m;
            i += 3;
            continue;
        }
        if (!std.ascii.isAlphabetic(c)) {
            p.push(.literal, pattern[i .. i + 1]);
            i += 1;
            continue;
        }
        var n: u32 = 1;
        while (i + n < pattern.len and pattern[i + n] == c) n += 1;
        i += n;
        var buf: [256]u8 = undefined;
        var w: Writer = .fixed(&buf);
        const ty = field(env, &lt, cf, exact, c, n, &mark, &w) catch null;
        if (ty) |x| p.push(x, w.buffered());
    }
    transliterate(env.nu, &p, out, src);
}

/// Writes one field's value and returns its part type, or null for a letter that formats
/// nothing.
fn field(env: *const Env, lt: *const Local, cf: ?calendar.Date, exact: bool, c: u8, n: u32, mark: *?u8, w: *Writer) Writer.Error!?parts_mod.Type {
    if (env.cal) |cl| if (try calendar.field(cl, cf.?, c, n, mark.*, w)) |ty| {
        mark.* = null;
        return std.meta.stringToEnum(parts_mod.Type, ty);
    };
    mark.* = null;
    const y = lt.g.y;
    if (env.dl) |l| if (try localeField(env, l, lt, exact, c, n, w)) |ty| return ty;
    const h = lt.h;
    switch (c) {
        'E' => {
            const name = day_names[lt.wd];
            try w.writeAll(if (n == 4) name else if (n == 5) name[0..1] else name[0..3]);
            return .weekday;
        },
        'G' => {
            const ad = y > 0;
            try w.writeAll(if (n == 4) (if (ad) "Anno Domini" else "Before Christ") else if (n == 5) (if (ad) "A" else "B") else if (ad) "AD" else "BC");
            return .era;
        },
        'y' => {
            const era_year = if (y <= 0) 1 - y else y;
            if (n == 2) try w.print("{d:0>2}", .{@as(u64, @intCast(@mod(era_year, 100)))}) else try w.print("{d}", .{era_year});
            return .year;
        },
        'M', 'L' => {
            const name = month_names[lt.g.m - 1];
            if (n <= 2) try num(w, lt.g.m, n) else try w.writeAll(if (n == 3) name[0..3] else if (n == 4) name else name[0..1]);
            return .month;
        },
        'd' => try num(w, lt.g.d, n),
        'h' => try num(w, if (@mod(h, 12) == 0) 12 else @mod(h, 12), n),
        'K' => try num(w, @mod(h, 12), n),
        'H' => try num(w, h, n),
        'k' => try num(w, if (h == 0) 24 else h, n),
        'm' => try num(w, lt.mi, n),
        's' => try num(w, lt.s, n),
        'S' => {
            var digits: [3]u8 = undefined;
            _ = std.fmt.bufPrint(&digits, "{d:0>3}", .{@as(u64, @intCast(lt.frac))}) catch unreachable;
            try w.writeAll(digits[0..@min(n, 3)]);
            return .fractionalSecond;
        },
        'a' => {
            const ampm = env.spec.str("@ampm", "AM,PM");
            const comma = std.mem.indexOfScalar(u8, ampm, ',') orelse ampm.len;
            try w.writeAll(if (h < 12) ampm[0..comma] else if (comma < ampm.len) ampm[comma + 1 ..] else "PM");
            return .dayPeriod;
        },
        'B' => {
            try w.writeAll(if (h == 12 and exact) (if (n == 5) "n" else "noon") else if (h < 12) "in the morning" else if (h <= 17) "in the afternoon" else if (h <= 20) "in the evening" else "at night");
            return .dayPeriod;
        },
        'z', 'O', 'v' => {
            try englishZone(env, lt.za, zoneKind(c, n, env.gmt), w);
            return .timeZoneName;
        },
        else => return null,
    }
    return switch (c) {
        'd' => .day,
        'h', 'K', 'H', 'k' => .hour,
        'm' => .minute,
        else => .second,
    };
}

fn localeField(env: *const Env, l: Locale, lt: *const Local, exact: bool, c: u8, n: u32, w: *Writer) Writer.Error!?parts_mod.Type {
    const standalone: u16 = if (c == 'c' or c == 'L') 3 else 0;
    switch (c) {
        'E', 'c' => {
            try w.writeAll(l.name(dd.col.days + (standalone + width(n)) * 7 + @as(u16, @intCast(lt.wd))));
            return .weekday;
        },
        'M', 'L' => {
            if (n < 3) return null;
            try w.writeAll(l.name(dd.col.months + (standalone + width(n)) * 12 + @as(u16, @intCast(lt.g.m - 1))));
            return .month;
        },
        'G' => {
            try w.writeAll(l.name(dd.col.eras + width(n) * 2 + @intFromBool(lt.g.y > 0)));
            return .era;
        },
        'a' => {
            try w.writeAll(l.name(dd.col.ampm + @intFromBool(lt.h >= 12)));
            return .dayPeriod;
        },
        'B' => {
            const k: u16 = if (lt.h == 0 and exact) 24 else if (lt.h == 12 and exact) 25 else @intCast(lt.h);
            try w.writeAll(l.name(dd.col.periods + width(n) * 26 + k));
            return .dayPeriod;
        },
        'z', 'O', 'v' => {
            try localeZone(env, l, zoneKind(c, n, env.gmt), lt.za, w);
            return .timeZoneName;
        },
        else => return null,
    }
}

/// An English zone name: a generic name in the repeated hour, a historical period's name, or
/// the zone's current name.
fn englishZone(env: *const Env, za: tz.At, kind: u8, w: *Writer) Writer.Error!void {
    const en = date.fileOf(env.source, "");
    if (kind >= 4 and za.overlap and za.tuple == 0) if (za.zone) |row| if (en.table(dd.ids.en_alt)) |alt| {
        var r: u32 = 0;
        while (r < alt.rows) : (r += 1) if (alt.cell(r, 0) == row) return w.writeAll(alt.text(r, if (kind == 4) 1 else 2));
    };
    if (kind == 2 or kind == 3) return tz.writeGmt(w, za.off, kind == 3);
    if (za.tuple != 0) {
        const t = tz.tuple(za.tuple);
        const id = switch (kind) {
            0 => t[0],
            1 => t[1],
            4 => t[if (za.overlap) 4 else 2],
            else => t[if (za.overlap) 5 else 3],
        };
        return tz.writeName(w, id, za.off);
    }
    const row = za.zone orelse return date.offsetName(w, @divFloor(za.off, 60), kind == 1 or kind == 5, false);
    const names = en.table(dd.ids.en_zones) orelse return;
    const i: u16 = switch (kind) {
        0 => @intFromBool(za.dst),
        1 => 2 + @as(u16, @intFromBool(za.dst)),
        4 => 4,
        else => 5,
    };
    try w.writeAll(names.text(row, i));
}

/// A locale's GMT format: its prefix and minus sign, with Hebrew's left-to-right marks.
fn localeOffset(l: Locale, off: i64, long: bool, w: *Writer) Writer.Error!void {
    const lrm = "\u{200e}";
    var prefix = l.name(dd.col.gmt);
    const marked = std.mem.endsWith(u8, prefix, lrm);
    if (marked) prefix = prefix[0 .. prefix.len - lrm.len];
    const sign = if (off < 0) l.name(dd.col.gmt + 1) else "+";
    const a = @abs(off);
    const h = a / 3600;
    const m = a / 60 % 60;
    const sec = a % 60;
    try w.writeAll(prefix);
    // Hebrew isolates the offset: GMT\u{200e}+5\u{200e}, but GMT-5\u{200e}.
    if (marked and off >= 0) try w.writeAll(lrm);
    try w.writeAll(sign);
    if (long) try w.print("{d:0>2}:{d:0>2}", .{ h, m }) else if (m != 0 or sec != 0) try w.print("{d}:{d:0>2}", .{ h, m }) else try w.print("{d}", .{h});
    if (sec != 0) try w.print(":{d:0>2}", .{sec});
    if (marked) try w.writeAll(lrm);
    if (marked and off < 0 and long) try w.writeAll(lrm);
}

fn zoneSlot(l: Locale, zone_row: u32, slot: u16) ?[]const u8 {
    const t = l.file.table(dd.ids.zones) orelse return null;
    if (zone_row >= t.rows) return null;
    const id = t.cell(zone_row, slot);
    if (id == dd.none) return null;
    return l.file.string(id);
}

fn readSlot(l: Locale, za: tz.At, long: bool, zone_row: u32, slot: u16, w: *Writer) Writer.Error!void {
    const s = zoneSlot(l, zone_row, slot) orelse zoneSlot(l, zone_row, if (slot >= 6) slot - 2 else slot);
    if (s) |x| return w.writeAll(x);
    try localeOffset(l, za.off, long, w);
}

/// A zone name in a date locale.
fn localeZone(env: *const Env, l: Locale, kind: u8, za: tz.At, w: *Writer) Writer.Error!void {
    _ = env;
    if (kind == 2 or kind == 3) return localeOffset(l, za.off, kind == 3, w);
    const long = kind == 1 or kind == 5;
    const overlap = kind >= 4 and za.overlap;
    const slot: u16 = switch (kind) {
        0 => @intFromBool(za.dst),
        1 => 2 + @as(u16, @intFromBool(za.dst)),
        4 => if (overlap) 6 else 4,
        else => if (overlap) 7 else 5,
    };
    // A historical period: its metazone's names, as the history picked them for this locale.
    // A locale the history lacks keeps the zone's own current names.
    if (za.tuple != 0) if (tz.localeIndex(l.file.tag())) |li| {
        const elements = [8]u32{ 0, 0, 1, 1, 2, 3, 4, 5 };
        const r = tz.localeSrc(za.tuple, li, elements[slot]);
        switch (r[0]) {
            .slot => |s| try readSlot(l, za, long, s[0], @intCast(s[1]), w),
            .gmt => try localeOffset(l, za.off, long, w),
            .str => |id| try tz.writeName(w, id, za.off),
            .own => try ownZone(l, za, long, slot, w),
        }
        if (r[1]) |id| try tz.writeName(w, id, za.off);
        return;
    };
    try ownZone(l, za, long, slot, w);
}

fn ownZone(l: Locale, za: tz.At, long: bool, slot: u16, w: *Writer) Writer.Error!void {
    const row = za.zone orelse return localeOffset(l, za.off, long, w);
    try readSlot(l, za, long, row, slot, w);
}

/// Copies `p` to `out`, with digits in numbering system `nu`, and the Arabic decimal
/// separator before fractional seconds in arab and arabext.
fn transliterate(nu: []const u8, p: *const Parts, out: *Parts, src: parts_mod.Source) void {
    const arabic = std.mem.eql(u8, nu, "arab") or std.mem.eql(u8, nu, "arabext");
    var i: u32 = 0;
    while (i < p.n) : (i += 1) {
        var v = p.value(i);
        var tail: []const u8 = "";
        const next_frac = i + 1 < p.n and p.items[i + 1].ty == .fractionalSecond;
        if (arabic and p.items[i].ty == .literal and next_frac and v.len > 0 and (v[v.len - 1] == '.' or v[v.len - 1] == ',')) {
            v = v[0 .. v.len - 1];
            tail = "\u{66b}";
        }
        var buf: [parts_mod.max_text]u8 = undefined;
        var w: Writer = .fixed(&buf);
        numdata.writeDigits(&w, nu, v) catch {
            out.full = true;
            return;
        };
        w.writeAll(tail) catch {};
        out.pushFrom(p.items[i].ty, w.buffered(), src);
    }
    if (p.full) out.full = true;
}
