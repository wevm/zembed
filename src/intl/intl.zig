//! Intl's resolution and formatting for the JavaScript surface (`src/lib/intl/native.js`),
//! which reads options in ECMA-402 order and calls `call` through the engine's `%Intl%`
//! native. Every argument and the reply are UTF-8 text: the reply starts with `v` and the
//! value, or with `R` or `T` and the message of a RangeError or TypeError.
//!
//! The module is pure: no I/O, and no allocation. Locale data comes from a `data.Source`,
//! read in place. Its layout follows djs's `crates/djs-core/src/builtins/intl/mod.rs`
//! (nanocode 3696f9d0, MIT or Apache-2.0, Copyright Earendil Inc).
//!
//! Operations, by the first argument:
//! - `c` tags: the canonical list (CanonicalizeLocaleList), tags joined by LF.
//! - `s` tags kind: the tags a kind supports (SupportedLocales).
//! - `r` kind tags raw: the resolved options of a new object of `kind`.
//! - `f` kind spec x y parts: x formatted, a range when y is not empty, as parts when `1`.
//!   A Collator's `f` writes how x sorts against y: -1, 0 or 1.
//! - `L` tag raw: the canonical tag of `new Intl.Locale(tag, options)`.
//! - `g` tag what: a getter or method of Intl.Locale.prototype.

const std = @import("std");
const assert = std.debug.assert;
const collator = @import("collator.zig");
pub const data = @import("data.zig");
const date = @import("date.zig");
const decimal = @import("decimal.zig");
const dtf = @import("dtf.zig");
const locale = @import("locale.zig");
const locale_api = @import("locale_api.zig");
const number = @import("number.zig");
const numdata = @import("numdata.zig");
const numfmt = @import("numfmt.zig");
const numrange = @import("numrange.zig");
const parts_mod = @import("parts.zig");
const plural = @import("plural.zig");
const spec_mod = @import("spec.zig");

const Writer = std.Io.Writer;
const Ctx = spec_mod.Ctx;
const Fault = spec_mod.Fault;
const Spec = spec_mod.Spec;
const Out = spec_mod.Out;

/// The entry a bare native cell's `%Intl%` native calls, over every locale a native build
/// embeds. Returns the reply's length in `out`, or null when `out` is too small. A runtime's
/// cell calls `callWith` over its `data.Set` instead.
pub fn call(args: []const []const u8, out: []u8) ?u32 {
    return callWith(data.embedded, args, out);
}

/// `call` over the locales `source` supplies.
pub fn callWith(source: data.Source, args: []const []const u8, out: []u8) ?u32 {
    assert(out.len > 1);
    var w: Writer = .fixed(out);
    var c: Ctx = .{};
    w.writeByte('v') catch return null;
    dispatch(source, &c, args, &w) catch |err| {
        if (err == error.NoSpace) return null;
        w.end = 0;
        w.print("{c}{s}", .{ @as(u8, if (err == error.Type) 'T' else 'R'), c.msg }) catch return null;
    };
    assert(w.end >= 1);
    return @intCast(w.end);
}

fn arg(args: []const []const u8, i: u32) []const u8 {
    return if (i < args.len) args[i] else "";
}

fn eql(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, a, b);
}

fn dispatch(source: data.Source, c: *Ctx, args: []const []const u8, w: *Writer) Fault!void {
    const op = arg(args, 0);
    if (op.len != 1) return c.typeError("unknown Intl operation", .{});
    switch (op[0]) {
        'c' => try canonicalList(source, c, arg(args, 1), null, w),
        's' => try canonicalList(source, c, arg(args, 1), arg(args, 2), w),
        'r' => try resolve(source, c, arg(args, 1), arg(args, 2), .{ .text = arg(args, 3) }, w),
        'f' => try format(source, c, args, w),
        'L' => try locale_api.construct(c, arg(args, 1), .{ .text = arg(args, 2) }, w),
        'g' => try locale_api.get(c, arg(args, 1), arg(args, 2), w),
        else => return c.typeError("unknown Intl operation", .{}),
    }
}

/// Writes the canonical form of `tag`, or fails with V8's RangeError.
pub fn canonical(c: *Ctx, tag: []const u8, w: *Writer) Fault!void {
    var t: locale.Tag = .{};
    locale.canonicalize(&t, tag) catch {
        var mw: Writer = .fixed(&c.buf);
        locale.writeRefusal(&mw, tag) catch {};
        c.msg = mw.buffered();
        return error.Range;
    };
    t.write(w) catch return error.NoSpace;
}

