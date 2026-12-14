//! Python value operations for PY-000 bytecode. Results borrow the machine arena.
//! Integers stop at i64. String offsets count Unicode scalars, but case conversion
//! and whitespace rules cover ASCII only. Primitives reserve fuel before expansion.

const std = @import("std");
const values = @import("value.zig");
const Value = values.Value;
const Error = values.Error;
const assert = std.debug.assert;
const max_bytes = 1 << 20;
const max_items = 1 << 16;
const spaces = " \t\r\n\x0b\x0c";

fn eq(x: []const u8, y: []const u8) bool {
    return std.mem.eql(u8, x, y);
}

fn integer(a: Value) Error!i64 {
    return switch (a) {
        .int => a.int,
        .boolean => @intFromBool(a.boolean),
        else => error.TypeError,
    };
}

fn number(a: Value) Error!f64 {
    return if (a == .float) a.float else @floatFromInt(try integer(a));
}

fn string(a: Value) Error![]const u8 {
    return if (a == .str) a.str else error.TypeError;
}

pub fn truth(a: Value) bool {
    return switch (a) {
        .none => false,
        .boolean => a.boolean,
        .int => a.int != 0,
        .float => a.float != 0,
        .str => a.str.len != 0,
        .list => a.list.len != 0,
        .dict => a.dict.len != 0,
        .range => |r| if (r.step > 0) r.start < r.stop else r.step < 0 and r.start > r.stop,
        else => true,
    };
}

fn rangeSize(r: values.Range) Error!i128 {
    if (r.step == 0) return error.ValueError;
    const distance = @as(i128, r.stop) - r.start;
    const span = if (r.step > 0) distance else -distance;
    if (span <= 0) return 0;
    const stride: i128 = @abs(r.step);
    assert(stride > 0);
    return 1 + @divTrunc(span - 1, stride);
}

pub fn len(a: Value) Error!i64 {
    return switch (a) {
        .str => |s| blk: {
            if (s.len > max_bytes) return error.LimitExceeded;
            break :blk @intCast(std.unicode.utf8CountCodepoints(s) catch return error.ValueError);
        },
        .list => std.math.cast(i64, a.list.len) orelse error.OverflowError,
        .dict => std.math.cast(i64, a.dict.len) orelse error.OverflowError,
        .range => std.math.cast(i64, try rangeSize(a.range)) orelse error.OverflowError,
        else => error.TypeError,
    };
}

pub fn index(a: Value, key: Value) Error!Value {
    if (a == .dict) {
        const k = try string(key);
        if (a.dict.len > max_items) return error.LimitExceeded;
        var budget: u64 = max_bytes;
        for (a.dict) |entry| {
            if (entry.key.len != k.len) continue;
            if (k.len > budget) return error.LimitExceeded;
            budget -= k.len;
            if (eq(k, entry.key)) return entry.value;
        }
        return error.KeyError;
    }
    const n: i128 = if (a == .range) try rangeSize(a.range) else try len(a);
    const offset = try integer(key);
    const i = if (offset < 0) n + offset else offset;
    if (i < 0 or i >= n) return error.IndexError;
    switch (a) {
        .range => |r| return .{ .int = @intCast(r.start + i * r.step) },
        .list => return a.list[@intCast(i)],
        .str => |s| {
            var it = std.unicode.Utf8View.initUnchecked(s).iterator();
            for (0..@intCast(i)) |_| _ = it.nextCodepointSlice();
            return .{ .str = it.nextCodepointSlice().? };
        },
        else => return error.TypeError,
    }
}

pub fn unary(op: []const u8, a: Value) Error!Value {
    if (eq(op, "not")) return .{ .boolean = !truth(a) };
    const minus = eq(op, "-");
    if (!minus and !eq(op, "+")) return error.TypeError;
    if (a == .float) return .{ .float = if (minus) -a.float else a.float };
    const x = try integer(a);
    if (minus and x == std.math.minInt(i64)) return error.OverflowError;
    return .{ .int = if (minus) -x else x };
}

