//! Writes `src/python/ucd.bin`, the character database of the Python interpreter's
//! `unicodedata` (`src/python/nat_ucd.zig` reads it), from the files of the Unicode
//! Character Database 17.0.0, the version CPython 3.15 reports. `tools/unicode.zig` calls
//! `write` with the UCD directory it reads.
//!
//! The file is little-endian. It starts with `magic`, then a directory of `section_count`
//! pairs of u32 (offset from the start of the file, length), then the sections:
//!
//! - `values`: four lists of value names, the categories, the bidirectional classes, the
//!   East Asian widths and the decomposition tags. Each list is a count byte, then that many
//!   names, each ended by a zero byte. Tag 0 is the empty tag of a canonical decomposition.
//! - `records`: four bytes per record: category, bidirectional class, combining class, and
//!   East Asian width in bits 0 to 2, with bits 3 to 6 set when NFD_QC, NFKD_QC, NFC_QC and
//!   NFKC_QC are not Yes, and the mirrored flag in bit 7.
//! - `props`: one u32 per run of code points that share a record, `start << 11 | record`,
//!   sorted by start, the first at 0.
//! - `decomp`: the u32 length of the plain stream, then the stream as raw DEFLATE. Each
//!   entry is a varint code point delta from the previous entry, a byte with the tag in the
//!   low five bits and bit 7 set when the decomposition is a primary composite's, a count
//!   byte, and that many varint code points. Hangul syllables are not listed.
//! - `numeric`: six bytes per run: a u24 start, a count, the index of the run's first value,
//!   and flags (bit 0 decimal, bit 1 digit). Each later code point of a run adds one.
//! - `values_f64`: the numeric values as f64.
//! - `name_index`: three u32 per chunk of names: first code point, offset in `names`, and the
//!   length of the chunk's plain stream.
//! - `names`: each chunk as raw DEFLATE. A plain chunk lists names in code point order, each
//!   as a varint delta from the previous code point (the first from the chunk's first), the
//!   length of the prefix it shares with the previous name, the rest of the name, and a zero.
//!   A byte `0x80 + i` in a name stands for word `i` of `words`.
//! - `algorithmic`: ranges named by a prefix and the hex code point: u32 start, u32 end, a
//!   prefix length byte and the prefix. Hangul syllables are named in code.
//! - `aliases`: the u32 length of the plain text, then the text as raw DEFLATE: one line per
//!   alias, `XXXX;NAME`, then one per named sequence, `XXXX YYYY ...;NAME`, the aliases first.
//! - `old`: the differences of Unicode 3.2.0 for `ucd_3_2_0`, as u32 runs of
//!   `start << 8 | flags`, where flag 1 marks code points unassigned in 3.2.0.
//! - `words`: a count byte, then the words names abbreviate, each ended by a zero byte.
//! - `corrections`: u32 pairs of a code point and the decomposition Unicode 3.2.0 gave it,
//!   from NormalizationCorrections.txt, for the corrections made after 3.2.0.
const std = @import("std");
const assert = std.debug.assert;

const max_cp: u32 = 0x10FFFF;
pub const magic = "zembedpy";
pub const section_count = 13;
/// Names per DEFLATE chunk: each `name()` inflates one chunk.
const chunk_names = 1024;

const categories = [_][]const u8{ "Cn", "Lu", "Ll", "Lt", "Mn", "Mc", "Me", "Nd", "Nl", "No", "Zs", "Zl", "Zp", "Cc", "Cf", "Cs", "Co", "Lm", "Lo", "Pc", "Pd", "Ps", "Pe", "Pi", "Pf", "Po", "Sm", "Sc", "Sk", "So" };
const widths = [_][]const u8{ "N", "A", "H", "W", "F", "Na" };

const Record = struct { cat: u8 = 0, bidi: u8 = 0, ccc: u8 = 0, eaw: u8 = 0, qc: u8 = 0, mirrored: bool = false };

