//! Intl.DateTimeFormat's option resolution (ECMA-402 11.1, CreateDateTimeFormat) as Node does
//! it over ICU 78: the locale's calendar, numbering system, hour cycle and time zone, and the
//! pattern its fields or styles select. The locale tables come from ICU's own output, so a
//! pattern is looked up by its fields, not built from a skeleton.
//!
//! A locale with date data holds its patterns by date key (weekday, era, year, month, day) and
//! by time key (hour, minute, second, hour cycle, day period, fractional digits), with glues
//! that join a date and a time. English composes from its own tables. `datefmt.zig` formats
//! with the resolved pattern, `daterange.zig` formats ranges, and `calendar.zig` holds the
//! calendars other than the Gregorian one.
//!
//! Ported from djs's `crates/djs-core/src/builtins/intl/date.rs` (nanocode 3696f9d0, MIT or
//! Apache-2.0, Copyright Earendil Inc).

const std = @import("std");
const assert = std.debug.assert;
const calendar = @import("calendar.zig");
const data = @import("data.zig");
const dd = @import("datedata.zig");
const numdata = @import("numdata.zig");
const spec_mod = @import("spec.zig");
const tz = @import("tz.zig");

const Ctx = spec_mod.Ctx;
const Fault = spec_mod.Fault;
const Spec = spec_mod.Spec;
const Out = spec_mod.Out;
const Writer = std.Io.Writer;
const Locale = dd.Locale;

const ctor = "Intl.DateTimeFormat";

/// A pattern under construction, in a fixed buffer. A pattern past it marks `full`, and the
/// format refuses it instead of writing a cut one.
pub const Pat = struct {
    buf: [max]u8 = undefined,
    len: u16 = 0,
    full: bool = false,

    pub const max = 768;

    pub fn add(p: *Pat, s: []const u8) void {
        if (s.len > max - p.len) {
            p.full = true;
            return;
        }
        @memcpy(p.buf[p.len..][0..s.len], s);
        p.len += @intCast(s.len);
        assert(p.len <= max);
    }

    pub fn slice(p: *const Pat) []const u8 {
        assert(p.len <= max);
        return p.buf[0..p.len];
    }

    pub fn set(p: *Pat, s: []const u8) void {
        p.len = 0;
        p.add(s);
    }
};

/// The languages DateTimeFormat has data for (ResolveLocale's available locales).
const languages = [_][]const u8{
    "en", "de", "fr", "es", "it", "pt", "nl", "ja", "zh", "ko", "ru", "pl", "tr", "ar",  "hi", "id", "vi", "hu", "nb", "no",
    "he", "ta", "sr", "cs", "uk", "sv", "da", "ms", "ro", "bn", "el", "sw", "ur", "fil", "ca", "th", "fa",
};

/// Whether DateTimeFormat resolves to language `lang` among the files `source` supplies.
pub fn hasLanguage(source: data.Source, lang: []const u8) bool {
    for (languages) |l| if (eql(l, lang)) return numdata.hasLanguage(source, lang);
    return false;
}

fn eql(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, a, b);
}

pub const widths = [_][]const u8{ "", "long", "short", "narrow" };
pub const nums = [_][]const u8{ "", "numeric", "2-digit" };
pub const months = [_][]const u8{ "", "numeric", "2-digit", "long", "short", "narrow" };
pub const cycles = [_][]const u8{ "h12", "h23", "h11", "h24" };
pub const styles = [_][]const u8{ "full", "long", "medium", "short" };
pub const tz_names = [_][]const u8{ "short", "long", "shortOffset", "longOffset", "shortGeneric", "longGeneric" };
pub const tz_letters = [_][]const u8{ "z", "zzzz", "O", "OOOO", "v", "vvvv" };
const era_only = [_][]const u8{ "", "GGGG", "G", "GGGGG" };

pub fn pos(values: []const []const u8, v: ?[]const u8) u8 {
    const x = v orelse return 0;
    for (values, 0..) |s, i| if (eql(s, x)) return @intCast(i);
    return 0;
}

/// The fields of an option bag, as resolve encodes them: weekday, era, year, month, day, day
/// period, hour, minute, second, each an index into its value list (0: absent).
pub const Fields = [9]u8;

pub fn dateKey(f: Fields) u32 {
    return (((@as(u32, f[0]) * 4 + f[1]) * 3 + f[2]) * 6 + f[3]) * 3 + f[4];
}

pub fn timeKey(f: Fields, cy: u32, fsd: u32) u32 {
    assert(cy < 7);
    return ((((@as(u32, f[6]) * 3 + f[7]) * 3 + f[8]) * 7 + cy) * 4 + f[5]) * 4 + fsd;
}

