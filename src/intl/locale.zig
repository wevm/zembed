//! Language tags: canonicalization (ECMA-402 6.2, UTS #35 annex C), likely subtags, and
//! Intl.Locale's construction and getters (ECMA-402 15), as Node does them over ICU 78 and
//! CLDR 48. The tables come from Node through `src/intl/gen/locales.mjs`.
//!
//! Canonicalization follows V8: the tag must start with a well-formed unicode_language_id
//! ("Incorrect locale information provided"), then the whole tag must parse ("Invalid
//! language tag: tag"). Aliases replace subtags, and variants, extensions and keywords sort.
//!
//! Ported from djs's `crates/djs-core/src/builtins/intl/locale.rs` (nanocode 3696f9d0, MIT
//! or Apache-2.0, Copyright Earendil Inc).

const std = @import("std");
const assert = std.debug.assert;
const data = @import("data.zig");

const Writer = std.Io.Writer;

/// Table ids in `locale.zint`, in the order `locales.mjs` writes them.
pub const Id = enum(u16) {
    likely,
    min_keep,
    lang_alias,
    region_alias,
    script_alias,
    variant_alias,
    ext_alias,
    region_hc,
    region_ca,
    region_wk,
    region_tz,
    locale_hc,
    locale_ca,
    locale_wk,
    locale_nu,
    locale_co,
    rtl_scripts,
    plurals,
    plural_ranges,
};

/// The text of table `id`: "key value" lines sorted by key, or "" when the file lacks it.
pub fn tableText(id: Id) []const u8 {
    const f = data.File.open(data.locale_tables, .locale_tables) catch return "";
    const t = f.table(@backingInt(id)) orelse return "";
    assert(t.rows >= 1);
    assert(t.columns == 1);
    return t.text(0, 0);
}

/// The value of `key` in table `id`, by binary search over the lines in place.
pub fn lookup(id: Id, key: []const u8) ?[]const u8 {
    const text = tableText(id);
    var lo: u32 = 0;
    var hi: u32 = @intCast(text.len);
    var steps: u32 = 0;
    while (lo < hi and steps < 64) : (steps += 1) {
        var mid = lo + (hi - lo) / 2;
        while (mid > lo and text[mid - 1] != '\n') mid -= 1;
        const end: u32 = if (std.mem.indexOfScalarPos(u8, text, mid, '\n')) |e| @intCast(e) else @intCast(text.len);
        const line = text[mid..end];
        const space = std.mem.indexOfScalar(u8, line, ' ') orelse line.len;
        switch (std.mem.order(u8, line[0..space], key)) {
            .eq => return if (space < line.len) line[space + 1 ..] else "",
            .lt => lo = end + 1,
            .gt => hi = mid,
        }
    }
    assert(steps < 64);
    return null;
}

/// Whether any key of table `id` starts with `prefix`.
fn hasPrefix(id: Id, prefix: []const u8) bool {
    const text = tableText(id);
    if (std.mem.startsWith(u8, text, prefix)) return true;
    var at: u32 = 0;
    while (std.mem.indexOfPos(u8, text, at, prefix)) |i| : (at = @intCast(i + 1)) {
        if (i > 0 and text[i - 1] == '\n') return true;
    }
    return false;
}

fn allAlpha(s: []const u8) bool {
    for (s) |c| if (!std.ascii.isAlphabetic(c)) return false;
    return true;
}

fn allAlnum(s: []const u8) bool {
    for (s) |c| if (!std.ascii.isAlphanumeric(c)) return false;
    return true;
}

fn allDigit(s: []const u8) bool {
    for (s) |c| if (!std.ascii.isDigit(c)) return false;
    return true;
}

pub fn isLanguage(s: []const u8) bool {
    return allAlpha(s) and (s.len == 2 or s.len == 3 or (s.len >= 5 and s.len <= 8));
}

pub fn isScript(s: []const u8) bool {
    return s.len == 4 and allAlpha(s);
}

