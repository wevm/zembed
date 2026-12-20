//! FormatNumericToParts (ECMA-402 16.5.4) on a resolved NumberFormat: rounding, notation,
//! the locale's pattern for the style and sign, and the parts ICU gives each piece.
//!
//! Ported from djs's `format_full` and `format_full_latn` in `number.rs` (nanocode 3696f9d0,
//! MIT or Apache-2.0, Copyright Earendil Inc), over the per-locale files instead of statics.

const std = @import("std");
const assert = std.debug.assert;
const data = @import("data.zig");
const decimal = @import("decimal.zig");
const number = @import("number.zig");
const numdata = @import("numdata.zig");
const parts_mod = @import("parts.zig");
const plural = @import("plural.zig");
const spec_mod = @import("spec.zig");

const Spec = spec_mod.Spec;
const Parts = parts_mod.Parts;
const Dec = decimal.Dec;
const Num = decimal.Num;
const Rounded = decimal.Rounded;
const Sym = numdata.Sym;
const Category = plural.Category;

const mark_number = "\u{e000}";
const mark_indian = "\u{e001}";
const mark_currency = 0xe002;
const mark_minus = 0xe003;
const mark_percent = 0xe004;

fn eql(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, a, b);
}

fn bidi(c: u21) bool {
    return c == 0x200e or c == 0x200f or c == 0x61c;
}

/// A resolved NumberFormat with its locale data open.
pub const Fmt = struct {
    s: Spec,
    chain: numdata.Chain,
    sym: numdata.Row,
    locale: []const u8,
    lang: []const u8,
    style: []const u8,
    notation: []const u8,
    nu: []const u8,
    grouping: []const u8,
    sd: []const u8,
    mode: decimal.Mode,
    strip: bool,
    digits: decimal.Digits,
    min2: bool,
    file_buf: [32]u8 = undefined,

    pub fn init(f: *Fmt, source: data.Source, s: Spec) void {
        f.s = s;
        f.locale = spec_mod.baseLocale(s.str("locale", "en-US"));
        f.lang = spec_mod.language(f.locale);
        f.chain = numdata.Chain.open(source, numdata.fileFor(source, f.locale, &f.file_buf));
        f.nu = s.str("numberingSystem", "latn");
        f.sym = numdata.symbols(&f.chain, f.nu);
        f.style = s.str("style", "decimal");
        f.notation = s.str("notation", "standard");
        const grouping = s.str("useGrouping", "auto");
        // ICU groups compact numbers as min2 under auto.
        f.grouping = if (eql(f.notation, "compact") and eql(grouping, "auto")) "min2" else grouping;
        f.sd = s.str("signDisplay", "auto");
        f.mode = decimal.modeOf(s.str("roundingMode", "halfExpand"));
        f.strip = eql(s.str("trailingZeroDisplay", "auto"), "stripIfInteger") or s.has("@strip");
        f.digits = number.digitsOf(s);
        f.min2 = f.chain.info(.min2).len > 0;
        assert(f.chain.len >= 1);
        assert(f.locale.len > 0);
    }

    fn symbol(f: *const Fmt, col: Sym) []const u8 {
        return f.sym.text(@backingInt(col));
    }

    fn opt(f: *const Fmt, name: []const u8) []const u8 {
        return f.s.str(name, "");
    }
};

/// The number a pattern wraps: digits, NaN or infinity, with an exponent or compact affix.
const Body = struct {
    kind: enum { digits, nan, inf } = .digits,
    r: Rounded = .{},
    exponent: ?i32 = null,
    compact: ?[]const u8 = null,
    /// The power of ten a compact number was divided by.
    scale: i32 = 0,
};

/// PluralRules' category of `x` in the resolved notation: a compact or scientific number
/// has ICU's exponent operand, and its other operands are the whole shown value's.
pub fn category(f: *const Fmt, x: *const Num, ordinal: bool) Category {
    const d = switch (x.*) {
        .dec => |*d| d,
        else => return .other,
    };
    var body: Body = .{};
    var zero = false;
    _ = numberBody(f, d, &body, &zero);
    const e = body.exponent orelse body.scale;
    var scaled = body.r;
    if (!scaled.dec.isZero()) scaled.dec.exp += e;
    scaled.min_frac = @max(scaled.min_frac - e, 0);
    assert(scaled.min_frac >= 0);
    assert(scaled.min_int >= 1);
    return plural.select(f.lang, ordinal, plural.operands(&scaled, e));
}

