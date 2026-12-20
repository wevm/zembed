//! Intl.Collator and String.prototype.localeCompare: option resolution (ECMA-402
//! InitializeCollator, as Node does over ICU 78) and comparison over `collate.zig`.
//!
//! A locale file carries its collations (`gen/collation.mjs`): one row per collation type,
//! each with flags, the script groups it reorders, a table of tailored letters and a Han
//! order. A supplied file brings its tailorings, and a language whose file has no collation
//! rows is not available to Collator. The special rules stay code, which a row's flags select:
//! zh's pinyin tones, vi's tone marks, ko's Han by Hangul reading, hu's doubled digraphs and
//! tr's dotted capital I.
//!
//! Departures from Node: Collator serves the 31 languages djs tailors, and fr-CA sorts
//! accents forward, where ICU sorts them backward.
//!
//! Ported from djs's `crates/djs-core/src/builtins/intl/collate.rs` (nanocode 3696f9d0, MIT or
//! Apache-2.0, Copyright Earendil Inc).

const std = @import("std");
const assert = std.debug.assert;
const collate = @import("collate.zig");
const data = @import("data.zig");
const numdata = @import("numdata.zig");
const spec_mod = @import("spec.zig");

const Ce = collate.Ce;
const Flag = collate.Flag;
const Queue = collate.Queue;
const Root = collate.Root;
const Text = collate.Text;
const Table = data.Table;
const Writer = std.Io.Writer;
const Ctx = spec_mod.Ctx;
const Fault = spec_mod.Fault;
const Spec = spec_mod.Spec;
const Out = spec_mod.Out;

const ctor = "Intl.Collator";

/// Locale table ids, as `gen/collation.mjs` writes them. DateTimeFormat takes 20 to 73.
const id_rows: u16 = 80;
const id_syllables: u16 = 86;

fn eql(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, a, b);
}

/// Whether Collator has data for language `lang` among the files `source` supplies.
pub fn available(source: data.Source, lang: []const u8) bool {
    const bytes = source.get(source.ctx, lang) orelse return false;
    const f = data.File.open(bytes, .locale) catch return false;
    return f.table(id_rows) != null;
}

/// A locale's files, nearest first, through which its collation tables resolve.
const Files = struct {
    chain: numdata.Chain,

    fn open(source: data.Source, locale: []const u8) Files {
        var buf: [64]u8 = undefined;
        const tag = numdata.fileFor(source, spec_mod.baseLocale(locale), &buf);
        return .{ .chain = numdata.Chain.open(source, tag) };
    }

    /// The nearest file's table `id`.
    fn table(fs: *const Files, id: u16) ?Table {
        if (id == 0) return null;
        for (fs.chain.files[0..fs.chain.len]) |f| if (f.table(id)) |t| return t;
        return null;
    }

    /// The row of collation `name`, else the standard row, else none (the root collation).
    fn row(fs: *const Files, name: []const u8) ?u32 {
        const t = fs.table(id_rows) orelse return null;
        var standard: ?u32 = null;
        var r: u32 = 0;
        while (r < t.rows) : (r += 1) {
            if (eql(t.text(r, 0), name)) return r;
            if (eql(t.text(r, 0), "standard")) standard = r;
        }
        assert(r == t.rows);
        return standard;
    }

    /// Whether the locale offers collation type `name`, other than its standard and search.
    /// Every locale offers CLDR's root types emoji and eor, as ICU does. They collate with the
    /// locale's standard row: their rules (CLDR root.xml) are not ported.
    fn offers(fs: *const Files, name: []const u8) bool {
        if (eql(name, "standard") or eql(name, "search")) return false;
        if (eql(name, "emoji") or eql(name, "eor")) return true;
        const t = fs.table(id_rows) orelse return false;
        var r: u32 = 0;
        while (r < t.rows) : (r += 1) if (eql(t.text(r, 0), name)) return true;
        return false;
    }

    fn flags(fs: *const Files, name: []const u8) u16 {
        const r = fs.row(name) orelse return 0;
        return fs.table(id_rows).?.cell(r, 1);
    }
};

