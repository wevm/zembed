//! A locale's number data: its file and its parents' (`src/intl/gen/numbers.mjs`), the
//! numbering systems, and which file serves a locale. A regional file leaves out what its
//! parent holds, so a row table looks a key up along the chain, and a whole table comes from
//! the nearest file that has it.

const std = @import("std");
const assert = std.debug.assert;
const data = @import("data.zig");

pub const Id = enum(u16) { info = 1, symbols = 2, units = 5, per = 6, compound = 7, percent_per = 8, compact = 9, currency = 10 };

/// Symbol row columns.
pub const Sym = enum(u16) { nu, decimal, group, cur_decimal, cur_group, minus, plus, percent, exp, nan, infinity, dec_neg, cur, cur_neg, acct, acct_neg, pct, pct_neg };

/// Info row columns.
pub const Info = enum(u16) { parent, nu, range_sep, approx, pct_gap, min2 };

/// The simple units ECMA-402 sanctions (Table 2), in the order the files index them.
pub const units = [_][]const u8{ "acre", "bit", "byte", "celsius", "centimeter", "day", "degree", "fahrenheit", "fluid-ounce", "foot", "gallon", "gigabit", "gigabyte", "gram", "hectare", "hour", "inch", "kilobit", "kilobyte", "kilogram", "kilometer", "liter", "megabit", "megabyte", "meter", "microsecond", "mile", "mile-scandinavian", "milliliter", "millimeter", "millisecond", "minute", "month", "nanosecond", "ounce", "percent", "petabyte", "pound", "second", "stone", "terabit", "terabyte", "week", "yard", "year" };

pub fn unitIndex(u: []const u8) ?u16 {
    for (units, 0..) |x, i| if (std.mem.eql(u8, x, u)) return @intCast(i);
    return null;
}

/// A file and its parents, nearest first.
pub const Chain = struct {
    files: [3]data.File = undefined,
    len: u32 = 0,

    /// The chain of the file `tag` names, from `source`, ending at English when it lacks one.
    pub fn open(source: data.Source, tag: []const u8) Chain {
        var c: Chain = .{};
        var name = tag;
        while (c.len < 3) {
            const bytes = source.get(source.ctx, name) orelse break;
            const f = data.File.open(bytes, .locale) catch break;
            c.files[c.len] = f;
            c.len += 1;
            const ti = f.table(@backingInt(Id.info)) orelse break;
            name = ti.text(0, @backingInt(Info.parent));
            if (name.len == 0) break;
        }
        if (c.len == 0) {
            c.files[0] = data.File.open(data.english, .locale) catch unreachable;
            c.len = 1;
        }
        assert(c.len >= 1);
        assert(c.len <= 3);
        return c;
    }

    pub fn first(c: *const Chain) data.File {
        assert(c.len >= 1);
        return c.files[0];
    }

    /// The nearest file's table `id`.
    pub fn whole(c: *const Chain, id: Id) ?data.Table {
        for (c.files[0..c.len]) |f| if (f.table(@backingInt(id))) |t| return t;
        return null;
    }

    /// The row of a row table whose first columns hold `key` (numbers or strings), along the chain.
    pub fn row(c: *const Chain, id: Id, key: []const Key) ?Row {
        for (c.files[0..c.len]) |f| {
            const t = f.table(@backingInt(id)) orelse continue;
            var r: u32 = 0;
            while (r < t.rows) : (r += 1) if (matches(t, r, key)) return .{ .table = t, .index = r };
        }
        return null;
    }

    pub fn info(c: *const Chain, col: Info) []const u8 {
        const t = c.files[0].table(@backingInt(Id.info)) orelse return "";
        assert(t.rows >= 1);
        return t.text(0, @backingInt(col));
    }
};

pub const Key = union(enum) { n: u16, s: []const u8 };

fn matches(t: data.Table, r: u32, key: []const Key) bool {
    for (key, 0..) |k, i| {
        const col: u16 = @intCast(i);
        switch (k) {
            .n => |n| if (t.cell(r, col) != n) return false,
            .s => |s| if (!std.mem.eql(u8, t.text(r, col), s)) return false,
        }
    }
    return true;
}

pub const Row = struct {
    table: data.Table,
    index: u32,

    pub fn text(r: Row, col: u16) []const u8 {
        return r.table.text(r.index, col);
    }

    pub fn num(r: Row, col: u16) u16 {
        return r.table.cell(r.index, col);
    }

    /// The text of a plural column group starting at `col`: the category's, else other's.
    pub fn plural(r: Row, col: u16, category: u3) []const u8 {
        const own = r.text(col + category);
        return if (own.len > 0) own else r.text(col + 5);
    }
};

