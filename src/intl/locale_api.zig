//! Intl.Locale (ECMA-402 15): the constructor's options and the getters and methods of
//! Intl.Locale.prototype on a canonical tag. The locale information (calendars, hour cycles,
//! week data, numbering systems, collations, time zones, text direction) follows ICU's data
//! as Node reports it, from `locale.zint`.
//!
//! Ported from djs's `locale.rs` (`construct`, `get`; nanocode 3696f9d0, MIT or Apache-2.0,
//! Copyright Earendil Inc).

const std = @import("std");
const assert = std.debug.assert;
const locale = @import("locale.zig");
const spec_mod = @import("spec.zig");

const Writer = std.Io.Writer;
const Ctx = spec_mod.Ctx;
const Fault = spec_mod.Fault;
const Spec = spec_mod.Spec;
const Tag = locale.Tag;

fn eql(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, a, b);
}

fn incorrect(c: *Ctx) Fault {
    return c.range("Incorrect locale information provided", .{});
}

fn parseTag(c: *Ctx, t: *Tag, tag: []const u8) Fault!void {
    // The Locale constructor reports every refused tag with one message, as Node 26 does.
    locale.canonicalize(t, tag) catch return incorrect(c);
    assert(t.lang.len > 0);
}

/// The u extension keys Locale's options set, in option order.
const option_keys = [_][2][]const u8{
    .{ "calendar", "ca" },        .{ "collation", "co" }, .{ "firstDayOfWeek", "fw" },
    .{ "hourCycle", "hc" },       .{ "caseFirst", "kf" }, .{ "numeric", "kn" },
    .{ "numberingSystem", "nu" },
};

/// Replaces the variants with the `variants` option's, which must hold only variant subtags.
/// The second canonicalization sorts them and rejects a duplicate.
fn setVariants(c: *Ctx, t: *Tag, v: []const u8) Fault!void {
    var it = std.mem.splitScalar(u8, v, '-');
    var n: u8 = 0;
    while (it.next()) |p| : (n += 1) {
        if (!locale.isVariant(p) or n == t.variants.len) return incorrect(c);
        t.variants[n] = t.add(p, .lower) catch return incorrect(c);
    }
    assert(n >= 1);
    t.nvariants = n;
    assert(t.nvariants <= t.variants.len);
}

/// Intl.Locale ( tag, options ): the canonical tag with the options applied.
pub fn construct(c: *Ctx, tag: []const u8, raw: Spec, w: *Writer) Fault!void {
    var t: Tag = .{};
    try parseTag(c, &t, tag);
    if (raw.get("language")) |l| {
        if (!locale.isLanguage(l)) return incorrect(c);
        t.lang = t.add(l, .lower) catch return incorrect(c);
    }
    if (raw.get("script")) |s| {
        if (!locale.isScript(s)) return incorrect(c);
        t.script = t.add(s, .title) catch return incorrect(c);
    }
    if (raw.get("region")) |r| {
        if (!locale.isRegion(r)) return incorrect(c);
        t.region = t.add(r, .upper) catch return incorrect(c);
    }
    if (raw.get("variants")) |v| try setVariants(c, &t, v);
    for (option_keys) |ok| {
        const v = raw.get(ok[0]) orelse continue;
        var lower: [256]u8 = undefined;
        const value: []const u8 = if (eql(ok[0], "hourCycle"))
            try raw.choose(c, ok[0], &.{ "h11", "h12", "h23", "h24" }, "", "locale")
        else if (eql(ok[0], "caseFirst"))
            try raw.choose(c, ok[0], &.{ "upper", "lower", "false" }, "", "locale")
        else if (eql(ok[0], "numeric"))
            (if (eql(v, "true")) "" else "false")
        else blk: {
            if (!locale.isType(v) or v.len > lower.len) return incorrect(c);
            break :blk std.ascii.lowerString(&lower, v);
        };
        t.setKey(ok[1], value) catch return incorrect(c);
    }
    // ICU canonicalizes again after the options (an option can be an alias).
    var buf: [1536]u8 = undefined;
    var tw: Writer = .fixed(&buf);
    t.write(&tw) catch return incorrect(c);
    var again: Tag = .{};
    try parseTag(c, &again, tw.buffered());
    again.write(w) catch return error.NoSpace;
}