/// What a comparison needs: the root, the locale's row and the resolved options.
const Options = struct {
    root: *const Root,
    flags: u16 = 0,
    groups: [2][2]u64 = undefined,
    group_len: u8 = 0,
    anchor: u64 = 0,
    tail: ?Table = null,
    han: ?Table = null,
    syllables: ?Table = null,
    numeric: bool = false,
    shifted: bool = false,
    search: bool = false,
    case_first: u8 = 0,
    level: u8 = 4,
    marks: [5]u16 = undefined,
    /// ja: the tertiary weights of small kana (hiragana first), and of normal-size hiragana.
    /// ja tells hiragana, katakana and half-width forms apart only past the tertiary level.
    small: [4]u8 = undefined,
    normal: u8 = 0,

    fn init(o: *Options, root: *const Root, source: data.Source, spec: Spec) void {
        o.* = .{ .root = root };
        const sensitivity = spec.str("sensitivity", "variant");
        o.level = if (eql(sensitivity, "base")) 1 else if (eql(sensitivity, "accent")) 2 else if (eql(sensitivity, "case")) 3 else 4;
        o.numeric = eql(spec.str("numeric", "!f"), "!t");
        o.shifted = eql(spec.str("ignorePunctuation", "!f"), "!t");
        const cf = spec.str("caseFirst", "false");
        o.case_first = if (eql(cf, "upper")) 2 else if (eql(cf, "lower")) 1 else 0;
        o.search = eql(spec.str("usage", "sort"), "search");
        const fs = Files.open(source, spec.str("locale", "en"));
        const r = fs.row(rowName(spec)) orelse return;
        const rows = fs.table(id_rows).?;
        o.flags = rows.cell(r, 1);
        o.tail = fs.table(rows.cell(r, 3));
        o.han = fs.table(rows.cell(r, 4));
        if (o.flags & Flag.ko != 0) o.syllables = fs.table(id_syllables);
        o.readGroups(rows.text(r, 2));
        if (o.flags & Flag.kana != 0) {
            for (&o.small, [_]u21{ 0x3041, 0x30A1, 0xFF6E, 0xFF67 }) |*t, cp| t.* = root.first(cp).t;
            o.normal = root.first(0x3042).t;
        }
        if (o.flags & Flag.vi != 0) {
            for (&o.marks, [_]u21{ 0x300, 0x309, 0x303, 0x301, 0x323 }) |*m, cp| m.* = root.first(cp).s;
        }
        assert(o.level >= 1);
        assert(o.level <= 4);
    }

    /// Reads the reorder groups, such as `Hira Hani`, and the primary they sort before.
    fn readGroups(o: *Options, text: []const u8) void {
        var it = std.mem.tokenizeScalar(u8, text, ' ');
        while (it.next()) |code| {
            if (o.group_len == o.groups.len) break;
            const range = o.root.group(code) orelse continue;
            o.groups[o.group_len] = range;
            o.group_len += 1;
        }
        if (o.group_len == 0) return;
        // Groups go before Latin's first letter, or after Latin, before Greek's (ja).
        const anchor: u21 = if (o.flags & Flag.after != 0) 0x3B1 else 'a';
        o.anchor = o.root.first(anchor).p >> 32;
        assert(o.anchor > 1);
    }
};

/// The row a resolved spec collates with: search, its collation, else the standard row.
fn rowName(spec: Spec) []const u8 {
    if (eql(spec.str("usage", "sort"), "search")) return "search";
    const co = spec.str("collation", "default");
    return if (eql(co, "default")) "standard" else co;
}

fn isLower(cp: u21) bool {
    return cp >= 'a' and cp <= 'z';
}

fn asciiLower(cp: u21) u21 {
    return if (cp >= 'A' and cp <= 'Z') cp + 32 else cp;
}

fn decodeAll(s: []const u8, out: *[8]u21) []const u21 {
    var at: u32 = 0;
    var n: u32 = 0;
    while (at < s.len and n < out.len) : (n += 1) out[n] = collate.decodeNext(s, &at);
    assert(n <= out.len);
    return out[0..n];
}

/// The tertiary weight of the uppercase of an ASCII letter.
fn upperTertiary(r: *const Root, c: u21) u8 {
    const upper = if (isLower(c)) c - 32 else c;
    assert(upper <= 0x7F or !isLower(c));
    return r.first(upper).t;
}

/// Whether `want` (NFD) starts at cps[i], its first code point in either case; the case of
/// the match (0 lower, 1 mixed, 2 upper). Combining marks after it add their own elements, as
/// ICU's contractions leave them.
fn tailMatch(cps: []const u21, used: []const bool, i: u32, want: []const u21, upper: u21) ?u8 {
    if (want.len == 0 or i + want.len > cps.len) return null;
    for (used[i..][0..want.len]) |u| if (u) return null;
    var case: u8 = 0;
    if (cps[i] == want[0]) {
        case = 0;
    } else if (upper != 0 and cps[i] == upper) {
        case = 2;
    } else return null;
    var rest_lower = false;
    for (want[1..], cps[i + 1 ..][0 .. want.len - 1]) |w, c| {
        if (w == c and isLower(w)) rest_lower = true;
        if (w != c and !(isLower(w) and c == w - 32)) return null;
    }
    // Ch is mixed case, and CH, or an uppercase letter with combining marks, upper.
    if (case == 2 and rest_lower) case = 1;
    assert(case <= 2);
    assert(i + want.len <= cps.len);
    return case;
}

