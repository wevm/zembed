//! The Unicode character database behind `unicodedata` and the `\N{...}` escapes of the
//! codecs: properties, names, decompositions, numeric values and normalization, read from
//! `ucd.bin`, which `tools/unicode_python.zig` writes from Unicode 17.0.0 and documents.
//! Names, decompositions and aliases are DEFLATE streams that a call inflates into a buffer
//! from the machine's allocator and frees before it returns. The parsed decompositions and
//! a hash index of the names stay with the machine after their first use. The `old`
//! argument selects `ucd_3_2_0`, which treats the code points unassigned in Unicode 3.2.0
//! as unassigned and otherwise reads the current data.
const std = @import("std");
const assert = std.debug.assert;
const vm_mod = @import("vm.zig");
const heap_mod = @import("heap.zig");
const natives = @import("natives.zig");
const text = @import("text.zig");
const object = @import("object.zig");
const num = @import("num.zig");

const Vm = vm_mod.Vm;
const Value = heap_mod.Value;
const Err = vm_mod.Err;
const Args = natives.Args;
const Entry = natives.Entry;
const Buf = text.Buf;
const flate = std.compress.flate;

const blob = @embedFile("ucd.bin");
const magic = "zembedpy";

/// The sections of `ucd.bin`, in file order.
const Section = enum(u8) { values, records, props, decomp, numeric, values_f64, name_index, names, algorithmic, aliases, old, words, corrections };

comptime {
    assert(std.mem.eql(u8, blob[0..magic.len], magic));
    assert(blob.len > magic.len + 13 * 8);
}

fn section(s: Section) []const u8 {
    const at = magic.len + @as(usize, @backingInt(s)) * 8;
    const off = std.mem.readInt(u32, blob[at..][0..4], .little);
    const len = std.mem.readInt(u32, blob[at + 4 ..][0..4], .little);
    assert(off + len <= blob.len);
    return blob[off..][0..len];
}

fn native(comptime key: []const u8, comptime f: natives.Fn) Entry {
    return .{ .owner = .native, .name = key, .func = f, .kind = .function };
}

pub const entries = [_]Entry{native("ucd_lookup", ucdLookup)} ++ propEntries(false) ++
    propEntries(true);

/// The value lists of `ucd.bin`: categories, bidirectional classes, widths and tags.
const value_lists = blk: {
    @setEvalBranchQuota(200_000);
    const s = section(.values);
    var lists: [4][]const []const u8 = undefined;
    var at: usize = 0;
    for (&lists) |*list| {
        const count = s[at];
        at += 1;
        var names: [count][]const u8 = undefined;
        for (&names) |*n| {
            const end = std.mem.indexOfScalarPos(u8, s, at, 0).?;
            n.* = s[at..end];
            at = end + 1;
        }
        const final = names;
        list.* = &final;
    }
    break :blk lists;
};

/// Name `i` of value list `list` (categories, bidirectional classes, widths, tags).
fn valueName(list: u8, i: u8) []const u8 {
    assert(list < value_lists.len);
    assert(i < value_lists[list].len);
    return value_lists[list][i];
}

/// A record's properties. `qc` holds the bits of `qc_bits` whose quick check is not Yes.
const Record = struct { cat: u8, bidi: u8, ccc: u8, eaw: u8, qc: u8, mirrored: bool };

/// The quick check bit of NFC, NFD, NFKC and NFKD, the forms in `ucd_normalize` order.
const qc_bits = [4]u8{ 0x20, 0x08, 0x40, 0x10 };

fn unassignedOld(cp: u21) bool {
    return runIndex(section(.old), cp, 8) & 1 != 0;
}

/// The value of the run of `runs` (u32 `start << shift | value`) that holds `cp`.
fn runIndex(runs: []const u8, cp: u21, comptime shift: u5) u32 {
    var lo: usize = 0;
    var hi: usize = runs.len / 4;
    while (hi - lo > 1) {
        const mid = (lo + hi) / 2;
        const start = std.mem.readInt(u32, runs[mid * 4 ..][0..4], .little) >> shift;
        if (start <= cp) lo = mid else hi = mid;
    }
    const v = std.mem.readInt(u32, runs[lo * 4 ..][0..4], .little);
    assert(v >> shift <= cp);
    return v & ((@as(u32, 1) << shift) - 1);
}

fn record(cp: u21) Record {
    const r = section(.records)[@as(usize, runIndex(section(.props), cp, 11)) * 4 ..][0..4];
    return .{ .cat = r[0], .bidi = r[1], .ccc = r[2], .eaw = r[3] & 0x07, .qc = r[3] & 0x78, .mirrored = r[3] & 0x80 != 0 };
}

/// The canonical combining class of `cp`.
pub fn combining(cp: u21) u8 {
    return record(cp).ccc;
}

/// The code points of Other_ID_Continue in Unicode 17.0.0 outside U+1369 to U+1371.
const xid_extra = [_]u21{ 0xb7, 0x387, 0x19da, 0x200c, 0x200d, 0x30fb, 0xff65 };

/// The letters that NFKC closure or Pattern_Syntax removes from XID_Start and XID_Continue.
const xid_removed = [_]u21{ 0x37a, 0x2e2f, 0xfdfa, 0xfdfb };