pub fn isRegion(s: []const u8) bool {
    return (s.len == 2 and allAlpha(s)) or (s.len == 3 and allDigit(s));
}

pub fn isVariant(s: []const u8) bool {
    if (!allAlnum(s)) return false;
    return (s.len >= 5 and s.len <= 8) or (s.len == 4 and std.ascii.isDigit(s[0]));
}

fn isSingleton(s: []const u8) bool {
    return s.len == 1 and allAlnum(s);
}

/// V8's JSLocale::StartsWithUnicodeLanguageId.
fn startsWithLanguageId(tag: []const u8) bool {
    if (tag.len == 0) return false;
    const body = if (tag[tag.len - 1] == '-') tag[0 .. tag.len - 1] else tag;
    var it = std.mem.splitScalar(u8, body, '-');
    if (!isLanguage(it.first())) return false;
    var next = it.next() orelse return true;
    if (isSingleton(next)) return true;
    if (isScript(next)) next = it.next() orelse return true;
    if (isRegion(next)) next = it.next() orelse return true;
    var count: u32 = 0;
    while (count < 4096) : (count += 1) {
        if (isSingleton(next)) return true;
        if (!isVariant(next)) return false;
        next = it.next() orelse return true;
    }
    return false;
}

/// A span of `Tag.pool`.
pub const R = struct { off: u16 = 0, len: u16 = 0 };
const Kv = struct { k: R = .{}, v: R = .{} };
const Ext = struct { c: u8 = 0, v: R = .{} };
const max_list = 24;

pub const Error = error{ Malformed, TooLong };

/// A parsed tag. Subtags live in `pool`; replacing one appends its new text.
pub const Tag = struct {
    pool: [1536]u8 = undefined,
    used: u16 = 0,
    lang: R = .{},
    script: R = .{},
    region: R = .{},
    variants: [max_list]R = undefined,
    nvariants: u8 = 0,
    attrs: [max_list]R = undefined,
    nattrs: u8 = 0,
    keys: [max_list]Kv = undefined,
    nkeys: u8 = 0,
    has_u: bool = false,
    tlang: R = .{},
    tfields: [max_list]Kv = undefined,
    ntfields: u8 = 0,
    has_t: bool = false,
    other: [max_list]Ext = undefined,
    nother: u8 = 0,
    private: R = .{},

    pub fn str(t: *const Tag, r: R) []const u8 {
        assert(r.off + r.len <= t.used);
        assert(t.used <= t.pool.len);
        return t.pool[r.off..][0..r.len];
    }

    /// Appends `s` to the pool. `case` lowers, uppers or titles it.
    pub fn add(t: *Tag, s: []const u8, case: enum { keep, lower, upper, title }) Error!R {
        if (s.len > t.pool.len - t.used) return error.TooLong;
        const r: R = .{ .off = t.used, .len = @intCast(s.len) };
        for (s, 0..) |c, i| t.pool[t.used + i] = switch (case) {
            .keep => c,
            .lower => std.ascii.toLower(c),
            .upper => std.ascii.toUpper(c),
            .title => if (i == 0) std.ascii.toUpper(c) else std.ascii.toLower(c),
        };
        t.used += @intCast(s.len);
        assert(t.used <= t.pool.len);
        assert(r.len == s.len);
        return r;
    }

    pub fn key(t: *const Tag, k: []const u8) ?[]const u8 {
        for (t.keys[0..t.nkeys]) |kv| if (std.mem.eql(u8, t.str(kv.k), k)) return t.str(kv.v);
        return null;
    }

    /// Sets keyword `k` of the u extension, keeping the keywords sorted.
    pub fn setKey(t: *Tag, k: []const u8, v: []const u8) Error!void {
        t.has_u = true;
        const value = try t.add(v, .keep);
        for (t.keys[0..t.nkeys]) |*kv| if (std.mem.eql(u8, t.str(kv.k), k)) {
            kv.v = value;
            return;
        };
        if (t.nkeys == max_list) return error.TooLong;
        t.keys[t.nkeys] = .{ .k = try t.add(k, .keep), .v = value };
        t.nkeys += 1;
        sortKv(t, t.keys[0..t.nkeys]);
    }

    pub fn writeBase(t: *const Tag, w: *Writer) Writer.Error!void {
        try w.writeAll(t.str(t.lang));
        if (t.script.len > 0) try w.print("-{s}", .{t.str(t.script)});
        if (t.region.len > 0) try w.print("-{s}", .{t.str(t.region)});
        for (t.variants[0..t.nvariants]) |v| try w.print("-{s}", .{t.str(v)});
    }

    /// The tag in canonical order: base name, extensions by singleton, private use last.
    pub fn write(t: *const Tag, w: *Writer) Writer.Error!void {
        try t.writeBase(w);
        var c: u8 = '0';
        while (c <= 'z') : (c += 1) {
            if (c == 't' and t.has_t and (t.tlang.len > 0 or t.ntfields > 0)) {
                try w.writeAll("-t");
                if (t.tlang.len > 0) try w.print("-{s}", .{t.str(t.tlang)});
                for (t.tfields[0..t.ntfields]) |kv| try w.print("-{s}-{s}", .{ t.str(kv.k), t.str(kv.v) });
            } else if (c == 'u' and t.has_u and (t.nattrs > 0 or t.nkeys > 0)) {
                try w.writeAll("-u");
                for (t.attrs[0..t.nattrs]) |a| try w.print("-{s}", .{t.str(a)});
                for (t.keys[0..t.nkeys]) |kv| {
                    try w.print("-{s}", .{t.str(kv.k)});
                    if (kv.v.len > 0) try w.print("-{s}", .{t.str(kv.v)});
                }
            }
            for (t.other[0..t.nother]) |e| if (e.c == c) try w.print("-{c}-{s}", .{ c, t.str(e.v) });
        }
        if (t.private.len > 0) try w.print("-x-{s}", .{t.str(t.private)});
    }
};