/// The elements of a tailored letter or expansion at cps[i], and how many code points it
/// takes.
fn tailored(o: *const Options, cps: []const u21, used: []const bool, i: u32, q: *Queue) ?u32 {
    const r = o.root;
    // Turkish: dotted İ (I and U+0307 in NFD) is the uppercase of i.
    if (o.flags & Flag.dotted != 0 and cps[i] == 'I' and i + 1 < cps.len and cps[i + 1] == 0x307 and !used[i + 1]) {
        const b = r.first('i');
        q.push(.{ .p = b.p, .s = b.s, .t = upperTertiary(r, 'i'), .case = 2 });
        return 2;
    }
    const tail = o.tail orelse return null;
    var row: u32 = 0;
    while (row < tail.rows) : (row += 1) {
        var buf: [8]u21 = undefined;
        const want = decodeAll(tail.text(row, 0), &buf);
        const exp = tail.text(row, 5);
        const case = tailMatch(cps, used, i, want, tail.cell(row, 1)) orelse continue;
        if (exp.len > 0) {
            expand(r, exp, case, q);
            return @intCast(want.len);
        }
        const after: u21 = tail.cell(row, 2);
        const anchor: u21 = tail.cell(row, 6);
        var b = r.first(after);
        // [before 1] anchor: the primary just before the anchor's.
        if (anchor != 0) b.p = ((r.first(anchor).p >> 32) - 1) << 32;
        const t: u8 = @intCast(tail.cell(row, 7) + switch (case) {
            2 => upperTertiary(r, after) + @intFromBool(want.len > 1),
            1 => upperTertiary(r, after),
            else => b.t,
        });
        q.push(.{ .p = b.p | tail.cell(row, 3), .s = b.s + (tail.cell(row, 4) << 3), .t = t, .case = case });
        return @intCast(want.len);
    }
    assert(row == tail.rows);
    return null;
}

/// An expansion, such as de-u-co-phonebk's ä as ae: the letters' elements, with a secondary
/// just after the expansion's and before æ's (&AE<<ä).
fn expand(r: *const Root, exp: []const u8, case: u8, q: *Queue) void {
    const start = q.len;
    var at: u32 = 0;
    var k: u32 = 0;
    while (at < exp.len) : (k += 1) {
        const ch = collate.decodeNext(exp, &at);
        r.single(if (case == 2 and k == 0 and isLower(ch)) ch - 32 else ch, q);
    }
    if (start < q.len) q.items[start].s += 4;
    assert(at == exp.len);
}

/// hu's doubled digraphs (ccs, ggy, ssz, ddzs) sort as the digraph twice.
fn huDouble(o: *const Options, cps: []const u21, used: []const bool, i: u32, q: *Queue) ?u32 {
    const tail = o.tail orelse return null;
    if (i + 1 >= cps.len or used[i + 1]) return null;
    if (asciiLower(cps[i]) != asciiLower(cps[i + 1])) return null;
    var row: u32 = 0;
    while (row < tail.rows) : (row += 1) {
        const seq = tail.text(row, 0);
        if (seq.len < 2 or seq.len > 3 or !std.ascii.isAlphabetic(seq[1])) continue;
        const n: u32 = @intCast(seq.len);
        if (i + 1 + n > cps.len) continue;
        var same = true;
        for (cps[i + 1 ..][0..n], used[i + 1 ..][0..n], seq) |c, u, s| {
            if (u or asciiLower(c) != s) same = false;
        }
        if (!same) continue;
        var one: [3]u21 = undefined;
        one[0] = cps[i];
        @memcpy(one[1..n], cps[i + 2 ..][0 .. n - 1]);
        const free = [_]bool{ false, false, false };
        _ = tailored(o, one[0..n], free[0..n], 0, q) orelse return null;
        _ = tailored(o, cps[i + 1 ..][0..n], free[0..n], 0, q) orelse return null;
        return n + 1;
    }
    assert(row == tail.rows);
    return null;
}

/// The secondary weight past every root one, where zh's ü and toned ê go.
const late: u16 = 0x1000;