/// The parts of `x` and its plural category. `approx` puts the approximately sign at the
/// sign's place, and `plural_of_range` overrides the category a unit or name takes.
pub fn format(f: *const Fmt, x: *const Num, approx: bool, plural_of_range: ?Category, out: *Parts) Category {
    var body: Body = .{};
    var neg = false;
    var zero = false;
    var cat: Category = .other;
    switch (x.*) {
        .nan => body.kind = .nan,
        .inf => |n| {
            neg = n;
            body.kind = .inf;
        },
        .dec => |*d| {
            neg = d.neg;
            cat = numberBody(f, d, &body, &zero);
        },
    }
    const sign: ?bool = if (body.kind == .nan)
        (if (eql(f.sd, "always")) false else null)
    else
        signOf(f.sd, neg, zero);
    const ap: ?[]const u8 = if (approx) f.chain.info(.approx) else null;
    layout(f, &body, sign, ap, plural_of_range orelse cat, out);
    moveCompactSign(out);
    assert(out.n <= parts_mod.max_items);
    assert(@backingInt(cat) <= 5);
    return cat;
}

fn signOf(sd: []const u8, neg: bool, zero: bool) ?bool {
    if (eql(sd, "never")) return null;
    if (eql(sd, "always")) return neg;
    if (eql(sd, "exceptZero")) return if (zero) null else neg;
    if (eql(sd, "negative")) return if (neg and !zero) true else null;
    return if (neg) true else null;
}

fn numberBody(f: *const Fmt, d_in: *const Dec, body: *Body, zero: *bool) Category {
    var d = d_in.*;
    if (eql(f.style, "percent") and !d.isZero()) d.exp += 2;
    if (eql(f.notation, "scientific") or eql(f.notation, "engineering")) return scientific(f, &d, body, zero);
    if (eql(f.notation, "compact")) return compact(f, &d, body, zero);
    decimal.round(&body.r, &d, f.digits, f.mode, f.strip);
    zero.* = body.r.dec.isZero();
    return plural.select(f.lang, false, plural.operands(&body.r, 0));
}

fn scientific(f: *const Fmt, d: *Dec, body: *Body, zero: *bool) Category {
    const engineering = eql(f.notation, "engineering");
    var e: i32 = if (d.isZero()) 0 else d.exp - 1;
    if (engineering) e -= @mod(e, 3);
    var m = d.*;
    m.exp -= e;
    decimal.round(&body.r, &m, f.digits, f.mode, f.strip);
    const limit: i32 = if (engineering) 2 else 0;
    if (!body.r.dec.isZero() and body.r.dec.exp - 1 > limit) {
        const step: i32 = if (engineering) 3 else 1;
        e += step;
        m.exp -= step;
        decimal.round(&body.r, &m, f.digits, f.mode, f.strip);
    }
    zero.* = body.r.dec.isZero();
    body.exponent = e;
    // The category of r × 10^e, with ICU's exponent operand.
    var scaled = body.r;
    if (!scaled.dec.isZero()) scaled.dec.exp += e;
    scaled.min_frac = @max(scaled.min_frac - e, 0);
    assert(scaled.min_int >= 1);
    return plural.select(f.lang, false, plural.operands(&scaled, e));
}

