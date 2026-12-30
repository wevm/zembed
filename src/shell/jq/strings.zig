//! jq's string builtins, formats and regular expressions, as jq 1.7.1 defines them
//! (src/builtin.c and the `@format` table). Regular expressions translate Oniguruma's
//! common syntax, named groups and `\d` among it, into the shell's POSIX engine, which
//! picks the leftmost-longest match where Oniguruma picks the leftmost-first.
const std = @import("std");
const assert = std.debug.assert;
/// The longest slice the jq machine holds: its offsets and lengths fit in 32 bits.
const max_len = std.math.maxInt(u32);
const Allocator = std.mem.Allocator;
const Bytes = []const u8;
const json = @import("json.zig");
const eval = @import("eval.zig");
const natives = @import("natives.zig");
const regex = @import("../regex.zig");
const clock = @import("../clock.zig");
const Value = json.Value;
const Machine = eval.Machine;
const Step = Machine.Step;
const K = eval.K;
const Error = eval.Error;

/// The byte offset of codepoint `k` in `s`.
pub fn offset(s: Bytes, k: u32) u32 {
    assert(s.len <= max_len);
    var i: u32 = 0;
    var c: u32 = 0;
    while (i < s.len and c < k) : (c += 1) {
        i = @min(i + (std.unicode.utf8ByteSequenceLength(s[i]) catch 1), s.len);
    }
    assert(i <= s.len);
    return i;
}

fn count(s: Bytes) u32 {
    assert(s.len <= max_len);
    return @intCast(std.unicode.utf8CountCodepoints(s) catch s.len);
}

pub fn split(a: Allocator, s: Bytes, sep: Bytes) Error!Value {
    assert(s.len <= max_len);
    assert(sep.len <= max_len);
    var out: std.ArrayList(Value) = .empty;
    if (s.len == 0) return .{ .array = &.{} };
    if (sep.len == 0) {
        var i: u32 = 0;
        while (i < s.len) {
            const len = @min(std.unicode.utf8ByteSequenceLength(s[i]) catch 1, s.len - i);
            try out.append(a, .{ .string = s[i .. i + len] });
            assert(out.items.len > 0);
            i += len;
        }
        return .{ .array = out.items };
    }
    var it = std.mem.splitSequence(u8, s, sep);
    while (it.next()) |part| try out.append(a, .{ .string = part });
    return .{ .array = out.items };
}

pub fn reverse(a: Allocator, s: Bytes) Error!Bytes {
    assert(s.len <= max_len);
    var out: std.ArrayList(u8) = .empty;
    assert(out.items.len == 0);
    var end = s.len;
    while (end > 0) {
        var start = end - 1;
        while (start > 0 and (s[start] & 0xc0) == 0x80) start -= 1;
        try out.appendSlice(a, s[start..end]);
        end = start;
    }
    return out.items;
}

fn ok(v: Value, k: ?*const K) Step {
    return Machine.yield(.{ .v = v }, k);
}

fn raise(m: *Machine, comptime fmt: []const u8, args: anytype) Error!Step {
    assert(m.choices.items.len <= eval.max_choices);
    assert(m.next_id > 0);
    return Machine.raiseStep(.{ .string = try m.a.print(fmt, args) });
}

fn needString(m: *Machine, name: Bytes, v: Value) Error!?Step {
    assert(m.choices.items.len <= eval.max_choices);
    assert(m.next_id > 0);
    if (v == .string) return null;
    return try raise(
        m,
        "{s} ({s}) cannot be {s}",
        .{ json.typeName(v), try natives.brief(m.a, v), name },
    );
}