/// zh's pinyin tones: a vowel (or m, n) with a macron, acute, caron or grave sorts just
/// before the plain letter in that order. ü, with or without a tone, and ê with one sort
/// after every other accent on their letter, in the same tone order, ü last.
fn tone(o: *const Options, cps: []const u21, used: []const bool, i: u32, q: *Queue) ?u32 {
    const next = struct {
        fn at(c: []const u21, u: []const bool, k: u32) ?u21 {
            return if (k < c.len and !u[k]) c[k] else null;
        }
    }.at;
    const toneOf = struct {
        fn of(mark: ?u21) ?u16 {
            const m = mark orelse return null;
            for ([_]u21{ 0x304, 0x301, 0x30C, 0x300 }, 0..) |t, k| if (t == m) return @intCast(k);
            return null;
        }
    }.of;
    const lower = asciiLower(cps[i]);
    const n1 = next(cps, used, i + 1);
    const late_letter = (lower == 'u' and n1 == 0x308) or (lower == 'e' and n1 == 0x302);
    const base: u32 = if (late_letter) 2 else switch (lower) {
        'a', 'e', 'i', 'o', 'u', 'm', 'n' => 1,
        else => return null,
    };
    const at = toneOf(next(cps, used, i + base));
    if (at == null and !(late_letter and lower == 'u')) return null;
    const len = base + @intFromBool(at != null);
    const start = q.len;
    o.root.single(cps[i], q);
    if (q.len == start) return null;
    const e = &q.items[q.len - 1];
    if (late_letter) e.s = late + (at orelse 4) else e.s -= 4 - at.?;
    assert(len <= 3);
    return len;
}

/// The main key of a Han code point in a locale's Han order (u16 cells: dense flag, count,
/// the dense ranks of U+4E00..U+9FFF, then code point low, high and rank by code point).
fn hanKey(r: *const Root, t: Table, cp: u21) ?u64 {
    const at = r.hanPosition(cp) orelse return null;
    const count: u64 = t.cell(1, 0);
    var rest: u32 = 2;
    if (t.cell(0, 0) == 1) {
        if (cp >= 0x4E00 and cp <= 0x9FFF) {
            const rank = t.cell(2 + (cp - 0x4E00), 0);
            return 0x1_0000 + if (rank == 0xFFFF) count + at else rank;
        }
        rest += 0x5200;
    }
    const n = (t.rows - rest) / 3;
    var lo: u32 = 0;
    var hi: u32 = n;
    while (lo < hi) {
        const mid = lo + (hi - lo) / 2;
        const c = @as(u32, t.cell(rest + mid * 3, 0)) | @as(u32, t.cell(rest + mid * 3 + 1, 0)) << 16;
        if (c < cp) lo = mid + 1 else hi = mid;
    }
    assert(lo <= n);
    if (lo < n) {
        const c = @as(u32, t.cell(rest + lo * 3, 0)) | @as(u32, t.cell(rest + lo * 3 + 1, 0)) << 16;
        if (c == cp) return 0x1_0000 + @as(u64, t.cell(rest + lo * 3 + 2, 0));
    }
    return 0x1_0000 + count + at;
}

/// A ko Han's elements: its reading's, then a secondary for its place among that reading's
/// Han.
fn koHan(o: *const Options, cp: u21, q: *Queue) bool {
    const han = o.han orelse return false;
    const syllables = o.syllables orelse return false;
    const key = hanKey(o.root, han, cp) orelse return false;
    const rank = key - 0x1_0000;
    if (rank >= han.cell(1, 0) or rank >= syllables.rows) return false;
    const row: u32 = @intCast(rank);
    const syl: u21 = syllables.cell(row, 0);
    o.root.single(0x1100 + syl / 588, q);
    o.root.single(0x1161 + syl % 588 / 28, q);
    if (syl % 28 != 0) o.root.single(0x11A7 + syl % 28, q);
    q.push(.{ .p = 0, .s = o.root.common_s + 1 + syllables.cell(row, 1), .t = o.root.common_t, .case = 0 });
    assert(q.len > 0);
    return true;
}

/// Moves the primaries of a reordered group's elements next to Latin: under the main key just
/// before the anchor, by group and then original key. The group of an element is its
/// primary's, as ICU reorders, so a symbol in a script's block stays a symbol.
fn reorder(o: *const Options, items: []Ce) void {
    for (items) |*e| {
        if (e.p == 0) continue;
        const main = e.p >> 32;
        for (o.groups[0..o.group_len], 0..) |g, k| {
            if (main < g[0] or main > g[1]) continue;
            // Every main key (Han and implicit ones too) fits in 24 bits.
            e.p = ((o.anchor - 1) << 32) | ((@as(u64, k) + 1) << 24) | (main & 0xFF_FFFF);
            break;
        }
    }
    assert(o.group_len <= o.groups.len);
}