/// A getter or method of Intl.Locale.prototype on canonical tag `tag`: a string, an
/// `@`-prefixed list, `!t` or `!f`, or nothing for undefined.
pub fn get(c: *Ctx, tag: []const u8, what: []const u8, w: *Writer) Fault!void {
    var t: Tag = .{};
    try parseTag(c, &t, tag);
    write(&t, what, w) catch |err| switch (err) {
        error.WriteFailed => return error.NoSpace,
        error.TooLong, error.Malformed => return incorrect(c),
    };
}

fn keyText(t: *const Tag, k: []const u8, w: *Writer) Writer.Error!void {
    const v = t.key(k) orelse return;
    try w.writeAll(if (v.len == 0) "true" else v);
}

fn write(t: *Tag, what: []const u8, w: *Writer) (Writer.Error || locale.Error)!void {
    if (eql(what, "toString")) return t.write(w);
    if (eql(what, "baseName")) {
        try t.writeBase(w);
        // ICU keeps va-posix in the base name.
        if (t.key("va")) |v| if (eql(v, "posix")) try w.writeAll("-u-va-posix");
        return;
    }
    if (eql(what, "language")) return w.writeAll(t.str(t.lang));
    if (eql(what, "variants")) {
        for (t.variants[0..t.nvariants], 0..) |v, i| try w.print("{s}{s}", .{ if (i == 0) "" else "-", t.str(v) });
        return;
    }
    if (eql(what, "script")) return w.writeAll(t.str(t.script));
    if (eql(what, "region")) return w.writeAll(t.str(t.region));
    for ([_][2][]const u8{ .{ "calendar", "ca" }, .{ "collation", "co" }, .{ "hourCycle", "hc" }, .{ "numberingSystem", "nu" } }) |k|
        if (eql(what, k[0])) return keyText(t, k[1], w);
    // A present keyword's value starts with `=`, so an empty one stays distinct from none.
    if (eql(what, "caseFirst")) return if (t.key("kf")) |v| w.print("={s}", .{v});
    // As Test262 (firstDayOfWeek/valid-id), a valueless fw reads as "", where Node reads "true".
    if (eql(what, "firstDayOfWeek")) return if (t.key("fw")) |v| w.print("={s}", .{v});
    if (eql(what, "numeric")) {
        const on = if (t.key("kn")) |v| v.len == 0 or eql(v, "true") else false;
        return w.writeAll(if (on) "!t" else "!f");
    }
    if (eql(what, "maximize")) {
        try locale.maximize(t);
        return t.write(w);
    }
    if (eql(what, "minimize")) {
        try locale.minimize(t);
        return t.write(w);
    }
    return info(t, what, w);
}

