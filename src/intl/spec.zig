//! Option lists, the text between the JavaScript surface (`src/lib/intl/native.js`) and the
//! formatters. A list is `name U+0002 value` pairs joined by U+0001. A raw list holds the
//! options a constructor read, in ECMA-402 order. A resolved list holds the resolved options:
//! a string, a number (`#12`), a boolean (`!t`, `!f`) or a list (`@a,b`). A name that starts
//! with `@` stays out of resolvedOptions.

const std = @import("std");
const assert = std.debug.assert;

const Writer = std.Io.Writer;

pub const Fault = error{ Range, Type, NoSpace };

/// The message of a refusal, which the surface throws as a RangeError or TypeError.
pub const Ctx = struct {
    buf: [640]u8 = undefined,
    msg: []const u8 = "",

    pub fn range(c: *Ctx, comptime fmt: []const u8, args: anytype) Fault {
        c.msg = std.fmt.bufPrint(&c.buf, fmt, args) catch c.buf[0..];
        assert(c.msg.len <= c.buf.len);
        return error.Range;
    }

    pub fn typeError(c: *Ctx, comptime fmt: []const u8, args: anytype) Fault {
        c.msg = std.fmt.bufPrint(&c.buf, fmt, args) catch c.buf[0..];
        assert(c.msg.len <= c.buf.len);
        return error.Type;
    }
};

pub const Spec = struct {
    text: []const u8,

    /// The value of the last pair named `name`. A later pair overrides an earlier one.
    pub fn get(s: Spec, name: []const u8) ?[]const u8 {
        var found: ?[]const u8 = null;
        var it = std.mem.splitScalar(u8, s.text, 1);
        var count: u32 = 0;
        while (it.next()) |pair| : (count += 1) {
            const mid = std.mem.indexOfScalar(u8, pair, 2) orelse continue;
            if (std.mem.eql(u8, pair[0..mid], name)) found = pair[mid + 1 ..];
        }
        assert(count <= s.text.len + 1);
        return found;
    }

    /// The value of `name` as a resolved string (`@`-prefixed names included).
    pub fn str(s: Spec, name: []const u8, default: []const u8) []const u8 {
        const v = s.get(name) orelse return default;
        assert(v.len < s.text.len);
        return v;
    }

    /// A resolved number (`#12`), or `default`.
    pub fn int(s: Spec, name: []const u8, default: u32) u32 {
        const v = s.get(name) orelse return default;
        const digits = if (v.len > 0 and v[0] == '#') v[1..] else v;
        return std.fmt.parseInt(u32, digits, 10) catch default;
    }

    pub fn has(s: Spec, name: []const u8) bool {
        return s.get(name) != null;
    }

    /// GetOption with a list of values: the value, `default` when absent, or V8's RangeError.
    pub fn choose(s: Spec, c: *Ctx, name: []const u8, values: []const []const u8, default: []const u8, ctor: []const u8) Fault![]const u8 {
        const v = s.get(name) orelse return default;
        for (values) |x| if (std.mem.eql(u8, x, v)) return x;
        return c.range("Value {s} out of range for {s} options property {s}", .{ v, ctor, name });
    }
};

/// A resolved list under construction.
pub const Out = struct {
    w: *Writer,
    first: bool = true,

    pub fn put(o: *Out, name: []const u8, value: []const u8) Fault!void {
        if (!o.first) o.w.writeByte(1) catch return error.NoSpace;
        o.first = false;
        o.w.print("{s}\x02{s}", .{ name, value }) catch return error.NoSpace;
    }

    pub fn num(o: *Out, name: []const u8, value: u32) Fault!void {
        var buf: [16]u8 = undefined;
        const text = std.fmt.bufPrint(&buf, "#{d}", .{value}) catch unreachable;
        try o.put(name, text);
    }
};

/// The first subtag of a tag.
pub fn language(tag: []const u8) []const u8 {
    const end = std.mem.indexOfScalar(u8, tag, '-') orelse tag.len;
    return tag[0..end];
}

/// A tag without its extensions (en-u-nu-thai is en).
pub fn baseLocale(tag: []const u8) []const u8 {
    var it = std.mem.splitScalar(u8, tag, '-');
    var end: u32 = 0;
    var first = true;
    while (it.next()) |p| {
        if (!first and p.len == 1) break;
        const len: u32 = @intCast(p.len);
        end = if (first) len else end + 1 + len;
        first = false;
    }
    assert(end <= tag.len);
    return tag[0..end];
}

/// The value of u extension keyword `key` in `tag`, if any.
pub fn keyword(tag: []const u8, key: []const u8) ?[]const u8 {
    var it = std.mem.splitScalar(u8, tag, '-');
    var in_u = false;
    var found: ?u32 = null;
    var at: u32 = 0;
    while (it.next()) |p| : (at += @as(u32, @intCast(p.len)) + 1) {
        if (p.len == 1) {
            if (found) |f| return valueEnd(tag, f, at);
            // Subtags after -x- are private use, so a -u- there starts no extension.
            if (std.ascii.eqlIgnoreCase(p, "x")) return null;
            in_u = std.ascii.eqlIgnoreCase(p, "u");
            continue;
        }
        if (!in_u) continue;
        if (p.len == 2) {
            if (found) |f| return valueEnd(tag, f, at);
            if (std.ascii.eqlIgnoreCase(p, key)) found = at + 3;
        }
    }
    if (found) |f| return valueEnd(tag, f, @as(u32, @intCast(tag.len)) + 1);
    return null;
}

fn valueEnd(tag: []const u8, start: u32, next: u32) []const u8 {
    const end = next - 1;
    if (start > end or start > tag.len) return "";
    return tag[start..end];
}