fn arithmetic(op: []const u8, a: Value, b: Value) Error!Value {
    const power = eq(op, "**");
    if (a == .float or b == .float or eq(op, "/") or (power and try number(b) < 0)) {
        const x = try number(a);
        const y = try number(b);
        if (eq(op, "+")) return .{ .float = x + y };
        if (eq(op, "-")) return .{ .float = x - y };
        if (eq(op, "*")) return .{ .float = x * y };
        if (power) {
            if (x == 0 and y < 0) return error.ZeroDivisionError;
            if (x < 0 and @trunc(y) != y) return error.ValueError;
            const result = std.math.pow(f64, x, y);
            if (std.math.isInf(result) and std.math.isFinite(x)) return error.OverflowError;
            return .{ .float = result };
        }
        if (y == 0) return error.ZeroDivisionError;
        if (eq(op, "/")) return .{ .float = x / y };
        if (eq(op, "//") or eq(op, "%")) {
            // The rounded quotient can hide a remainder, as in 1.0 // 0.1.
            var rem = @rem(x, y);
            var div = (x - rem) / y;
            if (rem == 0) {
                rem = std.math.copysign(@as(f64, 0), y);
            } else if ((rem < 0) != (y < 0)) {
                rem += y;
                div -= 1;
            }
            if (eq(op, "%")) return .{ .float = rem };
            if (div == 0) return .{ .float = std.math.copysign(div, x / y) };
            return .{ .float = @round(div) };
        }
        return error.TypeError;
    }
    const x = try integer(a);
    const y = try integer(b);
    const result: i128 = blk: {
        if (eq(op, "+")) break :blk @as(i128, x) + y;
        if (eq(op, "-")) break :blk @as(i128, x) - y;
        if (eq(op, "*")) break :blk @as(i128, x) * y;
        if (power) {
            assert(y >= 0);
            var base = x;
            var exponent: u64 = @intCast(y);
            var acc: i64 = 1;
            while (exponent != 0) : (exponent >>= 1) {
                if (exponent & 1 != 0)
                    acc = std.math.mul(i64, acc, base) catch return error.OverflowError;
                if (exponent > 1)
                    base = std.math.mul(i64, base, base) catch return error.OverflowError;
            }
            break :blk acc;
        }
        if (y == 0) return error.ZeroDivisionError;
        if (eq(op, "//")) break :blk @divFloor(@as(i128, x), y);
        if (eq(op, "%")) break :blk @mod(@as(i128, x), y);
        return error.TypeError;
    };
    return .{ .int = std.math.cast(i64, result) orelse return error.OverflowError };
}

pub fn sequence(
    ctx: anytype,
    comptime T: type,
    x: []const T,
    y: []const T,
    times: i64,
) Error![]const T {
    const limit = if (T == u8) max_bytes else max_items;
    if (times <= 0 or (x.len == 0 and y.len == 0)) return &.{};
    const n = (x.len +| y.len) *| @as(u64, @intCast(times));
    if (n > limit) return error.LimitExceeded;
    try ctx.charge(n);
    const out = try ctx.alloc.alloc(T, @intCast(n));
    var pos: u32 = 0;
    while (pos < out.len) {
        @memcpy(out[pos..][0..x.len], x);
        pos += @intCast(x.len);
        @memcpy(out[pos..][0..y.len], y);
        pos += @intCast(y.len);
    }
    assert(pos == n);
    return out;
}

fn order(ctx: anytype, a: Value, b: Value) Error!?std.math.Order {
    if (a == .str and b == .str) {
        try ctx.charge(@min(a.str.len, b.str.len));
        return std.mem.order(u8, a.str, b.str);
    }
    if (a != .float and b != .float) return std.math.order(try integer(a), try integer(b));
    const x = try number(a);
    const y = try number(b);
    if (std.math.isNan(x) or std.math.isNan(y)) return null;
    if (x == y and a != .float)
        return std.math.order(@as(i128, try integer(a)), @as(i128, @intFromFloat(y)));
    if (x == y and b != .float)
        return std.math.order(@as(i128, @intFromFloat(x)), @as(i128, try integer(b)));
    return std.math.order(x, y);
}