/// Writes `glue` with the date for {1} and the time for {0}, or date, glue, time.
pub fn join(p: *Pat, glue: []const u8, d: []const u8, t: []const u8) void {
    if (std.mem.indexOfScalar(u8, glue, '{') == null) {
        p.add(d);
        p.add(glue);
        p.add(t);
        return;
    }
    var i: u32 = 0;
    var date_done = false;
    var time_done = false;
    while (i < glue.len) {
        if (!date_done and std.mem.startsWith(u8, glue[i..], "{1}")) {
            p.add(d);
            date_done = true;
            i += 3;
        } else if (!time_done and std.mem.startsWith(u8, glue[i..], "{0}")) {
            p.add(t);
            time_done = true;
            i += 3;
        } else {
            p.add(glue[i .. i + 1]);
            i += 1;
        }
    }
    assert(i == glue.len);
}

/// Replaces each unquoted run of `z` with the letters of the requested zone name.
pub fn subZone(out: *Pat, p: []const u8, letters: []const u8) void {
    var quoted = false;
    var prev: u8 = 0;
    for (p) |c| {
        if (c == '\'') quoted = !quoted;
        if (!quoted and c == 'z') {
            if (prev != 'z') out.add(letters);
        } else out.add(&.{c});
        prev = if (quoted) 0 else c;
    }
}

const Skeleton = struct { f: Fields = @splat(0), z: ?[]const u8 = null };

/// The option-bag fields and zone name of a style pattern's skeleton, or null for a letter an
/// option bag has no field for.
fn skeletonFields(p: []const u8) ?Skeleton {
    var s: Skeleton = .{};
    var quoted = false;
    var i: u32 = 0;
    while (i < p.len) {
        const c = p[i];
        if (c == '\'') {
            quoted = !quoted;
            i += 1;
            continue;
        }
        var n: u32 = 1;
        while (i + n < p.len and p[i + n] == c) n += 1;
        i += n;
        if (quoted or !std.ascii.isAlphabetic(c)) continue;
        const num: u8 = if (n >= 2) 2 else 1;
        switch (c) {
            'E', 'c' => s.f[0] = if (n >= 4) 1 else 2,
            'G' => s.f[1] = if (n >= 4) 1 else 2,
            'y' => s.f[2] = if (n == 2) 2 else 1,
            'M', 'L' => s.f[3] = switch (n) {
                1 => 1,
                2 => 2,
                3 => 4,
                4 => 3,
                else => 5,
            },
            'd' => s.f[4] = num,
            'a' => {},
            'h', 'H', 'k', 'K' => s.f[6] = num,
            'm' => s.f[7] = num,
            's' => s.f[8] = num,
            'z' => s.z = if (n >= 4) "long" else "short",
            'O' => s.z = if (n >= 4) "longOffset" else "shortOffset",
            'v' => s.z = if (n >= 4) "longGeneric" else "shortGeneric",
            else => return null,
        }
    }
    assert(i >= p.len);
    return s;
}

fn hourLetter(p: []const u8) u8 {
    for (p) |c| if (c == 'h' or c == 'H' or c == 'k' or c == 'K') return c;
    return 0;
}

/// A date locale's pattern for date and time styles.
fn stylePattern(out: *Pat, l: Locale, cy: u32, ds: ?u8, ts: ?u8) void {
    const dp = if (ds) |d| l.style(d) else null;
    const tp = if (ts) |t| l.style(4 + cy * 4 + t) else null;
    // V8 rebuilds a date-time style pattern from its skeleton when the hour cycle changes its
    // hour letter (ja long + h11 -> y/M/d aK:mm:ss), as for an option bag.
    if (dp != null and tp != null) {
        const t0 = l.style(4 + ts.?).?;
        if (hourLetter(tp.?) != hourLetter(t0)) {
            var both: Pat = .{};
            both.add(dp.?);
            both.add(" ");
            both.add(tp.?);
            if (skeletonFields(both.slice())) |sk| {
                bagPattern(out, l, sk.f, 0, cy, sk.z);
                if (out.len > 0) return;
            }
        }
    }
    if (dp != null and tp != null) return join(out, l.name(dd.col.style_glue + (ds orelse 3)), dp.?, tp.?);
    if (dp) |d| out.add(d);
    if (tp) |t| out.add(t);
}

/// A date locale's pattern for an option bag.
fn bagPattern(out: *Pat, l: Locale, f: Fields, fsd: u32, cy: u32, tzn: ?[]const u8) void {
    const dk = dateKey(f);
    const tk = timeKey(f, cy, fsd);
    const has_t = f[5] != 0 or f[6] != 0 or f[7] != 0 or f[8] != 0 or fsd != 0;
    const kind: ?u8 = if (tzn) |z| pos(&tz_names, z) else null;
    var p: Pat = .{};
    if (!has_t) {
        p.add(l.cell(if (kind != null) dd.key.datez else dd.key.date, dk) orelse "");
    } else {
        const t = (if (kind) |k| findTimez(l, k, tk) orelse l.cell(dd.key.timez, tk) else l.cell(dd.key.time, tk)) orelse "";
        const weekday_only = f[0] != 0 and f[1] == 0 and f[2] == 0 and f[3] == 0 and f[4] == 0;
        const only_era = f[1] != 0 and f[0] == 0 and f[2] == 0 and f[3] == 0 and f[4] == 0;
        const wex = if (kind == null and weekday_only) findWeekday(l, @as(u32, f[0]) * 3024 + tk) else null;
        if (dk == 0) {
            p.add(t);
        } else if (wex) |w| {
            p.add(w);
        } else {
            const d = if (only_era) era_only[f[1]] else l.cell(dd.key.date, dk) orelse "";
            join(&p, l.name(dd.col.glue + glueIndex(f)), d, t);
        }
    }
    if (kind) |k| subZone(out, p.slice(), tz_letters[k]) else out.add(p.slice());
    if (p.full) out.full = true;
}