/// Whether `cp` is XID_Start (`start`) or XID_Continue, derived from its general category
/// and the exception lists of DerivedCoreProperties.txt in Unicode 17.0.0.
pub fn isXid(cp: u21, start: bool) bool {
    if (cp < 0x80) {
        const c: u8 = @intCast(cp);
        if (start) return std.ascii.isAlphabetic(c);
        return std.ascii.isAlphanumeric(c) or c == '_';
    }
    for (xid_removed) |r| if (cp == r) return false;
    if (cp >= 0xfc5e and cp <= 0xfc63) return false;
    if (cp >= 0xfe70 and cp <= 0xfe7e and cp % 2 == 0) return false;
    // These four NFKC to sequences that start with a nonspacing mark.
    for ([_]u21{ 0xe33, 0xeb3, 0xff9e, 0xff9f }) |r| if (start and cp == r) return false;
    if (cp == 0x1885 or cp == 0x1886 or cp == 0x2118 or cp == 0x212e) return true;
    const cat = valueName(0, record(cp).cat);
    assert(cat.len == 2);
    if (cat[0] == 'L' or std.mem.eql(u8, cat, "Nl")) return true;
    if (start) return false;
    if (cp >= 0x1369 and cp <= 0x1371) return true;
    for (xid_extra) |x| if (cp == x) return true;
    for ([_][]const u8{ "Mn", "Mc", "Nd", "Pc" }) |c| if (std.mem.eql(u8, cat, c)) return true;
    return false;
}

/// Whether UTF-8 `s` is an identifier as `str.isidentifier` defines it: an XID_Start
/// character or `_`, then XID_Continue characters.
pub fn isIdentifier(s: []const u8) bool {
    if (s.len == 0) return false;
    var i: usize = 0;
    const first = text.nextCp(s, &i);
    if (first != '_' and !isXid(first, true)) return false;
    while (i < s.len) if (!isXid(text.nextCp(s, &i), false)) return false;
    assert(i == s.len);
    return true;
}

/// A failure to read the database: no memory, or a stream that does not inflate.
pub const DbError = error{ OutOfMemory, Corrupt };

/// Inflates a raw DEFLATE stream of `len` plain bytes into a buffer the caller frees.
fn inflateRaw(gpa: std.mem.Allocator, data: []const u8, len: usize) DbError![]u8 {
    const out = try gpa.alloc(u8, len);
    errdefer gpa.free(out);
    var source: std.Io.Reader = .fixed(data);
    var sink: std.Io.Writer = .fixed(out);
    var stream = flate.Decompress.init(&source, .raw, &.{});
    const n = stream.reader.streamRemaining(&sink) catch return error.Corrupt;
    if (n != len) return error.Corrupt;
    assert(sink.end == len);
    return out;
}

/// Raises the Python exception for a database failure.
fn raiseDb(vm: *Vm, err: DbError) Err {
    return switch (err) {
        error.OutOfMemory => vm.raiseMsg(.MemoryError, ""),
        error.Corrupt => vm.raiseMsg(.SystemError, "corrupt character database"),
    };
}

/// An inflated section that starts with its plain length.
fn inflateSection(gpa: std.mem.Allocator, s: Section) DbError![]u8 {
    const d = section(s);
    return inflateRaw(gpa, d[4..], std.mem.readInt(u32, d[0..4], .little));
}

fn readVarint(d: []const u8, i: *usize) u32 {
    var v: u32 = 0;
    var shift: u5 = 0;
    while (true) : (shift += 7) {
        const c = d[i.*];
        i.* += 1;
        v |= @as(u32, c & 0x7F) << shift;
        if (c < 0x80) return v;
        assert(shift < 28);
    }
}

// Names.

const hangul_l = [_][]const u8{ "G", "GG", "N", "D", "DD", "R", "M", "B", "BB", "S", "SS", "", "J", "JJ", "C", "K", "T", "P", "H" };
const hangul_v = [_][]const u8{ "A", "AE", "YA", "YAE", "EO", "E", "YEO", "YE", "O", "WA", "WAE", "OE", "YO", "U", "WEO", "WE", "WI", "YU", "EU", "YI", "I" };
const hangul_t = [_][]const u8{ "", "G", "GG", "GS", "N", "NJ", "NH", "D", "L", "LG", "LM", "LB", "LS", "LT", "LP", "LH", "M", "B", "BS", "S", "SS", "NG", "J", "C", "K", "T", "P", "H" };
const s_base: u21 = 0xAC00;
const l_base: u21 = 0x1100;
const v_base: u21 = 0x1161;
const t_base: u21 = 0x11A7;
const t_count: u21 = 28;
const n_count: u21 = 21 * 28;
const s_count: u21 = 19 * n_count;

/// A name made by rule: a range, its prefix and the hex code point.
const Rule = struct { start: u32, end: u32, prefix: []const u8 };

const RuleIter = struct {
    at: usize = 0,

    fn next(it: *RuleIter) ?Rule {
        const s = section(.algorithmic);
        if (it.at >= s.len) return null;
        const start = std.mem.readInt(u32, s[it.at..][0..4], .little);
        const end = std.mem.readInt(u32, s[it.at + 4 ..][0..4], .little);
        const len = s[it.at + 8];
        const prefix = s[it.at + 9 ..][0..len];
        it.at += 9 + len;
        return .{ .start = start, .end = end, .prefix = prefix };
    }
};

