//! Intl.NumberFormat's option resolution and formatting (ECMA-402 16), as Node does them over
//! ICU 78: InitializeNumberFormat's digit options and FormatNumericToParts for the decimal,
//! percent, currency and unit styles in standard, scientific, engineering and compact notation.
//!
//! Patterns come from each locale's file (`numdata.zig`). A pattern marks the number, the
//! currency, the minus sign and the percent sign. ICU's currency spacing puts a no-break space
//! between a symbol that ends or starts with a letter and an adjacent digit.
//!
//! Ported from djs's `crates/djs-core/src/builtins/intl/number.rs` and `numsys.rs` (nanocode
//! 3696f9d0, MIT or Apache-2.0, Copyright Earendil Inc).

const std = @import("std");
const assert = std.debug.assert;
const data = @import("data.zig");
const decimal = @import("decimal.zig");
const numdata = @import("numdata.zig");
const parts_mod = @import("parts.zig");
const plural = @import("plural.zig");
const spec_mod = @import("spec.zig");

const Ctx = spec_mod.Ctx;
const Fault = spec_mod.Fault;
const Spec = spec_mod.Spec;
const Out = spec_mod.Out;
const Parts = parts_mod.Parts;
const Dec = decimal.Dec;
const Num = decimal.Num;
const Rounded = decimal.Rounded;
const Digits = decimal.Digits;

const ctor = "Intl.NumberFormat";
const increments = [_]u32{ 1, 2, 5, 10, 20, 25, 50, 100, 200, 250, 500, 1000, 2000, 2500, 5000 };

fn eql(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, a, b);
}

fn isUnit(u: []const u8) bool {
    if (numdata.unitIndex(u) != null) return true;
    const at = std.mem.indexOf(u8, u, "-per-") orelse return false;
    return numdata.unitIndex(u[0..at]) != null and numdata.unitIndex(u[at + 5 ..]) != null;
}

/// Parses an option the surface converted with ToNumber, as its shortest text.
fn optionNumber(v: []const u8) f64 {
    return std.fmt.parseFloat(f64, v) catch std.math.nan(f64);
}

fn digitOption(c: *Ctx, raw: Spec, name: []const u8, min: f64, max: f64) Fault!?u32 {
    const v = raw.get(name) orelse return null;
    const n = optionNumber(v);
    if (!(n >= min and n <= max)) return c.range("{s} value is out of range.", .{name});
    return @intFromFloat(@floor(n));
}

/// The digits of a currency's amounts, as ICU has them, or 2 for one it lacks.
pub fn currencyDigits(chain: *const numdata.Chain, code: []const u8) u32 {
    const row = chain.row(.currency, &.{.{ .s = code }}) orelse return 2;
    return row.num(3);
}

const Roundings = struct { mode: []const u8, priority: []const u8, tzd: []const u8, inc: u32 };

fn roundingOptions(c: *Ctx, raw: Spec) Fault!Roundings {
    var inc: u32 = 1;
    if (raw.get("roundingIncrement")) |v| {
        const n = optionNumber(v);
        if (!(n >= 1 and n <= 5000)) return c.range("roundingIncrement value is out of range.", .{});
        const k: u32 = @intFromFloat(@floor(n));
        if (std.mem.indexOfScalar(u32, &increments, k) == null) return c.range("roundingIncrement value is out of range.", .{});
        inc = k;
    }
    const mode = try raw.choose(c, "roundingMode", &decimal.mode_names, "halfExpand", ctor);
    const priority = try raw.choose(c, "roundingPriority", &.{ "auto", "morePrecision", "lessPrecision" }, "auto", ctor);
    const tzd = try raw.choose(c, "trailingZeroDisplay", &.{ "auto", "stripIfInteger" }, "auto", ctor);
    assert(inc >= 1);
    assert(mode.len > 0);
    return .{ .mode = mode, .priority = priority, .tzd = tzd, .inc = inc };
}

/// SetNumberFormatDigitOptions (ECMA-402 15.1.3) and the rounding options it writes.
pub fn digitOptions(c: *Ctx, raw: Spec, out: *Out, fd_default: [2]u32, compact: bool, week: bool) Fault!Digits {
    const min_int = (try digitOption(c, raw, "minimumIntegerDigits", 1, 21)) orelse 1;
    const has_sd = raw.has("minimumSignificantDigits") or raw.has("maximumSignificantDigits");
    const has_fd = raw.has("minimumFractionDigits") or raw.has("maximumFractionDigits");
    const r = try roundingOptions(c, raw);
    var need_sd = true;
    var need_fd = true;
    if (eql(r.priority, "auto")) {
        need_sd = has_sd;
        if (need_sd or (!has_fd and compact)) need_fd = false;
    }
    var d: Digits = .{ .min_int = min_int, .min_fd = 0, .max_fd = 0 };
    if (need_sd and has_sd) {
        d.min_sd = (try digitOption(c, raw, "minimumSignificantDigits", 1, 21)) orelse 1;
        d.max_sd = (try digitOption(c, raw, "maximumSignificantDigits", @floatFromInt(d.min_sd), 21)) orelse 21;
    }
    if (need_fd) try fractionDigits(c, raw, &d, has_fd, fd_default);
    var priority = r.priority;
    if (!need_sd and !need_fd) {
        d = .{ .min_int = min_int, .min_fd = 0, .max_fd = 0, .min_sd = 1, .max_sd = 2, .kind = .more };
        priority = if (eql(r.tzd, "stripIfInteger")) "auto" else "morePrecision";
    } else if (eql(r.priority, "auto")) {
        d.kind = if (has_sd) .significant else .fraction;
    } else d.kind = if (eql(r.priority, "morePrecision")) .more else .less;
    if (r.inc != 1) {
        if (d.kind != .fraction) return c.typeError("RoundingType is not fractionDigits", .{});
        if (d.max_fd != d.min_fd) return c.range("maximumFractionDigits value is out of range.", .{});
    }
    d.inc = r.inc;
    try writeDigits(out, d, r, priority, week);
    return d;
}