/// ja's kana: katakana and half-width forms take the hiragana tertiary weight of their size.
/// Normal-size kana carry the upper case bits, and circled forms keep their own weight.
fn foldKana(o: *const Options, items: []Ce) void {
    const kana = o.root.group("Hira") orelse return;
    for (items) |*e| {
        const main = e.p >> 32;
        if (e.p == 0 or main < kana[0] or main > kana[1]) continue;
        if (e.case == 2) {
            e.t = o.normal;
            continue;
        }
        if (std.mem.indexOfScalar(u8, &o.small, e.t) != null) e.t = o.small[0];
    }
    assert(kana[0] <= kana[1]);
}

/// Whether cp is a Thai, Lao or Tai Viet vowel written before its consonant. The root order
/// contracts it with the consonant, and the search collation sorts it alone, as ICU 78 does.
fn prevowel(cp: u21) bool {
    if (cp >= 0xE40 and cp <= 0xE44) return true;
    if (cp >= 0xEC0 and cp <= 0xEC4) return true;
    return cp == 0xAAB5 or cp == 0xAAB6 or cp == 0xAAB9 or cp == 0xAABB or cp == 0xAABC;
}

/// A contraction's pool entry and the positions it takes.
const Match = struct { e: u32, taken: [8]u32, n: u32 };

/// The longest contraction starting at `i`, matching discontiguously past combining marks.
fn contraction(r: *const Root, t: *Text, i: u32) ?Match {
    const c = t.cps[i];
    var lo: u32 = 0;
    var hi: u32 = r.contr.rows;
    const firstOf = struct {
        fn f(root: *const Root, e: u32) u32 {
            return seqAt(root, contrWord(root, e, 0) >> 3);
        }
    }.f;
    while (lo < hi) {
        const mid = lo + (hi - lo) / 2;
        if (firstOf(r, mid) < c) lo = mid + 1 else hi = mid;
    }
    while (lo < r.contr.rows and firstOf(r, lo) == c) : (lo += 1) {
        if (matchAt(r, t, i, lo)) |m| return m;
    }
    assert(lo <= r.contr.rows);
    return null;
}

fn contrWord(r: *const Root, e: u32, col: u16) u32 {
    return @as(u32, r.contr.cell(e, col)) | @as(u32, r.contr.cell(e, col + 1)) << 16;
}

fn seqAt(r: *const Root, k: u32) u32 {
    return @as(u32, r.seq.cell(k, 0)) | @as(u32, r.seq.cell(k, 1)) << 16;
}

fn matchAt(r: *const Root, t: *Text, i: u32, e: u32) ?Match {
    const head = contrWord(r, e, 0);
    const at = head >> 3;
    const len = head & 7;
    var m: Match = .{ .e = contrWord(r, e, 2), .taken = undefined, .n = 0 };
    var j = i + 1;
    // The highest combining class skipped over (a discontiguous match).
    var skipped: ?u8 = null;
    var k: u32 = 1;
    while (k < len) : (k += 1) {
        const want = seqAt(r, at + k);
        while (true) {
            const cp = t.get(j) orelse return null;
            if (t.used[j]) {
                j += 1;
                continue;
            }
            const cc = t.cls[j];
            const after_skip = if (skipped) |s| cc != 0 and s < cc else true;
            if (cp == want and after_skip) {
                m.taken[m.n] = j;
                m.n += 1;
                j += 1;
                break;
            }
            if (cc == 0) return null;
            skipped = @max(skipped orelse cc, cc);
            j += 1;
        }
    }
    assert(m.n + 1 == len);
    return m;
}

