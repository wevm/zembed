//! Intl table files, read in place: the bytes stay where the host keeps them, and no lookup
//! copies or decodes a table. `src/intl/gen/zint.mjs` writes them and documents the layout.
//! A file is a header, a directory of u16 tables, string ends and a UTF-8 pool.
//!
//! `Source` is the loader interface: a host returns a locale's file as a borrowed slice that
//! outlives the call (`intl.callWith`). `Embedded(true)` holds every locale, as native builds
//! link it, and `Embedded(false)` holds English alone, as Wasm modules link it. `Set` serves a
//! runtime: English from the build, then the files its host supplied, which `check` accepted.
//! English and the locale tables are always embedded, so every source formats English.

const std = @import("std");
const assert = std.debug.assert;

pub const version: u16 = 1;
pub const header_len: u32 = 96;

pub const Kind = enum(u16) { locale_tables = 0, locale = 1, zones = 2, collation = 3 };

pub const OpenError = error{Malformed};

/// The offsets of a header's tag (16 bytes, zero padded) and of its body's SHA-256.
pub const tag_at: u32 = 24;
pub const tag_len: u32 = 16;
pub const sum_at: u32 = 40;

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
        if (f.pool > len or read32(bytes, f.ends + f.strings * 4) > len - f.pool) return error.Malformed;
        if (f.tables != 0 and f.directory < header_len) return error.Malformed;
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
        const raw = f.bytes[tag_at..][0..tag_len];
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
        if (start > end or end > f.bytes.len - f.pool) return "";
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
/// long as the formatter runs, or null when the host has none. `has_language` reports whether
/// any file of a language is present, which locale negotiation reads.
pub const Source = struct {
    ctx: ?*const anyopaque = null,
    get: *const fn (ctx: ?*const anyopaque, tag: []const u8) ?[]const u8,
    has_language: *const fn (ctx: ?*const anyopaque, lang: []const u8) bool,
};

/// The locales with number data, sorted. `src/intl/gen/numbers.mjs` writes one file each.
pub const tags = @import("tags.zig").all;

comptime {
    for (tags[1..], tags[0 .. tags.len - 1]) |b, a| assert(std.mem.order(u8, a, b) == .lt);
}

pub const english = @embedFile("data/en.zint");
pub const locale_tables = @embedFile("data/locale.zint");
/// The time zone and calendar tables DateTimeFormat shares across locales.
pub const zones = @embedFile("data/zones.zint");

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

/// Whether `tag` names English or one of its regional files, which every build embeds.
pub fn isEnglish(tag: []const u8) bool {
    return std.mem.eql(u8, tag, "en") or std.mem.startsWith(u8, tag, "en-");
}

/// The language subtag of `tag`: what precedes its first hyphen.
fn languageOf(tag: []const u8) []const u8 {
    const end = std.mem.indexOfScalar(u8, tag, '-') orelse tag.len;
    assert(end <= tag.len);
    return tag[0..end];
}

/// The files a build embeds in its read-only data: every locale when `all`, else English
/// alone. Lazy analysis links only the instance a build names, so a Wasm module that names
/// `Embedded(false)` carries none of the other files.
pub fn Embedded(comptime all: bool) type {
    return struct {
        const files = blk: {
            var list: [tags.len][]const u8 = undefined;
            for (tags, 0..) |t, i| list[i] = if (all or isEnglish(t)) @embedFile("data/" ++ t ++ ".zint") else "";
            break :blk list;
        };

        fn get(ctx: ?*const anyopaque, tag: []const u8) ?[]const u8 {
            assert(ctx == null);
            const i = indexOf(tag) orelse return null;
            assert(i < files.len);
            return if (files[i].len == 0) null else files[i];
        }

        fn hasLanguage(ctx: ?*const anyopaque, lang: []const u8) bool {
            assert(ctx == null);
            for (tags, files) |t, f| if (f.len != 0 and std.mem.eql(u8, languageOf(t), lang)) return true;
            return false;
        }

        pub const source: Source = .{ .get = get, .has_language = hasLanguage };
    };
}

/// Every locale, as a native build embeds them.
pub const embedded: Source = Embedded(true).source;

/// One locale file a host supplied, keyed by the tag its header names.
pub const Supplied = struct { tag: []const u8, bytes: []const u8 };