/// The glue a date and a time join with, by month width: full (long month with a weekday),
/// long, medium, short.
pub fn glueIndex(f: Fields) u16 {
    if (f[3] == 3 and f[0] != 0) return 0;
    if (f[3] == 3) return 1;
    if (f[3] == 4) return 2;
    return 3;
}

fn findTimez(l: Locale, kind: u8, tk: u32) ?[]const u8 {
    const t = l.file.table(dd.ids.timez_ex) orelse return null;
    return dd.find(t, kind, tk);
}

fn findWeekday(l: Locale, k: u32) ?[]const u8 {
    const t = l.file.table(dd.ids.weekday_ex) orelse return null;
    return dd.find(t, null, k);
}

fn localePattern(out: *Pat, l: Locale, f: Fields, fsd: u32, cy: u32, ds: ?u8, ts: ?u8, tzn: ?[]const u8) void {
    if (ds != null or ts != null) return stylePattern(out, l, cy, ds, ts);
    bagPattern(out, l, f, fsd, cy, tzn);
}

/// The English tables of `en.zint`: patterns by date key, by time key with four cycles, and
/// by style.
fn englishPattern(en: data.File, id: u16, i: u32) ?[]const u8 {
    const t = en.table(id) orelse return null;
    return dd.pattern(en, t.cell(0, @intCast(i)));
}

/// Inserts the zone letters before a time pattern's quoted tail, or appends them.
fn insertZone(out: *Pat, t: []const u8, z: []const u8) void {
    const at = std.mem.indexOf(u8, t, "' (") orelse std.mem.indexOf(u8, t, "' \u{251c}");
    if (at) |i| {
        out.add(t[0..i]);
        out.add(" ");
        out.add(z);
        out.add(t[i..]);
    } else {
        out.add(t);
        out.add(" ");
        out.add(z);
    }
}

/// English's pattern for an option bag.
fn compose(out: *Pat, en: data.File, f: Fields, fsd: u32, cycle: u32, tzn: ?[]const u8) void {
    assert(cycle < 4);
    const dk = dateKey(f);
    // English's time table orders day periods narrow, short, long, where `f[5]` indexes
    // `widths` (long, short, narrow).
    const dp: u32 = if (f[5] == 0) 0 else 4 - @as(u32, f[5]);
    const tk = ((((@as(u32, f[6]) * 3 + f[7]) * 3 + f[8]) * 4 + cycle) * 4 + dp) * 4 + fsd;
    var d = englishPattern(en, dd.ids.en_date, dk);
    const t0 = englishPattern(en, dd.ids.en_time, tk);
    var time: Pat = .{};
    if (t0) |t| {
        var s = t;
        var cut: Pat = .{};
        if (d != null and f[6] == 0) if (std.mem.indexOf(u8, s, "' \u{251c}AM/PM: '")) |i| {
            const rest = s[i..];
            const end = if (std.mem.indexOf(u8, rest, "\u{2524}")) |j| i + j + 3 else s.len;
            cut.add(s[0..i]);
            cut.add(s[end..]);
            s = cut.slice();
        };
        const space = if (tzn != null) std.mem.indexOf(u8, s, " B") else null;
        if (space) |i| {
            time.add(s[0..i]);
            time.add("\u{202f}");
            time.add(s[i + 1 ..]);
        } else time.add(s);
    }
    if (tzn) |z| {
        const letters = tz_letters[pos(&tz_names, z)];
        var zoned: Pat = .{};
        if (t0 != null) insertZone(&zoned, time.slice(), letters) else zoned.add(letters);
        time = zoned;
    }
    const has_t = t0 != null or tzn != null;
    const only_era = f[1] != 0 and f[0] == 0 and f[2] == 0 and f[3] == 0 and f[4] == 0;
    if (only_era and has_t) d = era_only[f[1]];
    const date = d orelse return if (has_t) out.add(time.slice());
    if (!has_t) return out.add(date);
    var weekday_only = true;
    for (date) |c| weekday_only = weekday_only and c == 'E';
    const h12 = cycle == 0 or cycle == 2;
    out.add(date);
    if (weekday_only and f[6] != 0 and fsd == 0 and tzn == null and (h12 or f[7] != 0)) {
        out.add(" ");
    } else if (f[3] == 3) out.add("' at '") else out.add(", ");
    out.add(time.slice());
}

/// A locale's own numeric patterns (en-CA): date, time, glue, time without seconds, am, pm.
fn localTable(chain: *const numdata.Chain) ?data.Table {
    for (chain.files[0..chain.len]) |f| if (f.table(dd.ids.local)) |t| return t;
    return null;
}