fn equal(ctx: anytype, a: Value, b: Value) Error!bool {
    const Pair = struct { x: Value, y: Value, pos: u32 = 0 };
    var frames: [32]Pair = undefined;
    var depth: u32 = 1;
    frames[0] = .{ .x = a, .y = b };
    var remaining: u32 = max_items;
    while (depth > 0) {
        if (remaining == 0) return error.LimitExceeded;
        remaining -= 1;
        try ctx.charge(1);
        const pair = &frames[depth - 1];
        const x = pair.x;
        const y = pair.y;
        switch (x) {
            .list, .dict => {
                if (std.meta.activeTag(x) != std.meta.activeTag(y)) return false;
                const n = try len(x);
                if (n != try len(y)) return false;
                const i = pair.pos;
                if (i < n) {
                    if (depth == frames.len) return error.LimitExceeded;
                    pair.pos += 1;
                    if (x == .list) {
                        frames[depth] = .{ .x = x.list[i], .y = y.list[i] };
                    } else {
                        try ctx.charge(y.dict.len);
                        const entry = x.dict[i];
                        const value = index(y, .{ .str = entry.key }) catch |err| switch (err) {
                            error.KeyError => return false,
                            else => return err,
                        };
                        frames[depth] = .{ .x = entry.value, .y = value };
                    }
                    depth += 1;
                    continue;
                }
            },
            .none => if (y != .none) return false,
            .file => if (y != .file or x.file != y.file) return false,
            .function => if (y != .function or x.function != y.function) return false,
            .range => |r| {
                if (y != .range) return false;
                const n = try rangeSize(r);
                if (n != try rangeSize(y.range)) return false;
                if (n > 0 and r.start != y.range.start) return false;
                if (n > 1 and r.step != y.range.step) return false;
            },
            else => {
                const cmp = order(ctx, x, y) catch |err| switch (err) {
                    error.TypeError => return false,
                    else => return err,
                };
                if (cmp != .eq) return false;
            },
        }
        depth -= 1;
    }
    return true;
}

// A repetitive input can force a full comparison at each search position.
fn chargeSearch(ctx: anytype, text: []const u8, needle: []const u8) Error!void {
    if (text.len > max_bytes) return error.LimitExceeded;
    if (needle.len > text.len or needle.len <= 1) return;
    const work = @as(u64, text.len - needle.len + 1) * (needle.len - 1);
    if (work > 16 * max_bytes) return error.LimitExceeded;
    try ctx.charge(work);
}

fn contains(ctx: anytype, a: Value, b: Value) Error!bool {
    switch (b) {
        .str => |s| {
            try ctx.charge(s.len);
            const needle = try string(a);
            try chargeSearch(ctx, s, needle);
            return std.mem.find(u8, s, needle) != null;
        },
        .list => |list| {
            if (list.len > max_items) return error.LimitExceeded;
            for (list) |item| if (try equal(ctx, a, item)) return true;
            return false;
        },
        .dict => |entries| {
            try ctx.charge(entries.len);
            _ = index(b, a) catch |err| switch (err) {
                error.KeyError => return false,
                else => return err,
            };
            return true;
        },
        .range => |r| {
            const x = integer(a) catch return false;
            if (r.step == 0) return error.ValueError;
            if (r.step > 0 and (x < r.start or x >= r.stop)) return false;
            if (r.step < 0 and (x > r.start or x <= r.stop)) return false;
            return @rem(@as(i128, x) - r.start, r.step) == 0;
        },
        else => return error.TypeError,
    }
}

pub fn binary(ctx: anytype, op: []const u8, a: Value, b: Value) Error!Value {
    if (eq(op, "and")) return if (truth(a)) b else a;
    if (eq(op, "or")) return if (truth(a)) a else b;
    if (eq(op, "in") or eq(op, "not in"))
        return .{ .boolean = (try contains(ctx, a, b)) == eq(op, "in") };
    if (eq(op, "==") or eq(op, "!="))
        return .{ .boolean = (try equal(ctx, a, b)) == eq(op, "==") };
    if (eq(op, "is") or eq(op, "is not")) {
        const same = switch (a) {
            .none => b == .none,
            .boolean => b == .boolean and a.boolean == b.boolean,
            .file => b == .file and a.file == b.file,
            .list => b == .list and a.list.ptr == b.list.ptr,
            .dict => b == .dict and a.dict.ptr == b.dict.ptr,
            else => false,
        };
        return .{ .boolean = same == eq(op, "is") };
    }
    if (eq(op, "<") or eq(op, ">") or eq(op, "<=") or eq(op, ">=")) {
        const cmp = try order(ctx, a, b) orelse return .{ .boolean = false };
        return .{ .boolean = switch (cmp) {
            .eq => op.len == 2,
            .gt => op[0] == '>',
            .lt => op[0] == '<',
        } };
    }
    if (eq(op, "+")) {
        if (a == .str and b == .str) return .{ .str = try sequence(ctx, u8, a.str, b.str, 1) };
        if (a == .list and b == .list)
            return .{ .list = try sequence(ctx, Value, a.list, b.list, 1) };
    }
    if (eq(op, "*")) {
        const swap = b == .str or b == .list;
        const seq = if (swap) b else a;
        const count = if (swap) a else b;
        if (seq == .str)
            return .{ .str = try sequence(ctx, u8, seq.str, &.{}, try integer(count)) };
        if (seq == .list)
            return .{ .list = try sequence(ctx, Value, seq.list, &.{}, try integer(count)) };
    }
    return arithmetic(op, a, b);
}

