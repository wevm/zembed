//! Intl table files, read in place: the bytes stay where the host keeps them, and no lookup
//! copies or decodes a table. `src/intl/gen/zint.mjs` writes them and documents the layout.
//! A file is a header, a directory of u16 tables, string ends and a UTF-8 pool.
//!
//! `Source` is the loader interface: a host returns a locale's file as a borrowed slice that
//! outlives the call (`intl.callWith`). Cells embed every locale (`embedded`). English and the locale
//! tables are always embedded, so a host that supplies no other locale still formats English.

const std = @import("std");
const assert = std.debug.assert;

pub const version: u16 = 1;
pub const header_len: u32 = 96;

pub const Kind = enum(u16) { locale_tables = 0, locale = 1 };

pub const OpenError = error{Malformed};

/// A validated file. Every offset and index it hands out lies inside `bytes`.
pub const File = struct {
    bytes: []const u8,
    strings: u32,
    ends: u32,
    pool: u32,
    tables: u32,
    directory: u32,

    /// Checks the header and that every table and string lies inside `bytes`. The work is
    /// one pass over the directory, never over the tables.
    pub fn open(bytes: []const u8, kind: Kind) OpenError!File {
        if (bytes.len < header_len or bytes.len > std.math.maxInt(u32)) return error.Malformed;
        if (!std.mem.eql(u8, bytes[0..4], "ZINT")) return error.Malformed;
        if (read16(bytes, 4) != version or read16(bytes, 6) != @backingInt(kind)) return error.Malformed;
        const len: u32 = @intCast(bytes.len);
        const f: File = .{
            .bytes = bytes,
            .strings = read32(bytes, 72),
            .ends = read32(bytes, 76),
            .pool = read32(bytes, 80),
            .tables = read32(bytes, 84),
            .directory = read32(bytes, 88),
        };
        if (f.strings == 0 or f.strings > 0x10000) return error.Malformed;
        if (f.ends > len or (len - f.ends) / 4 < f.strings + 1) return error.Malformed;
        if (read32(bytes, f.ends + f.strings * 4) > len - f.pool or f.pool > len) return error.Malformed;
        if (f.directory > len or (len - f.directory) / 12 < f.tables) return error.Malformed;
        var i: u32 = 0;
        while (i < f.tables) : (i += 1) {
            const d = f.directory + i * 12;
            const cells = read32(bytes, d + 4);
            const at = read32(bytes, d + 8);
            if (read16(bytes, d + 2) == 0 or at > len or (len - at) / 2 < cells) return error.Malformed;
        }
        assert(f.strings >= 1);
        assert(f.directory >= header_len or f.tables == 0);
        return f;
    }

    /// The tag in the header, such as `de-AT`.
    pub fn tag(f: File) []const u8 {
        const raw = f.bytes[24..40];
        const end = std.mem.indexOfScalar(u8, raw, 0) orelse raw.len;
        assert(end <= 16);
        assert(f.bytes.len >= header_len);
        return raw[0..end];
    }

    /// The string `id`, or "" for an id past the end, which only a malformed table holds.
    pub fn string(f: File, id: u16) []const u8 {
        if (id >= f.strings) return "";
        const start = read32(f.bytes, f.ends + @as(u32, id) * 4);
        const end = read32(f.bytes, f.ends + (@as(u32, id) + 1) * 4);
        if (start > end or f.pool + end > f.bytes.len) return "";
        assert(start <= end);
        return f.bytes[f.pool + start .. f.pool + end];
    }

    /// The table `id`, or null when the file leaves it out.
    pub fn table(f: File, id: u16) ?Table {
        var i: u32 = 0;
        while (i < f.tables) : (i += 1) {
            const d = f.directory + i * 12;
            if (read16(f.bytes, d) != id) continue;
            const columns = read16(f.bytes, d + 2);
            assert(columns > 0);
            return .{ .file = f, .columns = columns, .rows = read32(f.bytes, d + 4) / columns, .at = read32(f.bytes, d + 8) };
        }
        return null;
    }
};

/// Rows of u16 cells, each a string id or a number as the table defines.
pub const Table = struct {
    file: File,
    columns: u16,
    rows: u32,
    at: u32,

    pub fn cell(t: Table, row: u32, column: u16) u16 {
        assert(row < t.rows);
        assert(column < t.columns);
        return read16(t.file.bytes, t.at + (row * t.columns + column) * 2);
    }

    /// The string a cell names.
    pub fn text(t: Table, row: u32, column: u16) []const u8 {
        return t.file.string(t.cell(row, column));
    }
};

/// The loader a host supplies: the file of locale `tag` (such as `de-AT`), borrowed for as
/// long as the formatter runs, or null when the host has none.
pub const Source = struct {
    ctx: ?*anyopaque = null,
    get: *const fn (ctx: ?*anyopaque, tag: []const u8) ?[]const u8,
};

/// The locales with number data, sorted. `src/intl/gen/numbers.mjs` writes one file each.
pub const tags = [_][]const u8{
    "ar", "ar-EG", "bn",    "ca",    "cs",    "da",    "de",    "de-AT",   "de-CH",   "de-LI",
    "el", "en",    "en-AU", "en-CA", "en-CH", "en-GB", "en-IN", "es",      "es-419",  "es-MX",
    "fa", "fa-AF", "fi",    "fil",   "fr",    "fr-BE", "fr-CA", "fr-CH",   "he",      "hi",
    "hu", "id",    "it",    "it-CH", "ja",    "ko",    "ms",    "nb",      "nl",      "nl-BE",
    "no", "pl",    "pt",    "pt-PT", "ro",    "ru",    "sr",    "sr-Latn", "sv",      "sw",
    "ta", "th",    "tr",    "uk",    "ur",    "vi",    "zh",    "zh-HK",   "zh-Hant",
};

comptime {
    for (tags[1..], tags[0 .. tags.len - 1]) |b, a| assert(std.mem.order(u8, a, b) == .lt);
}

const files = blk: {
    var list: [tags.len][]const u8 = undefined;
    for (tags, 0..) |t, i| list[i] = @embedFile("data/" ++ t ++ ".zint");
    break :blk list;
};

pub const english = @embedFile("data/en.zint");
pub const locale_tables = @embedFile("data/locale.zint");

/// The index of `tag` in `tags`, by binary search.
pub fn indexOf(tag: []const u8) ?u32 {
    var lo: u32 = 0;
    var hi: u32 = tags.len;
    while (lo < hi) {
        const mid = lo + (hi - lo) / 2;
        switch (std.mem.order(u8, tags[mid], tag)) {
            .eq => return mid,
            .lt => lo = mid + 1,
            .gt => hi = mid,
        }
    }
    assert(lo <= tags.len);
    return null;
}

fn embeddedGet(ctx: ?*anyopaque, tag: []const u8) ?[]const u8 {
    assert(ctx == null);
    const i = indexOf(tag) orelse return null;
    assert(i < files.len);
    return files[i];
}

/// Every locale, from the files built into the executable's read-only data.
pub const embedded: Source = .{ .get = embeddedGet };

pub fn read16(bytes: []const u8, at: u32) u16 {
    assert(at + 2 <= bytes.len);
    return std.mem.readInt(u16, bytes[at..][0..2], .little);
}

pub fn read32(bytes: []const u8, at: u32) u32 {
    assert(at + 4 <= bytes.len);
    return std.mem.readInt(u32, bytes[at..][0..4], .little);
}