const Decomp = struct { cp: u32, tag: u8, composes: bool, cps: []const u32 };

const Gen = struct {
    gpa: std.mem.Allocator,
    arena: std.mem.Allocator,
    io: std.Io,
    dir: []const u8,
    bidi_names: std.ArrayList([]const u8) = .empty,
    tags: std.ArrayList([]const u8) = .empty,
};

/// Reads the UCD files in `dir` and writes `out`.
pub fn write(gpa: std.mem.Allocator, arena: std.mem.Allocator, io: std.Io, dir: []const u8, out_path: []const u8) !void {
    var gen: Gen = .{ .gpa = gpa, .arena = arena, .io = io, .dir = dir };
    try gen.tags.append(arena, "");
    const recs = try arena.alloc(Record, max_cp + 1);
    @memset(recs, .{});
    const names = try arena.alloc(?[]const u8, max_cp + 1);
    @memset(names, null);
    var decomps: std.ArrayList(Decomp) = .empty;
    var algorithmic: std.ArrayList(u8) = .empty;
    try unicodeData(&gen, recs, names, &decomps, &algorithmic);
    try bidiClasses(&gen, recs);
    try eastAsian(&gen, recs);
    try exclusions(&gen, decomps.items);
    try quickChecks(&gen, recs);
    var sections: [section_count]std.ArrayList(u8) = @splat(.empty);
    try valueNames(&gen, &sections[0]);
    try propRuns(&gen, recs, &sections[1], &sections[2]);
    try decompStream(&gen, decomps.items, &sections[3]);
    try numeric(&gen, &sections[4], &sections[5]);
    const words = try topWords(&gen, names);
    try putList(&gen, &sections[11], words);
    try nameChunks(&gen, names, words, &sections[6], &sections[7]);
    sections[8] = algorithmic;
    try aliasText(&gen, &sections[9]);
    try oldRuns(&gen, &sections[10]);
    try corrections(&gen, &sections[12]);
    var file: std.ArrayList(u8) = .empty;
    try file.appendSlice(arena, magic);
    var offset: u32 = @intCast(magic.len + section_count * 8);
    for (sections) |s| {
        try putU32(arena, &file, offset);
        try putU32(arena, &file, @intCast(s.items.len));
        offset += @intCast(s.items.len);
    }
    for (sections, 0..) |s, i| {
        try file.appendSlice(arena, s.items);
        std.debug.print("unicode python: section {d}, {d} bytes\n", .{ i, s.items.len });
    }
    assert(file.items.len == offset);
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = out_path, .data = file.items });
    std.debug.print("unicode python: {d} bytes\n", .{file.items.len});
}

fn putU32(arena: std.mem.Allocator, list: *std.ArrayList(u8), v: u32) !void {
    var b: [4]u8 = undefined;
    std.mem.writeInt(u32, &b, v, .little);
    try list.appendSlice(arena, &b);
}

fn varint(arena: std.mem.Allocator, list: *std.ArrayList(u8), value: u32) !void {
    var v = value;
    while (v >= 0x80) : (v >>= 7) try list.append(arena, @intCast((v & 0x7F) | 0x80));
    try list.append(arena, @intCast(v));
}

/// The lines of a UCD file, each split at `;` with its comment removed. `@missing` lines
/// come back with their comment marker stripped when `missing` is set.
const Lines = struct {
    rest: std.mem.SplitIterator(u8, .scalar),
    fields: [16][]const u8 = undefined,
    missing: bool = false,

    fn open(gen: *Gen, name: []const u8) !Lines {
        const path = try std.fs.path.join(gen.arena, &.{ gen.dir, name });
        const data = try std.Io.Dir.cwd().readFileAlloc(gen.io, path, gen.arena, .unlimited);
        assert(data.len > 0);
        return .{ .rest = std.mem.splitScalar(u8, data, '\n') };
    }

    fn next(lines: *Lines) ?[]const []const u8 {
        while (lines.rest.next()) |raw0| {
            var raw = raw0;
            const tag = "# @missing:";
            if (lines.missing and std.mem.startsWith(u8, raw, tag)) raw = raw[tag.len..];
            const line = raw[0 .. std.mem.indexOfScalar(u8, raw, '#') orelse raw.len];
            if (std.mem.trim(u8, line, " \t\r").len == 0) continue;
            var count: u32 = 0;
            var parts = std.mem.splitScalar(u8, line, ';');
            while (parts.next()) |part| {
                if (count == lines.fields.len) break;
                lines.fields[count] = std.mem.trim(u8, part, " \t\r");
                count += 1;
            }
            assert(count >= 1);
            return lines.fields[0..count];
        }
        return null;
    }
};