const Output = struct {
    bytes: std.ArrayList(u8) = .empty,

    fn put(self: *Output, ctx: anytype, text: []const u8) Error!void {
        assert(self.bytes.items.len <= max_bytes);
        if (text.len > max_bytes - self.bytes.items.len) return error.LimitExceeded;
        try ctx.charge(text.len);
        try self.bytes.appendSlice(ctx.alloc, text);
    }

    fn quoted(self: *Output, ctx: anytype, text: []const u8) Error!void {
        if (text.len > max_bytes) return error.LimitExceeded;
        try ctx.charge(text.len);
        const quote: u8 = if (std.mem.findScalar(u8, text, '\'') != null and
            std.mem.findScalar(u8, text, '"') == null) '"' else '\'';
        try self.put(ctx, &.{quote});
        const hex = "0123456789abcdef";
        var start: u32 = 0;
        for (text, 0..) |c, i| {
            if (c != quote and c != '\\' and c >= 32 and c != 127) continue;
            try self.put(ctx, text[start..i]);
            switch (c) {
                '\n' => try self.put(ctx, "\\n"),
                '\r' => try self.put(ctx, "\\r"),
                '\t' => try self.put(ctx, "\\t"),
                '\\', '\'', '"' => try self.put(ctx, &.{ '\\', c }),
                else => try self.put(ctx, &.{ '\\', 'x', hex[c >> 4], hex[c & 15] }),
            }
            start = @intCast(i + 1);
        }
        try self.put(ctx, text[start..]);
        try self.put(ctx, &.{quote});
    }

    fn scalar(self: *Output, ctx: anytype, a: Value) Error!void {
        var buf: [96]u8 = undefined;
        const text: []const u8 = switch (a) {
            .str => |s| return self.quoted(ctx, s),
            .none => "None",
            .boolean => |v| if (v) "True" else "False",
            .int => |v| std.fmt.bufPrint(&buf, "{d}", .{v}) catch unreachable,
            .float => |v| {
                const magnitude = @abs(v);
                if ((magnitude != 0 and magnitude < 0.0001) or magnitude >= 1e16) {
                    const s = std.fmt.bufPrint(&buf, "{e}", .{v}) catch return error.OverflowError;
                    const i = std.mem.findScalar(u8, s, 'e') orelse return self.put(ctx, s);
                    try self.put(ctx, s[0 .. i + 1]);
                    const neg = s[i + 1] == '-';
                    const exp = s[i + 1 + @as(u32, @intFromBool(neg or s[i + 1] == '+')) ..];
                    try self.put(ctx, if (neg) "-" else "+");
                    if (exp.len < 2) try self.put(ctx, "0");
                    return self.put(ctx, exp);
                }
                const s = std.fmt.bufPrint(&buf, "{d}", .{v}) catch return error.OverflowError;
                try self.put(ctx, s);
                if (std.math.isFinite(v) and std.mem.findScalar(u8, s, '.') == null)
                    try self.put(ctx, ".0");
                return;
            },
            .range => |r| if (r.step == 1)
                std.fmt.bufPrint(&buf, "range({d}, {d})", .{ r.start, r.stop }) catch unreachable
            else
                std.fmt.bufPrint(&buf, "range({d}, {d}, {d})", .{ r.start, r.stop, r.step }) catch
                    unreachable,
            .module => |name| {
                try self.put(ctx, "<module '");
                try self.put(ctx, name);
                return self.put(ctx, "'>");
            },
            .builtin => |name| {
                try self.put(ctx, "<built-in function ");
                try self.put(ctx, name);
                return self.put(ctx, ">");
            },
            .function => "<function>",
            .method, .dict_get => "<bound method>",
            .file => "<file>",
            else => return error.TypeError,
        };
        try self.put(ctx, text);
    }
};