fn info(t: *Tag, what: []const u8, w: *Writer) (Writer.Error || locale.Error)!void {
    var max = t.*;
    try locale.maximize(&max);
    const lists = [_]struct { []const u8, []const u8, ?locale.Id, ?locale.Id, locale.Id, []const u8 }{
        .{ "calendars", "ca", .locale_ca, .region_ca, .region_ca, "gregory" },
        .{ "hourCycles", "hc", .locale_hc, .region_hc, .region_hc, "h23" },
        .{ "collations", "co", null, null, .locale_co, "emoji,eor" },
        .{ "numberingSystems", "nu", null, null, .locale_nu, "latn" },
    };
    for (lists) |l| if (eql(what, l[0])) {
        if (t.key(l[1])) |v| return w.print("@{s}", .{if (v.len == 0) "yes" else v});
        const value = if (l[2]) |own| regionData(t, &max, own, l[3].?, l[5]) else localeData(t, l[4], l[5]);
        return w.print("@{s}", .{value});
    };
    if (eql(what, "timeZones")) {
        if (t.region.len == 0) return;
        return w.print("@{s}", .{locale.lookup(.region_tz, t.str(t.region)) orelse ""});
    }
    if (eql(what, "textInfo")) {
        var rtl = false;
        var it = std.mem.splitScalar(u8, locale.tableText(.rtl_scripts), ',');
        while (it.next()) |s| rtl = rtl or eql(s, max.str(max.script));
        return w.writeAll(if (rtl) "rtl" else "ltr");
    }
    if (eql(what, "weekInfo")) return weekInfo(t, &max, w);
}

/// firstDay:weekend:minimalDays, with a -u-fw- keyword's first day.
fn weekInfo(t: *const Tag, max: *const Tag, w: *Writer) Writer.Error!void {
    const week = regionData(t, max, .locale_wk, .region_wk, "1:6,7:1");
    const days = [_][]const u8{ "mon", "tue", "wed", "thu", "fri", "sat", "sun" };
    if (t.key("fw")) |fw| for (days, 0..) |d, i| if (eql(d, fw)) {
        const colon = std.mem.indexOfScalar(u8, week, ':') orelse 0;
        return w.print("{d}{s}", .{ i + 1, week[colon..] });
    };
    try w.writeAll(week);
}

/// The region of the locale information: rg, the tag's own region, sd, then the likely one.
fn regionFor(t: *const Tag, max: *const Tag, buf: *[2]u8) []const u8 {
    if (subdivisionRegion(t, "rg", buf)) |r| return r;
    if (t.region.len > 0) return t.str(t.region);
    if (subdivisionRegion(t, "sd", buf)) |r| return r;
    assert(max.region.len > 0 or max.lang.len > 0);
    return max.str(max.region);
}

fn subdivisionRegion(t: *const Tag, key: []const u8, buf: *[2]u8) ?[]const u8 {
    const v = t.key(key) orelse return null;
    if (v.len < 3) return null;
    buf.* = .{ std.ascii.toUpper(v[0]), std.ascii.toUpper(v[1]) };
    assert(buf[0] != 0);
    return buf;
}

fn regionData(t: *const Tag, max: *const Tag, own: locale.Id, by_region: locale.Id, default: []const u8) []const u8 {
    const overridden = t.key("rg") != null or (t.region.len == 0 and t.key("sd") != null);
    if (!overridden) {
        var buf: [32]u8 = undefined;
        const k = std.fmt.bufPrint(&buf, "{s}-{s}-{s}", .{ max.str(max.lang), max.str(max.script), max.str(max.region) }) catch "";
        if (locale.lookup(own, k)) |v| return v;
    }
    var rb: [2]u8 = undefined;
    return locale.lookup(by_region, regionFor(t, max, &rb)) orelse default;
}

/// Locale data by ICU's resource fallback of the tag itself: L-S-R, L-S, L-R, L; und is root.
fn localeData(t: *const Tag, table: locale.Id, default: []const u8) []const u8 {
    const l = t.str(t.lang);
    if (eql(l, "und")) return default;
    const s = t.str(t.script);
    const r = t.str(t.region);
    const combos = [_][2]bool{ .{ true, true }, .{ true, false }, .{ false, true }, .{ false, false } };
    for (combos) |sr| {
        var buf: [32]u8 = undefined;
        var w: Writer = .fixed(&buf);
        w.writeAll(l) catch continue;
        if (sr[0] and s.len > 0) w.print("-{s}", .{s}) catch continue;
        if (sr[1] and r.len > 0) w.print("-{s}", .{r}) catch continue;
        if (locale.lookup(table, w.buffered())) |v| return v;
    }
    return default;
}