fn parseRange(field: []const u8) ![2]u32 {
    const dots = std.mem.indexOf(u8, field, "..");
    const low = try std.fmt.parseInt(u32, field[0 .. dots orelse field.len], 16);
    const high = if (dots) |d| try std.fmt.parseInt(u32, field[d + 2 ..], 16) else low;
    if (high < low or high > max_cp) return error.BadRange;
    return .{ low, high };
}

fn indexIn(list: []const []const u8, name: []const u8) !u8 {
    for (list, 0..) |n, i| if (std.mem.eql(u8, n, name)) return @intCast(i);
    std.debug.print("unicode python: unknown value {s}\n", .{name});
    return error.UnknownValue;
}

/// Whether `name` is `prefix` and the hex code point `cp`: a name made by rule.
fn ruleName(name: []const u8, cp: u32) ?[]const u8 {
    const dash = std.mem.lastIndexOfScalar(u8, name, '-') orelse return null;
    var buf: [8]u8 = undefined;
    const hex = std.fmt.bufPrint(&buf, "{X:0>4}", .{cp}) catch return null;
    if (!std.mem.eql(u8, name[dash + 1 ..], hex)) return null;
    return name[0 .. dash + 1];
}

/// Appends a range named by rule, merging it with the previous one of the same prefix.
fn addRule(gen: *Gen, out: *std.ArrayList(u8), start: u32, end: u32, prefix: []const u8, last: *u32) !void {
    if (out.items.len >= prefix.len + 9 and last.* + 1 == start) {
        const at = out.items.len - prefix.len - 9;
        if (out.items[at + 8] == prefix.len and std.mem.eql(u8, out.items[at + 9 ..], prefix)) {
            std.mem.writeInt(u32, out.items[at + 4 ..][0..4], end, .little);
            last.* = end;
            return;
        }
    }
    try putU32(gen.arena, out, start);
    try putU32(gen.arena, out, end);
    try out.append(gen.arena, @intCast(prefix.len));
    try out.appendSlice(gen.arena, prefix);
    last.* = end;
}

fn unicodeData(gen: *Gen, recs: []Record, names: []?[]const u8, decomps: *std.ArrayList(Decomp), rules: *std.ArrayList(u8)) !void {
    var lines = try Lines.open(gen, "UnicodeData.txt");
    var first: ?u32 = null;
    var last_rule: u32 = 0;
    while (lines.next()) |f| {
        const cp = try std.fmt.parseInt(u32, f[0], 16);
        const rec: Record = .{
            .cat = try indexIn(&categories, f[2]),
            .ccc = try std.fmt.parseInt(u8, f[3], 10),
            .mirrored = std.mem.eql(u8, f[9], "Y"),
        };
        const name = f[1];
        if (std.mem.endsWith(u8, name, ", First>")) {
            first = cp;
            continue;
        }
        const start = first orelse cp;
        first = null;
        for (recs[start .. cp + 1]) |*r| r.* = rec;
        if (start != cp) {
            const prefix: ?[]const u8 = if (std.mem.startsWith(u8, name, "<CJK Ideograph"))
                "CJK UNIFIED IDEOGRAPH-"
            else if (std.mem.startsWith(u8, name, "<Tangut Ideograph"))
                "TANGUT IDEOGRAPH-"
            else
                null;
            if (prefix) |p| try addRule(gen, rules, start, cp, p, &last_rule);
        } else if (name[0] != '<') {
            if (ruleName(name, cp)) |p| try addRule(gen, rules, cp, cp, p, &last_rule) else names[cp] = try gen.arena.dupe(u8, name);
        }
        if (f[5].len > 0 and !(cp >= 0xAC00 and cp <= 0xD7A3)) try decomps.append(gen.arena, try parseDecomp(gen, cp, f[5]));
    }
}