fn lessR(t: *const Tag, a: R, b: R) bool {
    return std.mem.order(u8, t.str(a), t.str(b)) == .lt;
}

fn sortR(t: *const Tag, list: []R) void {
    var i: u32 = 1;
    while (i < list.len) : (i += 1) {
        var j = i;
        while (j > 0 and lessR(t, list[j], list[j - 1])) : (j -= 1) std.mem.swap(R, &list[j], &list[j - 1]);
    }
}

fn sortKv(t: *const Tag, list: []Kv) void {
    var i: u32 = 1;
    while (i < list.len) : (i += 1) {
        var j = i;
        while (j > 0 and lessR(t, list[j].k, list[j - 1].k)) : (j -= 1) std.mem.swap(Kv, &list[j], &list[j - 1]);
    }
}

/// Subtags of a lowercased tag, at most `limit`.
const Subtags = struct {
    list: [512][]const u8 = undefined,
    len: u32 = 0,

    fn of(s: []const u8) Error!Subtags {
        var out: Subtags = .{};
        var it = std.mem.splitScalar(u8, s, '-');
        while (it.next()) |p| {
            if (out.len == out.list.len) return error.TooLong;
            out.list[out.len] = p;
            out.len += 1;
        }
        assert(out.len >= 1);
        return out;
    }
};