/// Writes the name of `cp` into `out`. Returns false when it has none.
pub fn name(vm: *Vm, cp: u21, out: *Buf) Err!bool {
    if (cp >= s_base and cp < s_base + s_count) {
        const s = cp - s_base;
        try out.add("HANGUL SYLLABLE ");
        try out.add(hangul_l[s / n_count]);
        try out.add(hangul_v[(s % n_count) / t_count]);
        try out.add(hangul_t[s % t_count]);
        return true;
    }
    var rules: RuleIter = .{};
    while (rules.next()) |r| if (cp >= r.start and cp <= r.end) {
        try out.print("{s}{X:0>4}", .{ r.prefix, cp });
        return true;
    };
    // Unassigned, private use and surrogate code points have no names to inflate.
    const cat = valueName(0, record(cp).cat);
    if (cat[0] == 'C' and (cat[1] == 'n' or cat[1] == 'o' or cat[1] == 's')) return false;
    const index = section(.name_index);
    var lo: usize = 0;
    var hi: usize = index.len / 12;
    while (hi - lo > 1) {
        const mid = (lo + hi) / 2;
        if (std.mem.readInt(u32, index[mid * 12 ..][0..4], .little) <= cp) lo = mid else hi = mid;
    }
    const c = try nameCursor(vm, lo);
    if (c.current and c.cp > cp) c.rewind();
    if (c.current and c.cp == cp) {
        try expand(c.prev[0..c.prev_len], out);
        return true;
    }
    // Each call resumes where the last one stopped, so a scan in code point order decodes
    // each name once. The charge counts the names decoded.
    var steps: u32 = 0;
    const found = while (c.next()) |n| : (steps += 1) {
        if (n.cp >= cp) break n.cp == cp;
    } else false;
    try vm.charge(steps / 2 + 1);
    if (found) try expand(c.prev[0..c.prev_len], out);
    return found;
}

/// The machine's open chunk of names, opened at chunk `i` unless it is already there.
fn nameCursor(vm: *Vm, i: usize) Err!*Chunk {
    _ = try Table.load(vm);
    const t = &vm.ucd_table.?;
    if (t.cursor) |*c| {
        if (c.index == i) return c;
        c.close(vm.gpa);
        t.cursor = null;
    }
    try vm.charge(16 << 10 >> 6);
    t.cursor = Chunk.open(vm.gpa, i) catch |err| return raiseDb(vm, err);
    assert(t.cursor.?.index == i);
    return &t.cursor.?;
}

/// Writes an abbreviated name with each word byte replaced by its word.
fn expand(bytes: []const u8, out: *Buf) Err!void {
    for (bytes) |b| {
        if (b < 0x80) try out.byte(b) else try out.add(word(b - 0x80));
    }
}

fn word(i: u8) []const u8 {
    const s = section(.words);
    var at: usize = 1;
    var k: u8 = 0;
    while (k < i) : (k += 1) at = std.mem.indexOfScalarPos(u8, s, at, 0).? + 1;
    assert(i < s[0]);
    return s[at..std.mem.indexOfScalarPos(u8, s, at, 0).?];
}

const Named = struct { cp: u21, bytes: []const u8 };

/// The names of one inflated chunk, in code point order.
const Chunk = struct {
    plain: []u8,
    index: usize,
    /// The code point the chunk's deltas start from.
    base: u32,
    at: usize = 0,
    cp: u32,
    /// Whether `cp` and `prev` hold a decoded name, which they do after the first `next`.
    current: bool = false,
    prev: [256]u8 = undefined,
    prev_len: usize = 0,

    fn open(gpa: std.mem.Allocator, i: usize) DbError!Chunk {
        const index = section(.name_index);
        const e = index[i * 12 ..][0..12];
        const off = std.mem.readInt(u32, e[4..8], .little);
        const end = if ((i + 1) * 12 < index.len) std.mem.readInt(u32, index[(i + 1) * 12 + 4 ..][0..4], .little) else section(.names).len;
        const plain = try inflateRaw(gpa, section(.names)[off..end], std.mem.readInt(u32, e[8..12], .little));
        const base = std.mem.readInt(u32, e[0..4], .little);
        return .{ .plain = plain, .index = i, .base = base, .cp = base };
    }

    /// Returns to the chunk's first name.
    fn rewind(c: *Chunk) void {
        c.at = 0;
        c.cp = c.base;
        c.current = false;
        c.prev_len = 0;
    }

    fn close(c: *Chunk, gpa: std.mem.Allocator) void {
        gpa.free(c.plain);
    }

    fn next(c: *Chunk) ?Named {
        if (c.at >= c.plain.len) return null;
        c.cp += readVarint(c.plain, &c.at);
        const shared = c.plain[c.at];
        c.at += 1;
        const end = std.mem.indexOfScalarPos(u8, c.plain, c.at, 0).?;
        const rest = c.plain[c.at..end];
        assert(shared <= c.prev_len and shared + rest.len <= c.prev.len);
        @memcpy(c.prev[shared..][0..rest.len], rest);
        c.prev_len = shared + rest.len;
        c.at = end + 1;
        c.current = true;
        return .{ .cp = @intCast(c.cp), .bytes = c.prev[0..c.prev_len] };
    }
};

/// The code points a name stands for: one character or a named sequence.
pub const Found = struct { cps: [8]u21 = undefined, len: u8 = 0 };

fn one(cp: u21) Found {
    var f: Found = .{ .len = 1 };
    f.cps[0] = cp;
    return f;
}