fn parseDecomp(gen: *Gen, cp: u32, field: []const u8) !Decomp {
    var it = std.mem.tokenizeScalar(u8, field, ' ');
    var tag: u8 = 0;
    var cps: std.ArrayList(u32) = .empty;
    while (it.next()) |tok| {
        if (tok[0] == '<') {
            for (gen.tags.items, 0..) |t, i| {
                if (std.mem.eql(u8, t, tok)) tag = @intCast(i);
            }
            if (tag == 0) {
                tag = @intCast(gen.tags.items.len);
                try gen.tags.append(gen.arena, try gen.arena.dupe(u8, tok));
            }
            continue;
        }
        try cps.append(gen.arena, try std.fmt.parseInt(u32, tok, 16));
    }
    assert(cps.items.len > 0 and cps.items.len < 32);
    return .{ .cp = cp, .tag = tag, .composes = tag == 0 and cps.items.len == 2, .cps = cps.items };
}

/// Bidirectional classes from DerivedBidiClass.txt, whose `@missing` lines give the default
/// of unassigned code points, as CPython reports them.
fn bidiClasses(gen: *Gen, recs: []Record) !void {
    var short: std.StringHashMapUnmanaged([]const u8) = .empty;
    var aliases = try Lines.open(gen, "PropertyValueAliases.txt");
    while (aliases.next()) |f| {
        if (f.len < 3 or !std.mem.eql(u8, f[0], "bc")) continue;
        try short.put(gen.arena, f[2], f[1]);
        try gen.bidi_names.append(gen.arena, f[1]);
    }
    var lines = try Lines.open(gen, "extracted/DerivedBidiClass.txt");
    lines.missing = true;
    while (lines.next()) |f| {
        const r = try parseRange(f[0]);
        const name = short.get(f[1]) orelse f[1];
        const v = try indexIn(gen.bidi_names.items, name);
        for (recs[r[0] .. r[1] + 1]) |*rec| rec.bidi = v;
    }
}

fn eastAsian(gen: *Gen, recs: []Record) !void {
    var lines = try Lines.open(gen, "EastAsianWidth.txt");
    while (lines.next()) |f| {
        const r = try parseRange(f[0]);
        const v = try indexIn(&widths, f[1]);
        for (recs[r[0] .. r[1] + 1]) |*rec| rec.eaw = v;
    }
}

/// Clears `composes` for the decompositions of Full_Composition_Exclusion characters.
fn exclusions(gen: *Gen, decomps: []Decomp) !void {
    var lines = try Lines.open(gen, "DerivedNormalizationProps.txt");
    while (lines.next()) |f| {
        if (f.len < 2 or !std.mem.eql(u8, f[1], "Full_Composition_Exclusion")) continue;
        const r = try parseRange(f[0]);
        for (decomps) |*d| {
            if (d.cp >= r[0] and d.cp <= r[1]) d.composes = false;
        }
    }
}

/// Sets the quick check bits of the records from DerivedNormalizationProps.txt.
fn quickChecks(gen: *Gen, recs: []Record) !void {
    const props = [_][]const u8{ "NFD_QC", "NFKD_QC", "NFC_QC", "NFKC_QC" };
    var lines = try Lines.open(gen, "DerivedNormalizationProps.txt");
    while (lines.next()) |f| {
        if (f.len < 3) continue;
        const bit: u8 = for (props, 0..) |p, i| {
            if (std.mem.eql(u8, p, f[1])) break @as(u8, 8) << @intCast(i);
        } else continue;
        const r = try parseRange(f[0]);
        for (recs[r[0] .. r[1] + 1]) |*rec| rec.qc |= bit;
    }
}