fn localPattern(out: *Pat, t: data.Table, f: Fields, fsd: u32, custom: bool) bool {
    if (custom or fsd != 0 or f[0] != 0 or f[1] != 0 or f[5] != 0) return false;
    const date: ?[]const u8 = if (f[2] == 0 and f[3] == 0 and f[4] == 0) null else if (f[2] == 1 and f[3] == 1 and f[4] == 1) t.text(0, 0) else return false;
    const time: ?[]const u8 = if (f[6] == 0 and f[7] == 0 and f[8] == 0) null else if (f[6] == 1 and f[7] == 1 and f[8] == 1) t.text(0, 1) else if (f[6] == 1 and f[7] == 1 and f[8] == 0) t.text(0, 3) else return false;
    if (date == null and time == null) return false;
    if (date) |d| out.add(d);
    if (date != null and time != null) out.add(t.text(0, 2));
    if (time) |x| out.add(x);
    return true;
}

/// English's pattern for date and time styles.
fn englishStyles(out: *Pat, en: data.File, cycle: u32, ds: ?u8, ts: ?u8) void {
    const dp = if (ds) |d| englishPattern(en, dd.ids.en_style, d) else null;
    const tp = if (ts) |t| englishPattern(en, dd.ids.en_style, 4 + cycle * 4 + t) else null;
    if (dp) |d| out.add(d);
    if (dp != null and tp != null) out.add(if (ds.? <= 1) "' at '" else ", ");
    if (tp) |t| out.add(t);
}

/// The longest run of a field's letter anywhere in the pattern, quoted text included.
fn quotedWidth(p: []const u8, letter: u8) u32 {
    var best: u32 = 0;
    var run: u32 = 0;
    for (p) |c| {
        run = if (c == letter) run + 1 else 0;
        best = @max(best, run);
    }
    return best;
}

/// The longest run of a field's letter outside quotes (`j`: any hour letter).
pub fn fieldWidth(p: []const u8, letter: u8) u32 {
    var best: u32 = 0;
    var quoted = false;
    var run: u32 = 0;
    var prev: u8 = 0;
    for (p) |c| {
        if (c == '\'') {
            quoted = !quoted;
            run = 0;
            prev = c;
            continue;
        }
        const hit = !quoted and (c == letter or
            (letter == 'j' and (c == 'h' or c == 'H' or c == 'k' or c == 'K')) or
            (letter == 'E' and c == 'c') or (letter == 'M' and c == 'L') or
            (letter == 'z' and (c == 'z' or c == 'O' or c == 'v')));
        run = if (hit and (run == 0 or c == prev)) run + 1 else if (hit) 1 else 0;
        best = @max(best, run);
        prev = c;
    }
    return best;
}

/// How many times a letter appears outside quotes.
fn unquotedCount(p: []const u8, letter: u8) u32 {
    var quoted = false;
    var n: u32 = 0;
    for (p) |c| {
        if (c == '\'') quoted = !quoted;
        if (!quoted and c == letter) n += 1;
    }
    return n;
}

/// Whether a code point is Unicode White_Space.
fn isSpace(cp: u21) bool {
    return switch (cp) {
        0x09...0x0d, 0x20, 0x85, 0xa0, 0x1680, 0x2000...0x200a, 0x2028, 0x2029, 0x202f, 0x205f, 0x3000 => true,
        else => false,
    };
}

/// Whether a numeric month field has text glued to it (ja M月, cs M.), not a space or the end.
fn monthHasSuffix(p: []const u8) bool {
    var quoted = false;
    for (p, 0..) |c, i| {
        if (c == '\'') {
            quoted = !quoted;
            continue;
        }
        if (quoted or (c != 'M' and c != 'L') or i + 1 >= p.len or p[i + 1] == c) continue;
        var j = i + 1;
        if (p[j] == '\'') j += 1;
        if (j >= p.len) return false;
        const n = std.unicode.utf8ByteSequenceLength(p[j]) catch return true;
        if (j + n > p.len) return true;
        const cp = std.unicode.utf8Decode(p[j..][0..n]) catch return true;
        return !isSpace(cp);
    }
    return false;
}

fn widthIndex(s: []const u8) ?u16 {
    if (eql(s, "long")) return 0;
    if (eql(s, "short")) return 1;
    if (eql(s, "narrow")) return 2;
    return null;
}

/// Whether row columns `a` and `b` of `count` names each hold the same strings.
fn sameRun(l: Locale, a: u16, b: u16, count: u16) bool {
    var i: u16 = 0;
    while (i < count) : (i += 1) if (l.names.cell(0, a + i) != l.names.cell(0, b + i)) return false;
    return true;
}