/// Looks up a character name for the machine. The first lookup builds the index of every
/// name and charges for a search of them all. Later ones charge for one chunk's names.
pub fn lookupName(vm: *Vm, raw: []const u8, sequences: bool) Err!?Found {
    var buf: [256]u8 = undefined;
    if (raw.len > buf.len) return null;
    const key = std.ascii.upperString(&buf, raw);
    try vm.charge(key.len / 16 + 1);
    if (lookupRules(key)) |f| return f;
    const names = try nameIndex(vm);
    const h = nameHash(key);
    var lo: usize = 0;
    var hi: usize = names.len;
    while (lo < hi) {
        const mid = (lo + hi) / 2;
        if (names[mid].hash < h) lo = mid + 1 else hi = mid;
    }
    // Names that share a hash each inflate their chunk to compare the whole name.
    while (lo < names.len and names[lo].hash == h) : (lo += 1) {
        const cp: u21 = @intCast(names[lo].cp);
        var out = Buf.init(vm);
        defer out.deinit();
        if (try name(vm, cp, &out) and std.mem.eql(u8, out.items(), key)) return one(cp);
    }
    // Unicode keeps names and aliases distinct, so a name found above is never an alias.
    try vm.charge(section(.aliases).len / 16 + 1);
    return lookupAlias(vm.gpa, key, sequences) catch |err| raiseDb(vm, err);
}

/// A name's hash and code point, which `lookupName` finds by binary search.
const NameEntry = struct { hash: u32, cp: u32 };

fn nameHash(key: []const u8) u32 {
    return @truncate(std.hash.Wyhash.hash(0, key));
}

fn lessHash(_: void, a: NameEntry, b: NameEntry) bool {
    return a.hash < b.hash;
}

/// The names the chunks hold, sorted by hash. The machine builds them on the first lookup
/// and keeps them with the decomposition table, since a build inflates every chunk.
fn nameIndex(vm: *Vm) Err![]const NameEntry {
    _ = try Table.load(vm);
    const t = &vm.ucd_table.?;
    if (t.names.len > 0) return t.names;
    try vm.charge(section(.names).len / 16 + 1);
    var list: std.ArrayList(NameEntry) = .empty;
    errdefer list.deinit(vm.gpa);
    var buf: [256]u8 = undefined;
    const count = section(.name_index).len / 12;
    var i: usize = 0;
    while (i < count) : (i += 1) {
        var chunk = Chunk.open(vm.gpa, i) catch |err| return raiseDb(vm, err);
        defer chunk.close(vm.gpa);
        while (chunk.next()) |n| {
            const full = expandInto(n.bytes, &buf) orelse continue;
            const entry: NameEntry = .{ .hash = nameHash(full), .cp = n.cp };
            list.append(vm.gpa, entry) catch return vm.raiseMsg(.MemoryError, "");
        }
    }
    const names = list.toOwnedSlice(vm.gpa) catch return vm.raiseMsg(.MemoryError, "");
    std.sort.pdq(NameEntry, names, {}, lessHash);
    assert(names.len > 0);
    t.names = names;
    return names;
}

/// Writes the name an abbreviated name stands for into `buf`, or returns null when it
/// does not fit.
fn expandInto(bytes: []const u8, buf: *[256]u8) ?[]const u8 {
    var at: usize = 0;
    for (bytes) |b| {
        const piece: []const u8 = if (b < 0x80) &.{b} else word(b - 0x80);
        if (at + piece.len > buf.len) return null;
        @memcpy(buf[at..][0..piece.len], piece);
        at += piece.len;
    }
    assert(at <= buf.len);
    return buf[0..at];
}

/// Looks up a character name, ignoring ASCII case. Aliases match, and named sequences match
/// only when `sequences` is set. The compiler calls it for `\N{...}` in string literals.
pub fn lookupKey(gpa: std.mem.Allocator, raw: []const u8, sequences: bool) DbError!?Found {
    var buf: [256]u8 = undefined;
    if (raw.len > buf.len) return null;
    const key = std.ascii.upperString(&buf, raw);
    if (try lookupComputed(gpa, key, sequences)) |f| return f;
    return lookupChunks(gpa, key);
}

/// Looks up an uppercase name that no chunk holds: a Hangul syllable, a name a rule
/// computes from the code point, an alias or a named sequence.
fn lookupComputed(gpa: std.mem.Allocator, key: []const u8, sequences: bool) DbError!?Found {
    if (lookupRules(key)) |f| return f;
    return lookupAlias(gpa, key, sequences);
}

/// Finds a Hangul syllable or a name made by rule.
fn lookupRules(key: []const u8) ?Found {
    if (lookupHangul(key)) |cp| return one(cp);
    var rules: RuleIter = .{};
    while (rules.next()) |r| if (std.mem.startsWith(u8, key, r.prefix)) {
        const hex = key[r.prefix.len..];
        if (hex.len < 4 or hex.len > 6) continue;
        const cp = std.fmt.parseInt(u21, hex, 16) catch continue;
        var tmp: [8]u8 = undefined;
        const canon = std.fmt.bufPrint(&tmp, "{X:0>4}", .{cp}) catch continue;
        if (cp >= r.start and cp <= r.end and std.mem.eql(u8, canon, hex)) return one(cp);
    };
    return null;
}