fn compact(f: *const Fmt, d: *const Dec, body: *Body, zero: *bool) Category {
    // ICU has no long compact form for a currency's symbol or code.
    const long: u16 = @intFromBool(eql(f.opt("compactDisplay"), "long") and
        (!eql(f.style, "currency") or eql(f.opt("currencyDisplay"), "name")));
    const table = f.chain.whole(.compact);
    var mag: i32 = if (d.isZero()) 0 else d.exp - 1;
    var row: ?u32 = null;
    var scale: i32 = 0;
    var rounds: u32 = 0;
    while (rounds < 24) : (rounds += 1) {
        row = null;
        var m = d.*;
        if (mag >= 3) if (table) |t| if (compactRow(t, long, @min(mag, 20))) |r| {
            m.exp -= t.cell(r, 2);
            row = r;
        };
        decimal.round(&body.r, &m, f.digits, f.mode, f.strip);
        scale = d.exp - m.exp;
        const new_mag: i32 = if (body.r.dec.isZero()) 0 else body.r.dec.exp - 1 + scale;
        if (new_mag > mag and mag < 20) {
            mag = new_mag;
            continue;
        }
        break;
    }
    zero.* = body.r.dec.isZero();
    body.scale = scale;
    // ICU picks the compact pattern by the shown number's category, and a unit's or
    // currency's name by the whole value's, rounded as the unscaled value would be.
    const shown = plural.select(f.lang, false, plural.operands(&body.r, 0));
    var cat = shown;
    if (scale > 0) {
        var whole: Rounded = .{};
        decimal.round(&whole, d, f.digits, f.mode, f.strip);
        cat = plural.select(f.lang, false, plural.operands(&whole, 0));
    }
    if (row) |r| {
        const t = table.?;
        const one = body.r.dec.len == 1 and body.r.dec.d[0] == 1 and body.r.dec.exp == 1 and !d.neg;
        const exact = t.text(r, 9);
        const own = t.text(r, 3 + @as(u16, @backingInt(shown)));
        body.compact = if (one and exact.len > 0) exact else if (own.len > 0) own else t.text(r, 8);
    }
    assert(rounds < 24);
    return cat;
}

fn compactRow(t: data.Table, long: u16, mag: i32) ?u32 {
    var r: u32 = 0;
    while (r < t.rows) : (r += 1) if (t.cell(r, 0) == long and t.cell(r, 1) == mag) return r;
    return null;
}

/// The digits of `r` with the locale's separators and grouping, in numbering system nu.
fn digitParts(f: *const Fmt, r: *const Rounded, indian: bool, currency: bool, out: *Parts) void {
    const dec_sym = f.symbol(if (currency) .cur_decimal else .decimal);
    const grp_sym = f.symbol(if (currency) .cur_group else .group);
    const d = &r.dec;
    var int_buf: [400]u8 = undefined;
    var n: u32 = 0;
    const int_len: u32 = @intCast(@max(d.exp, 0));
    const pad: u32 = if (int_len < r.min_int) @intCast(r.min_int - @as(i32, @intCast(int_len))) else 0;
    if (int_len + pad > int_buf.len) return out.push(.integer, "0");
    while (n < pad) : (n += 1) int_buf[n] = '0';
    var k: u32 = 0;
    while (k < int_len) : (k += 1) {
        int_buf[n] = '0' + d.digit(k);
        n += 1;
    }
    groupParts(f, int_buf[0..n], indian, grp_sym, out);
    const own: i64 = @as(i64, d.len) - d.exp;
    const nfrac: u32 = @intCast(@max(@max(own, r.min_frac), 0));
    if (nfrac == 0) return;
    var frac_buf: [1400]u8 = undefined;
    const count = @min(nfrac, frac_buf.len);
    var j: u32 = 0;
    while (j < count) : (j += 1) frac_buf[j] = '0' + d.digit(@as(i64, d.exp) + j);
    out.push(.decimal, dec_sym);
    pushDigits(f, .fraction, frac_buf[0..count], out);
    assert(j == count);
}

fn pushDigits(f: *const Fmt, ty: parts_mod.Type, ascii: []const u8, out: *Parts) void {
    var buf: [4096]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    numdata.writeDigits(&w, f.nu, ascii) catch {
        out.full = true;
        return;
    };
    out.push(ty, w.buffered());
}