pub fn call0(m: *Machine, name: Bytes, v: Value, k: ?*const K) Error!Step {
    assert(name.len > 0);
    assert(m.choices.items.len <= eval.max_choices);
    assert(m.next_id > 0);
    const a = m.a;
    const eql = std.mem.eql;
    if (eql(u8, name, "utf8bytelength")) {
        if (v != .string) return raise(
            m,
            "{s} ({s}) only strings have UTF-8 byte length",
            .{ json.typeName(v), try natives.brief(a, v) },
        );
        return ok(Value.num(@floatFromInt(v.string.len)), k);
    }
    if (eql(u8, name, "fromjson")) {
        if (v != .string) return raise(
            m,
            "{s} ({s}) cannot be parsed as JSON",
            .{ json.typeName(v), try natives.brief(a, v) },
        );
        var r: json.Reader = .{ .a = a, .src = v.string };
        const x = r.next() catch return raise(
            m,
            "{s} (while parsing '{s}')",
            .{ r.message, v.string },
        );
        return ok(x orelse .null, k);
    }
    if (eql(u8, name, "tonumber")) {
        if (v == .number) return ok(v, k);
        if (v != .string) return raise(
            m,
            "{s} ({s}) cannot be parsed as a number",
            .{ json.typeName(v), try natives.brief(a, v) },
        );
        const t = std.mem.trim(u8, v.string, " \t\n\r");
        _ = std.fmt.parseFloat(f64, t) catch return raise(
            m,
            "Cannot parse '{s}' as JSON",
            .{v.string},
        );
        return ok(try json.literal(a, t), k);
    }
    if (eql(u8, name, "ascii_downcase") or eql(u8, name, "ascii_upcase")) {
        if (v != .string) return raise(
            m,
            "{s} ({s}) cannot be {s}",
            .{ json.typeName(v), try natives.brief(a, v), "case-converted" },
        );
        const out = try a.dupe(u8, v.string);
        for (out) |*c| c.* = if (name[6] == 'd') std.ascii.toLower(c.*) else std.ascii.toUpper(c.*);
        return ok(.{ .string = out }, k);
    }
    return call0s(m, name, v, k);
}

fn call0s(m: *Machine, name: Bytes, v: Value, k: ?*const K) Error!Step {
    assert(name.len > 0);
    assert(m.choices.items.len <= eval.max_choices);
    assert(m.next_id > 0);
    const a = m.a;
    const eql = std.mem.eql;
    if (eql(u8, name, "explode")) {
        if (try needString(m, "exploded", v)) |s| return s;
        var out: std.ArrayList(Value) = .empty;
        const view = std.unicode.Utf8View.init(v.string) catch
            return raise(m, "invalid UTF-8", .{});
        var it = view.iterator();
        while (it.nextCodepoint()) |cp| try out.append(a, Value.num(@floatFromInt(cp)));
        return ok(.{ .array = out.items }, k);
    }
    if (eql(u8, name, "implode")) {
        if (v != .array) return raise(m, "Cannot implode {s}", .{json.typeName(v)});
        var out: std.ArrayList(u8) = .empty;
        for (v.array) |x| {
            if (x != .number) return raise(m, "Unicode codepoint must be numeric", .{});
            var buf: [4]u8 = undefined;
            const cp: u21 = @intFromFloat(std.math.clamp(x.number.f, 0, 0x10ffff));
            const n = std.unicode.utf8Encode(cp, &buf) catch
                std.unicode.utf8Encode(0xfffd, &buf) catch 0;
            try out.appendSlice(a, buf[0..n]);
        }
        return ok(.{ .string = out.items }, k);
    }
    if (eql(u8, name, "trim") or eql(u8, name, "ltrim") or eql(u8, name, "rtrim")) {
        if (v != .string) return raise(
            m,
            "{s} ({s}) cannot be trimmed",
            .{ json.typeName(v), try natives.brief(a, v) },
        );
        const ws = " \t\n\r\x0b\x0c";
        const s = switch (name[0]) {
            't' => std.mem.trim(u8, v.string, ws),
            'l' => std.mem.trimStart(u8, v.string, ws),
            else => std.mem.trimEnd(u8, v.string, ws),
        };
        return ok(.{ .string = s }, k);
    }
    return time0(m, name, v, k);
}