fn lookupHangul(key: []const u8) ?u21 {
    const prefix = "HANGUL SYLLABLE ";
    if (!std.mem.startsWith(u8, key, prefix)) return null;
    var rest = key[prefix.len..];
    var parts: [3]u21 = undefined;
    for ([_][]const []const u8{ &hangul_l, &hangul_v, &hangul_t }, 0..) |table, col| {
        var best: ?usize = null;
        for (table, 0..) |j, i| {
            if (std.mem.startsWith(u8, rest, j) and (best == null or j.len > table[best.?].len)) best = i;
        }
        const b = best orelse return null;
        parts[col] = @intCast(b);
        rest = rest[table[b].len..];
    }
    if (rest.len != 0) return null;
    return s_base + (parts[0] * 21 + parts[1]) * t_count + parts[2];
}

/// Searches the aliases and, with `sequences`, the named sequences.
fn lookupAlias(gpa: std.mem.Allocator, key: []const u8, sequences: bool) DbError!?Found {
    const plain = try inflateSection(gpa, .aliases);
    defer gpa.free(plain);
    var lines = std.mem.splitScalar(u8, plain, '\n');
    while (lines.next()) |line| {
        const semi = std.mem.indexOfScalar(u8, line, ';') orelse continue;
        if (!std.mem.eql(u8, line[semi + 1 ..], key)) continue;
        var f: Found = .{};
        var cps = std.mem.tokenizeScalar(u8, line[0..semi], ' ');
        while (cps.next()) |h| {
            if (f.len == f.cps.len) return null;
            f.cps[f.len] = std.fmt.parseInt(u21, h, 16) catch return null;
            f.len += 1;
        }
        if (f.len > 1 and !sequences) continue;
        return f;
    }
    return null;
}

/// Searches every chunk of names, comparing each name as it expands.
fn lookupChunks(gpa: std.mem.Allocator, key: []const u8) DbError!?Found {
    const count = section(.name_index).len / 12;
    var i: usize = 0;
    while (i < count) : (i += 1) {
        var chunk = try Chunk.open(gpa, i);
        defer chunk.close(gpa);
        while (chunk.next()) |n| {
            if (matches(n.bytes, key)) return one(n.cp);
        }
    }
    return null;
}

fn matches(bytes: []const u8, key: []const u8) bool {
    var at: usize = 0;
    for (bytes) |b| {
        const piece: []const u8 = if (b < 0x80) &.{b} else word(b - 0x80);
        if (!std.mem.startsWith(u8, key[at..], piece)) return false;
        at += piece.len;
    }
    return at == key.len;
}

// Decompositions.

const Decomp = struct { cp: u21, tag: u8, composes: bool, start: u32, len: u8 };

/// The decompositions, inflated and parsed, sorted by code point.
/// The parsed decomposition table. The machine keeps it after the first use, since a parse
/// inflates the whole section.
pub const Table = struct {
    entries: []Decomp,
    pool: []u21,
    /// The name index `lookupName` builds on first use, or empty before it.
    names: []NameEntry = &.{},
    /// The chunk of names `name` read last, kept open for the next call.
    cursor: ?Chunk = null,

    fn load(vm: *Vm) Err!Table {
        if (vm.ucd_table) |t| return t;
        const t = try parse(vm);
        vm.ucd_table = t;
        assert(t.entries.len > 0);
        return t;
    }

    fn parse(vm: *Vm) Err!Table {
        try vm.charge(section(.decomp).len / 16 + 1);
        const plain = inflateSection(vm.gpa, .decomp) catch |err| return raiseDb(vm, err);
        defer vm.gpa.free(plain);
        var list: std.ArrayList(Decomp) = .empty;
        errdefer list.deinit(vm.gpa);
        var pool: std.ArrayList(u21) = .empty;
        errdefer pool.deinit(vm.gpa);
        var i: usize = 0;
        var cp: u32 = 0;
        while (i < plain.len) {
            cp += readVarint(plain, &i);
            const flags = plain[i];
            const n = plain[i + 1];
            i += 2;
            const start: u32 = @intCast(pool.items.len);
            var k: u8 = 0;
            while (k < n) : (k += 1) pool.append(vm.gpa, @intCast(readVarint(plain, &i))) catch return vm.raiseMsg(.MemoryError, "");
            list.append(vm.gpa, .{ .cp = @intCast(cp), .tag = flags & 0x1F, .composes = flags & 0x80 != 0, .start = start, .len = n }) catch return vm.raiseMsg(.MemoryError, "");
        }
        assert(i == plain.len);
        return .{
            .entries = list.toOwnedSlice(vm.gpa) catch return vm.raiseMsg(.MemoryError, ""),
            .pool = pool.toOwnedSlice(vm.gpa) catch return vm.raiseMsg(.MemoryError, ""),
        };
    }

    pub fn free(t: Table, vm: *Vm) void {
        vm.gpa.free(t.entries);
        vm.gpa.free(t.pool);
        if (t.names.len > 0) vm.gpa.free(t.names);
        if (t.cursor) |c| vm.gpa.free(c.plain);
    }

    fn find(t: Table, cp: u21) ?Decomp {
        var lo: usize = 0;
        var hi: usize = t.entries.len;
        while (lo < hi) {
            const mid = (lo + hi) / 2;
            const e = t.entries[mid];
            if (e.cp == cp) return e;
            if (e.cp < cp) lo = mid + 1 else hi = mid;
        }
        return null;
    }

    fn cps(t: Table, d: Decomp) []const u21 {
        return t.pool[d.start..][0..d.len];
    }
};

// The natives.