fn putList(gen: *Gen, out: *std.ArrayList(u8), list: []const []const u8) !void {
    try out.append(gen.arena, @intCast(list.len));
    for (list) |n| {
        try out.appendSlice(gen.arena, n);
        try out.append(gen.arena, 0);
    }
}

fn valueNames(gen: *Gen, out: *std.ArrayList(u8)) !void {
    try putList(gen, out, &categories);
    try putList(gen, out, gen.bidi_names.items);
    try putList(gen, out, &widths);
    try putList(gen, out, gen.tags.items);
}

fn propRuns(gen: *Gen, recs: []const Record, rec_out: *std.ArrayList(u8), runs: *std.ArrayList(u8)) !void {
    var unique: std.ArrayList(Record) = .empty;
    var prev: ?u32 = null;
    var last: Record = .{};
    var last_index: u32 = 0;
    for (recs, 0..) |r, cp| {
        const index: u32 = blk: {
            if (prev != null and std.meta.eql(last, r)) break :blk last_index;
            for (unique.items, 0..) |u, i| if (std.meta.eql(u, r)) break :blk @intCast(i);
            if (unique.items.len == 1 << 11) return error.TooManyRecords;
            try unique.append(gen.arena, r);
            break :blk @intCast(unique.items.len - 1);
        };
        last = r;
        last_index = index;
        if (prev != null and prev.? == index) continue;
        prev = index;
        try putU32(gen.arena, runs, (@as(u32, @intCast(cp)) << 11) | index);
    }
    for (unique.items) |u| {
        try rec_out.appendSlice(gen.arena, &.{ u.cat, u.bidi, u.ccc, u.eaw | u.qc | (@as(u8, @intFromBool(u.mirrored)) << 7) });
    }
}

/// Appends the u32 length of `plain`, then `plain` as raw DEFLATE.
fn deflate(gen: *Gen, out: *std.ArrayList(u8), plain: []const u8, with_len: bool) !void {
    const flate = std.compress.flate;
    var sink = try std.Io.Writer.Allocating.initCapacity(gen.arena, 1 << 12);
    const window = try gen.arena.alloc(u8, flate.max_window_len);
    var c = try flate.Compress.init(&sink.writer, window, .raw, .best);
    try c.writer.writeAll(plain);
    try c.finish();
    if (with_len) try putU32(gen.arena, out, @intCast(plain.len));
    try out.appendSlice(gen.arena, sink.written());
}

fn decompStream(gen: *Gen, decomps: []const Decomp, out: *std.ArrayList(u8)) !void {
    var plain: std.ArrayList(u8) = .empty;
    var prev: u32 = 0;
    for (decomps) |d| {
        try varint(gen.arena, &plain, d.cp - prev);
        prev = d.cp;
        try plain.append(gen.arena, d.tag | (@as(u8, @intFromBool(d.composes)) << 7));
        try plain.append(gen.arena, @intCast(d.cps.len));
        for (d.cps) |c| try varint(gen.arena, &plain, c);
    }
    try deflate(gen, out, plain.items, true);
}