fn time0(m: *Machine, name: Bytes, v: Value, k: ?*const K) Error!Step {
    assert(name.len > 0);
    assert(m.choices.items.len <= eval.max_choices);
    assert(m.next_id > 0);
    const a = m.a;
    const eql = std.mem.eql;
    if (eql(u8, name, "gmtime") or eql(u8, name, "localtime")) {
        if (v != .number) return raise(m, "gmtime() requires a number", .{});
        const t = v.number.f;
        const secs = @floor(t);
        // Past this second the year no longer fits C's `struct tm`. A NaN fails this too.
        if (!(@abs(secs) < max_secs)) return raise(m, bad_epoch, .{});
        const c = clock.civil(@intFromFloat(secs));
        const out = try a.alloc(Value, 8);
        assert(out.len == 8);
        const fields = [_]f64{
            @floatFromInt(c.year),    @floatFromInt(c.month - 1), @floatFromInt(c.day),
            @floatFromInt(c.hour),    @floatFromInt(c.minute),
            @as(
                f64,
                @floatFromInt(c.second),
            ) + (t - secs),
            @floatFromInt(c.weekday), @floatFromInt(c.yday),
        };
        for (out, fields) |*o, f| o.* = Value.num(f);
        return ok(.{ .array = out }, k);
    }
    if (eql(u8, name, "mktime")) {
        if (v != .array or v.array.len < 6) return raise(
            m,
            "mktime requires array of 6 numbers",
            .{},
        );
        const secs = epochOf(v.array) orelse
            return raise(m, "mktime requires parsed datetime inputs", .{});
        return ok(Value.num(@floatFromInt(secs)), k);
    }
    return m.compileError("{s}/0 is not defined", .{name});
}

/// The first second whose year less 1900 no longer fits a C int.
const max_secs = 67_768_036_191_676_800;
const bad_epoch = "error converting number of seconds since epoch to datetime";

/// The second since the epoch that a broken-down time names, or null when a part does not
/// fit the C int that jq keeps it in.
fn epochOf(parts: []const Value) ?i64 {
    assert(parts.len >= 6);
    var f: [6]i64 = undefined;
    for (&f, parts[0..6]) |*x, part| {
        x.* = natives.toInt(if (part == .number) part.number.f else 0);
        if (@abs(x.*) > std.math.maxInt(i32)) return null;
    }
    const secs = daysFromCivil(f[0], f[1] + 1, f[2]) * 86400 + f[3] * 3600 + f[4] * 60 + f[5];
    assert(@abs(secs) < 1 << 58);
    return secs;
}

/// Days since 1970-01-01 of a proleptic Gregorian date (Howard Hinnant's algorithm).
fn daysFromCivil(year: i64, month: i64, day: i64) i64 {
    const y = if (month <= 2) year - 1 else year;
    const era = @divFloor(y, 400);
    const yoe = y - era * 400;
    const mp = @mod(month + 9, 12);
    const doy = @divFloor(153 * mp + 2, 5) + day - 1;
    const doe = yoe * 365 + @divFloor(yoe, 4) - @divFloor(yoe, 100) + doy;
    return era * 146097 + doe - 719468;
}

pub fn callN(m: *Machine, name: Bytes, v: Value, args: []const Value, k: ?*const K) Error!Step {
    assert(args.len > 0);
    assert(m.choices.items.len <= eval.max_choices);
    assert(m.next_id > 0);
    const a = m.a;
    const eql = std.mem.eql;
    if (eql(u8, name, "split") and args.len == 1) {
        if (v != .string or args[0] != .string) return raise(
            m,
            "split input and separator must be strings",
            .{},
        );
        return ok(try split(a, v.string, args[0].string), k);
    }
    if (eql(u8, name, "ltrimstr") or eql(u8, name, "rtrimstr")) {
        if (v != .string or args[0] != .string) return ok(v, k);
        const s = v.string;
        const t = args[0].string;
        if (name[0] == 'l' and std.mem.startsWith(u8, s, t)) return ok(
            .{ .string = s[t.len..] },
            k,
        );
        if (name[0] == 'r' and std.mem.endsWith(u8, s, t)) return ok(
            .{ .string = s[0 .. s.len - t.len] },
            k,
        );
        return ok(v, k);
    }
    if (eql(u8, name, "startswith") or eql(u8, name, "endswith")) {
        if (v != .string or args[0] != .string) return raise(
            m,
            "{s}() requires string inputs",
            .{name},
        );
        const r = if (name[0] == 's') std.mem.startsWith(
            u8,
            v.string,
            args[0].string,
        ) else std.mem.endsWith(u8, v.string, args[0].string);
        return ok(Value.boolean(r), k);
    }
    if (eql(u8, name, "indices")) return indices(m, v, args[0], k);
    if (eql(u8, name, "strftime") or eql(
        u8,
        name,
        "strflocaltime",
    )) return strftime(m, v, args[0], k);
    if (eql(u8, name, "strptime")) return strptime(m, v, args[0], k);
    if (eql(u8, name, "_match_impl")) return matchImpl(m, v, args, k);
    if (eql(u8, name, "halt_error")) {
        const text = if (v == .string) v.string else try std.mem.concat(
            a,
            u8,
            &.{ try json.stringify(a, v), "\n" },
        );
        m.host.message(m.host.context, text);
        m.halt_status = @intCast(
            natives.toInt(if (args[0] == .number) args[0].number.f else 5) & 0xff,
        );
        return error.Halt;
    }
    return m.compileError("{s}/{d} is not defined", .{ name, args.len });
}