/// Whether a locale prints a text field the same at two widths. Only the form the pattern
/// prints counts: format (E, M) or stand-alone (c, L).
fn sameNames(l: Locale, pattern: []const u8, letter: u8, a: []const u8, b: []const u8) bool {
    const x = widthIndex(a);
    const y = widthIndex(b);
    switch (letter) {
        'E' => {
            const s: u16 = if (fieldWidth(pattern, 'c') != 0 and unquotedCount(pattern, 'E') == 0) 3 else 0;
            if (x == null or y == null) return false;
            return sameRun(l, dd.col.days + (s + x.?) * 7, dd.col.days + (s + y.?) * 7, 7);
        },
        'G' => {
            if (x == null or y == null) return false;
            return sameRun(l, dd.col.eras + x.? * 2, dd.col.eras + y.? * 2, 2);
        },
        'M' => {
            const s: u16 = if (fieldWidth(pattern, 'L') != 0 and unquotedCount(pattern, 'M') == 0) 3 else 0;
            if (x != null and y != null) return sameRun(l, dd.col.months + (s + x.?) * 12, dd.col.months + (s + y.?) * 12, 12);
            // Narrow months that are bare numbers print like M. ICU's pattern has MMMMM unless
            // text is glued to the number (ja M月, cs d. M.), which V8 reports as numeric.
            if (x == 2 and eql(b, "numeric")) {
                var i: u16 = 0;
                var buf: [4]u8 = undefined;
                while (i < 12) : (i += 1) {
                    const want = std.fmt.bufPrint(&buf, "{d}", .{i + 1}) catch unreachable;
                    if (!eql(l.name(dd.col.months + (s + 2) * 12 + i), want)) return false;
                }
                return !monthHasSuffix(pattern);
            }
            return false;
        },
        else => return false,
    }
}

fn chooseOpt(c: *Ctx, raw: Spec, name: []const u8, values: []const []const u8) Fault!?[]const u8 {
    if (raw.get(name) == null) return null;
    return try raw.choose(c, name, values, "", ctor);
}

/// The options CreateDateTimeFormat reads, resolved against the locale's keywords.
const Options = struct {
    cal: u8 = 0,
    ca_kept: bool = false,
    nu: []const u8 = "latn",
    nu_kept: ?[]const u8 = null,
    hour12: ?bool = null,
    hc: ?[]const u8 = null,
    hc_kept: ?[]const u8 = null,
    zone: []const u8 = "UTC",
    zone_buf: [64]u8 = undefined,
    f: Fields = @splat(0),
    fsd: u32 = 0,
    tzn: ?[]const u8 = null,
    ds: ?u8 = null,
    ts: ?u8 = null,
};

/// A -u- keyword of the first requested tag in the locale's language.
fn keywordOf(tags: []const u8, lang: []const u8, key: []const u8) ?[]const u8 {
    var it = std.mem.splitScalar(u8, tags, '\n');
    while (it.next()) |t| if (eql(spec_mod.language(t), lang)) return spec_mod.keyword(t, key);
    return null;
}

/// A calendar or numberingSystem option's shape: one or more 3-8 alphanumeric subtags.
fn wellFormed(v: []const u8) bool {
    if (v.len == 0) return false;
    var it = std.mem.splitScalar(u8, v, '-');
    while (it.next()) |p| {
        if (p.len < 3 or p.len > 8) return false;
        for (p) |b| if (!std.ascii.isAlphanumeric(b)) return false;
    }
    return true;
}

/// The locale's own numbering system for dates.
fn defaultSystem(locale: []const u8) []const u8 {
    const regions = [_][]const u8{ "BH", "DJ", "EG", "ER", "IL", "IQ", "JO", "KM", "KW", "LB", "MR", "OM", "PS", "QA", "SA", "SD", "SO", "SS", "SY", "TD", "YE" };
    var it = std.mem.splitScalar(u8, locale, '-');
    const lang = it.first();
    if (eql(lang, "ar")) while (it.next()) |s| for (regions) |r| if (eql(r, s)) return "arab";
    if (eql(lang, "bn")) return "beng";
    if (eql(lang, "fa")) return "arabext";
    return "latn";
}