pub fn format(ctx: anytype, a: Value, repr: bool) Error![]const u8 {
    if (a == .str and !repr) return a.str;
    if (a == .int) {
        var buf: [20]u8 = undefined;
        const text = std.fmt.bufPrint(&buf, "{d}", .{a.int}) catch unreachable;
        try ctx.charge(text.len);
        return ctx.alloc.dupe(u8, text);
    }
    const Frame = struct { value: Value, next: u32 = 0 };
    var stack: [32]Frame = undefined;
    var depth: u32 = 0;
    var out: Output = .{};
    var current = a;
    // Each visit writes at least one byte. The output limit also bounds shared subtrees.
    while (true) {
        if (current == .list or current == .dict) {
            if (depth == stack.len) return error.LimitExceeded;
            stack[depth] = .{ .value = current };
            depth += 1;
            try out.put(ctx, if (current == .list) "[" else "{");
        } else try out.scalar(ctx, current);
        while (depth > 0) {
            const frame = &stack[depth - 1];
            const container = frame.value;
            const i = frame.next;
            if (i == try len(container)) {
                try out.put(ctx, if (container == .list) "]" else "}");
                depth -= 1;
                continue;
            }
            if (i != 0) try out.put(ctx, ", ");
            frame.next += 1;
            if (container == .list) {
                current = container.list[i];
            } else {
                const entry = container.dict[i];
                try out.quoted(ctx, entry.key);
                try out.put(ctx, ": ");
                current = entry.value;
            }
            break;
        } else return out.bytes.items;
    }
}

pub fn toInt(a: Value) Error!i64 {
    switch (a) {
        .str => |s| return std.fmt.parseInt(i64, std.mem.trim(u8, s, spaces), 10) catch |err|
            return if (err == error.Overflow) error.OverflowError else error.ValueError,
        .float => |x| {
            if (std.math.isNan(x)) return error.ValueError;
            if (x < -0x1p63 or x >= 0x1p63) return error.OverflowError;
            return @intFromFloat(x);
        },
        else => return integer(a),
    }
}

fn items(ctx: anytype, a: Value) Error![]const Value {
    if (a == .str) try ctx.charge(a.str.len);
    const n = try len(a);
    if (n > max_items) return error.LimitExceeded;
    try ctx.charge(@intCast(n));
    const out = try ctx.alloc.alloc(Value, @intCast(n));
    switch (a) {
        .list => |list| @memcpy(out, list),
        .dict => |dict| for (dict, out) |entry, *v| {
            v.* = .{ .str = entry.key };
        },
        .range => |r| for (out, 0..) |*v, i| {
            v.* = .{ .int = @intCast(r.start + @as(i128, i) * r.step) };
        },
        .str => |s| {
            var it = std.unicode.Utf8View.initUnchecked(s).iterator();
            for (out) |*v| v.* = .{ .str = it.nextCodepointSlice().? };
        },
        else => return error.TypeError,
    }
    return out;
}

fn reduce(ctx: anytype, name: []const u8, args: []const Value) Error!Value {
    const any = eq(name, "any");
    const logical = any or eq(name, "all");
    if (args.len == 0 or (logical and args.len != 1)) return error.TypeError;
    const seq: Value = if (args.len == 1) args[0] else .{ .list = args };
    const list = if (seq == .list) seq.list else try items(ctx, seq);
    if (list.len > max_items) return error.LimitExceeded;
    if (logical) {
        for (list) |v| {
            try ctx.charge(1);
            if (truth(v) == any) return .{ .boolean = any };
        }
        return .{ .boolean = !any };
    }
    if (list.len == 0) return error.ValueError;
    var best = list[0];
    const want: std.math.Order = if (eq(name, "min")) .lt else .gt;
    for (list[1..]) |v| {
        try ctx.charge(1);
        if (try order(ctx, v, best) == want) best = v;
    }
    return best;
}