fn indices(m: *Machine, v: Value, i: Value, k: ?*const K) Error!Step {
    assert(m.choices.items.len <= eval.max_choices);
    assert(m.next_id > 0);
    const a = m.a;
    if (v == .null) return ok(.null, k);
    var out: std.ArrayList(Value) = .empty;
    if (v == .string and i == .string) {
        if (i.string.len == 0) return ok(.null, k);
        var at: u32 = 0;
        while (std.mem.findPos(u8, v.string, at, i.string)) |p| {
            try out.append(a, Value.num(@floatFromInt(count(v.string[0..p]))));
            at = @intCast(p + 1);
            assert(at <= v.string.len);
        }
        return ok(.{ .array = out.items }, k);
    }
    if (v == .array) {
        const sub: []const Value = if (i == .array) i.array else &.{i};
        const r = try natives.index(a, v, .{ .array = sub });
        return switch (r) {
            .ok => |x| ok(x, k),
            .err => |e| Machine.raiseStep(e),
        };
    }
    return raise(
        m,
        "Cannot determine indices of {s} in {s}",
        .{ json.typeName(i), json.typeName(v) },
    );
}

fn strftime(m: *Machine, v: Value, f: Value, k: ?*const K) Error!Step {
    assert(m.choices.items.len <= eval.max_choices);
    assert(m.next_id > 0);
    if (f != .string) return raise(m, "strftime/1 requires a string format", .{});
    const epoch: i64 = switch (v) {
        .number => |n| blk: {
            if (!(@abs(@floor(n.f)) < max_secs)) return raise(m, bad_epoch, .{});
            break :blk natives.toInt(@floor(n.f));
        },
        .array => |xs| blk: {
            if (xs.len < 6) return raise(m, "strftime/1 requires parsed datetime inputs", .{});
            break :blk epochOf(xs) orelse
                return raise(m, "strftime/1 requires parsed datetime inputs", .{});
        },
        else => return raise(m, "strftime/1 requires parsed datetime inputs", .{}),
    };
    var out: std.ArrayList(u8) = .empty;
    try clock.strftime(m.a, &out, f.string, epoch);
    return ok(.{ .string = out.items }, k);
}