fn groupParts(f: *const Fmt, int: []const u8, indian: bool, grp: []const u8, out: *Parts) void {
    const min: u32 = if (eql(f.grouping, "!f")) std.math.maxInt(u32) else if (eql(f.grouping, "always"))
        4
    else if (eql(f.grouping, "min2")) 5 else if (f.min2) 5 else 4;
    if (int.len < min) return pushDigits(f, .integer, int, out);
    // Group starts from the right: three digits, then three or two (India).
    var starts: [256]u32 = undefined;
    var count: u32 = 0;
    var end: u32 = @intCast(int.len);
    var size: u32 = 3;
    while (end > size and count < starts.len) : (count += 1) {
        end -= size;
        starts[count] = end;
        if (indian) size = 2;
    }
    pushDigits(f, .integer, int[0..end], out);
    var k = count;
    while (k > 0) {
        k -= 1;
        const stop: u32 = if (k == 0) @intCast(int.len) else starts[k - 1];
        out.push(.group, grp);
        pushDigits(f, .integer, int[starts[k]..stop], out);
    }
    assert(end > 0);
}

/// The body's parts, grouped as the chosen pattern says.
fn bodyParts(f: *const Fmt, body: *const Body, indian: bool, currency: bool, out: *Parts) void {
    switch (body.kind) {
        .nan => return out.push(.nan, f.symbol(.nan)),
        .inf => return out.push(.infinity, f.symbol(.infinity)),
        .digits => {},
    }
    var core: Parts = .{};
    digitParts(f, &body.r, indian, currency, &core);
    if (body.exponent) |e| {
        core.push(.exponentSeparator, f.symbol(.exp));
        if (e < 0) core.push(.exponentMinusSign, f.symbol(.minus));
        var buf: [16]u8 = undefined;
        pushDigits(f, .exponentInteger, std.fmt.bufPrint(&buf, "{d}", .{@abs(e)}) catch "0", &core);
    }
    const pattern = body.compact orelse return out.extend(&core);
    const at = std.mem.indexOf(u8, pattern, "{0}");
    // A pattern without the number (fr mille) replaces it.
    const pre = if (at) |i| pattern[0..i] else "";
    const post = if (at) |i| pattern[i + 3 ..] else pattern;
    compactAffix(out, pre);
    if (at != null) out.extend(&core);
    compactAffix(out, post);
}

/// The text around a compact number: spaces and bidi marks are literals, the rest compact.
fn compactAffix(out: *Parts, s: []const u8) void {
    const core = trimEdges(s);
    if (core.len == 0) return out.push(.literal, s);
    const start = @intFromPtr(core.ptr) - @intFromPtr(s.ptr);
    out.push(.literal, s[0..start]);
    out.push(.compact, core);
    out.push(.literal, s[start + core.len ..]);
}

fn isEdge(c: u21) bool {
    return bidi(c) or c == ' ' or c == 0xa0 or c == 0x202f or c == '\t';
}

/// `s` without the spaces and bidi marks at its ends.
fn trimEdges(s: []const u8) []const u8 {
    var start: u32 = 0;
    var end: u32 = @intCast(s.len);
    while (start < end) {
        const n = std.unicode.utf8ByteSequenceLength(s[start]) catch break;
        if (start + n > end) break;
        const c = std.unicode.utf8Decode(s[start..][0..n]) catch break;
        if (!isEdge(c)) break;
        start += n;
    }
    while (end > start) {
        var b = end - 1;
        while (b > start and s[b] & 0xc0 == 0x80) b -= 1;
        const c = std.unicode.utf8Decode(s[b..end]) catch break;
        if (!isEdge(c)) break;
        end = b;
    }
    assert(start <= end);
    return s[start..end];
}

/// The style's pattern and affixes around the body.
fn layout(f: *const Fmt, body: *const Body, sign: ?bool, ap: ?[]const u8, cat: Category, out: *Parts) void {
    const signed = sign != null or ap != null;
    const compact_percent = eql(f.style, "unit") and eql(f.opt("unit"), "percent") and
        eql(f.notation, "compact") and !eql(f.opt("unitDisplay"), "long");
    if (eql(f.style, "currency")) return currencyLayout(f, body, sign, ap, cat, out);
    if (eql(f.style, "percent") or compact_percent) return percentLayout(f, body, sign, ap, out);
    if (eql(f.style, "unit")) return unitLayout(f, body, sign, ap, cat, out);
    const neg = f.symbol(.dec_neg);
    const indian = std.mem.indexOf(u8, neg, mark_indian) != null;
    var b: Parts = .{};
    bodyParts(f, body, indian, false, &b);
    affix(f, if (signed) neg else mark_number, sign, ap, &b, null, out);
}