/// CanonicalizeLocaleList, then SupportedLocales for `kind` when given.
fn canonicalList(source: data.Source, c: *Ctx, tags: []const u8, kind: ?[]const u8, w: *Writer) Fault!void {
    if (tags.len == 0) return;
    const start = w.end;
    var it = std.mem.splitScalar(u8, tags, '\n');
    var count: u32 = 0;
    while (it.next()) |tag| {
        var buf: [1024]u8 = undefined;
        var one: Writer = .fixed(&buf);
        try canonical(c, tag, &one);
        const t = one.buffered();
        if (kind) |k| if (!available(source, k, t)) continue;
        if (contains(w.buffered()[start..], t)) continue;
        if (count > 0) w.writeByte('\n') catch return error.NoSpace;
        w.writeAll(t) catch return error.NoSpace;
        count += 1;
    }
    assert(w.end >= start);
}

fn contains(list: []const u8, tag: []const u8) bool {
    var it = std.mem.splitScalar(u8, list, '\n');
    while (it.next()) |t| if (eql(t, tag)) return true;
    return false;
}

/// Whether a kind has data for a tag's language, among the locales `source` supplies.
fn available(source: data.Source, kind: []const u8, tag: []const u8) bool {
    const lang = spec_mod.language(tag);
    if (eql(kind, "PluralRules")) return plural.rulesOf(lang, false) != null;
    if (eql(kind, "Collator")) return collator.available(source, lang);
    if (eql(kind, "DateTimeFormat")) return date.hasLanguage(source, lang);
    return numdata.hasLanguage(source, lang);
}

/// The locale a kind resolves to (ResolveLocale with lookup): the first requested tag with
/// data, keeping its language, script and regions, else en-US.
fn resolveLocale(source: data.Source, kind: []const u8, tags: []const u8, buf: []u8) []const u8 {
    var it = std.mem.splitScalar(u8, tags, '\n');
    while (it.next()) |t| {
        if (t.len == 0 or !available(source, kind, t)) continue;
        var w: Writer = .fixed(buf);
        var parts = std.mem.splitScalar(u8, spec_mod.baseLocale(t), '-');
        w.writeAll(parts.first()) catch return "en-US";
        var n: u32 = 1;
        while (parts.next()) |p| : (n += 1) {
            const script = p.len == 4 and n == 1;
            const region = (p.len == 2 or p.len == 3) and (std.ascii.isUpper(p[0]) or std.ascii.isDigit(p[0]));
            if (script or region) w.print("-{s}", .{p}) catch return "en-US";
        }
        return w.buffered();
    }
    return "en-US";
}

fn resolve(source: data.Source, c: *Ctx, kind: []const u8, tags: []const u8, raw: Spec, w: *Writer) Fault!void {
    if (eql(kind, "Collator")) {
        var cbuf: [256]u8 = undefined;
        var cout: Out = .{ .w = w };
        return collator.resolve(c, source, resolveLocale(source, kind, tags, &cbuf), tags, raw, &cout);
    }
    const name = if (eql(kind, "PluralRules")) "Intl.PluralRules" else if (eql(kind, "DateTimeFormat")) "Intl.DateTimeFormat" else "Intl.NumberFormat";
    _ = try raw.choose(c, "localeMatcher", &.{ "lookup", "best fit" }, "best fit", name);
    var buf: [256]u8 = undefined;
    const loc = resolveLocale(source, kind, tags, &buf);
    var out: Out = .{ .w = w };
    if (eql(kind, "NumberFormat")) return number.resolve(c, source, loc, tags, raw, &out);
    if (eql(kind, "PluralRules")) return resolvePlural(c, loc, tags, raw, &out);
    if (eql(kind, "DateTimeFormat")) return date.resolve(c, source, loc, tags, raw, &out);
    return c.typeError("unknown Intl kind {s}", .{kind});
}