/// Every embedded locale as a list of supplied files, sorted by tag, which a native runtime
/// takes without the per-file work of `check`. With `full`, each entry borrows its file from
/// `Embedded(true)` in place. Without it, each holds only the file's 96-byte header, which
/// binds a snapshot as the whole file does, for a build that links no formatter. The comptime
/// pass checks each header's magic, version, kind and tag, and `zig build tidy` checks each
/// body against the SHA-256 its header holds, so the stamp a header names is the file's own.
pub fn Builtin(comptime full: bool) type {
    return struct {
        const entries = blk: {
            @setEvalBranchQuota(100 * tags.len * header_len);
            var items: [tags.len]Supplied = undefined;
            for (tags, 0..) |t, i| {
                const bytes = @embedFile("data/" ++ t ++ ".zint");
                if (bytes.len <= header_len) @compileError("short locale file " ++ t);
                if (!std.mem.eql(u8, bytes[0..4], "ZINT")) @compileError("bad magic in " ++ t);
                if (read16(bytes, 4) != version) @compileError("bad version in " ++ t);
                if (read16(bytes, 6) != @backingInt(Kind.locale)) @compileError("bad kind in " ++ t);
                const raw = bytes[tag_at..][0..tag_len];
                const end = std.mem.indexOfScalar(u8, raw, 0) orelse raw.len;
                if (!std.mem.eql(u8, raw[0..end], t)) @compileError("bad tag in " ++ t);
                const head: [header_len]u8 = bytes[0..header_len].*;
                items[i] = .{ .tag = t, .bytes = if (full) Embedded(true).files[i] else &head };
            }
            break :blk items;
        };

        /// The list, which outlives every runtime.
        pub const list: []const Supplied = &entries;
    };
}

/// A runtime's locales: the build's English files, then the files its host supplied, sorted
/// by tag. A supplied file replaces an embedded one of the same tag, and no other embedded
/// file serves, so a runtime formats alike on every target. The set borrows `list`.
pub const Set = struct {
    list: []const Supplied = &.{},

    fn find(set: *const Set, tag: []const u8) ?[]const u8 {
        for (set.list) |item| if (std.mem.eql(u8, item.tag, tag)) return item.bytes;
        assert(set.list.len <= max_supplied);
        return null;
    }

    fn get(ctx: ?*const anyopaque, tag: []const u8) ?[]const u8 {
        const set: *const Set = @ptrCast(@alignCast(ctx.?));
        if (set.find(tag)) |bytes| return bytes;
        if (!isEnglish(tag)) return null;
        return Embedded(false).source.get(null, tag);
    }

    fn hasLanguage(ctx: ?*const anyopaque, lang: []const u8) bool {
        const set: *const Set = @ptrCast(@alignCast(ctx.?));
        for (set.list) |item| if (std.mem.eql(u8, languageOf(item.tag), lang)) return true;
        assert(set.list.len <= max_supplied);
        return std.mem.eql(u8, lang, "en");
    }

    /// The source over this set. The set must outlive every call that reads it.
    pub fn source(set: *const Set) Source {
        return .{ .ctx = set, .get = get, .has_language = hasLanguage };
    }
};

/// The most locale files one runtime takes. It bounds every lookup over a `Set`.
pub const max_supplied: u32 = 256;

pub const CheckError = error{InvalidLocale};

/// Accepts a locale file a host supplied under `tag`: a valid header and directory of kind
/// `locale`, a body whose SHA-256 matches the header's, and a header tag equal to `tag`.
pub fn check(bytes: []const u8, tag: []const u8) CheckError!void {
    const f = File.open(bytes, .locale) catch return error.InvalidLocale;
    if (tag.len == 0 or tag.len > tag_len) return error.InvalidLocale;
    if (!std.mem.eql(u8, f.tag(), tag)) return error.InvalidLocale;
    var sum: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(bytes[header_len..], &sum, .{});
    if (!std.mem.eql(u8, &sum, bytes[sum_at..][0..32])) return error.InvalidLocale;
    assert(bytes.len >= header_len);
    assert(f.tag().len == tag.len);
}

pub fn read16(bytes: []const u8, at: u32) u16 {
    assert(at + 2 <= bytes.len);
    return std.mem.readInt(u16, bytes[at..][0..2], .little);
}

pub fn read32(bytes: []const u8, at: u32) u32 {
    assert(at + 4 <= bytes.len);
    return std.mem.readInt(u32, bytes[at..][0..4], .little);
}