/// The symbol row of numbering system `nu`, else the latn row.
pub fn symbols(c: *const Chain, nu: []const u8) Row {
    if (c.row(.symbols, &.{.{ .s = nu }})) |r| return r;
    if (c.row(.symbols, &.{.{ .s = "latn" }})) |r| return r;
    const t = c.whole(.symbols).?;
    return .{ .table = t, .index = 0 };
}

/// The file of `source` that serves a base locale: lang-region, lang-script, the script a
/// region implies, Latin American Spanish, then the language, then English.
pub fn fileFor(source: data.Source, base: []const u8, buf: []u8) []const u8 {
    var it = std.mem.splitScalar(u8, base, '-');
    const lang = it.first();
    var script: []const u8 = "";
    var region: []const u8 = "";
    while (it.next()) |p| {
        if (p.len == 4 and script.len == 0 and region.len == 0) script = p else if ((p.len == 2 or p.len == 3) and region.len == 0) region = p;
    }
    var w: std.Io.Writer = .fixed(buf);
    if (region.len > 0) {
        w.print("{s}-{s}", .{ lang, region }) catch return lang;
        if (has(source, w.buffered()) and (script.len == 0 or !std.mem.eql(u8, lang, "zh"))) return w.buffered();
    }
    w.end = 0;
    const implied = impliedScript(lang, script, region);
    if (implied.len > 0) {
        if (std.mem.eql(u8, lang, "zh") and std.mem.eql(u8, implied, "Hant") and (eql(region, "HK") or eql(region, "MO")) and has(source, "zh-HK")) return "zh-HK";
        w.print("{s}-{s}", .{ lang, implied }) catch return lang;
        if (has(source, w.buffered())) return w.buffered();
    }
    if (std.mem.eql(u8, lang, "es") and region.len > 0 and latinAmerica(region) and has(source, "es-419")) return "es-419";
    if (has(source, lang)) return lang;
    assert(lang.len <= base.len);
    return "en";
}

fn has(source: data.Source, tag: []const u8) bool {
    return source.get(source.ctx, tag) != null;
}

fn eql(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, a, b);
}

fn impliedScript(lang: []const u8, script: []const u8, region: []const u8) []const u8 {
    if (script.len > 0) return script;
    if (eql(lang, "zh") and (eql(region, "TW") or eql(region, "HK") or eql(region, "MO"))) return "Hant";
    assert(region.len <= 3);
    return "";
}

fn latinAmerica(region: []const u8) bool {
    const list = [_][]const u8{ "419", "AR", "BO", "BR", "BZ", "CL", "CO", "CR", "CU", "DO", "EC", "GT", "HN", "MX", "NI", "PA", "PE", "PR", "PY", "SV", "US", "UY", "VE" };
    for (list) |r| if (eql(r, region)) return true;
    return false;
}

/// Whether `source` supplies a file for language `lang`.
pub fn hasLanguage(source: data.Source, lang: []const u8) bool {
    return source.has_language(source.ctx, lang);
}