fn resolvePlural(c: *Ctx, loc: []const u8, tags: []const u8, raw: Spec, out: *Out) Fault!void {
    const lang = spec_mod.language(loc);
    // ICU's plural data is per language (pt-PT has its own), so the region drops.
    const default = eql(loc, "en-US") and !anyAvailable(tags);
    try out.put("locale", if (default or eql(spec_mod.baseLocale(loc), "pt-PT")) loc else lang);
    const ty = try raw.choose(c, "type", &.{ "cardinal", "ordinal" }, "cardinal", "Intl.PluralRules");
    try out.put("type", ty);
    const notation = try raw.choose(c, "notation", &.{ "standard", "scientific", "engineering", "compact" }, "standard", "Intl.PluralRules");
    try out.put("notation", notation);
    const cd = try raw.choose(c, "compactDisplay", &.{ "short", "long" }, "short", "Intl.PluralRules");
    if (eql(notation, "compact")) try out.put("compactDisplay", cd);
    var digits_buf: [512]u8 = undefined;
    var dw: Writer = .fixed(&digits_buf);
    var digits: Out = .{ .w = &dw };
    const d = try number.digitOptions(c, raw, &digits, .{ 0, 3 }, eql(notation, "compact"), false);
    // As V8: with a roundingPriority, resolvedOptions shows no fraction digits.
    const hide_fd = if (raw.get("roundingPriority")) |p| !eql(p, "auto") else false;
    try copyDigits(out, .{ .text = dw.buffered() }, hide_fd, true);
    var cats: [64]u8 = undefined;
    var cw: Writer = .fixed(&cats);
    cw.writeByte('@') catch unreachable;
    const mask = plural.categories(lang, eql(ty, "ordinal"));
    var first = true;
    for (plural.names, 0..) |n, i| if (mask & (@as(u8, 1) << @intCast(i)) != 0) {
        if (!first) cw.writeByte(',') catch unreachable;
        cw.writeAll(n) catch unreachable;
        first = false;
    };
    try out.put("pluralCategories", cw.buffered());
    try copyDigits(out, .{ .text = dw.buffered() }, hide_fd, false);
    assert(d.min_int >= 1);
}

/// Copies the digit options (`lead`) or the rounding options after them.
fn copyDigits(out: *Out, digits: Spec, hide_fd: bool, lead: bool) Fault!void {
    var it = std.mem.splitScalar(u8, digits.text, 1);
    while (it.next()) |pair| {
        const mid = std.mem.indexOfScalar(u8, pair, 2) orelse continue;
        const name = pair[0..mid];
        const is_lead = std.mem.endsWith(u8, name, "Digits") or name[0] == '@';
        if (is_lead != lead) continue;
        const hidden = hide_fd and std.mem.endsWith(u8, name, "FractionDigits");
        if (hidden) {
            var buf: [64]u8 = undefined;
            try out.put(std.fmt.bufPrint(&buf, "@{s}", .{name}) catch name, pair[mid + 1 ..]);
        } else try out.put(name, pair[mid + 1 ..]);
    }
}

fn anyAvailable(tags: []const u8) bool {
    var it = std.mem.splitScalar(u8, tags, '\n');
    while (it.next()) |t| if (t.len > 0 and plural.rulesOf(spec_mod.language(t), false) != null) return true;
    return false;
}

fn format(source: data.Source, c: *Ctx, args: []const []const u8, w: *Writer) Fault!void {
    const kind = arg(args, 1);
    const s: Spec = .{ .text = arg(args, 2) };
    if (eql(kind, "Collator")) return collator.compare(source, s, arg(args, 3), arg(args, 4), w);
    const as_parts = eql(arg(args, 5), "1");
    if (eql(kind, "DateTimeFormat")) return dtf.format(c, source, s, arg(args, 3), arg(args, 4), as_parts, w);
    var x: decimal.Num = undefined;
    decimal.parse(&x, arg(args, 3));
    var f: numfmt.Fmt = undefined;
    f.init(source, s);
    if (eql(kind, "PluralRules")) return selectPlural(c, &f, &x, arg(args, 4), w);
    if (!eql(kind, "NumberFormat")) return c.typeError("unknown Intl kind {s}", .{kind});
    var p: parts_mod.Parts = .{};
    if (arg(args, 4).len > 0) {
        var y: decimal.Num = undefined;
        decimal.parse(&y, arg(args, 4));
        try numrange.format(c, &f, .{ .x = &x, .y = &y, .xs = arg(args, 3), .ys = arg(args, 4) }, &p);
    } else _ = numfmt.format(&f, &x, false, null, &p);
    if (p.full) return c.range("Intl.NumberFormat result too long", .{});
    const written = if (as_parts) p.writeEncoded(w) else p.writeText(w);
    written catch return error.NoSpace;
}

/// PluralRules' select, or selectRange when `y` is not empty.
fn selectPlural(c: *Ctx, f: *const numfmt.Fmt, x: *const decimal.Num, y_text: []const u8, w: *Writer) Fault!void {
    const ordinal = eql(f.s.str("type", "cardinal"), "ordinal");
    const a = numfmt.category(f, x, ordinal);
    var cat = a;
    if (y_text.len > 0) {
        var y: decimal.Num = undefined;
        decimal.parse(&y, y_text);
        if (x.* == .nan or y == .nan) return c.range("Invalid start or end value", .{});
        const b = numfmt.category(f, &y, ordinal);
        cat = plural.range(f.lang, a, b);
    }
    w.writeAll(plural.names[@backingInt(cat)]) catch return error.NoSpace;
}