fn readKeywords(c: *Ctx, o: *Options, locale: []const u8, tags: []const u8, raw: Spec) Fault!void {
    const lang = spec_mod.language(locale);
    const ca_opt = raw.get("calendar");
    if (ca_opt) |v| if (!wellFormed(v)) return c.range("Invalid calendar : {s}", .{v});
    const ca_key = if (keywordOf(tags, lang, "ca")) |v| calendar.canonical(v) else null;
    const ca_o = if (ca_opt) |v| calendar.canonical(v) else null;
    if (ca_o) |x| {
        o.cal = x;
        o.ca_kept = ca_key != null and ca_key.? == x;
    } else if (ca_key) |k| {
        o.cal = k;
        o.ca_kept = true;
    } else o.cal = calendar.defaultFor(locale);
    const nu_key = if (keywordOf(tags, lang, "nu")) |v| (if (numdata.supported(v)) v else null) else null;
    const nu_opt = raw.get("numberingSystem");
    if (nu_opt) |v| if (!wellFormed(v)) return c.range("Invalid numberingSystem : {s}", .{v});
    const nu_o = if (nu_opt) |v| (if (numdata.supported(v)) v else null) else null;
    if (nu_o) |x| {
        o.nu = x;
        if (nu_key == null or eql(nu_key.?, x)) o.nu_kept = nu_key;
    } else if (nu_key) |k| {
        o.nu = k;
        o.nu_kept = k;
    } else o.nu = defaultSystem(locale);
    if (raw.get("hour12")) |v| o.hour12 = eql(v, "true");
    const hc_opt = try chooseOpt(c, raw, "hourCycle", &cycles);
    // A supported -u-hc- keyword stands in for hourCycle when neither hourCycle nor hour12 is
    // given. It stays in the resolved locale then, or when hourCycle names the same cycle
    // (ResolveLocale keeps a keyword its option repeats).
    var hc_key: ?[]const u8 = null;
    if (keywordOf(tags, lang, "hc")) |v| for (cycles) |x| if (eql(x, v)) {
        hc_key = x;
    };
    const same = hc_opt != null and hc_key != null and eql(hc_opt.?, hc_key.?);
    if (o.hour12 == null and (hc_opt == null or same)) o.hc_kept = hc_key;
    o.hc = hc_opt orelse o.hc_kept;
    if (raw.get("timeZone")) |z| {
        var w: Writer = .fixed(&o.zone_buf);
        const ok = tz.canonical(z, &w) catch false;
        if (!ok) return c.range("Invalid time zone specified: {s}", .{z});
        o.zone = w.buffered();
    } else {
        // The host's zone, as minutes east of UTC.
        const off = std.fmt.parseInt(i64, raw.str("@offset", "0"), 10) catch 0;
        if (off != 0) {
            var w: Writer = .fixed(&o.zone_buf);
            offsetName(&w, off, true, true) catch {};
            o.zone = w.buffered();
        }
    }
}

/// An offset in minutes as +hh:mm (`bare`), or as GMT, GMT+5 or GMT+05:30 (`long`).
pub fn offsetName(w: *Writer, minutes: i64, long: bool, bare: bool) Writer.Error!void {
    const sign: u8 = if (minutes < 0) '-' else '+';
    const h = @abs(minutes) / 60;
    const m = @abs(minutes) % 60;
    if (bare) return w.print("{c}{d:0>2}:{d:0>2}", .{ sign, h, m });
    if (minutes == 0) return w.writeAll("GMT");
    if (long) return w.print("GMT{c}{d:0>2}:{d:0>2}", .{ sign, h, m });
    if (m == 0) return w.print("GMT{c}{d}", .{ sign, h });
    try w.print("GMT{c}{d}:{d:0>2}", .{ sign, h, m });
}

fn readFields(c: *Ctx, o: *Options, raw: Spec) Fault!void {
    o.f[0] = pos(&widths, try chooseOpt(c, raw, "weekday", widths[1..]));
    o.f[1] = pos(&widths, try chooseOpt(c, raw, "era", widths[1..]));
    o.f[2] = pos(&nums, try chooseOpt(c, raw, "year", nums[1..]));
    o.f[3] = pos(&months, try chooseOpt(c, raw, "month", months[1..]));
    o.f[4] = pos(&nums, try chooseOpt(c, raw, "day", nums[1..]));
    o.f[5] = pos(&widths, try chooseOpt(c, raw, "dayPeriod", &.{ "narrow", "short", "long" }));
    o.f[6] = pos(&nums, try chooseOpt(c, raw, "hour", nums[1..]));
    o.f[7] = pos(&nums, try chooseOpt(c, raw, "minute", nums[1..]));
    o.f[8] = pos(&nums, try chooseOpt(c, raw, "second", nums[1..]));
    if (raw.get("fractionalSecondDigits")) |v| {
        const x = std.fmt.parseFloat(f64, v) catch std.math.nan(f64);
        if (!(x >= 1 and x <= 3)) return c.range("fractionalSecondDigits value is out of range.", .{});
        o.fsd = @intFromFloat(x);
    }
    o.tzn = try chooseOpt(c, raw, "timeZoneName", &tz_names);
    _ = try raw.choose(c, "formatMatcher", &.{ "basic", "best fit" }, "best fit", ctor);
    if (try chooseOpt(c, raw, "dateStyle", &styles)) |d| o.ds = pos(&styles, d);
    if (try chooseOpt(c, raw, "timeStyle", &styles)) |t| o.ts = pos(&styles, t);
    var explicit = o.fsd != 0 or o.tzn != null;
    for (o.f) |x| explicit = explicit or x != 0;
    if ((o.ds != null or o.ts != null) and explicit) return c.typeError("Invalid option : option", .{});
    const need = raw.str("@required", "any");
    // ToDateTimeOptions: toLocaleDateString takes no timeStyle, toLocaleTimeString no dateStyle.
    if (eql(need, "date") and o.ts != null) return c.typeError("Invalid option : timeStyle", .{});
    if (eql(need, "time") and o.ds != null) return c.typeError("Invalid option : dateStyle", .{});
    const defaults = raw.str("@defaults", "date");
    if (o.ds == null and o.ts == null) {
        const f = o.f;
        const has_date = f[0] != 0 or f[2] != 0 or f[3] != 0 or f[4] != 0;
        const has_time = f[5] != 0 or f[6] != 0 or f[7] != 0 or f[8] != 0 or o.fsd != 0;
        const need_defaults = if (eql(need, "date")) !has_date else if (eql(need, "time")) !has_time else !has_date and !has_time;
        if (need_defaults and !eql(defaults, "time")) o.f[2..5].* = .{ 1, 1, 1 };
        if (need_defaults and !eql(defaults, "date")) o.f[6..9].* = .{ 1, 1, 1 };
    } else if (eql(need, "date") and o.ds == null) {
        return c.typeError("Invalid option : dateStyle", .{});
    } else if (eql(need, "time") and o.ts == null) {
        return c.typeError("Invalid option : timeStyle", .{});
    }
}