/// A function of `unicodedata` or of `ucd_3_2_0` that the module exposes as a native.
const Prop = enum {
    name,
    category,
    bidirectional,
    combining,
    east_asian_width,
    mirrored,
    decomposition,
    decimal,
    digit,
    numeric,
    normalize,
    is_normalized,
    isxidstart,
    isxidcontinue,
};

/// The natives of `p`: the module's under its own name, and for `old` the methods of
/// `ucd_3_2_0` under `ucd_3_2_0.NAME`, so each call reaches the database without a frame.
fn propEntries(comptime old: bool) [std.enums.values(Prop).len]Entry {
    var out: [std.enums.values(Prop).len]Entry = undefined;
    for (std.enums.values(Prop), 0..) |p, i| {
        const key = (if (old) "ucd_3_2_0." else "") ++ @tagName(p);
        const S = struct {
            fn call(vm: *Vm, a: Args) Err!Value {
                return propCall(vm, a, p, old);
            }
        };
        out[i] = native(key, S.call);
    }
    return out;
}

fn propCall(vm: *Vm, a: Args, comptime p: Prop, comptime old: bool) Err!Value {
    const fname = @tagName(p);
    switch (p) {
        .normalize, .is_normalized => return normalizeCall(vm, a, p == .is_normalized, old),
        .name, .decimal, .digit, .numeric => return defaultCall(vm, a, p, old),
        else => {},
    }
    try natives.arity(vm, a, (if (old) "UCD." else "unicodedata.") ++ fname, 1, 1);
    const cp = try cpArg(vm, a.at(0), fname, "argument");
    if (p == .isxidstart) return .boolean(isXid(cp, true));
    if (p == .isxidcontinue) return .boolean(isXid(cp, false));
    if (p == .decomposition) return decomposition(vm, cp, old);
    const r = record(cp);
    const unassigned = old and unassignedOld(cp);
    return switch (p) {
        .category => text.newStr(vm, if (unassigned) "Cn" else valueName(0, r.cat)),
        .bidirectional => text.newStr(vm, if (unassigned) "" else valueName(1, r.bidi)),
        .combining => Value.small(if (unassigned) 0 else r.ccc).?,
        .east_asian_width => text.newStr(vm, if (unassigned) "N" else valueName(2, r.eaw)),
        .mirrored => Value.small(@intFromBool(!unassigned and r.mirrored)).?,
        else => comptime unreachable,
    };
}

/// `name`, `decimal`, `digit` and `numeric`, which return their optional default for a
/// character without the property and raise ValueError without one.
fn defaultCall(vm: *Vm, a: Args, comptime p: Prop, comptime old: bool) Err!Value {
    try natives.arity(vm, a, @tagName(p), 1, 2);
    const cp = try cpArg(vm, a.at(0), @tagName(p), "argument 1");
    const found: ?Value = switch (p) {
        .name => try nameValue(vm, cp, old),
        else => blk: {
            const n = numericOf(cp, old) orelse break :blk null;
            if (p == .numeric) break :blk .float(n.value);
            if (p == .decimal and !n.decimal) break :blk null;
            if (p == .digit and !n.digit) break :blk null;
            break :blk try num.fromI64(vm, @intFromFloat(n.value));
        },
    };
    if (found) |v| return v;
    if (a.count() == 2) return a.at(1);
    return vm.raiseMsg(.ValueError, switch (p) {
        .name => "no such name",
        .decimal => "not a decimal",
        .digit => "not a digit",
        else => "not a numeric character",
    });
}

/// The code point of a str of one character, or CPython's TypeError naming function
/// `fname` and its `argument` for any other value.
fn cpArg(vm: *Vm, v: Value, fname: []const u8, argument: []const u8) Err!u21 {
    if (!text.isStr(vm, v)) {
        const shown = object.typeName(vm, v);
        return vm.typeError("{s}() {s} must be a unicode character, not {s}", .{ fname, argument, shown });
    }
    const n = text.len(vm, v);
    if (n != 1) {
        const msg = "{s}(): {s} must be a unicode character, not a string of length {d}";
        return vm.typeError(msg, .{ fname, argument, n });
    }
    const bytes = text.slice(vm, v);
    var i: usize = 0;
    const cp = text.nextCp(bytes, &i);
    assert(i == bytes.len);
    return cp;
}

/// A character's numeric value, and whether it is also a decimal and a digit.
const Numeric = struct { value: f64, decimal: bool, digit: bool };

fn numericOf(cp: u21, old: bool) ?Numeric {
    if (old and unassignedOld(cp)) return null;
    const runs = section(.numeric);
    var lo: usize = 0;
    var hi: usize = runs.len / 6;
    while (lo < hi) {
        const mid = (lo + hi) / 2;
        const e = runs[mid * 6 ..][0..6];
        const start = std.mem.readInt(u24, e[0..3], .little);
        if (cp < start) {
            hi = mid;
            continue;
        }
        if (cp >= start + e[3]) {
            lo = mid + 1;
            continue;
        }
        const at = @as(usize, e[4]) * 8;
        const base: f64 = @bitCast(std.mem.readInt(u64, section(.values_f64)[at..][0..8], .little));
        const value = base + @as(f64, @floatFromInt(cp - start));
        // Decimals and digits are the integers 0 to 9.
        assert(e[5] == 0 or value == @floor(value));
        return .{ .value = value, .decimal = e[5] & 1 != 0, .digit = e[5] & 2 != 0 };
    }
    return null;
}