const Symbol = struct { ty: parts_mod.Type, text: []const u8 };

/// Lays out `pattern` with the body and signs (djs `affix_parts`). A bidi mark next to the
/// minus belongs to the sign and shows only with it.
fn affix(f: *const Fmt, pattern: []const u8, sign: ?bool, ap: ?[]const u8, body: *const Parts, sym: ?Symbol, out: *Parts) void {
    var lit_start: u32 = 0;
    var i: u32 = 0;
    while (i < pattern.len) {
        const n = std.unicode.utf8ByteSequenceLength(pattern[i]) catch 1;
        const c = std.unicode.utf8Decode(pattern[i..][0..n]) catch pattern[i];
        switch (c) {
            0xe000, 0xe001, mark_currency, mark_minus, mark_percent => {},
            else => {
                i += n;
                continue;
            },
        }
        var lit = pattern[lit_start..i];
        if (c == mark_minus) {
            const mark = trailingBidi(lit);
            lit = lit[0 .. lit.len - mark.len];
            out.push(.literal, lit);
            if (ap) |a| out.push(.approximatelySign, a);
            if (sign != null) out.push(.literal, mark);
            if (sign) |neg| out.push(if (neg) .minusSign else .plusSign, f.symbol(if (neg) .minus else .plus));
            i += n;
            const after = leadingBidi(pattern[i..]);
            if (sign != null) out.push(.literal, after);
            i += @intCast(after.len);
            lit_start = i;
            continue;
        }
        out.push(.literal, lit);
        switch (c) {
            mark_percent => out.push(.percentSign, f.symbol(.percent)),
            mark_currency => if (sym) |s| currencySpaced(pattern, i, n, body, s, out),
            else => out.extend(body),
        }
        i += n;
        lit_start = i;
    }
    out.push(.literal, pattern[lit_start..]);
    assert(i == pattern.len);
}

fn trailingBidi(s: []const u8) []const u8 {
    var start = s.len;
    while (start >= 2) {
        const b = if (start >= 3 and s[start - 3] >= 0xe0) start - 3 else start - 2;
        const c = std.unicode.utf8Decode(s[b..start]) catch break;
        if (!bidi(c)) break;
        start = b;
    }
    return s[start..];
}

fn leadingBidi(s: []const u8) []const u8 {
    var end: u32 = 0;
    while (end < s.len) {
        const n = std.unicode.utf8ByteSequenceLength(s[end]) catch break;
        if (end + n > s.len) break;
        const c = std.unicode.utf8Decode(s[end..][0..n]) catch break;
        if (!bidi(c)) break;
        end += n;
    }
    return s[0..end];
}

fn isNumberMark(pattern: []const u8, at: u32) bool {
    return std.mem.startsWith(u8, pattern[at..], mark_number) or std.mem.startsWith(u8, pattern[at..], mark_indian);
}

/// ICU's currency spacing: a no-break space between a letter-edged symbol and a digit.
fn currencySpaced(pattern: []const u8, at: u32, n: u32, body: *const Parts, s: Symbol, out: *Parts) void {
    const next_number = isNumberMark(pattern, at + n);
    const prev_number = at >= 3 and isNumberMark(pattern, at - 3);
    const first = firstCode(body);
    const last = lastCode(body);
    const next_digit = next_number and first != null and isNumeric(first.?);
    const prev_digit = prev_number and last != null and isNumeric(last.?);
    const sym_first = std.unicode.utf8Decode(s.text[0 .. std.unicode.utf8ByteSequenceLength(s.text[0]) catch 1]) catch s.text[0];
    const sym_last = lastCodeOf(s.text);
    if (prev_digit and isLetter(sym_first)) out.push(.literal, "\u{a0}");
    out.push(s.ty, s.text);
    if (next_digit and isLetter(sym_last)) out.push(.literal, "\u{a0}");
}