/// The collation elements of one string, one at a time.
const Elements = struct {
    o: *const Options,
    text: Text,
    q: Queue = .{},
    qat: u32 = 0,
    digits: [254]u8 = undefined,
    dlen: u32 = 0,
    dat: u32 = 0,
    after_variable: bool = false,

    fn reset(g: *Elements) void {
        g.text.reset();
        g.q.len = 0;
        g.qat = 0;
        g.dlen = 0;
        g.dat = 0;
        g.after_variable = false;
    }

    fn next(g: *Elements) ?Ce {
        const o = g.o;
        while (g.raw()) |got| {
            var e = got;
            // vi: the tone marks follow the grave in Vietnamese order (hook, tilde, acute, dot below).
            if (o.flags & Flag.vi != 0 and e.p == 0) {
                for (o.marks, 0..) |m, k| if (m == e.s) {
                    e.s = o.marks[0] + @as(u16, @intCast(k));
                    break;
                };
            }
            if (!o.shifted) return e;
            // Variable elements (spaces and punctuation) drop, with the ignorables after them.
            const main = e.p >> 32;
            if (main != 0 and main <= o.root.var_top) {
                g.after_variable = true;
                continue;
            }
            if (main != 0) g.after_variable = false;
            if (!g.after_variable) return e;
        }
        return null;
    }

    fn raw(g: *Elements) ?Ce {
        const zero = g.o.root.mainKey(g.o.root.digit_zero) << 32;
        while (true) {
            if (g.qat < g.q.len) {
                g.qat += 1;
                return g.q.items[g.qat - 1];
            }
            if (g.dat < g.dlen) {
                g.dat += 1;
                return .{ .p = zero | (@as(u64, g.digits[g.dat - 1]) + 1), .s = g.o.root.common_s, .t = g.o.root.common_t, .case = 0 };
            }
            g.q.len = 0;
            g.qat = 0;
            g.dlen = 0;
            g.dat = 0;
            if (!g.produce()) return null;
        }
    }

    /// Collates the next position into the queue, or returns false at the end.
    fn produce(g: *Elements) bool {
        const t = &g.text;
        const o = g.o;
        const r = o.root;
        while (true) {
            _ = t.get(t.pos) orelse return false;
            if (!t.used[t.pos]) break;
            t.advance();
        }
        const i = t.pos;
        const c = t.cps[i];
        if (o.numeric and r.digit(c) != null) return g.digitRun();
        t.ensure(i + 8);
        const cps = t.cps[0..t.len];
        const used = t.used[0..t.len];
        const taken = blk: {
            if (o.flags & Flag.tones != 0) if (tone(o, cps, used, i, &g.q)) |n| break :blk n;
            if (o.flags & Flag.hu != 0) if (huDouble(o, cps, used, i, &g.q)) |n| break :blk n;
            break :blk tailored(o, cps, used, i, &g.q);
        };
        if (taken) |n| {
            for (0..n) |_| t.advance();
            return true;
        }
        g.untailored(i, c);
        assert(t.pos == i);
        t.advance();
        return true;
    }

    fn untailored(g: *Elements, i: u32, c: u21) void {
        const t = &g.text;
        const o = g.o;
        const r = o.root;
        const ko = o.flags & Flag.ko != 0;
        if (i > 0 and r.prefixOf(t.cps[i - 1], c) != null) {
            g.q.push(r.unpack(r.prefixOf(t.cps[i - 1], c).?));
        } else if (!(o.search and prevowel(c)) and contraction(r, t, i) != null) {
            const m = contraction(r, t, i).?;
            for (m.taken[0..m.n]) |j| t.used[j] = true;
            r.pushWords(m.e, &g.q);
        } else if (ko and koHan(o, c, &g.q)) {} else if (!ko and o.han != null and hanKey(r, o.han.?, c) != null) {
            g.q.push(.{ .p = hanKey(r, o.han.?, c).? << 32, .s = r.common_s, .t = r.common_t, .case = 0 });
        } else r.single(c, &g.q);
        const items = g.q.items[0..g.q.len];
        if (o.flags & Flag.kana != 0) foldKana(o, items);
        // A ko Han with a Hangul reading reorders with Hangul, since its elements are jamo.
        if (o.group_len > 0) reorder(o, items);
    }

    /// A run of decimal digits as one number: its count of significant digits, then each.
    fn digitRun(g: *Elements) bool {
        const t = &g.text;
        const r = g.o.root;
        while (t.get(t.pos)) |cp| {
            if (t.used[t.pos]) break;
            const d = r.digit(cp) orelse break;
            if (g.dlen > 0 or d != 0) {
                if (g.dlen == g.digits.len) break;
                g.digits[g.dlen] = d;
                g.dlen += 1;
            }
            t.advance();
        }
        if (g.dlen == 0) {
            g.digits[0] = 0;
            g.dlen = 1;
        }
        g.q.push(.{ .p = (r.mainKey(r.digit_zero) << 32) | g.dlen, .s = r.common_s, .t = r.common_t, .case = 0 });
        assert(g.dlen <= g.digits.len);
        return true;
    }
};

const Level = enum { primary, secondary, case_level, tertiary };

fn caseKey(o: *const Options, e: Ce) u64 {
    return if (o.case_first == 2) 2 - @as(u64, @min(e.case, 2)) else e.case;
}

/// An element's key at `level`, or null when the level ignores it.
fn keyOf(o: *const Options, e: Ce, level: Level) ?u64 {
    return switch (level) {
        .primary => if (e.p != 0) e.p else null,
        .secondary => if (e.s != 0) e.s else null,
        .case_level => if (e.p != 0) caseKey(o, e) else null,
        .tertiary => if (e.t == 0) null else if (o.case_first == 0) e.t else caseKey(o, e) << 8 | e.t,
    };
}

fn nextKey(g: *Elements, level: Level) ?u64 {
    while (g.next()) |e| if (keyOf(g.o, e, level)) |k| return k;
    return null;
}