pub fn builtin(ctx: anytype, name: []const u8, args: []const Value) Error!Value {
    if (eq(name, "range")) {
        if (args.len == 0 or args.len > 3) return error.TypeError;
        const step = if (args.len == 3) try integer(args[2]) else 1;
        if (step == 0) return error.ValueError;
        return .{ .range = .{
            .start = if (args.len > 1) try integer(args[0]) else 0,
            .stop = try integer(args[@intFromBool(args.len > 1)]),
            .step = step,
        } };
    }
    if (eq(name, "min") or eq(name, "max") or eq(name, "all") or eq(name, "any"))
        return reduce(ctx, name, args);
    if (eq(name, "pow") and args.len == 2) return binary(ctx, "**", args[0], args[1]);
    if (args.len == 0) {
        if (eq(name, "list")) return .{ .list = &.{} };
        if (eq(name, "dict")) return .{ .dict = &.{} };
        if (eq(name, "int")) return .{ .int = 0 };
        if (eq(name, "float")) return .{ .float = 0 };
        if (eq(name, "bool")) return .{ .boolean = false };
        if (eq(name, "str")) return .{ .str = "" };
    }
    if (args.len != 1) return error.TypeError;
    const a = args[0];
    if (eq(name, "bool")) return .{ .boolean = truth(a) };
    if (eq(name, "str") or eq(name, "repr"))
        return .{ .str = try format(ctx, a, eq(name, "repr")) };
    if (eq(name, "list")) return .{ .list = try items(ctx, a) };
    if (a == .str) {
        if (a.str.len > max_bytes) return error.LimitExceeded;
        try ctx.charge(a.str.len);
    }
    if (eq(name, "len")) return .{ .int = try len(a) };
    if (eq(name, "int")) return .{ .int = try toInt(a) };
    if (eq(name, "float")) {
        if (a != .str) return .{ .float = try number(a) };
        const s = std.mem.trim(u8, a.str, spaces);
        return .{ .float = std.fmt.parseFloat(f64, s) catch return error.ValueError };
    }
    if (eq(name, "abs")) {
        if (a == .float) return .{ .float = @abs(a.float) };
        return unary(if (try integer(a) < 0) "-" else "+", a);
    }
    if (eq(name, "pow")) return error.TypeError;
    return error.NameError;
}

fn split(ctx: anytype, text: []const u8, args: []const Value, lines: bool) Error!Value {
    if (args.len > 2 or (lines and args.len > 0)) return error.TypeError;
    const whitespace = !lines and (args.len == 0 or args[0] == .none);
    const sep = if (whitespace or lines) "" else try string(args[0]);
    if (!whitespace and !lines and sep.len == 0) return error.ValueError;
    try chargeSearch(ctx, text, sep);
    const limit = if (args.len == 2) try integer(args[1]) else -1;
    var parts: std.ArrayList(Value) = .empty;
    var rest = text;
    while (true) {
        if (whitespace) rest = std.mem.trimStart(u8, rest, spaces);
        if (rest.len == 0 and (lines or whitespace)) break;
        if (parts.items.len == max_items) return error.LimitExceeded;
        try ctx.charge(1);
        const end = blk: {
            if (limit == parts.items.len) break :blk rest.len;
            if (lines) break :blk std.mem.findAny(u8, rest, "\r\n") orelse rest.len;
            if (whitespace) break :blk std.mem.findAny(u8, rest, spaces) orelse rest.len;
            break :blk std.mem.find(u8, rest, sep) orelse rest.len;
        };
        try parts.append(ctx.alloc, .{ .str = rest[0..end] });
        if (end == rest.len) break;
        const crlf = lines and std.mem.startsWith(u8, rest[end..], "\r\n");
        const width = if (crlf) 2 else @max(1, sep.len);
        assert(end + width <= rest.len);
        rest = rest[end + width ..];
    }
    return .{ .list = parts.items };
}

fn replace(ctx: anytype, s: []const u8, args: []const Value) Error!Value {
    if (args.len < 2 or args.len > 3) return error.TypeError;
    const needle = try string(args[0]);
    const replacement = try string(args[1]);
    const limit = if (args.len == 3) try integer(args[2]) else -1;
    try chargeSearch(ctx, s, needle);
    var out: Output = .{};
    var rest = s;
    var count: u32 = 0;
    if (needle.len == 0) {
        const view = std.unicode.Utf8View.init(s) catch return error.ValueError;
        var it = view.iterator();
        while (count != limit) : (count += 1) {
            try out.put(ctx, replacement);
            const c = it.nextCodepointSlice() orelse break;
            try out.put(ctx, c);
            rest = rest[c.len..];
        }
    } else {
        while (count != limit) : (count += 1) {
            const i = std.mem.find(u8, rest, needle) orelse break;
            try out.put(ctx, rest[0..i]);
            try out.put(ctx, replacement);
            rest = rest[i + needle.len ..];
        }
    }
    try out.put(ctx, rest);
    return .{ .str = out.bytes.items };
}

