//! Writes `src/unicode.bin`, the Unicode property tables of the regular expression escapes
//! `\p{...}` and `\P{...}` in `src` (`src/unicode.zig` reads them), from the files of the
//! Unicode Character Database 17.0.0, the version test262 at its pinned commit expects.
//!
//! unicode UCD_DIR OUT MAPPINGS [PYTHON]
//!
//! With PYTHON, it also writes the Python interpreter's database (`tools/unicode_python.zig`).
//!
//! UCD_DIR holds the files of https://www.unicode.org/Public/17.0.0/ucd/ under their own names
//! (`extracted/DerivedGeneralCategory.txt`, `emoji/emoji-data.txt`, and so on), and
//! `emoji/emoji-sequences.txt` and `emoji/emoji-zwj-sequences.txt` from
//! https://www.unicode.org/Public/17.0.0/emoji/. The list of binary properties and their
//! aliases is ECMA-262's table "Binary Unicode property aliases", as djs's
//! `scripts/gen-unicode.py` at `21eda41a` lists it (`src/LICENSE-djs`). The format is this
//! tool's own, and `src/unicode.zig` documents it.

const std = @import("std");
const assert = std.debug.assert;
const unicode_python = @import("unicode_python.zig");

const Range = [2]u32;
const Set = std.ArrayList(Range);

const max_cp: u32 = 0x10FFFF;
const magic = "zembedu";

const kind_leaf: u8 = 1;
const kind_group: u8 = 2;
const kind_script: u8 = 3;
const kind_binary: u8 = 4;
const kind_strings: u8 = 5;
const kind_all_strings: u8 = 6;
const kind_explicit: u8 = 7;

/// ECMA-262's binary properties with their aliases. Any, ASCII, and Assigned come from the
/// General_Category data.
const binary = [_][2][]const u8{
    .{ "ASCII", "" },                             .{ "ASCII_Hex_Digit", "AHex" },
    .{ "Alphabetic", "Alpha" },                   .{ "Any", "" },
    .{ "Assigned", "" },                          .{ "Bidi_Control", "Bidi_C" },
    .{ "Bidi_Mirrored", "Bidi_M" },               .{ "Case_Ignorable", "CI" },
    .{ "Cased", "" },                             .{ "Changes_When_Casefolded", "CWCF" },
    .{ "Changes_When_Casemapped", "CWCM" },       .{ "Changes_When_Lowercased", "CWL" },
    .{ "Changes_When_NFKC_Casefolded", "CWKCF" }, .{ "Changes_When_Titlecased", "CWT" },
    .{ "Changes_When_Uppercased", "CWU" },        .{ "Dash", "" },
    .{ "Default_Ignorable_Code_Point", "DI" },    .{ "Deprecated", "Dep" },
    .{ "Diacritic", "Dia" },                      .{ "Emoji", "" },
    .{ "Emoji_Component", "EComp" },              .{ "Emoji_Modifier", "EMod" },
    .{ "Emoji_Modifier_Base", "EBase" },          .{ "Emoji_Presentation", "EPres" },
    .{ "Extended_Pictographic", "ExtPict" },      .{ "Extender", "Ext" },
    .{ "Grapheme_Base", "Gr_Base" },              .{ "Grapheme_Extend", "Gr_Ext" },
    .{ "Hex_Digit", "Hex" },                      .{ "IDS_Binary_Operator", "IDSB" },
    .{ "IDS_Trinary_Operator", "IDST" },          .{ "ID_Continue", "IDC" },
    .{ "ID_Start", "IDS" },                       .{ "Ideographic", "Ideo" },
    .{ "Join_Control", "Join_C" },                .{ "Logical_Order_Exception", "LOE" },
    .{ "Lowercase", "Lower" },                    .{ "Math", "" },
    .{ "Noncharacter_Code_Point", "NChar" },      .{ "Pattern_Syntax", "Pat_Syn" },
    .{ "Pattern_White_Space", "Pat_WS" },         .{ "Quotation_Mark", "QMark" },
    .{ "Radical", "" },                           .{ "Regional_Indicator", "RI" },
    .{ "Sentence_Terminal", "STerm" },            .{ "Soft_Dotted", "SD" },
    .{ "Terminal_Punctuation", "Term" },          .{ "Unified_Ideograph", "UIdeo" },
    .{ "Uppercase", "Upper" },                    .{ "Variation_Selector", "VS" },
    .{ "White_Space", "space" },                  .{ "XID_Continue", "XIDC" },
    .{ "XID_Start", "XIDS" },
};