/// Parses a lowercased unicode_locale_id, or fails when it is not well-formed.
pub fn parse(t: *Tag, s: []const u8) Error!void {
    const subs = try Subtags.of(s);
    const sub = subs.list[0..subs.len];
    if (!isLanguage(sub[0])) return error.Malformed;
    t.lang = try t.add(sub[0], .lower);
    var i: u32 = 1;
    if (i < sub.len and isScript(sub[i])) {
        t.script = try t.add(sub[i], .title);
        i += 1;
    }
    if (i < sub.len and isRegion(sub[i])) {
        t.region = try t.add(sub[i], .upper);
        i += 1;
    }
    while (i < sub.len and isVariant(sub[i])) : (i += 1) {
        for (t.variants[0..t.nvariants]) |v| if (std.mem.eql(u8, t.str(v), sub[i])) return error.Malformed;
        if (t.nvariants == max_list) return error.TooLong;
        t.variants[t.nvariants] = try t.add(sub[i], .lower);
        t.nvariants += 1;
    }
    var seen: [36]bool = @splat(false);
    while (i < sub.len) {
        if (!isSingleton(sub[i])) return error.Malformed;
        const c = sub[i][0];
        const slot: u32 = if (std.ascii.isDigit(c)) c - '0' else c - 'a' + 10;
        if (seen[slot]) return error.Malformed;
        seen[slot] = true;
        i = try parseExtension(t, sub, i + 1, c);
    }
    assert(i == sub.len);
    assert(t.lang.len >= 2);
}

fn join(t: *Tag, parts: []const []const u8) Error!R {
    const start = t.used;
    for (parts, 0..) |p, k| {
        if (k > 0) _ = try t.add("-", .keep);
        _ = try t.add(p, .lower);
    }
    return .{ .off = start, .len = t.used - start };
}

fn parseExtension(t: *Tag, sub: []const []const u8, from: u32, c: u8) Error!u32 {
    var i = from;
    switch (c) {
        'x' => {
            while (i < sub.len and sub[i].len >= 1 and sub[i].len <= 8 and allAlnum(sub[i])) i += 1;
            if (i == from or i != sub.len) return error.Malformed;
            t.private = try join(t, sub[from..i]);
        },
        'u' => {
            t.has_u = true;
            while (i < sub.len and sub[i].len >= 3 and sub[i].len <= 8 and allAlnum(sub[i])) : (i += 1) {
                var dup = false;
                for (t.attrs[0..t.nattrs]) |a| dup = dup or std.mem.eql(u8, t.str(a), sub[i]);
                if (dup) continue;
                if (t.nattrs == max_list) return error.TooLong;
                t.attrs[t.nattrs] = try t.add(sub[i], .lower);
                t.nattrs += 1;
            }
            while (i < sub.len and sub[i].len == 2 and allAlnum(sub[i]) and std.ascii.isAlphabetic(sub[i][1])) {
                const k = sub[i];
                i += 1;
                const ts = i;
                while (i < sub.len and sub[i].len >= 3 and sub[i].len <= 8 and allAlnum(sub[i])) i += 1;
                if (t.key(k) != null) continue;
                if (t.nkeys == max_list) return error.TooLong;
                t.keys[t.nkeys] = .{ .k = try t.add(k, .lower), .v = try join(t, sub[ts..i]) };
                t.nkeys += 1;
            }
            if (i == from) return error.Malformed;
        },
        't' => i = try parseT(t, sub, from),
        else => {
            while (i < sub.len and sub[i].len >= 2 and sub[i].len <= 8 and allAlnum(sub[i])) i += 1;
            if (i == from) return error.Malformed;
            if (t.nother == max_list) return error.TooLong;
            t.other[t.nother] = .{ .c = c, .v = try join(t, sub[from..i]) };
            t.nother += 1;
        },
    }
    assert(i >= from);
    return i;
}