/// The decimal numbering systems ICU formats in, with each one's zero digit.
const zeros = [_]struct { []const u8, u21 }{
    .{ "adlm", 0x1e950 },     .{ "ahom", 0x11730 },     .{ "arab", 0x660 },       .{ "arabext", 0x6f0 },    .{ "bali", 0x1b50 },
    .{ "beng", 0x9e6 },       .{ "bhks", 0x11c50 },     .{ "brah", 0x11066 },     .{ "cakm", 0x11136 },     .{ "cham", 0xaa50 },
    .{ "deva", 0x966 },       .{ "diak", 0x11950 },     .{ "fullwide", 0xff10 },  .{ "gara", 0x10d40 },     .{ "gong", 0x11da0 },
    .{ "gonm", 0x11d50 },     .{ "gujr", 0xae6 },       .{ "gukh", 0x16130 },     .{ "guru", 0xa66 },       .{ "hmng", 0x16b50 },
    .{ "hmnp", 0x1e140 },     .{ "java", 0xa9d0 },      .{ "kali", 0xa900 },      .{ "kawi", 0x11f50 },     .{ "khmr", 0x17e0 },
    .{ "knda", 0xce6 },       .{ "krai", 0x16d70 },     .{ "lana", 0x1a80 },      .{ "lanatham", 0x1a90 },  .{ "laoo", 0xed0 },
    .{ "latn", 0x30 },        .{ "lepc", 0x1c40 },      .{ "limb", 0x1946 },      .{ "mathbold", 0x1d7ce }, .{ "mathdbl", 0x1d7d8 },
    .{ "mathmono", 0x1d7f6 }, .{ "mathsanb", 0x1d7ec }, .{ "mathsans", 0x1d7e2 }, .{ "mlym", 0xd66 },       .{ "modi", 0x11650 },
    .{ "mong", 0x1810 },      .{ "mroo", 0x16a60 },     .{ "mtei", 0xabf0 },      .{ "mymr", 0x1040 },      .{ "mymrepka", 0x116da },
    .{ "mymrpao", 0x116d0 },  .{ "mymrshan", 0x1090 },  .{ "mymrtlng", 0xa9f0 },  .{ "nagm", 0x1e4f0 },     .{ "newa", 0x11450 },
    .{ "nkoo", 0x7c0 },       .{ "olck", 0x1c50 },      .{ "onao", 0x1e5f1 },     .{ "orya", 0xb66 },       .{ "osma", 0x104a0 },
    .{ "outlined", 0x1ccf0 }, .{ "rohg", 0x10d30 },     .{ "saur", 0xa8d0 },      .{ "segment", 0x1fbf0 },  .{ "shrd", 0x111d0 },
    .{ "sind", 0x112f0 },     .{ "sinh", 0xde6 },       .{ "sora", 0x110f0 },     .{ "sund", 0x1bb0 },      .{ "sunu", 0x11bf0 },
    .{ "takr", 0x116c0 },     .{ "talu", 0x19d0 },      .{ "tamldec", 0xbe6 },    .{ "telu", 0xc66 },       .{ "thai", 0xe50 },
    .{ "tibt", 0xf20 },       .{ "tirh", 0x114d0 },     .{ "tnsa", 0x16ac0 },     .{ "tols", 0x11de0 },     .{ "vaii", 0xa620 },
    .{ "wara", 0x118e0 },     .{ "wcho", 0x1e2f0 },
};
const hanidec = [_]u21{ 0x3007, 0x4e00, 0x4e8c, 0x4e09, 0x56db, 0x4e94, 0x516d, 0x4e03, 0x516b, 0x4e5d };

pub fn supported(nu: []const u8) bool {
    if (eql(nu, "hanidec")) return true;
    for (zeros) |z| if (eql(z[0], nu)) return true;
    return false;
}

/// Writes ASCII digits `s` in numbering system `nu`.
pub fn writeDigits(w: *std.Io.Writer, nu: []const u8, s: []const u8) std.Io.Writer.Error!void {
    if (nu.len == 0 or eql(nu, "latn")) return w.writeAll(s);
    var zero: ?u21 = null;
    for (zeros) |z| if (eql(z[0], nu)) {
        zero = z[1];
    };
    var buf: [4]u8 = undefined;
    for (s) |c| {
        if (!std.ascii.isDigit(c)) {
            try w.writeByte(c);
            continue;
        }
        const d = c - '0';
        const cp: u21 = if (eql(nu, "hanidec")) hanidec[d] else if (zero) |z| z + d else c;
        const n = std.unicode.utf8Encode(cp, &buf) catch unreachable;
        try w.writeAll(buf[0..n]);
    }
}

/// The locale's own numbering system: Locale data's first, as ICU's resource fallback finds it.
pub fn defaultSystem(base: []const u8) []const u8 {
    const locale = @import("locale.zig");
    var it = std.mem.splitScalar(u8, base, '-');
    const lang = it.first();
    var script: []const u8 = "";
    var region: []const u8 = "";
    while (it.next()) |p| {
        if (p.len == 4 and script.len == 0) script = p else if (p.len == 2 or p.len == 3) region = p;
    }
    var buf: [32]u8 = undefined;
    const keys = [_][3][]const u8{ .{ lang, script, region }, .{ lang, script, "" }, .{ lang, "", region }, .{ lang, "", "" } };
    for (keys) |k| {
        var w: std.Io.Writer = .fixed(&buf);
        w.writeAll(k[0]) catch continue;
        if (k[1].len > 0) w.print("-{s}", .{k[1]}) catch continue;
        if (k[2].len > 0) w.print("-{s}", .{k[2]}) catch continue;
        if (locale.lookup(.locale_nu, w.buffered())) |v| {
            const end = std.mem.indexOfScalar(u8, v, ',') orelse v.len;
            return v[0..end];
        }
    }
    return "latn";
}