/// The date locale serving a base locale: the nearest file of its chain with date tables.
pub fn dateLocale(source: data.Source, base: []const u8) ?Locale {
    var buf: [64]u8 = undefined;
    const chain = numdata.Chain.open(source, numdata.fileFor(source, base, &buf));
    for (chain.files[0..chain.len]) |f| if (Locale.open(f)) |l| return l;
    return null;
}

/// The file of a date locale's tag, or English's.
pub fn fileOf(source: data.Source, tag: []const u8) data.File {
    if (tag.len > 0) if (source.get(source.ctx, tag)) |bytes| if (data.File.open(bytes, .locale)) |f| return f else |_| {};
    return data.File.open(data.english, .locale) catch unreachable;
}

/// A pattern for the option bag or styles, without a calendar's own date patterns.
fn build(out: *Pat, source: data.Source, l: ?Locale, local: ?data.Table, o: *const Options, f: Fields, ds: ?u8, ts: ?u8) void {
    const cy = cycleKey(o);
    if (l) |dl| return localePattern(out, dl, f, o.fsd, cy, ds, ts, o.tzn);
    const en = fileOf(source, "");
    if (ds != null or ts != null) return englishStyles(out, en, cycleOf(o), ds, ts);
    if (local) |t| if (localPattern(out, t, f, o.fsd, o.hour12 != null or o.hc != null or o.tzn != null)) return;
    compose(out, en, f, o.fsd, cycleOf(o), o.tzn);
}

/// The hour cycle English's tables index: h12, h23, h11 or h24.
fn cycleOf(o: *const Options) u32 {
    if (o.hour12) |h| return if (h) 0 else 1;
    if (o.hc) |x| return pos(&cycles, x);
    return 0;
}

/// The hour cycle choice a date locale's tables index: none, hour12 true or false, then
/// hourCycle h12, h23, h11 or h24.
fn cycleKey(o: *const Options) u32 {
    if (o.hour12) |h| return if (h) 1 else 2;
    if (o.hc) |x| return 3 + @as(u32, pos(&cycles, x));
    return 0;
}

/// ResolveLocale and CreateDateTimeFormat for `locale`, chosen from the requested `tags`.
pub fn resolve(c: *Ctx, source: data.Source, locale: []const u8, tags: []const u8, raw: Spec, out: *Out) Fault!void {
    var o: Options = .{};
    try readKeywords(c, &o, locale, tags, raw);
    try readFields(c, &o, raw);
    const dl = dateLocale(source, locale);
    var buf: [64]u8 = undefined;
    const chain = numdata.Chain.open(source, numdata.fileFor(source, locale, &buf));
    const local = if (dl == null) localTable(&chain) else null;
    const cal_file = if (dl) |l| l.file else fileOf(source, "");
    const cal = if (o.cal != 0) calendar.localeFor(cal_file, o.cal) else null;
    if (o.cal != 0 and cal == null) {
        // No names or patterns for this calendar in this locale: format Gregorian, as
        // resolvedOptions then reports.
        o.cal = 0;
        o.ca_kept = false;
    }
    var pattern: Pat = .{};
    if (cal) |cl| {
        const has_t = o.f[5] != 0 or o.f[6] != 0 or o.f[7] != 0 or o.f[8] != 0 or o.fsd != 0 or o.ts != null;
        var time: Pat = .{};
        if (has_t) {
            const own = cl.time(o.f, o.fsd, cycleKey(&o), o.ts, o.tzn != null);
            if (own) |t| {
                if (o.tzn) |z| subZone(&time, t, tz_letters[pos(&tz_names, z)]) else time.add(t);
            } else {
                var tf = o.f;
                tf[0..5].* = .{ 0, 0, 0, 0, 0 };
                build(&time, source, dl, local, &o, tf, null, o.ts);
            }
        }
        var p: Pat = .{};
        cl.compose(&p, o.f, o.ds, time.slice(), o.tzn != null);
        if (o.tzn != null and !has_t) subZone(&pattern, p.slice(), tz_letters[pos(&tz_names, o.tzn.?)]) else pattern.add(p.slice());
        if (time.full or p.full) pattern.full = true;
    } else build(&pattern, source, dl, local, &o, o.f, o.ds, o.ts);
    if (pattern.full) return c.range("Intl.DateTimeFormat pattern too long", .{});
    try writeResolved(out, &o, locale, pattern.slice(), dl, local, raw);
}