fn parseT(t: *Tag, sub: []const []const u8, from: u32) Error!u32 {
    var i = from;
    t.has_t = true;
    // The t extension's tlang: a unicode_language_id without extensions.
    if (i < sub.len and isLanguage(sub[i])) {
        const ls = i;
        i += 1;
        if (i < sub.len and isScript(sub[i])) i += 1;
        if (i < sub.len and isRegion(sub[i])) i += 1;
        const vs = i;
        while (i < sub.len and isVariant(sub[i])) : (i += 1) {
            // A tlang repeats no variant (UTS #35, Test262 reject-duplicate-variants-in-tlang).
            for (sub[vs..i]) |v| if (std.mem.eql(u8, v, sub[i])) return error.Malformed;
        }
        t.tlang = try join(t, sub[ls..i]);
    }
    while (i < sub.len and sub[i].len == 2 and std.ascii.isAlphabetic(sub[i][0]) and std.ascii.isDigit(sub[i][1])) {
        const k = sub[i];
        i += 1;
        const ts = i;
        while (i < sub.len and sub[i].len >= 3 and sub[i].len <= 8 and allAlnum(sub[i])) i += 1;
        if (ts == i) return error.Malformed;
        var dup = false;
        for (t.tfields[0..t.ntfields]) |kv| dup = dup or std.mem.eql(u8, t.str(kv.k), k);
        if (dup) continue;
        if (t.ntfields == max_list) return error.TooLong;
        t.tfields[t.ntfields] = .{ .k = try t.add(k, .lower), .v = try join(t, sub[ts..i]) };
        t.ntfields += 1;
    }
    if (i == from) return error.Malformed;
    assert(i > from);
    return i;
}

/// Replaces the language (and the fields the rule matched) by an alias replacement, filling
/// the fields the tag lacks (UTS #35 annex C).
fn applyLang(t: *Tag, repl: []const u8, matched_region: bool) Error!void {
    var it = std.mem.splitScalar(u8, repl, '-');
    t.lang = try t.add(it.first(), .lower);
    if (matched_region) t.region = .{};
    var next = it.next();
    if (next) |s| if (isScript(s)) {
        if (t.script.len == 0) t.script = try t.add(s, .title);
        next = it.next();
    };
    if (next) |s| if (isRegion(s)) {
        if (t.region.len == 0) t.region = try t.add(s, .upper);
        next = it.next();
    };
    while (next) |v| : (next = it.next()) {
        var have = false;
        for (t.variants[0..t.nvariants]) |x| have = have or std.ascii.eqlIgnoreCase(t.str(x), v);
        if (have) continue;
        if (t.nvariants == max_list) return error.TooLong;
        t.variants[t.nvariants] = try t.add(v, .lower);
        t.nvariants += 1;
    }
    assert(t.lang.len > 0);
}

fn removeVariant(t: *Tag, i: u32) void {
    assert(i < t.nvariants);
    std.mem.copyForwards(R, t.variants[i .. t.nvariants - 1], t.variants[i + 1 .. t.nvariants]);
    t.nvariants -= 1;
}

/// A lowercase alias key built from parts, in a caller buffer.
fn aliasKey(buf: []u8, parts: []const []const u8) []const u8 {
    var w: Writer = .fixed(buf);
    for (parts, 0..) |p, k| {
        if (k > 0) w.writeByte('-') catch return "";
        for (p) |c| w.writeByte(std.ascii.toLower(c)) catch return "";
    }
    return w.buffered();
}

/// The language alias rule of the variants together: lang-v1-v2 or und-v1-v2.
fn variantsRule(t: *Tag) Error!bool {
    if (t.nvariants <= 1) return false;
    var sorted = t.variants;
    sortR(t, sorted[0..t.nvariants]);
    var joined_buf: [256]u8 = undefined;
    var jw: Writer = .fixed(&joined_buf);
    for (sorted[0..t.nvariants], 0..) |v, k| {
        if (k > 0) jw.writeByte('-') catch return false;
        jw.writeAll(t.str(v)) catch return false;
    }
    var buf: [300]u8 = undefined;
    const r = lookup(.lang_alias, aliasKey(&buf, &.{ t.str(t.lang), jw.buffered() })) orelse
        lookup(.lang_alias, aliasKey(&buf, &.{ "und", jw.buffered() })) orelse return false;
    t.nvariants = 0;
    const lang = t.lang;
    try applyLang(t, r, false);
    if (std.mem.eql(u8, t.str(t.lang), "und")) t.lang = lang;
    return true;
}