/// Numeric values from DerivedNumericValues.txt, and the decimal and digit flags from
/// UnicodeData.txt.
fn numeric(gen: *Gen, runs: *std.ArrayList(u8), values: *std.ArrayList(u8)) !void {
    var flags = try gen.arena.alloc(u8, max_cp + 1);
    @memset(flags, 0);
    var data = try Lines.open(gen, "UnicodeData.txt");
    while (data.next()) |f| {
        const cp = try std.fmt.parseInt(u32, f[0], 16);
        if (f[6].len > 0) flags[cp] |= 1;
        if (f[7].len > 0) flags[cp] |= 2;
    }
    const by_cp = try gen.arena.alloc(f64, max_cp + 1);
    @memset(by_cp, std.math.nan(f64));
    var lines = try Lines.open(gen, "extracted/DerivedNumericValues.txt");
    while (lines.next()) |f| {
        const r = try parseRange(f[0]);
        @memset(by_cp[r[0] .. r[1] + 1], try rational(f[3]));
    }
    var vals: std.ArrayList(f64) = .empty;
    var run_at: ?usize = null;
    for (by_cp, 0..) |value, i| {
        if (std.math.isNan(value)) continue;
        const cp: u32 = @intCast(i);
        if (run_at) |at| {
            const count = runs.items[at + 3];
            const start = std.mem.readInt(u24, runs.items[at..][0..3], .little);
            const base = vals.items[runs.items[at + 4]];
            if (cp == start + count and value == base + @as(f64, @floatFromInt(count)) and value == @floor(value) and
                count < 255 and runs.items[at + 5] == flags[cp])
            {
                runs.items[at + 3] = count + 1;
                continue;
            }
        }
        const index: u8 = blk: {
            for (vals.items, 0..) |v, k| if (v == value) break :blk @intCast(k);
            try vals.append(gen.arena, value);
            break :blk @intCast(vals.items.len - 1);
        };
        run_at = runs.items.len;
        try runs.appendSlice(gen.arena, &.{ @intCast(cp & 0xFF), @intCast((cp >> 8) & 0xFF), @intCast(cp >> 16), 1, index, flags[cp] });
    }
    for (vals.items) |v| {
        var b: [8]u8 = undefined;
        std.mem.writeInt(u64, &b, @bitCast(v), .little);
        try values.appendSlice(gen.arena, &b);
    }
}

fn rational(s: []const u8) !f64 {
    const slash = std.mem.indexOfScalar(u8, s, '/');
    const n: f64 = @floatFromInt(try std.fmt.parseInt(i64, s[0 .. slash orelse s.len], 10));
    const d: f64 = if (slash) |i| @floatFromInt(try std.fmt.parseInt(i64, s[i + 1 ..], 10)) else 1;
    return n / d;
}

/// The 128 words whose abbreviation saves the most bytes, most saving first.
fn topWords(gen: *Gen, names: []const ?[]const u8) ![]const []const u8 {
    var counts: std.StringArrayHashMapUnmanaged(u32) = .empty;
    for (names) |maybe| {
        var it = std.mem.tokenizeScalar(u8, maybe orelse continue, ' ');
        while (it.next()) |w| {
            const e = try counts.getOrPut(gen.arena, w);
            if (!e.found_existing) e.value_ptr.* = 0;
            e.value_ptr.* += 1;
        }
    }
    const Item = struct { word: []const u8, saving: u64 };
    var items: std.ArrayList(Item) = .empty;
    for (counts.keys(), counts.values()) |w, c| try items.append(gen.arena, .{ .word = w, .saving = (w.len - 1) * @as(u64, c) });
    std.mem.sort(Item, items.items, {}, struct {
        fn more(_: void, a: Item, b: Item) bool {
            if (a.saving != b.saving) return a.saving > b.saving;
            return std.mem.lessThan(u8, a.word, b.word);
        }
    }.more);
    const out = try gen.arena.alloc([]const u8, @min(128, items.items.len));
    for (out, 0..) |*o, i| o.* = items.items[i].word;
    return out;
}

/// A name with each word of `words` replaced by its byte.
fn abbreviate(gen: *Gen, name: []const u8, words: []const []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var it = std.mem.splitScalar(u8, name, ' ');
    var first = true;
    while (it.next()) |w| {
        if (!first) try out.append(gen.arena, ' ');
        first = false;
        const index: ?usize = for (words, 0..) |x, i| {
            if (std.mem.eql(u8, x, w)) break i;
        } else null;
        if (index) |i| try out.append(gen.arena, @intCast(0x80 + i)) else try out.appendSlice(gen.arena, w);
    }
    return out.items;
}