fn levelOrder(x: *Elements, y: *Elements, level: Level) std.math.Order {
    x.reset();
    y.reset();
    while (true) {
        const a = nextKey(x, level);
        const b = nextKey(y, level);
        if (a == null and b == null) return .eq;
        if (a == null) return .lt;
        if (b == null) return .gt;
        if (a.? != b.?) return std.math.order(a.?, b.?);
    }
}

fn order(o: *const Options, a: []const u8, b: []const u8) std.math.Order {
    var x: Elements = .{ .o = o, .text = .{ .root = o.root, .src = a } };
    var y: Elements = .{ .o = o, .text = .{ .root = o.root, .src = b } };
    var r = levelOrder(&x, &y, .primary);
    if (r == .eq and (o.level == 2 or o.level == 4)) r = levelOrder(&x, &y, .secondary);
    if (r == .eq and o.level == 3) r = levelOrder(&x, &y, .case_level);
    if (r == .eq and o.level == 4) r = levelOrder(&x, &y, .tertiary);
    return r;
}

/// Writes -1, 0 or 1: how `a` sorts against `b` under the resolved options `spec`.
pub fn compare(source: data.Source, spec: Spec, a: []const u8, b: []const u8, w: *Writer) Fault!void {
    const r: std.math.Order = if (eql(a, b)) .eq else blk: {
        const root = Root.open();
        var o: Options = undefined;
        o.init(&root, source, spec);
        break :blk order(&o, a, b);
    };
    w.writeAll(switch (r) {
        .lt => "-1",
        .eq => "0",
        .gt => "1",
    }) catch return error.NoSpace;
}

/// Whether a zh locale is Traditional Chinese.
fn isHant(locale: []const u8) bool {
    var it = std.mem.splitScalar(u8, spec_mod.baseLocale(locale), '-');
    _ = it.first();
    var hans = false;
    var hant = false;
    var region = false;
    while (it.next()) |s| {
        if (eql(s, "Hant")) hant = true;
        if (eql(s, "Hans")) hans = true;
        if (eql(s, "TW") or eql(s, "HK") or eql(s, "MO")) region = true;
    }
    return hant or (!hans and region);
}

/// The locale ICU has collation data for: zh keeps a region only with its own script, and
/// other languages keep only the regions with their own data, as `nl-BE` resolves to `nl`.
fn dataLocale(locale: []const u8, w: *Writer) Writer.Error!void {
    var it = std.mem.splitScalar(u8, locale, '-');
    const lang = it.first();
    const second = it.next() orelse "";
    if (!eql(lang, "zh")) {
        const regions = [_][]const u8{ "en-US", "de-AT", "fr-CA", "nb-NO", "he-IL", "ar-SA", "id-ID" };
        var buf: [16]u8 = undefined;
        const tag = std.fmt.bufPrint(&buf, "{s}-{s}", .{ lang, second }) catch "";
        for (regions) |r| if (eql(r, tag)) return w.writeAll(tag);
        return w.writeAll(lang);
    }
    if (second.len != 4) return w.writeAll(locale);
    const region = it.next() orelse "";
    const hans_region = eql(second, "Hans") and (eql(region, "CN") or eql(region, "SG"));
    const hant_region = eql(second, "Hant") and (eql(region, "HK") or eql(region, "TW") or eql(region, "MO"));
    if (hans_region or hant_region) return w.print("zh-{s}-{s}", .{ second, region });
    if (eql(second, "Hans") or eql(second, "Hant")) return w.print("zh-{s}", .{second});
    return w.writeAll("zh");
}

/// The requested tag whose language matches the resolved locale's, which keywords come from.
fn keywordTag(tags: []const u8, lang: []const u8) []const u8 {
    var it = std.mem.splitScalar(u8, tags, '\n');
    while (it.next()) |t| if (eql(spec_mod.language(t), lang)) return t;
    return "";
}