fn languageRules(t: *Tag) Error!bool {
    var buf: [300]u8 = undefined;
    var i: u32 = 0;
    while (i < t.nvariants) : (i += 1) {
        const v = t.str(t.variants[i]);
        const hit = lookup(.lang_alias, aliasKey(&buf, &.{ t.str(t.lang), v })) orelse
            if (!std.mem.eql(u8, t.str(t.lang), "und")) lookup(.lang_alias, aliasKey(&buf, &.{ "und", v })) else null;
        if (hit) |r| {
            removeVariant(t, i);
            const lang = t.lang;
            try applyLang(t, r, false);
            if (std.mem.eql(u8, t.str(t.lang), "und")) t.lang = lang;
            return true;
        }
    }
    if (t.region.len > 0) {
        if (lookup(.lang_alias, aliasKey(&buf, &.{ t.str(t.lang), t.str(t.region) }))) |r| {
            try applyLang(t, r, true);
            return true;
        }
    }
    if (lookup(.lang_alias, t.str(t.lang))) |r| {
        try applyLang(t, r, false);
        return true;
    }
    return false;
}

fn regionRule(t: *Tag) Error!bool {
    const r = lookup(.region_alias, t.str(t.region)) orelse return false;
    var opts = std.mem.splitScalar(u8, r, ' ');
    var pick = opts.first();
    if (std.mem.indexOfScalar(u8, r, ' ') != null) {
        var probe: Tag = .{};
        probe.lang = try probe.add(t.str(t.lang), .keep);
        if (t.script.len > 0) probe.script = try probe.add(t.str(t.script), .keep);
        try maximize(&probe);
        while (opts.next()) |o| if (std.mem.eql(u8, o, probe.str(probe.region))) {
            pick = o;
        };
    }
    t.region = try t.add(pick, .keep);
    return true;
}

fn canonicalLanguageId(t: *Tag) Error!void {
    var round: u32 = 0;
    while (round < 8) : (round += 1) {
        if (try variantsRule(t)) continue;
        var changed = try languageRules(t);
        if (t.script.len > 0) if (lookup(.script_alias, t.str(t.script))) |r| {
            t.script = try t.add(r, .keep);
            changed = true;
        };
        if (t.region.len > 0 and try regionRule(t)) changed = true;
        for (t.variants[0..t.nvariants]) |*v| if (lookup(.variant_alias, t.str(v.*))) |r| {
            v.* = try t.add(r, .keep);
            changed = true;
        };
        if (!changed) break;
    }
    sortR(t, t.variants[0..t.nvariants]);
    var i: u32 = 1;
    while (i < t.nvariants) {
        if (std.mem.eql(u8, t.str(t.variants[i]), t.str(t.variants[i - 1]))) removeVariant(t, i) else i += 1;
    }
    assert(round <= 8);
}

/// The canonical type of keyword `k` in extension `ext`.
fn extType(t: *Tag, ext: []const u8, k: []const u8, v: R) Error!R {
    var lower_buf: [512]u8 = undefined;
    if (v.len > lower_buf.len - 16) return v;
    const ty = std.ascii.lowerString(&lower_buf, t.str(v));
    var buf: [600]u8 = undefined;
    if (lookup(.ext_alias, aliasKey(&buf, &.{ ext, k, ty }))) |r| {
        if (std.mem.eql(u8, r, "-")) return .{};
        return try t.add(r, .keep);
    }
    if (std.mem.eql(u8, ty, "true") and std.mem.eql(u8, ext, "u")) return .{};
    return v;
}