/// Parses a time with a strptime format of the common conversions into jq's broken-down
/// time array.
fn strptime(m: *Machine, v: Value, f: Value, k: ?*const K) Error!Step {
    assert(m.choices.items.len <= eval.max_choices);
    assert(m.next_id > 0);
    if (v != .string or f != .string) return raise(
        m,
        "strptime/1 requires string inputs and arguments",
        .{},
    );
    var p: [6]i64 = .{ 1900, 0, 1, 0, 0, 0 };
    const s = v.string;
    const fmt = f.string;
    assert(s.len <= max_len);
    var i: u32 = 0;
    var j: u32 = 0;
    while (j < fmt.len) : (j += 1) {
        if (fmt[j] != '%' or j + 1 >= fmt.len) {
            if (i >= s.len or s[i] != fmt[j]) return raise(
                m,
                "date \"{s}\" does not match format \"{s}\"",
                .{ s, fmt },
            );
            i += 1;
            continue;
        }
        j += 1;
        const width: u32 = if (fmt[j] == 'Y') 4 else 2;
        assert(width >= 2);
        const slot: ?u32 = switch (fmt[j]) {
            'Y' => 0,
            'm' => 1,
            'd' => 2,
            'H' => 3,
            'M' => 4,
            'S' => 5,
            else => null,
        };
        if (fmt[j] == 'Z' or fmt[j] == 'z') {
            while (i < s.len and (std.ascii.isAlphanumeric(
                s[i],
            ) or s[i] == '+' or s[i] == '-')) i += 1;
            continue;
        }
        const at = slot orelse return raise(
            m,
            "strptime/1: unsupported conversion %{c}",
            .{fmt[j]},
        );
        const start = i;
        while (i < s.len and i - start < width and std.ascii.isDigit(s[i])) i += 1;
        if (i == start) return raise(m, "date \"{s}\" does not match format \"{s}\"", .{ s, fmt });
        p[at] = std.fmt.parseInt(i64, s[start..i], 10) catch 0;
    }
    if (i != s.len) return raise(m, "date \"{s}\" does not match format \"{s}\"", .{ s, fmt });
    const days = daysFromCivil(p[0], p[1], p[2]);
    const c = clock.civil(days * 86400);
    const out = try m.a.alloc(Value, 8);
    const fields = [_]i64{ p[0], p[1] - 1, p[2], p[3], p[4], p[5], c.weekday, c.yday };
    for (out, fields) |*o, x| o.* = Value.num(@floatFromInt(x));
    return ok(.{ .array = out }, k);
}

/// Rewrites an Oniguruma pattern for `regex.zig`. Returns the pattern and, for each group
/// it keeps, the group's name, or null for an unnamed group, or "" for a hidden one.
fn translate(
    a: Allocator,
    src: Bytes,
    extended: bool,
) Error!struct { text: Bytes, names: []const ?Bytes } {
    assert(src.len <= max_len);
    var out: std.ArrayList(u8) = .empty;
    var names: std.ArrayList(?Bytes) = .empty;
    assert(names.items.len == 0);
    var i: u32 = 0;
    var bracket = false;
    while (i < src.len) : (i += 1) {
        const c = src[i];
        if (extended and !bracket and (c == ' ' or c == '\t' or c == '\n')) continue;
        if (c == '\\' and i + 1 < src.len) {
            const d = src[i + 1];
            i += 1;
            switch (d) {
                'd' => try out.appendSlice(a, if (bracket) "0-9" else "[0-9]"),
                'D' => try out.appendSlice(a, "[^0-9]"),
                'h' => try out.appendSlice(a, "[0-9a-fA-F]"),
                'n' => try out.append(a, '\n'),
                't' => try out.append(a, '\t'),
                else => try out.appendSlice(a, &.{ '\\', d }),
            }
            continue;
        }
        if (bracket) {
            if (c == ']') bracket = false;
            try out.append(a, c);
            continue;
        }
        if (c == '[') {
            bracket = true;
            try out.append(a, c);
            if (i + 1 < src.len and src[i + 1] == '^') {
                i += 1;
                try out.append(a, '^');
            }
            if (i + 1 < src.len and src[i + 1] == ']') {
                i += 1;
                try out.append(a, ']');
            }
            continue;
        }
        if (c == '(' and i + 2 < src.len and src[i + 1] == '?') {
            if (src[i + 2] == ':') {
                try names.append(a, "");
                i += 2;
            } else if (src[i + 2] == '<' or src[i + 2] == 'P') {
                const open = std.mem.findScalarPos(u8, src, i, '<') orelse return error.Limit;
                const close = std.mem.findScalarPos(u8, src, open, '>') orelse return error.Limit;
                assert(close > open);
                try names.append(a, src[open + 1 .. close]);
                i = @intCast(close);
            } else try names.append(a, null);
            try out.append(a, '(');
            continue;
        }
        if (c == '(') try names.append(a, null);
        // Lazy and possessive quantifiers have no POSIX form, so they act greedily.
        if ((c == '?' or c == '+') and i > 0 and (src[i - 1] == '*' or src[i - 1] == '+' or
            src[i - 1] == '?' or src[i - 1] == '}') and out.items.len > 0) continue;
        try out.append(a, c);
    }
    return .{ .text = out.items, .names = names.items };
}