fn nameChunks(gen: *Gen, names: []const ?[]const u8, words: []const []const u8, index: *std.ArrayList(u8), data: *std.ArrayList(u8)) !void {
    var plain: std.ArrayList(u8) = .empty;
    var count: u32 = 0;
    var first: u32 = 0;
    var prev_cp: u32 = 0;
    var prev: []const u8 = "";
    for (names, 0..) |maybe, i| {
        const name = try abbreviate(gen, maybe orelse continue, words);
        const cp: u32 = @intCast(i);
        if (count == 0) {
            first = cp;
            prev_cp = cp;
            prev = "";
        }
        var shared: usize = 0;
        while (shared < @min(prev.len, name.len, 255) and prev[shared] == name[shared]) shared += 1;
        try varint(gen.arena, &plain, cp - prev_cp);
        try plain.append(gen.arena, @intCast(shared));
        try plain.appendSlice(gen.arena, name[shared..]);
        try plain.append(gen.arena, 0);
        prev_cp = cp;
        prev = name;
        count += 1;
        if (count == chunk_names or cp == max_cp) {
            try flushChunk(gen, index, data, first, plain.items);
            plain.clearRetainingCapacity();
            count = 0;
        }
    }
    if (count > 0) try flushChunk(gen, index, data, first, plain.items);
}

fn flushChunk(gen: *Gen, index: *std.ArrayList(u8), data: *std.ArrayList(u8), first: u32, plain: []const u8) !void {
    try putU32(gen.arena, index, first);
    try putU32(gen.arena, index, @intCast(data.items.len));
    try putU32(gen.arena, index, @intCast(plain.len));
    try deflate(gen, data, plain, false);
}

fn aliasText(gen: *Gen, out: *std.ArrayList(u8)) !void {
    var plain: std.ArrayList(u8) = .empty;
    var aliases = try Lines.open(gen, "NameAliases.txt");
    while (aliases.next()) |f| try plain.print(gen.arena, "{s};{s}\n", .{ f[0], f[1] });
    var seqs = try Lines.open(gen, "NamedSequences.txt");
    while (seqs.next()) |f| try plain.print(gen.arena, "{s};{s}\n", .{ f[1], f[0] });
    try deflate(gen, out, plain.items, true);
}

/// The code points unassigned in Unicode 3.2.0, from DerivedAge.txt.
fn oldRuns(gen: *Gen, out: *std.ArrayList(u8)) !void {
    const assigned = try gen.arena.alloc(bool, max_cp + 1);
    @memset(assigned, false);
    var lines = try Lines.open(gen, "DerivedAge.txt");
    while (lines.next()) |f| {
        const dot = std.mem.indexOfScalar(u8, f[1], '.') orelse return error.BadAge;
        const major = try std.fmt.parseInt(u32, f[1][0..dot], 10);
        const minor = try std.fmt.parseInt(u32, f[1][dot + 1 ..], 10);
        if (major > 3 or (major == 3 and minor > 2)) continue;
        const r = try parseRange(f[0]);
        @memset(assigned[r[0] .. r[1] + 1], true);
    }
    var prev: ?bool = null;
    for (assigned, 0..) |a, cp| {
        if (prev != null and prev.? == a) continue;
        prev = a;
        try putU32(gen.arena, out, (@as(u32, @intCast(cp)) << 8) | @intFromBool(!a));
    }
}

fn corrections(gen: *Gen, out: *std.ArrayList(u8)) !void {
    var lines = try Lines.open(gen, "NormalizationCorrections.txt");
    while (lines.next()) |f| {
        if (f.len < 4 or std.mem.eql(u8, f[3], "3.2.0")) continue;
        try putU32(gen.arena, out, try std.fmt.parseInt(u32, f[0], 16));
        try putU32(gen.arena, out, try std.fmt.parseInt(u32, f[1], 16));
    }
}