fn canonicalTag(t: *Tag) Error!void {
    try canonicalLanguageId(t);
    // ICU turns the variant posix into the keyword va-posix.
    var i: u32 = 0;
    while (i < t.nvariants) : (i += 1) if (std.mem.eql(u8, t.str(t.variants[i]), "posix")) {
        removeVariant(t, i);
        if (t.key("va") == null) try t.setKey("va", "posix");
        break;
    };
    sortR(t, t.attrs[0..t.nattrs]);
    for (t.keys[0..t.nkeys]) |*kv| kv.v = try extType(t, "u", t.str(kv.k), kv.v);
    sortKv(t, t.keys[0..t.nkeys]);
    if (t.tlang.len > 0) {
        var inner: Tag = .{};
        if (parse(&inner, t.str(t.tlang))) {
            try canonicalLanguageId(&inner);
            var buf: [256]u8 = undefined;
            var w: Writer = .fixed(&buf);
            inner.writeBase(&w) catch return error.TooLong;
            t.tlang = try t.add(w.buffered(), .lower);
        } else |_| {}
    }
    for (t.tfields[0..t.ntfields]) |*kv| kv.v = try extType(t, "t", t.str(kv.k), kv.v);
    sortKv(t, t.tfields[0..t.ntfields]);
    assert(t.nkeys <= max_list);
    assert(t.ntfields <= max_list);
}

/// CanonicalizeUnicodeLocaleId as V8 does it.
pub fn canonicalize(t: *Tag, tag: []const u8) error{Refused}!void {
    if (!startsWithLanguageId(tag)) return error.Refused;
    var lower: [1024]u8 = undefined;
    if (tag.len > lower.len) return error.Refused;
    parse(t, std.ascii.lowerString(&lower, tag)) catch return error.Refused;
    canonicalTag(t) catch return error.Refused;
    assert(t.lang.len > 0);
    assert(t.used <= t.pool.len);
}

/// Writes V8's RangeError message for a requested tag `canonicalize` refused. Node 26 shows
/// the tag as given, where djs's older V8 lowered it.
pub fn writeRefusal(w: *Writer, tag: []const u8) Writer.Error!void {
    assert(w.buffer.len > 0);
    try w.writeAll("Invalid language tag: ");
    try w.writeAll(tag);
}

fn langKnown(lang: []const u8) bool {
    if (lookup(.likely, lang) != null) return true;
    var buf: [16]u8 = undefined;
    if (lang.len > 12) return false;
    @memcpy(buf[0..lang.len], lang);
    buf[lang.len] = '-';
    return hasPrefix(.likely, buf[0 .. lang.len + 1]);
}

const Lsr = struct { lang: []const u8, script: []const u8, region: []const u8, buf: [64]u8 };

fn likelyValue(out: *Lsr, k: []const u8, lang: []const u8) bool {
    const v = lookup(.likely, k) orelse return false;
    var w: Writer = .fixed(&out.buf);
    if (v.len > 0 and v[0] == '~') {
        w.print("{s}{s}", .{ lang, v[1..] }) catch return false;
    } else w.writeAll(v) catch return false;
    var it = std.mem.splitScalar(u8, w.buffered(), '-');
    out.lang = it.first();
    out.script = it.next() orelse "";
    out.region = it.next() orelse "";
    assert(out.lang.len > 0);
    return true;
}

fn eql(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, a, b);
}