fn isNumeric(c: u21) bool {
    return (c >= '0' and c <= '9') or (c >= 0x660 and c <= 0x669) or (c >= 0x6f0 and c <= 0x6f9) or
        (c >= 0x966 and c <= 0x96f) or (c >= 0x9e6 and c <= 0x9ef) or (c >= 0xe50 and c <= 0xe59) or
        (c >= 0xff10 and c <= 0xff19);
}

/// A letter as ICU's currency spacing sees one ([:^S:] of the symbol's edge): not a symbol,
/// digit, space or punctuation.
fn isLetter(c: u21) bool {
    if (c < 0x80) return std.ascii.isAlphabetic(@intCast(c));
    return switch (c) {
        0xa2...0xa5, 0x20a0...0x20cf, 0x58f, 0x60b, 0x9f2, 0x9f3, 0xe3f, 0x17db, 0xfdfc, 0xfe69, 0xff04, 0xffe0, 0xffe1, 0xffe5, 0xffe6 => false,
        0xa0, 0x202f, 0x200e, 0x200f, 0x61c => false,
        else => true,
    };
}

fn firstCode(p: *const Parts) ?u21 {
    if (p.n == 0) return null;
    const v = p.value(0);
    const n = std.unicode.utf8ByteSequenceLength(v[0]) catch return null;
    if (n > v.len) return null;
    return std.unicode.utf8Decode(v[0..n]) catch null;
}

fn lastCode(p: *const Parts) ?u21 {
    if (p.n == 0) return null;
    return lastCodeOf(p.value(p.n - 1));
}

fn lastCodeOf(v: []const u8) u21 {
    if (v.len == 0) return 0;
    var b = v.len - 1;
    while (b > 0 and v[b] & 0xc0 == 0x80) b -= 1;
    return std.unicode.utf8Decode(v[b..]) catch v[v.len - 1];
}

/// `pattern` with a minus marker before everything when it has none.
fn withSign(pattern: []const u8, buf: []u8) []const u8 {
    if (std.mem.indexOf(u8, pattern, "\u{e003}") != null) return pattern;
    return std.fmt.bufPrint(buf, "\u{e003}{s}", .{pattern}) catch pattern;
}

fn currencyLayout(f: *const Fmt, body: *const Body, sign_in: ?bool, ap: ?[]const u8, cat: Category, out: *Parts) void {
    const code = f.opt("currency");
    const cd = f.s.str("currencyDisplay", "symbol");
    const row = f.chain.row(.currency, &.{.{ .s = code }});
    const signed = sign_in != null or ap != null;
    if (eql(cd, "name")) {
        var name_buf: [64]u8 = undefined;
        const pattern = if (row) |r| r.plural(4, @backingInt(cat)) else std.fmt.bufPrint(&name_buf, "{{0}} {s}", .{code}) catch "{0}";
        const neg = f.symbol(.dec_neg);
        var b: Parts = .{};
        bodyParts(f, body, std.mem.indexOf(u8, neg, mark_indian) != null, false, &b);
        var num: Parts = .{};
        affix(f, if (signed) neg else mark_number, sign_in, ap, &b, null, &num);
        return wrapPattern(pattern, &num, .currency, out);
    }
    const text = if (eql(cd, "code")) code else if (row) |r| r.text(if (eql(cd, "narrowSymbol")) 2 else 1) else code;
    const acct = eql(f.opt("currencySign"), "accounting");
    const compacted = body.compact != null;
    const acct_neg = f.symbol(.acct_neg);
    const parens = std.mem.indexOfScalar(u8, acct_neg, '(') != null;
    var buf: [256]u8 = undefined;
    var sign = sign_in;
    var pattern: []const u8 = if (compacted and signed)
        withSign(f.symbol(.cur), &buf)
    else if (sign_in == true and acct)
        acct_neg
    else if (acct and !compacted and parens)
        f.symbol(.acct)
    else if (!signed) f.symbol(.cur) else f.symbol(.cur_neg);
    const parenthesized = acct and sign_in == true and parens and !compacted;
    var buf2: [256]u8 = undefined;
    if (signed and !parenthesized) pattern = withSign(pattern, &buf2);
    if (parenthesized) sign = null;
    // An accounting number groups as the accounting pattern does, compact or not (en-IN groups
    // its accounting amounts in threes).
    const grouping = if (acct) f.symbol(.acct) else pattern;
    var b: Parts = .{};
    bodyParts(f, body, std.mem.indexOf(u8, grouping, mark_indian) != null, true, &b);
    affix(f, pattern, sign, ap, &b, .{ .ty = .currency, .text = text }, out);
}