fn matchImpl(m: *Machine, v: Value, args: []const Value, k: ?*const K) Error!Step {
    assert(args.len >= 3);
    assert(m.choices.items.len <= eval.max_choices);
    assert(m.next_id > 0);
    const a = m.a;
    if (v != .string) return raise(
        m,
        "{s} ({s}) cannot be matched, as it is not a string",
        .{ json.typeName(v), try natives.brief(a, v) },
    );
    if (args[0] != .string) return raise(
        m,
        "{s} ({s}) cannot be matched, as it is not a string",
        .{ json.typeName(args[0]), try natives.brief(a, args[0]) },
    );
    const flags = if (args[1] == .string) args[1].string else "";
    const test_mode = args[2].truthy();
    const global = std.mem.findScalar(u8, flags, 'g') != null;
    const fold = std.mem.findScalar(u8, flags, 'i') != null;
    const skip_empty = std.mem.findScalar(u8, flags, 'n') != null;
    const tr = translate(a, args[0].string, std.mem.findScalar(u8, flags, 'x') != null) catch
        return raise(m, "{s} (at offset 0) is not a valid regex", .{args[0].string});
    const re = regex.compile(a, tr.text, fold) catch
        return raise(m, "{s} (at offset 0) is not a valid regex", .{args[0].string});
    const s = v.string;
    var matches: std.ArrayList(Value) = .empty;
    var from: u32 = 0;
    while (from <= s.len) {
        const groups = (regex.searchAt(a, re, s, from) catch return raise(
            m,
            "regex too complex",
            .{},
        )) orelse break;
        const g0 = groups[0].?;
        assert(g0.start <= g0.end);
        if (test_mode) return ok(.true, k);
        if (!(skip_empty and g0.start == g0.end)) try matches.append(
            a,
            try matchObject(a, s, groups, tr.names),
        );
        if (!global) break;
        from = if (g0.end > g0.start) g0.end else g0.end + 1;
    }
    if (test_mode) return ok(.false, k);
    return ok(.{ .array = matches.items }, k);
}

fn matchObject(
    a: Allocator,
    s: Bytes,
    groups: []const ?regex.Span,
    names: []const ?Bytes,
) Error!Value {
    assert(s.len <= max_len);
    assert(groups.len <= max_len);
    var caps: std.ArrayList(Value) = .empty;
    for (groups[1..], 0..) |g, k| {
        const name: ?Bytes = if (k < names.len) names[k] else null;
        if (name) |n| if (n.len == 0) continue;
        const pairs = try a.alloc(json.Pair, 4);
        if (g) |span| {
            pairs[0] = .{
                .key = "offset",
                .value = Value.num(@floatFromInt(count(s[0..span.start]))),
            };
            pairs[1] = .{
                .key = "length",
                .value = Value.num(@floatFromInt(count(s[span.start..span.end]))),
            };
            pairs[2] = .{ .key = "string", .value = .{ .string = s[span.start..span.end] } };
        } else {
            pairs[0] = .{ .key = "offset", .value = Value.num(-1) };
            pairs[1] = .{ .key = "length", .value = Value.num(0) };
            pairs[2] = .{ .key = "string", .value = .null };
        }
        pairs[3] = .{ .key = "name", .value = if (name) |n| .{ .string = n } else .null };
        try caps.append(a, .{ .object = pairs });
    }
    const g0 = groups[0].?;
    assert(g0.end <= s.len);
    const pairs = try a.alloc(json.Pair, 4);
    pairs[0] = .{ .key = "offset", .value = Value.num(@floatFromInt(count(s[0..g0.start]))) };
    pairs[1] = .{ .key = "length", .value = Value.num(@floatFromInt(count(s[g0.start..g0.end]))) };
    pairs[2] = .{ .key = "string", .value = .{ .string = s[g0.start..g0.end] } };
    pairs[3] = .{ .key = "captures", .value = .{ .array = caps.items } };
    return .{ .object = pairs };
}