/// The files that list binary properties as `range ; name`.
const binary_files = [_][]const u8{
    "PropList.txt",
    "DerivedCoreProperties.txt",
    "DerivedNormalizationProps.txt",
    "emoji/emoji-data.txt",
    "extracted/DerivedBinaryProperties.txt",
};

/// ECMA-262's properties of strings, without RGI_Emoji, their union.
const string_props = [_][]const u8{
    "Basic_Emoji",                 "Emoji_Keycap_Sequence",  "RGI_Emoji_Flag_Sequence",
    "RGI_Emoji_Modifier_Sequence", "RGI_Emoji_Tag_Sequence", "RGI_Emoji_ZWJ_Sequence",
};

const Gen = struct {
    gpa: std.mem.Allocator,
    arena: std.mem.Allocator,
    io: std.Io,
    dir: []const u8,
    directory: std.ArrayList(u8) = .empty,
    data: std.ArrayList(u8) = .empty,
    /// Encoded sets by their bytes, so equal sets share one copy.
    seen: std.StringHashMapUnmanaged(u32) = .empty,
    /// The General_Category leaves in directory order, which a binary property's mask names.
    leaves: std.ArrayList(Set) = .empty,
};

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    if (args.len != 4 and args.len != 5) {
        std.debug.print("usage: unicode UCD_DIR OUT MAPPINGS [PYTHON]\n", .{});
        std.process.exit(2);
    }
    var gen: Gen = .{ .gpa = init.gpa, .arena = arena, .io = init.io, .dir = args[1] };
    defer gen.directory.deinit(gen.gpa);
    defer gen.data.deinit(gen.gpa);
    defer gen.seen.deinit(gen.gpa);
    const assigned = try generalCategory(&gen);
    const after_gc = gen.data.items.len;
    try scripts(&gen);
    const after_sc = gen.data.items.len;
    try binaries(&gen, assigned);
    const after_bin = gen.data.items.len;
    try strings(&gen);
    std.debug.print("unicode: gc {d}, scripts {d}, binary {d}, strings {d}\n", .{
        after_gc, after_sc - after_gc, after_bin - after_sc, gen.data.items.len - after_bin,
    });
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(gen.gpa);
    try out.appendSlice(gen.gpa, magic);
    var len: [4]u8 = undefined;
    std.mem.writeInt(u32, &len, @intCast(gen.directory.items.len), .little);
    try out.appendSlice(gen.gpa, &len);
    try out.appendSlice(gen.gpa, gen.directory.items);
    try out.appendSlice(gen.gpa, gen.data.items);
    assert(out.items.len > magic.len + len.len);
    try std.Io.Dir.cwd().writeFile(gen.io, .{ .sub_path = args[2], .data = out.items });
    std.debug.print("unicode: {d} bytes, directory {d}, data {d}\n", .{
        out.items.len, gen.directory.items.len, gen.data.items.len,
    });
    try mappings(&gen, args[3]);
    if (args.len == 5) try unicode_python.write(gen.gpa, arena, gen.io, args[1], args[4]);
}