fn fractionDigits(c: *Ctx, raw: Spec, d: *Digits, has_fd: bool, fd_default: [2]u32) Fault!void {
    if (!has_fd) {
        d.min_fd = fd_default[0];
        d.max_fd = fd_default[1];
        return;
    }
    const lo = try digitOption(c, raw, "minimumFractionDigits", 0, 100);
    const hi = try digitOption(c, raw, "maximumFractionDigits", 0, 100);
    if (lo == null) {
        d.min_fd = @min(fd_default[0], hi.?);
        d.max_fd = hi.?;
    } else if (hi == null) {
        d.min_fd = lo.?;
        d.max_fd = @max(fd_default[1], lo.?);
    } else {
        if (lo.? > hi.?) return c.range("maximumFractionDigits value is out of range.", .{});
        d.min_fd = lo.?;
        d.max_fd = hi.?;
    }
    assert(d.min_fd <= d.max_fd);
}

fn writeDigits(out: *Out, d: Digits, r: Roundings, priority: []const u8, week: bool) Fault!void {
    try out.num("minimumIntegerDigits", d.min_int);
    if (d.kind != .significant) {
        try out.num("minimumFractionDigits", d.min_fd);
        try out.num("maximumFractionDigits", d.max_fd);
    }
    if (d.kind != .fraction) {
        try out.num("minimumSignificantDigits", d.min_sd);
        try out.num("maximumSignificantDigits", d.max_sd);
    }
    try out.put("@kind", @tagName(d.kind));
    try out.num("roundingIncrement", d.inc);
    try out.put("roundingMode", r.mode);
    try out.put("roundingPriority", priority);
    // As Node: resolvedOptions says auto for weeks, which still strip.
    try out.put("trailingZeroDisplay", if (week) "auto" else r.tzd);
    if (week) try out.put("@strip", "!t");
}

/// The numbering system and the locale resolvedOptions shows (with a kept -u-nu-), and the
/// locale's own system for a range when the option chose latn over it.
const Systems = struct { nu: []const u8, keep: ?[]const u8, range_nu: ?[]const u8 };

pub fn systems(c: *Ctx, locale: []const u8, tags: []const u8, raw: Spec) Fault!Systems {
    const lang = spec_mod.language(locale);
    var source: []const u8 = "";
    var it = std.mem.splitScalar(u8, tags, '\n');
    var first = true;
    while (it.next()) |t| {
        if (first) source = t;
        first = false;
        if (eql(spec_mod.language(t), lang)) {
            source = t;
            break;
        }
    }
    var nu_key = spec_mod.keyword(source, "nu");
    if (nu_key) |k| if (!numdata.supported(k)) {
        nu_key = null;
    };
    const nu_opt = raw.get("numberingSystem");
    if (nu_opt) |v| if (!validSystem(v)) return c.range("Invalid numberingSystem : {s}", .{v});
    const own = numdata.defaultSystem(spec_mod.baseLocale(locale));
    const opt = if (nu_opt) |o| (if (numdata.supported(o)) o else null) else null;
    var s: Systems = .{ .nu = own, .keep = null, .range_nu = null };
    if (opt) |o| {
        s.nu = o;
        if (nu_key) |k| s.keep = if (eql(o, k)) k else null;
    } else if (nu_key) |k| {
        s.nu = k;
        s.keep = k;
    }
    if (eql(s.nu, "latn") and !eql(own, "latn") and nu_key == null) s.range_nu = own;
    assert(s.nu.len > 0);
    return s;
}

fn validSystem(v: []const u8) bool {
    if (v.len == 0) return false;
    var it = std.mem.splitScalar(u8, v, '-');
    while (it.next()) |p| {
        if (p.len < 3 or p.len > 8) return false;
        for (p) |ch| if (!std.ascii.isAlphanumeric(ch)) return false;
    }
    return true;
}