/// AddLikelySubtags as ICU 78 does it: language, then script (or any), then region (or any).
pub fn maximize(t: *Tag) Error!void {
    var lsr: Lsr = undefined;
    // ICU keeps a full L-S-R, even with Zzzz or ZZ, except a language whose likely region is
    // 001 with region ZZ.
    if (!eql(t.str(t.lang), "und") and t.script.len > 0 and t.region.len > 0) {
        const world = eql(t.str(t.region), "ZZ") and likelyValue(&lsr, t.str(t.lang), t.str(t.lang)) and eql(lsr.region, "001");
        if (!world) return;
    }
    var lang = t.str(t.lang);
    if (eql(lang, "und")) lang = "";
    if (t.script.len > 0 and eql(t.str(t.script), "Zzzz")) t.script = .{};
    if (t.region.len > 0 and eql(t.str(t.region), "ZZ")) t.region = .{};
    if (lang.len > 0 and t.script.len > 0 and t.region.len > 0) return;
    const l = if (lang.len == 0) "und" else lang;
    if (!eql(l, "und") and !langKnown(l)) return;
    var node_buf: [32]u8 = undefined;
    var node: []const u8 = l;
    if (t.script.len > 0) {
        const ls = aliasKeyKeep(&node_buf, &.{ l, t.str(t.script) });
        var probe: [40]u8 = undefined;
        const prefixed = aliasKeyKeep(&probe, &.{ ls, "" });
        if (lookup(.likely, ls) != null or hasPrefix(.likely, prefixed)) node = ls;
    }
    var key_buf: [48]u8 = undefined;
    var found = t.region.len > 0 and likelyValue(&lsr, aliasKeyKeep(&key_buf, &.{ node, t.str(t.region) }), l);
    if (!found) found = likelyValue(&lsr, node, l) or likelyValue(&lsr, l, l) or likelyValue(&lsr, "und", l);
    if (!found) return;
    if (lang.len == 0) t.lang = try t.add(lsr.lang, .keep);
    if (t.script.len == 0) t.script = try t.add(lsr.script, .keep);
    if (t.region.len == 0) t.region = try t.add(lsr.region, .keep);
    assert(t.lang.len > 0);
}

fn aliasKeyKeep(buf: []u8, parts: []const []const u8) []const u8 {
    var w: Writer = .fixed(buf);
    for (parts, 0..) |p, k| {
        if (k > 0) w.writeByte('-') catch return "";
        w.writeAll(p) catch return "";
    }
    return w.buffered();
}

fn sameLsr(a: *const Tag, b: *const Tag) bool {
    return eql(a.str(a.lang), b.str(b.lang)) and eql(a.str(a.script), b.str(b.script)) and
        eql(a.str(a.region), b.str(b.region));
}

/// RemoveLikelySubtags as ICU 78 does it.
pub fn minimize(t: *Tag) Error!void {
    var key_buf: [48]u8 = undefined;
    if (lookup(.min_keep, aliasKeyKeep(&key_buf, &.{ t.str(t.lang), t.str(t.script), t.str(t.region) })) != null) return;
    var max: Tag = .{};
    max.lang = try max.add(t.str(t.lang), .keep);
    if (t.script.len > 0 and !eql(t.str(t.script), "Zzzz")) max.script = try max.add(t.str(t.script), .keep);
    if (t.region.len > 0 and !eql(t.str(t.region), "ZZ")) max.region = try max.add(t.str(t.region), .keep);
    try maximize(&max);
    for ([_][2]bool{ .{ false, false }, .{ false, true }, .{ true, false } }) |sr| {
        var probe: Tag = .{};
        probe.lang = try probe.add(max.str(max.lang), .keep);
        if (sr[0]) probe.script = try probe.add(max.str(max.script), .keep);
        if (sr[1]) probe.region = try probe.add(max.str(max.region), .keep);
        var m = probe;
        try maximize(&m);
        if (sameLsr(&m, &max)) return copyLsr(t, &probe);
    }
    try copyLsr(t, &max);
}

fn copyLsr(t: *Tag, from: *const Tag) Error!void {
    t.lang = try t.add(from.str(from.lang), .keep);
    t.script = if (from.script.len > 0) try t.add(from.str(from.script), .keep) else .{};
    t.region = if (from.region.len > 0) try t.add(from.str(from.region), .keep) else .{};
    assert(t.lang.len > 0);
}

/// The value of a u extension type option (one or more 3-8 alphanumerics).
pub fn isType(s: []const u8) bool {
    if (s.len == 0) return false;
    var it = std.mem.splitScalar(u8, s, '-');
    while (it.next()) |p| if (p.len < 3 or p.len > 8 or !allAlnum(p)) return false;
    return true;
}