/// The data lines of a UCD file, each split at `;` with its comment removed.
const Lines = struct {
    rest: std.mem.SplitIterator(u8, .scalar),
    fields: [15][]const u8 = undefined,

    fn open(gen: *Gen, name: []const u8) !Lines {
        const path = try std.fs.path.join(gen.arena, &.{ gen.dir, name });
        const text = try std.Io.Dir.cwd().readFileAlloc(gen.io, path, gen.arena, .unlimited);
        assert(text.len > 0);
        return .{ .rest = std.mem.splitScalar(u8, text, '\n') };
    }

    /// Returns the next line's fields, or null at the end.
    fn next(lines: *Lines) ?[]const []const u8 {
        while (lines.rest.next()) |raw| {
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

/// Parses `XXXX` or `XXXX..YYYY`.
fn parseRange(field: []const u8) !Range {
    const dots = std.mem.indexOf(u8, field, "..");
    const low = try std.fmt.parseInt(u32, field[0 .. dots orelse field.len], 16);
    const high = if (dots) |d| try std.fmt.parseInt(u32, field[d + 2 ..], 16) else low;
    if (high < low or high > max_cp) return error.BadRange;
    assert(low <= high);
    return .{ low, high };
}

/// Sorts and merges the ranges of `set`.
fn normalize(set: *Set) void {
    std.mem.sortUnstable(Range, set.items, {}, struct {
        fn less(_: void, a: Range, b: Range) bool {
            return a[0] < b[0];
        }
    }.less);
    var out: u32 = 0;
    for (set.items) |range| {
        if (out > 0 and range[0] <= set.items[out - 1][1] +| 1) {
            set.items[out - 1][1] = @max(set.items[out - 1][1], range[1]);
        } else {
            set.items[out] = range;
            out += 1;
        }
    }
    set.shrinkRetainingCapacity(out);
    assert(set.items.len == out);
}

/// The complement of a normalized set in 0 to 0x10FFFF.
fn complement(gen: *Gen, set: Set) !Set {
    var out: Set = .empty;
    var low: u32 = 0;
    for (set.items) |range| {
        assert(range[0] >= low);
        if (range[0] > low) try out.append(gen.arena, .{ low, range[0] - 1 });
        low = range[1] + 1;
    }
    if (low <= max_cp) try out.append(gen.arena, .{ low, max_cp });
    return out;
}

/// Members of `a` that are not in `b`, both normalized.
fn subtract(gen: *Gen, a: Set, b: Set) !Set {
    const inverse = try complement(gen, b);
    var out: Set = .empty;
    for (a.items) |x| {
        for (inverse.items) |y| {
            const low = @max(x[0], y[0]);
            const high = @min(x[1], y[1]);
            if (low <= high) try out.append(gen.arena, .{ low, high });
        }
    }
    return out;
}

fn varint(gen: *Gen, list: *std.ArrayList(u8), value: u32) !void {
    var v = value;
    while (v >= 0x80) : (v >>= 7) try list.append(gen.gpa, @as(u8, @truncate(v)) | 0x80);
    try list.append(gen.gpa, @intCast(v));
    assert(v < 0x80);
}

/// Appends a normalized set to the data and returns its offset, sharing an equal earlier copy.
fn putSet(gen: *Gen, set: Set) !u32 {
    var bytes: std.ArrayList(u8) = .empty;
    try varint(gen, &bytes, @intCast(set.items.len));
    var next: u32 = 0;
    for (set.items) |range| {
        assert(range[0] >= next);
        try varint(gen, &bytes, range[0] - next);
        try varint(gen, &bytes, range[1] - range[0]);
        next = range[1] + 1;
    }
    const owned = try gen.arena.dupe(u8, bytes.items);
    bytes.deinit(gen.gpa);
    if (gen.seen.get(owned)) |offset| return offset;
    const offset: u32 = @intCast(gen.data.items.len);
    try gen.data.appendSlice(gen.gpa, owned);
    try gen.seen.put(gen.gpa, owned, offset);
    return offset;
}

/// Appends a directory entry: its kind, its names, and its fields.
fn entry(gen: *Gen, kind: u8, names: []const u8, fields: []const u32) !void {
    assert(std.mem.indexOfScalar(u8, names, 0) == null);
    try gen.directory.append(gen.gpa, kind);
    try gen.directory.appendSlice(gen.gpa, names);
    try gen.directory.append(gen.gpa, 0);
    for (fields) |field| try varint(gen, &gen.directory, field);
}

/// The names of a `PropertyValueAliases.txt` line from its third field, short name first,
/// joined by commas.
fn aliases(gen: *Gen, fields: []const []const u8) ![]const u8 {
    assert(fields.len >= 3);
    var out: std.ArrayList(u8) = .empty;
    for (fields[1..], 0..) |name, index| {
        if (name.len == 0) continue;
        if (index > 0) try out.append(gen.arena, ',');
        try out.appendSlice(gen.arena, name);
    }
    return out.items;
}

/// Writes the General_Category leaves and groups, and returns the assigned code points.
fn generalCategory(gen: *Gen) !Set {
    var leaves: std.StringArrayHashMapUnmanaged(Set) = .empty;
    var lines = try Lines.open(gen, "extracted/DerivedGeneralCategory.txt");
    while (lines.next()) |fields| {
        const slot = try leaves.getOrPut(gen.arena, fields[1]);
        if (!slot.found_existing) slot.value_ptr.* = .empty;
        try slot.value_ptr.append(gen.arena, try parseRange(fields[0]));
    }
    var order: std.ArrayList([]const u8) = .empty;
    var aliases_text = try Lines.open(gen, "PropertyValueAliases.txt");
    var groups: std.ArrayList([2][]const u8) = .empty;
    while (aliases_text.next()) |fields| {
        if (!std.mem.eql(u8, fields[0], "gc")) continue;
        const names = try aliases(gen, fields);
        const leaf = leaves.getPtr(fields[1]) orelse {
            try groups.append(gen.arena, .{ names, fields[1] });
            continue;
        };
        normalize(leaf);
        try entry(gen, kind_leaf, names, &.{try putSet(gen, leaf.*)});
        try order.append(gen.arena, fields[1]);
        try gen.leaves.append(gen.arena, leaf.*);
    }
    try writeGroups(gen, groups.items, order.items);
    var unassigned = leaves.get("Cn") orelse return error.NoCn;
    normalize(&unassigned);
    return complement(gen, unassigned);
}

/// Writes each General_Category group as the mask of its leaves.
fn writeGroups(gen: *Gen, groups: []const [2][]const u8, order: []const []const u8) !void {
    assert(order.len <= 32);
    assert(groups.len > 0);
    for (groups) |group| {
        const short = group[1];
        var mask: u32 = 0;
        for (order, 0..) |leaf, bit| {
            const member = switch (short.len) {
                1 => leaf[0] == short[0],
                else => std.mem.eql(u8, short, "LC") and leaf[0] == 'L' and
                    (leaf[1] == 'u' or leaf[1] == 'l' or leaf[1] == 't'),
            };
            if (member) mask |= @as(u32, 1) << @intCast(bit);
        }
        if (mask == 0) return error.EmptyGroup;
        try entry(gen, kind_group, group[0], &.{mask});
    }
}

/// Writes the code points listed in `ScriptExtensions.txt`, then each Script value with its
/// Script set and the code points whose Script_Extensions name it.
fn scripts(gen: *Gen) !void {
    var by_long: std.StringHashMapUnmanaged(Set) = .empty;
    var assigned: Set = .empty;
    var lines = try Lines.open(gen, "Scripts.txt");
    while (lines.next()) |fields| {
        const range = try parseRange(fields[0]);
        const slot = try by_long.getOrPut(gen.arena, fields[1]);
        if (!slot.found_existing) slot.value_ptr.* = .empty;
        try slot.value_ptr.append(gen.arena, range);
        try assigned.append(gen.arena, range);
    }
    normalize(&assigned);
    var explicit: Set = .empty;
    var extra: std.StringHashMapUnmanaged(Set) = .empty;
    var ext = try Lines.open(gen, "ScriptExtensions.txt");
    while (ext.next()) |fields| {
        const range = try parseRange(fields[0]);
        try explicit.append(gen.arena, range);
        var names = std.mem.tokenizeScalar(u8, fields[1], ' ');
        while (names.next()) |short| {
            const slot = try extra.getOrPut(gen.arena, short);
            if (!slot.found_existing) slot.value_ptr.* = .empty;
            try slot.value_ptr.append(gen.arena, range);
        }
    }
    normalize(&explicit);
    try entry(gen, kind_explicit, "", &.{try putSet(gen, explicit)});
    const unknown = try complement(gen, assigned);
    var values = try Lines.open(gen, "PropertyValueAliases.txt");
    var count: u32 = 0;
    while (values.next()) |fields| {
        if (!std.mem.eql(u8, fields[0], "sc")) continue;
        var own: Set = by_long.get(fields[2]) orelse .empty;
        if (std.mem.eql(u8, fields[1], "Zzzz")) own = unknown;
        normalize(&own);
        var added: Set = extra.get(fields[1]) orelse .empty;
        normalize(&added);
        try entry(gen, kind_script, try aliases(gen, fields), &.{
            try putSet(gen, own), try putSet(gen, added),
        });
        count += 1;
    }
    if (count < 100) return error.FewScripts;
    assert(by_long.count() <= count);
}

/// Writes ECMA-262's binary properties.
fn binaries(gen: *Gen, assigned: Set) !void {
    var done: std.ArrayList(Set) = .empty;
    var sets: std.StringHashMapUnmanaged(Set) = .empty;
    for (binary) |prop| try sets.put(gen.arena, prop[0], .empty);
    for (binary_files) |name| {
        var lines = try Lines.open(gen, name);
        while (lines.next()) |fields| {
            if (fields.len < 2) continue;
            const set = sets.getPtr(fields[1]) orelse continue;
            try set.append(gen.arena, try parseRange(fields[0]));
        }
    }
    try sets.getPtr("ASCII").?.append(gen.arena, .{ 0, 0x7F });
    try sets.getPtr("Any").?.append(gen.arena, .{ 0, max_cp });
    try sets.getPtr("Assigned").?.appendSlice(gen.arena, assigned.items);
    for (binary) |prop| {
        const set = sets.getPtr(prop[0]).?;
        if (set.items.len == 0) {
            std.debug.print("unicode: no code points for {s}\n", .{prop[0]});
            return error.EmptyProperty;
        }
        normalize(set);
        const names = if (prop[1].len == 0)
            prop[0]
        else
            try std.mem.join(gen.arena, ",", &.{ prop[0], prop[1] });
        const coded = try code(gen, set.*, done.items);
        const diff = try putSet(gen, coded.diff);
        try entry(gen, kind_binary, names, &.{ diff, coded.mask, coded.base });
        try done.append(gen.arena, set.*);
    }
    assert(sets.count() == binary.len);
    assert(done.items.len == binary.len);
}

/// The symmetric difference of two normalized sets, by merging their boundaries: each range
/// starts at its first member and ends before the member after its last.
fn xor(gen: *Gen, a: Set, b: Set) !Set {
    var points: std.ArrayList(u32) = .empty;
    for ([_]Set{ a, b }) |set| for (set.items) |range| {
        try points.append(gen.arena, range[0]);
        try points.append(gen.arena, range[1] + 1);
    };
    std.mem.sortUnstable(u32, points.items, {}, std.sort.asc(u32));
    var out: Set = .empty;
    var open: ?u32 = null;
    var i: u32 = 0;
    while (i < points.items.len) {
        const point = points.items[i];
        var count: u32 = 0;
        while (i < points.items.len and points.items[i] == point) : (i += 1) count += 1;
        if (count % 2 == 0) continue;
        if (open) |start| {
            try out.append(gen.arena, .{ start, point - 1 });
            open = null;
        } else open = point;
    }
    assert(open == null);
    return out;
}

/// The bytes `putSet` writes for a set.
fn size(set: Set) u32 {
    var total: u32 = varintLen(@intCast(set.items.len));
    var next: u32 = 0;
    for (set.items) |range| {
        total += varintLen(range[0] - next) + varintLen(range[1] - range[0]);
        next = range[1] + 1;
    }
    return total;
}

fn varintLen(value: u32) u32 {
    var n: u32 = 1;
    var v = value >> 7;
    while (v != 0) : (v >>= 7) n += 1;
    assert(n <= 5);
    return n;
}

const Coded = struct { diff: Set, mask: u32, base: u32, bytes: u32 };

/// Codes a binary property as the leaves of `mask`, XOR the earlier property `base` (an index
/// plus 1, or 0 for none), XOR `diff`, choosing each greedily for the fewest bytes.
fn code(gen: *Gen, set: Set, earlier: []const Set) !Coded {
    var best = try greedy(gen, set, 0);
    var ranked: [3]?u32 = .{ null, null, null };
    var scores: [3]u32 = @splat(std.math.maxInt(u32));
    for (earlier, 0..) |other, index| {
        const score = size(try xor(gen, set, other));
        var slot: u32 = 0;
        while (slot < 3 and scores[slot] <= score) slot += 1;
        if (slot == 3) continue;
        var k: u32 = 2;
        while (k > slot) : (k -= 1) {
            ranked[k] = ranked[k - 1];
            scores[k] = scores[k - 1];
        }
        ranked[slot] = @intCast(index);
        scores[slot] = score;
    }
    for (ranked) |maybe| {
        const index = maybe orelse continue;
        const coded = try greedy(gen, try xor(gen, set, earlier[index]), index + 1);
        if (coded.bytes < best.bytes) best = coded;
    }
    assert(best.base <= earlier.len);
    return best;
}

/// Toggles the leaf that saves the most bytes until none saves any.
fn greedy(gen: *Gen, target: Set, base: u32) !Coded {
    var out: Coded = .{ .diff = target, .mask = 0, .base = base, .bytes = size(target) };
    while (true) {
        var pick: ?u32 = null;
        var pick_diff: Set = .empty;
        var pick_bytes = out.bytes;
        for (gen.leaves.items, 0..) |leaf, bit| {
            const diff = try xor(gen, out.diff, leaf);
            const mask = out.mask ^ (@as(u32, 1) << @intCast(bit));
            const bytes = size(diff) + varintLen(mask) + varintLen(base);
            if (bytes >= pick_bytes) continue;
            pick = @intCast(bit);
            pick_diff = diff;
            pick_bytes = bytes;
        }
        const bit = pick orelse return out;
        out.mask ^= @as(u32, 1) << @intCast(bit);
        out.diff = pick_diff;
        out.bytes = pick_bytes;
    }
}

const Strings = struct {
    singles: Set = .empty,
    seqs: std.ArrayList([]const u32) = .empty,
};

/// Writes the properties of strings from the two emoji files, then RGI_Emoji.
fn strings(gen: *Gen) !void {
    var props: [string_props.len]Strings = @splat(.{});
    for ([_][]const u8{ "emoji/emoji-sequences.txt", "emoji/emoji-zwj-sequences.txt" }) |name| {
        var lines = try Lines.open(gen, name);
        while (lines.next()) |fields| {
            if (fields.len < 2) return error.BadLine;
            const index = for (string_props, 0..) |prop, i| {
                if (std.mem.eql(u8, prop, fields[1])) break i;
            } else return error.UnknownStringProperty;
            const prop = &props[index];
            if (std.mem.indexOfScalar(u8, fields[0], ' ') == null) {
                try prop.singles.append(gen.arena, try parseRange(fields[0]));
                continue;
            }
            var seq: std.ArrayList(u32) = .empty;
            var cps = std.mem.tokenizeScalar(u8, fields[0], ' ');
            while (cps.next()) |cp| try seq.append(gen.arena, try std.fmt.parseInt(u32, cp, 16));
            assert(seq.items.len >= 2);
            // The decoder in `src/unicode.zig` holds a sequence in 16 code points.
            if (seq.items.len > 16) return error.SequenceTooLong;
            try prop.seqs.append(gen.arena, seq.items);
        }
    }
    for (&props, string_props) |*prop, name| {
        normalize(&prop.singles);
        const singles = try putSet(gen, prop.singles);
        try entry(gen, kind_strings, name, &.{ singles, try putSeqs(gen, prop.seqs.items) });
    }
    try entry(gen, kind_all_strings, "RGI_Emoji", &.{});
}

fn seqLess(_: void, a: []const u32, b: []const u32) bool {
    return std.mem.order(u32, a, b) == .lt;
}

fn zigzag(delta: i64) u32 {
    const magnitude: u64 = @intCast(if (delta >= 0) delta else -delta);
    const value: u64 = if (delta >= 0) magnitude << 1 else (magnitude << 1) - 1;
    assert(value <= std.math.maxInt(u32));
    return @intCast(value);
}

/// Appends sorted sequences, each as the length it shares with the one before, the count of
/// the rest, and the rest as zigzag deltas from the code point before each.
fn putSeqs(gen: *Gen, seqs: [][]const u32) !u32 {
    std.mem.sortUnstable([]const u32, seqs, {}, seqLess);
    const offset: u32 = @intCast(gen.data.items.len);
    try varint(gen, &gen.data, @intCast(seqs.len));
    var previous: []const u32 = &.{};
    for (seqs) |seq| {
        var shared: u32 = 0;
        const common = @min(seq.len, previous.len);
        while (shared < common and seq[shared] == previous[shared]) shared += 1;
        if (shared == seq.len) return error.DuplicateSequence;
        try varint(gen, &gen.data, shared);
        try varint(gen, &gen.data, @intCast(seq.len - shared));
        var before: u32 = if (shared > 0) seq[shared - 1] else 0;
        for (seq[shared..]) |cp| {
            try varint(gen, &gen.data, zigzag(@as(i64, cp) - before));
            before = cp;
        }
        previous = seq;
    }
    assert(gen.data.items.len > offset);
    return offset;
}

const Table = std.AutoArrayHashMapUnmanaged(u64, []const u32);

fn sequence(gen: *Gen, text: []const u8) ![]const u32 {
    var fields = std.mem.tokenizeScalar(u8, text, ' ');
    var points: std.ArrayList(u32) = .empty;
    while (fields.next()) |cp| try points.append(gen.arena, try std.fmt.parseInt(u32, cp, 16));
    assert(points.items.len > 0);
    assert(points.items.len <= 18);
    return points.items;
}

fn mappings(gen: *Gen, path: []const u8) !void {
    const a = gen.arena;
    var excluded = try std.DynamicBitSetUnmanaged.initEmpty(a, max_cp + 1);
    var props = try Lines.open(gen, "DerivedNormalizationProps.txt");
    while (props.next()) |f| {
        if (!std.mem.eql(u8, f[1], "Full_Composition_Exclusion")) continue;
        const r = try parseRange(f[0]);
        excluded.setRangeValue(.{ .start = r[0], .end = r[1] + 1 }, true);
    }
    var upper: Table = .empty;
    var lower: Table = .empty;
    var classes: Table = .empty;
    var canonical: Table = .empty;
    var compatibility: Table = .empty;
    var pairs: Table = .empty;
    var data = try Lines.open(gen, "UnicodeData.txt");
    while (data.next()) |f| {
        const cp = try std.fmt.parseInt(u32, f[0], 16);
        if (f[12].len != 0) try upper.put(a, cp, try sequence(gen, f[12]));
        if (f[13].len != 0) try lower.put(a, cp, try sequence(gen, f[13]));
        const class = try std.fmt.parseInt(u8, f[3], 10);
        if (class != 0) try classes.put(a, cp, try a.dupe(u32, &.{class}));
        if (f[5].len == 0) continue;
        if (std.mem.indexOfScalar(u8, f[5], '>')) |end| {
            try compatibility.put(a, cp, try sequence(gen, f[5][end + 1 ..]));
            continue;
        }
        const seq = try sequence(gen, f[5]);
        try canonical.put(a, cp, seq);
        if (excluded.isSet(cp)) continue;
        assert(seq.len == 2);
        const key = (@as(u64, seq[0]) << 21) | seq[1];
        try pairs.putNoClobber(a, key, try a.dupe(u32, &.{cp}));
    }
    var special = try Lines.open(gen, "SpecialCasing.txt");
    while (special.next()) |f| {
        if (f[4].len != 0) continue;
        const cp = try std.fmt.parseInt(u32, f[0], 16);
        try lower.put(a, cp, try sequence(gen, f[1]));
        try upper.put(a, cp, try sequence(gen, f[3]));
    }
    gen.data.clearRetainingCapacity();
    const tables = [_]Table{ lower, upper, classes, canonical, compatibility, pairs };
    try gen.data.appendNTimes(gen.gpa, 0, (tables.len + 1) * 4);
    for (tables, 0..) |table, i| {
        writeOffset(gen, i * 4);
        try encodeMappings(gen, table);
    }
    writeOffset(gen, tables.len * 4);
    try std.Io.Dir.cwd().writeFile(gen.io, .{ .sub_path = path, .data = gen.data.items });
}

fn writeOffset(gen: *Gen, pos: u64) void {
    assert(pos + 4 <= gen.data.items.len);
    std.mem.writeInt(u32, gen.data.items[pos..][0..4], @intCast(gen.data.items.len), .little);
}

/// Each block starts with an absolute key. Gaps encode the length flag in their low bit.
/// The first code point of each sequence continues the delta stream from the last.
fn encodeMappings(gen: *Gen, table: Table) !void {
    const keys = try gen.arena.dupe(u64, table.keys());
    std.mem.sortUnstable(u64, keys, {}, std.sort.asc(u64));
    const start = gen.data.items.len;
    const blocks = (keys.len + 31) / 32;
    try gen.data.appendNTimes(gen.gpa, 0, 4 + blocks * 12);
    std.mem.writeInt(u32, gen.data.items[start..][0..4], @intCast(blocks), .little);
    var last: u64 = 0;
    var before: u32 = 0;
    for (keys, 0..) |key, i| {
        if (i % 32 == 0) {
            const pos = start + 4 + i / 32 * 12;
            std.mem.writeInt(u64, gen.data.items[pos..][0..8], key, .little);
            writeOffset(gen, pos + 8);
            before = 0;
            last = key;
        }
        const seq = table.get(key).?;
        assert(last <= key);
        var gap = (key - last) * 2 + @as(u64, @intFromBool(seq.len != 1));
        while (gap >= 128) : (gap >>= 7) try gen.data.append(gen.gpa, @as(u8, @truncate(gap)) | 128);
        try gen.data.append(gen.gpa, @intCast(gap));
        if (seq.len != 1) try varint(gen, &gen.data, @intCast(seq.len));
        for (seq) |cp| {
            try varint(gen, &gen.data, zigzag(@as(i64, cp) - before));
            before = cp;
        }
        last = key;
    }
}