fn join(ctx: anytype, sep: []const u8, a: Value) Error!Value {
    const list = if (a == .list) a.list else try items(ctx, a);
    if (list.len > max_items) return error.LimitExceeded;
    try ctx.charge(list.len);
    var out: Output = .{};
    for (list, 0..) |v, i| {
        if (i != 0) try out.put(ctx, sep);
        try out.put(ctx, try string(v));
    }
    return .{ .str = out.bytes.items };
}

fn lookup(ctx: anytype, s: []const u8, name: []const u8, args: []const Value) Error!Value {
    if (!eq(name, "join") and !eq(name, "startswith") and !eq(name, "endswith") and
        !eq(name, "count") and !eq(name, "find") and !eq(name, "index"))
        return error.AttributeError;
    if (args.len != 1) return error.TypeError;
    if (eq(name, "join")) return join(ctx, s, args[0]);
    const needle = try string(args[0]);
    if (eq(name, "startswith")) return .{ .boolean = std.mem.startsWith(u8, s, needle) };
    if (eq(name, "endswith")) return .{ .boolean = std.mem.endsWith(u8, s, needle) };
    try chargeSearch(ctx, s, needle);
    if (eq(name, "count")) {
        if (needle.len == 0) return .{ .int = 1 + try len(.{ .str = s }) };
        return .{ .int = @intCast(std.mem.count(u8, s, needle)) };
    }
    if (std.mem.find(u8, s, needle)) |pos|
        return .{ .int = try len(.{ .str = s[0..pos] }) };
    if (eq(name, "index")) return error.ValueError;
    return .{ .int = -1 };
}

pub fn method(ctx: anytype, a: Value, name: []const u8, args: []const Value) Error!Value {
    if (a == .dict and eq(name, "get")) {
        if (args.len == 0 or args.len > 2) return error.TypeError;
        try ctx.charge(a.dict.len);
        return index(a, args[0]) catch |err| switch (err) {
            error.KeyError => if (args.len == 2) args[1] else .none,
            else => return err,
        };
    }
    if (a != .str) return error.AttributeError;
    const s = a.str;
    if (s.len > max_bytes) return error.LimitExceeded;
    try ctx.charge(s.len);
    if (eq(name, "split") or eq(name, "splitlines"))
        return split(ctx, s, args, eq(name, "splitlines"));
    if (eq(name, "replace")) return replace(ctx, s, args);
    if (eq(name, "strip") or eq(name, "lstrip") or eq(name, "rstrip")) {
        if (args.len > 1) return error.TypeError;
        const chars = if (args.len == 0 or args[0] == .none) spaces else try string(args[0]);
        if (chars.len > max_bytes) return error.LimitExceeded;
        try ctx.charge(chars.len);
        var remove: [128]bool = @splat(false);
        for (chars) |c| {
            if (c >= remove.len) return error.ValueError;
            remove[c] = true;
        }
        var rest = s;
        if (!eq(name, "rstrip")) {
            while (rest.len != 0 and rest[0] < 128 and remove[rest[0]]) rest = rest[1..];
        }
        if (!eq(name, "lstrip")) {
            while (rest.len != 0) {
                const last = rest[rest.len - 1];
                if (last >= 128 or !remove[last]) break;
                rest = rest[0 .. rest.len - 1];
            }
        }
        return .{ .str = rest };
    }
    if (eq(name, "lower") or eq(name, "upper")) {
        if (args.len != 0) return error.TypeError;
        const out = try ctx.alloc.alloc(u8, s.len);
        const lower = eq(name, "lower");
        for (s, out) |c, *dest| dest.* = if (lower) std.ascii.toLower(c) else std.ascii.toUpper(c);
        return .{ .str = out };
    }
    return lookup(ctx, s, name, args);
}