/// The decomposition as CPython formats it, or ''.
fn decomposition(vm: *Vm, cp: u21, old: bool) Err!Value {
    if (old and unassignedOld(cp)) return text.newStr(vm, "");
    var out = Buf.init(vm);
    defer out.deinit();
    if (cp >= s_base and cp < s_base + s_count) {
        const s = cp - s_base;
        try out.print("{X:0>4} {X:0>4}", .{ l_base + s / n_count, v_base + (s % n_count) / t_count });
        if (s % t_count != 0) try out.print(" {X:0>4}", .{t_base + s % t_count});
        return out.toStr();
    }
    const t = try Table.load(vm);
    const d = t.find(cp) orelse return text.newStr(vm, "");
    if (d.tag != 0) try out.print("{s} ", .{valueName(3, d.tag)});
    for (t.cps(d), 0..) |c, i| try out.print("{s}{X:0>4}", .{ if (i == 0) "" else " ", c });
    return out.toStr();
}

/// The name of `cp` as a str, or null.
fn nameValue(vm: *Vm, cp: u21, old: bool) Err!?Value {
    if (old and unassignedOld(cp)) return null;
    var out = Buf.init(vm);
    defer out.deinit();
    if (!try name(vm, cp, &out)) return null;
    return try out.toStr();
}

/// `ucd_lookup(name, sequences)`: the character or named sequence, or None.
fn ucdLookup(vm: *Vm, a: Args) Err!Value {
    try natives.arity(vm, a, "ucd_lookup", 2, 2);
    if (!text.isStr(vm, a.at(0))) return vm.typeError("expected str", .{});
    const f = try lookupName(vm, text.slice(vm, a.at(0)), a.at(1) == .true) orelse return .none;
    var out = Buf.init(vm);
    defer out.deinit();
    for (f.cps[0..f.len]) |c| try out.cp(c);
    return out.toStr();
}

/// `normalize(form, unistr)` and `is_normalized(form, unistr)`.
fn normalizeCall(vm: *Vm, a: Args, comptime check: bool, comptime old: bool) Err!Value {
    const fname = if (check) "is_normalized" else "normalize";
    try natives.arity(vm, a, fname, 2, 2);
    for ([2]Value{ a.at(0), a.at(1) }, 1..) |v, i| if (!text.isStr(vm, v)) {
        const shown = object.typeName(vm, v);
        return vm.typeError("{s}() argument {d} must be str, not {s}", .{ fname, i, shown });
    };
    const form_name = text.slice(vm, a.at(0));
    const form: u2 = for ([_][]const u8{ "NFC", "NFD", "NFKC", "NFKD" }, 0..) |f, i| {
        if (std.mem.eql(u8, form_name, f)) break @intCast(i);
    } else return vm.raiseMsg(.ValueError, "invalid normalization form");
    const sv = a.at(1);
    const s = text.slice(vm, sv);
    if (quickYes(s, qc_bits[form], old)) {
        if (check) return .true;
        if (object.classOf(vm, sv) == vm.class(.str)) return sv;
        return text.newStr(vm, s);
    }
    var out = Buf.init(vm);
    defer out.deinit();
    try normalize(vm, s, .{ .compose = form % 2 == 0, .compat = form >= 2, .old = old }, &out);
    if (check) return .boolean(std.mem.eql(u8, out.items(), s));
    return out.toStr();
}

/// The interned name of an identifier in NFKC, as the parser normalizes a non-ASCII name
/// (PEP 3131).
pub fn identifier(vm: *Vm, s: []const u8) Err!Value {
    const ascii = for (s) |c| {
        if (c >= 0x80) break false;
    } else true;
    if (ascii or quickYes(s, qc_bits[2], false)) return text.intern(vm, s);
    var out = Buf.init(vm);
    defer out.deinit();
    try normalize(vm, s, .{ .compose = true, .compat = true, .old = false }, &out);
    assert(out.items().len > 0);
    return text.intern(vm, out.items());
}

/// Whether the quick check proves `s` already normalized: every character's check is Yes
/// and the combining classes never fall. Unicode 3.2.0 normalizes with the current data
/// except for its corrections, so the check holds for it too.
fn quickYes(s: []const u8, bit: u8, old: bool) bool {
    var i: usize = 0;
    var last: u8 = 0;
    while (i < s.len) {
        const c = text.nextCp(s, &i);
        if (c < 0x80) {
            last = 0;
            continue;
        }
        if (old and correction(c) != null) return false;
        const r = record(c);
        if (r.qc & bit != 0 or (r.ccc != 0 and r.ccc < last)) return false;
        last = r.ccc;
    }
    assert(i == s.len);
    return true;
}

const Form = struct { compose: bool, compat: bool, old: bool };

fn normalize(vm: *Vm, s: []const u8, form: Form, out: *Buf) Err!void {
    try vm.charge(s.len / 4 + 1);
    const t = try Table.load(vm);
    var cps: std.ArrayList(u21) = .empty;
    defer cps.deinit(vm.gpa);
    var i: usize = 0;
    while (i < s.len) try decompose(vm, t, text.nextCp(s, &i), form, &cps);
    try reorder(vm, cps.items);
    var n = cps.items.len;
    if (form.compose) n = try composeAll(vm, t, cps.items, form.old);
    for (cps.items[0..n]) |c| try out.cp(c);
}