fn percentLayout(f: *const Fmt, body: *const Body, sign: ?bool, ap: ?[]const u8, out: *Parts) void {
    const signed = sign != null or ap != null;
    var buf: [256]u8 = undefined;
    const pattern: []const u8 = if (eql(f.notation, "compact")) blk: {
        // ICU signs a compact percent next to its number (tr %-50).
        const p = f.symbol(.pct);
        if (!signed) break :blk p;
        const at = std.mem.indexOf(u8, p, mark_number) orelse std.mem.indexOf(u8, p, mark_indian) orelse break :blk p;
        break :blk std.fmt.bufPrint(&buf, "{s}\u{e003}{s}", .{ p[0..at], p[at..] }) catch p;
    } else if (signed) withSign(f.symbol(.pct_neg), &buf) else f.symbol(.pct);
    var b: Parts = .{};
    bodyParts(f, body, std.mem.indexOf(u8, pattern, mark_indian) != null, false, &b);
    affix(f, pattern, sign, ap, &b, null, out);
    if (!eql(f.notation, "compact")) return;
    // ICU marks a compact percent's sign as a unit, spaced its own way.
    const gap = f.chain.info(.pct_gap);
    var i: u32 = 0;
    while (i < out.n) : (i += 1) {
        if (out.items[i].ty != .percentSign) continue;
        out.items[i].ty = .unit;
        const spaced = i > 0 and out.items[i - 1].ty == .literal and trimEdges(out.value(i - 1)).len == 0;
        if (spaced and gap.len == 0) {
            out.remove(i - 1);
        } else if (spaced) {
            out.set(i - 1, gap);
        } else if (gap.len > 0 and i > 0 and out.items[i - 1].ty != .literal) out.insert(i, .literal, gap);
        break;
    }
}

fn unitLayout(f: *const Fmt, body: *const Body, sign: ?bool, ap: ?[]const u8, cat: Category, out: *Parts) void {
    const unit = f.opt("unit");
    const disp: u16 = if (eql(f.opt("unitDisplay"), "long")) 1 else if (eql(f.opt("unitDisplay"), "narrow")) 2 else 0;
    var pat_buf: [256]u8 = undefined;
    const pattern = unitPattern(f, unit, disp, cat, &pat_buf);
    const signed = sign != null or ap != null;
    const is_percent = eql(unit, "percent") or std.mem.startsWith(u8, unit, "percent-per-");
    // ICU signs a percent unit ahead of its pattern (tr -%5), as the percent style.
    const lead = signed and is_percent and disp != 1 and !eql(f.notation, "compact") and !std.mem.startsWith(u8, pattern, "{0}");
    const neg = f.symbol(.dec_neg);
    const indian = if (is_percent and disp != 1) std.mem.indexOf(u8, f.symbol(.pct), mark_indian) != null else std.mem.indexOf(u8, neg, mark_indian) != null;
    var b: Parts = .{};
    bodyParts(f, body, indian, false, &b);
    if (lead) {
        var none: Parts = .{};
        affix(f, "\u{e003}", sign, ap, &none, null, out);
    }
    var num: Parts = .{};
    affix(f, if (signed and !lead) neg else mark_number, if (lead) null else sign, if (lead) null else ap, &b, null, &num);
    wrapPattern(pattern, &num, .unit, out);
}