/// Resolves a new Collator's options: `loc` is the negotiated locale, `tags` the requested
/// ones. The locale keeps each keyword whose value applies and that no option overrides.
pub fn resolve(c: *Ctx, source: data.Source, loc: []const u8, tags: []const u8, raw: Spec, out: *Out) Fault!void {
    const usage = try raw.choose(c, "usage", &.{ "sort", "search" }, "sort", ctor);
    _ = try raw.choose(c, "localeMatcher", &.{ "lookup", "best fit" }, "best fit", ctor);
    if (raw.get("collation")) |co| {
        var ok = co.len >= 3 and co.len <= 8;
        for (co) |ch| if (!std.ascii.isAlphanumeric(ch)) {
            ok = false;
        };
        if (!ok) return c.range("Invalid collation : {s}", .{co});
    }
    const case_option = if (raw.has("caseFirst")) try raw.choose(c, "caseFirst", &.{ "upper", "lower", "false" }, "false", ctor) else null;
    const sensitivity = try raw.choose(c, "sensitivity", &.{ "base", "accent", "case", "variant" }, "variant", ctor);
    var base_buf: [64]u8 = undefined;
    var bw: Writer = .fixed(&base_buf);
    dataLocale(loc, &bw) catch return error.NoSpace;
    const base = bw.buffered();
    const lang = spec_mod.language(base);
    const fs = Files.open(source, base);
    const search = eql(usage, "search");
    const tag = keywordTag(tags, lang);
    var keys: Keys = .{};
    const numeric = keys.numeric(raw, tag);
    const sort_flags = fs.flags(if (search) "search" else "standard");
    const case_first = keys.caseFirst(case_option, tag, sort_flags);
    const co = collationOf(&fs, raw, tag, lang, base, search);
    var locale_buf: [128]u8 = undefined;
    var lw: Writer = .fixed(&locale_buf);
    keys.writeLocale(&lw, base, co.tag) catch return error.NoSpace;
    try out.put("locale", lw.buffered());
    try out.put("usage", usage);
    try out.put("sensitivity", sensitivity);
    const ignore = if (raw.get("ignorePunctuation")) |v| eql(v, "true") else sort_flags & Flag.ignore != 0;
    try out.put("ignorePunctuation", if (ignore) "!t" else "!f");
    try out.put("collation", co.name);
    try out.put("numeric", if (numeric) "!t" else "!f");
    try out.put("caseFirst", case_first);
}

/// The collation a Collator reports, and the co keyword its locale keeps.
const Collation = struct { name: []const u8, tag: ?[]const u8 };

/// co from the option, else the keyword. zh reports its own default, pinyin, or stroke for
/// Traditional Chinese.
fn collationOf(fs: *const Files, raw: Spec, tag: []const u8, lang: []const u8, base: []const u8, search: bool) Collation {
    const zh = eql(lang, "zh");
    const keyword: ?[]const u8 = if (spec_mod.keyword(tag, "co")) |co| (if (fs.offers(co)) co else null) else null;
    // The search collation reports default, and the locale keeps a co keyword it offers.
    if (search) return .{ .name = "default", .tag = keyword };
    // An offered option replaces the keyword and drops it from the locale (ResolveLocale). With
    // no offered keyword, the locale names the option, as V8 reports ICU's locale. An option the
    // locale does not offer leaves the keyword.
    if (raw.get("collation")) |co| if (fs.offers(co)) {
        const replaced = keyword != null and !eql(keyword.?, co);
        return .{ .name = co, .tag = if (replaced) null else co };
    };
    if (keyword) |co| return .{ .name = co, .tag = co };
    if (zh) return .{ .name = if (isHant(base)) "stroke" else "pinyin", .tag = null };
    assert(!search);
    return .{ .name = "default", .tag = null };
}

/// The kf and kn keywords a resolved locale keeps.
const Keys = struct {
    kf: ?[]const u8 = null,
    kn: ?bool = null,

    fn numeric(k: *Keys, raw: Spec, tag: []const u8) bool {
        const kw = spec_mod.keyword(tag, "kn");
        const kn: ?bool = if (kw) |v| (if (v.len == 0 or eql(v, "true")) true else if (eql(v, "false")) false else null) else null;
        const option: ?bool = if (raw.get("numeric")) |v| eql(v, "true") else null;
        if (option) |o| {
            if (kn != null and kn.? == o) k.kn = o;
            return o;
        }
        k.kn = kn;
        return kn orelse false;
    }

    fn caseFirst(k: *Keys, option: ?[]const u8, tag: []const u8, flags: u16) []const u8 {
        const kw = spec_mod.keyword(tag, "kf");
        const kf: ?[]const u8 = if (kw) |v| (if (eql(v, "upper") or eql(v, "lower") or eql(v, "false")) v else null) else null;
        if (option) |o| {
            if (kf != null and eql(kf.?, o)) k.kf = o;
            return o;
        }
        if (kf) |v| {
            k.kf = v;
            return v;
        }
        // Danish sorts uppercase first by default (CLDR's [caseFirst upper]).
        return if (flags & Flag.upper != 0) "upper" else "false";
    }

    /// The locale with its kept keywords in canonical order: co, kf, kn.
    fn writeLocale(k: *const Keys, w: *Writer, base: []const u8, co: ?[]const u8) Writer.Error!void {
        try w.writeAll(base);
        if (co == null and k.kf == null and k.kn == null) return;
        try w.writeAll("-u");
        if (co) |v| try w.print("-co-{s}", .{v});
        if (k.kf) |v| try w.print("-kf-{s}", .{v});
        if (k.kn) |v| try w.writeAll(if (v) "-kn" else "-kn-false");
    }
};