fn writeResolved(out: *Out, o: *const Options, locale: []const u8, pattern: []const u8, dl: ?Locale, local: ?data.Table, raw: Spec) Fault!void {
    var lb: [256]u8 = undefined;
    var lw: Writer = .fixed(&lb);
    lw.writeAll(locale) catch return error.NoSpace;
    // Unicode extension keywords in key order: ca, hc, nu.
    var first = true;
    const kept = [3]?[]const u8{ if (o.ca_kept) calendar.names[o.cal] else null, o.hc_kept, o.nu_kept };
    const keys = [3][]const u8{ "ca", "hc", "nu" };
    for (kept, keys) |k, key| if (k) |v| {
        lw.print("{s}{s}-{s}", .{ if (first) "-u-" else "-", key, v }) catch return error.NoSpace;
        first = false;
    };
    try out.put("locale", lw.buffered());
    try out.put("calendar", calendar.names[o.cal]);
    if (o.cal != 0) {
        var cb: [4]u8 = undefined;
        try out.put("@cal", std.fmt.bufPrint(&cb, "{d}", .{o.cal}) catch unreachable);
    }
    try out.put("numberingSystem", o.nu);
    // V8 resolves a link to ICU's canonical zone, so Asia/Kolkata reads Asia/Calcutta, where
    // ECMA-402 keeps the requested name.
    try out.put("timeZone", o.zone);
    if (raw.get("timeZone")) |z| if (tz.greenwichAlias(z)) {
        try out.put("@zone", "Africa/Abidjan");
        try out.put("@gmt", "1");
    };
    if (fieldWidth(pattern, 'j') != 0) {
        const hc: []const u8 = if (fieldWidth(pattern, 'h') != 0) "h12" else if (fieldWidth(pattern, 'K') != 0) "h11" else if (fieldWidth(pattern, 'k') != 0) "h24" else "h23";
        try out.put("hourCycle", hc);
        try out.put("hour12", if (eql(hc, "h12") or eql(hc, "h11")) "!t" else "!f");
    }
    if (o.ds == null and o.ts == null) try writeFields(out, o, pattern, dl) else {
        if (o.ds) |d| try out.put("dateStyle", styles[d]);
        if (o.ts) |t| try out.put("timeStyle", styles[t]);
    }
    if (local) |t| {
        var ab: [64]u8 = undefined;
        try out.put("@ampm", std.fmt.bufPrint(&ab, "{s},{s}", .{ t.text(0, 4), t.text(0, 5) }) catch "AM,PM");
    }
    if (dl) |l| try out.put("@dl", l.file.tag());
    try out.put("@pattern", pattern);
    // The range key: fields, fractional digits, cycle choice, zone name kind, styles.
    var rk: [14]u8 = undefined;
    for (o.f, 0..) |x, i| rk[i] = '0' + x;
    rk[9] = '0' + @as(u8, @intCast(o.fsd));
    rk[10] = '0' + @as(u8, @intCast(cycleKey(o)));
    rk[11] = if (o.tzn) |z| '1' + pos(&tz_names, z) else '0';
    rk[12] = if (o.ds) |d| '0' + d else '9';
    rk[13] = if (o.ts) |t| '0' + t else '9';
    try out.put("@rk", &rk);
}

fn writeFields(out: *Out, o: *const Options, pattern: []const u8, dl: ?Locale) Fault!void {
    const names = [_][]const u8{ "weekday", "era", "year", "month", "day", "dayPeriod", "hour", "minute", "second", "fractionalSecondDigits", "timeZoneName" };
    const letters = "EGyMdBjmsSz";
    for (names, letters) |name, letter| {
        var count = fieldWidth(pattern, letter);
        // V8 finds a field by substring over the whole pattern, quoted text included, so pt
        // "MMM 'de' y" also reports day: numeric.
        if (count == 0 and std.mem.indexOfScalar(u8, "EGyMdms", letter) != null) count = quotedWidth(pattern, letter);
        if (count == 0) continue;
        var v: []const u8 = switch (letter) {
            'E', 'G' => if (count == 4) "long" else if (count == 5) "narrow" else "short",
            'B' => if (o.f[5] == 3) "narrow" else if (o.f[5] == 2) "short" else "long",
            'M' => switch (count) {
                1 => "numeric",
                2 => "2-digit",
                3 => "short",
                4 => "long",
                else => "narrow",
            },
            'S' => {
                try out.num(name, count);
                continue;
            },
            'z' => o.tzn orelse "short",
            else => if (count == 2) "2-digit" else "numeric",
        };
        // The locale tables come from ICU's output, so where two widths print the same names
        // they can hold the other width's letters. ICU's own pattern has the requested width
        // then, and V8 reports it.
        const asked: []const u8 = switch (letter) {
            'E' => widths[o.f[0]],
            'G' => widths[o.f[1]],
            'M' => months[o.f[3]],
            else => "",
        };
        if (asked.len > 0 and !eql(asked, v)) if (dl) |l| if (sameNames(l, pattern, letter, asked, v)) {
            v = asked;
        };
        try out.put(name, v);
    }
}