/// InitializeNumberFormat's resolution of `raw` for `locale` into resolved options.
pub fn resolve(c: *Ctx, source: data.Source, locale: []const u8, tags: []const u8, raw: Spec, out: *Out) Fault!void {
    const s = try systems(c, locale, tags, raw);
    var shown_buf: [256]u8 = undefined;
    const shown = if (s.keep) |k| std.fmt.bufPrint(&shown_buf, "{s}-u-nu-{s}", .{ locale, k }) catch locale else locale;
    try out.put("locale", shown);
    try out.put("numberingSystem", s.nu);
    if (s.range_nu) |r| try out.put("@rnu", r);
    const style = try raw.choose(c, "style", &.{ "decimal", "percent", "currency", "unit" }, "decimal", ctor);
    var code_buf: [3]u8 = undefined;
    const currency: ?[]const u8 = if (raw.get("currency")) |v| blk: {
        if (v.len != 3 or !allAlpha(v)) return c.range("Invalid currency code : {s}", .{v});
        break :blk std.ascii.upperString(&code_buf, v);
    } else null;
    const cd = try raw.choose(c, "currencyDisplay", &.{ "code", "symbol", "narrowSymbol", "name" }, "symbol", ctor);
    const cs = try raw.choose(c, "currencySign", &.{ "standard", "accounting" }, "standard", ctor);
    // As Test262's constructor-unit: a currency style without a currency fails before the unit.
    if (eql(style, "currency") and currency == null) return c.typeError("Currency code is required with currency style.", .{});
    const unit = raw.get("unit");
    if (unit) |u| if (!isUnit(u)) return c.range("Invalid unit argument for Intl.NumberFormat() '{s}'", .{u});
    const ud = try raw.choose(c, "unitDisplay", &.{ "short", "narrow", "long" }, "short", ctor);
    if (eql(style, "unit") and unit == null) return c.typeError("Invalid unit argument for Intl.NumberFormat() ''", .{});
    try out.put("style", style);
    const notation = try raw.choose(c, "notation", &.{ "standard", "scientific", "engineering", "compact" }, "standard", ctor);
    var fd: [2]u32 = .{ 0, 3 };
    if (eql(style, "currency")) {
        try out.put("currency", currency.?);
        try out.put("currencyDisplay", cd);
        // As Node: signDisplay never drops the accounting form.
        const never = if (raw.get("signDisplay")) |v| eql(v, "never") else false;
        try out.put("currencySign", if (never) "standard" else cs);
        // ECMA-402 2025: the currency's digits apply in standard notation only.
        if (eql(notation, "standard")) {
            var buf: [32]u8 = undefined;
            const chain = numdata.Chain.open(source, numdata.fileFor(source, spec_mod.baseLocale(locale), &buf));
            const digits = currencyDigits(&chain, currency.?);
            fd = .{ digits, digits };
        }
    } else if (eql(style, "unit")) {
        try out.put("unit", unit.?);
        try out.put("unitDisplay", ud);
    } else if (eql(style, "percent")) fd = .{ 0, 0 };
    const compact = eql(notation, "compact");
    _ = try digitOptions(c, raw, out, fd, compact, eql(style, "unit") and eql(unit.?, "week"));
    try resolveRest(c, raw, out, notation);
}

fn resolveRest(c: *Ctx, raw: Spec, out: *Out, notation: []const u8) Fault!void {
    const compact = eql(notation, "compact");
    const cdisp = try raw.choose(c, "compactDisplay", &.{ "short", "long" }, "short", ctor);
    const grouping: []const u8 = if (raw.get("useGrouping")) |g| blk: {
        if (eql(g, "false")) break :blk "!f";
        if (eql(g, "true")) break :blk "always";
        for ([_][]const u8{ "min2", "auto", "always" }) |x| if (eql(x, g)) break :blk x;
        return c.range("Value {s} out of range for {s} options property useGrouping", .{ g, ctor });
    } else if (compact) "min2" else "auto";
    try out.put("useGrouping", grouping);
    try out.put("notation", notation);
    if (compact) try out.put("compactDisplay", cdisp);
    const sd = try raw.choose(c, "signDisplay", &.{ "auto", "never", "always", "exceptZero", "negative" }, "auto", ctor);
    try out.put("signDisplay", sd);
    assert(grouping.len > 0);
    assert(sd.len > 0);
}

fn allAlpha(s: []const u8) bool {
    for (s) |ch| if (!std.ascii.isAlphabetic(ch)) return false;
    return true;
}

/// The digit settings a resolved list holds.
pub fn digitsOf(s: Spec) Digits {
    const kind: Digits.Kind = blk: {
        const k = s.str("@kind", "fraction");
        inline for (@typeInfo(Digits.Kind).@"enum".field_names) |name| if (eql(k, name)) break :blk @field(Digits.Kind, name);
        break :blk .fraction;
    };
    const d: Digits = .{
        .min_int = s.int("minimumIntegerDigits", 1),
        .min_fd = s.int("minimumFractionDigits", 0),
        .max_fd = s.int("maximumFractionDigits", 3),
        .min_sd = s.int("minimumSignificantDigits", 1),
        .max_sd = s.int("maximumSignificantDigits", 21),
        .kind = kind,
        .inc = s.int("roundingIncrement", 1),
    };
    assert(d.min_int >= 1);
    assert(d.inc >= 1);
    return d;
}