/// The pattern of `unit` for a display and category: its own, a compound ICU names, the
/// percent-per pattern, or X's pattern inside Y's per pattern.
fn unitPattern(f: *const Fmt, unit: []const u8, disp: u16, cat: Category, buf: []u8) []const u8 {
    const c = @backingInt(cat);
    if (numdata.unitIndex(unit)) |u| {
        if (f.chain.row(.units, &.{ .{ .n = u }, .{ .n = disp } })) |r| return r.plural(2, c);
        return "{0}";
    }
    const at = std.mem.indexOf(u8, unit, "-per-") orelse return "{0}";
    const x = numdata.unitIndex(unit[0..at]) orelse return "{0}";
    const y = numdata.unitIndex(unit[at + 5 ..]) orelse return "{0}";
    if (f.chain.whole(.compound)) |t| {
        var r: u32 = 0;
        while (r < t.rows) : (r += 1) if (t.cell(r, 0) == x and t.cell(r, 1) == y and t.cell(r, 2) == disp) {
            const own = t.text(r, 3 + @as(u16, c));
            return if (own.len > 0) own else t.text(r, 8);
        };
    }
    if (eql(unit[0..at], "percent")) if (f.chain.whole(.percent_per)) |t| {
        var r: u32 = 0;
        while (r < t.rows) : (r += 1) if (t.cell(r, 0) == disp) {
            const own = t.text(r, 1 + @as(u16, c));
            return if (own.len > 0) own else t.text(r, 6);
        };
    };
    const xr = f.chain.row(.units, &.{ .{ .n = x }, .{ .n = disp } }) orelse return "{0}";
    const per = f.chain.row(.per, &.{ .{ .n = y }, .{ .n = disp } }) orelse return "{0}";
    const outer = per.text(2);
    const hole = std.mem.indexOf(u8, outer, "{0}") orelse return outer;
    return std.fmt.bufPrint(buf, "{s}{s}{s}", .{ outer[0..hole], xr.plural(2, c), outer[hole + 3 ..] }) catch "{0}";
}

/// Splits a "{0}" pattern around the formatted number: the text around it is a part of type
/// `ty` with its outer spaces and bidi marks as literals.
fn wrapPattern(pattern: []const u8, num: *const Parts, ty: parts_mod.Type, out: *Parts) void {
    const at = std.mem.indexOf(u8, pattern, "{0}");
    const pre = if (at) |i| pattern[0..i] else "";
    const post = if (at) |i| pattern[i + 3 ..] else pattern;
    wrapText(pre, ty, out);
    if (at != null) out.extend(num);
    wrapText(post, ty, out);
    assert(out.n <= parts_mod.max_items);
}

fn wrapText(s: []const u8, ty: parts_mod.Type, out: *Parts) void {
    const core = trimEdges(s);
    if (core.len == 0) return out.push(.literal, s);
    const start = @intFromPtr(core.ptr) - @intFromPtr(s.ptr);
    out.push(.literal, s[0..start]);
    out.push(ty, core);
    out.push(.literal, s[start + core.len ..]);
}

/// Every sign ahead of a compact prefix follows it, in order, next to the number.
fn moveCompactSign(p: *Parts) void {
    var first_num: ?u32 = null;
    var sign_at: ?u32 = null;
    var i: u32 = 0;
    while (i < p.n) : (i += 1) {
        const ty = p.items[i].ty;
        if (first_num == null and (ty == .integer or ty == .nan or ty == .infinity)) first_num = i;
        if (sign_at == null and (ty == .minusSign or ty == .plusSign or ty == .approximatelySign)) sign_at = i;
    }
    const n = first_num orelse return;
    const s = sign_at orelse return;
    if (s >= n) return;
    var c: ?u32 = null;
    i = s;
    while (i < n) : (i += 1) if (p.items[i].ty == .compact) {
        c = i;
    };
    const last = c orelse return;
    var moved: [4]parts_mod.Part = undefined;
    var count: u32 = 0;
    i = last;
    while (i > s) {
        i -= 1;
        const ty = p.items[i].ty;
        if ((ty == .minusSign or ty == .plusSign or ty == .approximatelySign) and count < moved.len) {
            moved[count] = p.items[i];
            count += 1;
            p.remove(i);
        }
    }
    const at = n - count;
    while (count > 0) {
        count -= 1;
        std.mem.copyBackwards(parts_mod.Part, p.items[at + 1 .. p.n + 1], p.items[at..p.n]);
        p.items[at] = moved[count];
        p.n += 1;
    }
}