/// Applies a `@format` to a value. Returns null for an unknown format.
pub fn format(a: Allocator, name: Bytes, v: Value) Error!?Value {
    assert(name.len > 0);
    assert(name.len <= max_len);
    const eql = std.mem.eql;
    if (eql(u8, name, "text")) return .{ .string = try natives.tostring(a, v) };
    if (eql(u8, name, "json")) return .{ .string = try json.stringify(a, v) };
    if (eql(u8, name, "csv") or eql(u8, name, "tsv")) return .{
        .string = try row(a, v, name[0] == 'c'),
    };
    if (eql(u8, name, "sh")) return .{ .string = try shell(a, v) };
    const s = try natives.tostring(a, v);
    var out: std.ArrayList(u8) = .empty;
    if (eql(u8, name, "html")) {
        for (s) |c| try out.appendSlice(a, switch (c) {
            '<' => "&lt;",
            '>' => "&gt;",
            '&' => "&amp;",
            '\'' => "&apos;",
            '"' => "&quot;",
            else => &.{c},
        });
    } else if (eql(u8, name, "uri")) {
        for (s) |c| {
            if (std.ascii.isAlphanumeric(c) or c == '-' or c == '_' or c == '.' or c == '~') {
                try out.append(a, c);
                assert(out.items.len > 0);
            } else try out.print(a, "%{X:0>2}", .{c});
        }
    } else if (eql(u8, name, "base64")) {
        const enc = std.base64.standard.Encoder;
        const buf = try a.alloc(u8, enc.calcSize(s.len));
        return .{ .string = enc.encode(buf, s) };
    } else if (eql(u8, name, "base64d")) {
        const trimmed = std.mem.trimEnd(u8, s, "=");
        const dec = std.base64.standard_no_pad.Decoder;
        const size = dec.calcSizeForSlice(trimmed) catch return .{ .string = s };
        const buf = try a.alloc(u8, size);
        dec.decode(buf, trimmed) catch return .{ .string = s };
        return .{ .string = buf };
    } else return null;
    return .{ .string = out.items };
}

fn row(a: Allocator, v: Value, csv: bool) Error!Bytes {
    var out: std.ArrayList(u8) = .empty;
    assert(out.items.len == 0);
    if (v != .array) return natives.tostring(a, v);
    for (v.array, 0..) |x, k| {
        if (k > 0) try out.append(a, if (csv) ',' else '\t');
        switch (x) {
            .null => {},
            .true => try out.appendSlice(a, "true"),
            .false => try out.appendSlice(a, "false"),
            .number => |n| try out.appendSlice(a, try json.numberText(a, n)),
            .string => |s| if (csv) {
                try out.append(a, '"');
                assert(out.items.len > 0);
                assert(out.items.len > 0);
                for (s) |c| if (c == '"') try out.appendSlice(a, "\"\"") else try out.append(a, c);
                try out.append(a, '"');
            } else for (s) |c| try out.appendSlice(a, switch (c) {
                '\t' => "\\t",
                '\n' => "\\n",
                '\r' => "\\r",
                '\\' => "\\\\",
                else => &.{c},
            }),
            else => {},
        }
    }
    return out.items;
}

fn shell(a: Allocator, v: Value) Error!Bytes {
    const items: []const Value = if (v == .array) v.array else &.{v};
    assert(items.len <= max_len);
    var out: std.ArrayList(u8) = .empty;
    for (items, 0..) |x, k| {
        if (k > 0) try out.append(a, ' ');
        if (x == .string) {
            try out.append(a, '\'');
            assert(out.items.len > 0);
            for (x.string) |c| if (c == '\'') try out.appendSlice(
                a,
                "'\\''",
            ) else try out.append(a, c);
            try out.append(a, '\'');
        } else try out.appendSlice(a, try json.stringify(a, x));
    }
    return out.items;
}