/// Appends the full decomposition of `c`, expanding with an explicit stack.
fn decompose(vm: *Vm, t: Table, c: u21, form: Form, out: *std.ArrayList(u21)) Err!void {
    var stack: [64]u21 = undefined;
    var top: usize = 1;
    stack[0] = c;
    while (top > 0) {
        top -= 1;
        const x = stack[top];
        if (x >= s_base and x < s_base + s_count) {
            const sx = x - s_base;
            try push(vm, out, l_base + sx / n_count);
            try push(vm, out, v_base + (sx % n_count) / t_count);
            if (sx % t_count != 0) try push(vm, out, t_base + sx % t_count);
            continue;
        }
        if (form.old) if (correction(x)) |fixed| {
            stack[top] = fixed;
            top += 1;
            continue;
        };
        const d = blk: {
            if (form.old and unassignedOld(x)) break :blk null;
            const d = t.find(x) orelse break :blk null;
            if (d.tag != 0 and !form.compat) break :blk null;
            break :blk d;
        };
        const parts = if (d) |e| t.cps(e) else {
            try push(vm, out, x);
            continue;
        };
        if (top + parts.len > stack.len) return vm.raiseMsg(.MemoryError, "decomposition too deep");
        var k = parts.len;
        while (k > 0) {
            k -= 1;
            stack[top] = parts[k];
            top += 1;
        }
    }
}

/// The decomposition Unicode 3.2.0 gave a character that a later version corrected.
fn correction(cp: u21) ?u21 {
    const s = section(.corrections);
    var at: usize = 0;
    while (at + 8 <= s.len) : (at += 8) {
        if (std.mem.readInt(u32, s[at..][0..4], .little) == cp) return @intCast(std.mem.readInt(u32, s[at + 4 ..][0..4], .little));
    }
    return null;
}

fn push(vm: *Vm, list: *std.ArrayList(u21), c: u21) Err!void {
    list.append(vm.gpa, c) catch return vm.raiseMsg(.MemoryError, "");
}

/// The longest run an insertion sort takes, whose time grows with the square of the run.
const long_run = 32;

/// Sorts a run by combining class in one pass over it, keeping equal classes in order.
fn countingSort(vm: *Vm, run: []u21) Err!void {
    assert(run.len > long_run);
    const from = vm.gpa.dupe(u21, run) catch return vm.raiseMsg(.MemoryError, "");
    defer vm.gpa.free(from);
    var next: [256]u32 = @splat(0);
    for (from) |c| next[combining(c)] += 1;
    var at: u32 = 0;
    for (&next) |*n| {
        const count = n.*;
        n.* = at;
        at += count;
    }
    assert(at == run.len);
    for (from) |c| {
        const class = combining(c);
        run[next[class]] = c;
        next[class] += 1;
    }
}

/// Sorts each run of non-starters by combining class, keeping equal classes in order.
fn reorder(vm: *Vm, cps: []u21) Err!void {
    var i: usize = 0;
    while (i < cps.len) {
        if (combining(cps[i]) == 0) {
            i += 1;
            continue;
        }
        var j = i;
        while (j < cps.len and combining(cps[j]) != 0) j += 1;
        try vm.charge(j - i);
        if (j - i > long_run) try countingSort(vm, cps[i..j]) else std.sort.insertion(u21, cps[i..j], {}, struct {
            fn less(_: void, x: u21, y: u21) bool {
                return combining(x) < combining(y);
            }
        }.less);
        i = j;
    }
    assert(i == cps.len);
}

/// The lowest second character of a composing pair, so most text needs no scan of the pairs.
const first_second = 0x300;

/// The primary composite of `a` and `b`, if one exists.
fn composite(t: Table, a: u21, b: u21, old: bool) ?u21 {
    if (a >= l_base and a < l_base + 19 and b >= v_base and b < v_base + 21) {
        return s_base + ((a - l_base) * 21 + (b - v_base)) * t_count;
    }
    if (a >= s_base and a < s_base + s_count and (a - s_base) % t_count == 0 and b > t_base and b < t_base + t_count) {
        return a + (b - t_base);
    }
    // Unicode 3.2.0 composes with the current pairs, as CPython does.
    _ = old;
    if (b < first_second) return null;
    for (t.entries) |e| {
        if (!e.composes) continue;
        const p = t.cps(e);
        if (p[0] == a and p[1] == b) return e.cp;
    }
    return null;
}

/// Composes canonically ordered code points in place. Returns the new length. A character
/// joins the last starter unless a character between them has a class of 0 or one at least
/// its own.
fn composeAll(vm: *Vm, t: Table, cps: []u21, old: bool) Err!usize {
    if (cps.len == 0) return 0;
    var starter: ?usize = if (combining(cps[0]) == 0) 0 else null;
    var last_ccc: u8 = 0;
    var w: usize = 1;
    var i: usize = 1;
    while (i < cps.len) : (i += 1) {
        const c = cps[i];
        const ccc = combining(c);
        if (starter) |st| {
            const adjacent = w - 1 == st;
            if (adjacent or (last_ccc != 0 and last_ccc < ccc)) {
                try vm.charge(if (c < first_second) 1 else t.entries.len / 64);
                if (composite(t, cps[st], c, old)) |comp| {
                    cps[st] = comp;
                    continue;
                }
            }
        }
        if (ccc == 0) starter = w;
        last_ccc = ccc;
        cps[w] = c;
        w += 1;
    }
    assert(w <= cps.len);
    return w;
}
