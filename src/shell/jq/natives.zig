//! jq's builtins written in Zig, as jq 1.7.1 defines them (src/builtin.c): arithmetic and
//! comparison, indexing, paths, destructuring, and the functions the prelude builds on.
//! Each takes its arguments as values, the cartesian product of their outputs. Nested
//! values are walked with explicit stacks.
const std = @import("std");
const assert = std.debug.assert;
/// The longest slice the jq machine holds: its offsets and lengths fit in 32 bits.
const max_len = std.math.maxInt(u32);
const Allocator = std.mem.Allocator;
const Bytes = []const u8;
const json = @import("json.zig");
const parse = @import("parse.zig");
const eval = @import("eval.zig");
const strings = @import("strings.zig");
const Value = json.Value;
const Machine = eval.Machine;
const Step = Machine.Step;
const Item = eval.Item;
const K = eval.K;
const Error = eval.Error;

pub const Result = union(enum) { ok: Value, err: Value };

fn err(a: Allocator, comptime fmt: []const u8, args: anytype) Error!Result {
    assert(fmt.len > 0);
    return .{ .err = .{ .string = try a.print(fmt, args) } };
}

/// jq's short rendering of a value in an error message, cut at 11 bytes.
pub fn brief(a: Allocator, v: Value) Error!Bytes {
    const s = try json.stringify(a, v);
    assert(s.len > 0);
    if (s.len <= 11) return s;
    assert(s.len > 11);
    return std.mem.concat(a, u8, &.{ s[0..10], "..." });
}

pub fn paren(a: Allocator, v: Value) Error!Bytes {
    return a.print(" ({s})", .{try brief(a, v)});
}

fn typeOrder(v: Value) u8 {
    return switch (v) {
        .null => 0,
        .false => 1,
        .true => 2,
        .number => 3,
        .string => 4,
        .array => 5,
        .object => 6,
    };
}

/// Orders two values as jq sorts them: by type, then by value, arrays element by element and
/// objects by their sorted keys and then their values.
/// The order of two values when neither holds others, or null when one is a container.
fn scalarOrder(x: Value, y: Value) ?i32 {
    const tx = typeOrder(x);
    const ty = typeOrder(y);
    assert(tx <= 6);
    if (tx != ty) return if (tx < ty) -1 else 1;
    return switch (x) {
        .number => |n| numberOrder(n.f, y.number.f),
        .string => |str| switch (std.mem.order(u8, str, y.string)) {
            .lt => -1,
            .gt => 1,
            .eq => 0,
        },
        .array, .object => null,
        else => 0,
    };
}

/// The order of two numbers. As in jq 1.7, a NaN on the left is below every number, another NaN
/// included, so no NaN equals itself.
fn numberOrder(x: f64, y: f64) i32 {
    if (x == y) return 0;
    return if (x < y or std.math.isNan(x)) -1 else 1;
}

/// Whether a sort puts `p` before `q`. It asks whether `q` is above `p`, since each of two NaNs is
/// below the other, and a sort needs neither to come first.
fn sortsBefore(a: Allocator, p: Value, q: Value) bool {
    return (compare(a, q, p) catch 0) > 0;
}

/// The order of two arrays of scalars, or null when either holds a container.
fn flatOrder(xs: []const Value, ys: []const Value) ?i32 {
    for (xs[0..@min(xs.len, ys.len)], ys[0..@min(xs.len, ys.len)]) |p, q| {
        const c = scalarOrder(p, q) orelse return null;
        if (c != 0) return c;
    }
    if (xs.len == ys.len) return 0;
    return if (xs.len < ys.len) -1 else 1;
}

pub fn compare(a: Allocator, x: Value, y: Value) Error!i32 {
    // Sorts compare scalars and keys such as `[.type]` most often, which need no stack.
    if (scalarOrder(x, y)) |c| return c;
    if (x == .array and y == .array) if (flatOrder(x.array, y.array)) |c| return c;
    const Task = union(enum) { pair: [2]Value, lens: [2]u32 };
    var stack: std.ArrayList(Task) = .empty;
    // An arena takes back its last allocation, which the stack usually is.
    defer stack.deinit(a);
    try stack.append(a, .{ .pair = .{ x, y } });
    assert(stack.items.len > 0);
    assert(stack.items.len == 1);
    while (stack.pop()) |t| {
        switch (t) {
            .lens => |l| if (l[0] != l[1]) return if (l[0] < l[1]) -1 else 1,
            .pair => |p| {
                const tx = typeOrder(p[0]);
                assert(tx <= 6);
                const ty = typeOrder(p[1]);
                if (tx != ty) return if (tx < ty) -1 else 1;
                switch (p[0]) {
                    .number => |n| {
                        const c = numberOrder(n.f, p[1].number.f);
                        if (c != 0) return c;
                    },
                    .string => |s| switch (std.mem.order(u8, s, p[1].string)) {
                        .lt => return -1,
                        .gt => return 1,
                        .eq => {},
                    },
                    .array => |xs| {
                        const ys = p[1].array;
                        try stack.append(a, .{ .lens = .{ @intCast(xs.len), @intCast(ys.len) } });
                        var k = @min(xs.len, ys.len);
                        while (k > 0) {
                            k -= 1;
                            try stack.append(a, .{ .pair = .{ xs[k], ys[k] } });
                        }
                    },
                    .object => |xo| {
                        const yo = p[1].object;
                        const kx = try json.sortedKeys(a, xo);
                        const ky = try json.sortedKeys(a, yo);
                        for (0..@min(kx.len, ky.len)) |k| {
                            switch (std.mem.order(u8, xo[kx[k]].key, yo[ky[k]].key)) {
                                .lt => return -1,
                                .gt => return 1,
                                .eq => {},
                            }
                        }
                        if (kx.len != ky.len) return if (kx.len < ky.len) -1 else 1;
                        var k = kx.len;
                        while (k > 0) {
                            k -= 1;
                            try stack.append(a, .{ .pair = .{ xo[kx[k]].value, yo[ky[k]].value } });
                        }
                    },
                    else => {},
                }
            },
        }
    }
    return 0;
}

pub fn equal(a: Allocator, x: Value, y: Value) Error!bool {
    return try compare(a, x, y) == 0;
}

/// Returns an object's pairs with `key` set to `v`, in place when present.
pub fn withKey(
    a: Allocator,
    pairs: []const json.Pair,
    key: Bytes,
    v: Value,
) Error![]const json.Pair {
    assert(pairs.len <= max_len);
    assert(key.len <= max_len);
    for (pairs, 0..) |p, k| if (std.mem.eql(u8, p.key, key)) {
        const out = try a.dupe(json.Pair, pairs);
        out[k].value = v;
        return out;
    };
    const out = try a.alloc(json.Pair, pairs.len + 1);
    assert(out.len == pairs.len + 1);
    @memcpy(out[0..pairs.len], pairs);
    out[pairs.len] = .{ .key = key, .value = v };
    return out;
}

pub fn tostring(a: Allocator, v: Value) Error!Bytes {
    if (v == .string) return v.string;
    return json.stringify(a, v);
}

pub fn binop(m: *Machine, op: u8, x: Value, y: Value) Error!Result {
    assert(m.choices.items.len <= eval.max_choices);
    assert(m.next_id > 0);
    const a = m.a;
    switch (op) {
        'e', 'n', '<', 'l', '>', 'g' => {
            const c = try compare(a, x, y);
            return .{ .ok = Value.boolean(switch (op) {
                'e' => c == 0,
                'n' => c != 0,
                '<' => c < 0,
                'l' => c <= 0,
                '>' => c > 0,
                else => c >= 0,
            }) };
        },
        '+' => return add(a, x, y),
        '-' => return subtract(a, x, y),
        '*' => return multiply(a, x, y),
        else => return divide(a, op, x, y),
    }
}

fn add(a: Allocator, x: Value, y: Value) Error!Result {
    if (x == .null) return .{ .ok = y };
    if (y == .null) return .{ .ok = x };
    if (x == .number and y == .number) return .{ .ok = Value.num(x.number.f + y.number.f) };
    if (x == .string and y == .string) return .{
        .ok = .{ .string = try std.mem.concat(a, u8, &.{ x.string, y.string }) },
    };
    if (x == .array and y == .array) return .{
        .ok = .{ .array = try std.mem.concat(a, Value, &.{ x.array, y.array }) },
    };
    if (x == .object and y == .object) {
        var pairs = x.object;
        for (y.object) |p| pairs = try withKey(a, pairs, p.key, p.value);
        return .{ .ok = .{ .object = pairs } };
    }
    return err(a, "{s} ({s}) and {s} ({s}) cannot be added", .{
        json.typeName(x), try brief(a, x), json.typeName(y), try brief(a, y),
    });
}

fn subtract(a: Allocator, x: Value, y: Value) Error!Result {
    if (x == .number and y == .number) return .{ .ok = Value.num(x.number.f - y.number.f) };
    if (x == .array and y == .array) {
        var out: std.ArrayList(Value) = .empty;
        outer: for (x.array) |e| {
            for (y.array) |r| if (try equal(a, e, r)) continue :outer;
            try out.append(a, e);
            assert(out.items.len > 0);
        }
        return .{ .ok = .{ .array = out.items } };
    }
    return err(a, "{s} ({s}) and {s} ({s}) cannot be subtracted", .{
        json.typeName(x), try brief(a, x), json.typeName(y), try brief(a, y),
    });
}

fn multiply(a: Allocator, x: Value, y: Value) Error!Result {
    if (x == .number and y == .number) return .{ .ok = Value.num(x.number.f * y.number.f) };
    if ((x == .string and y == .number) or (x == .number and y == .string)) {
        const s = if (x == .string) x.string else y.string;
        const n = if (x == .number) x.number.f else y.number.f;
        if (n <= 0) return .{ .ok = .null };
        const times: u32 = @intFromFloat(@min(@ceil(n), 1 << 24));
        assert(times > 0);
        assert(times <= 1 << 24);
        var out: std.ArrayList(u8) = .empty;
        for (0..times) |_| try out.appendSlice(a, s);
        return .{ .ok = .{ .string = out.items } };
    }
    if (x == .object and y == .object) return .{ .ok = try deepMerge(a, x, y) };
    return err(a, "{s} ({s}) and {s} ({s}) cannot be multiplied", .{
        json.typeName(x), try brief(a, x), json.typeName(y), try brief(a, y),
    });
}

/// Merges objects recursively, as `*` does, with an explicit stack of levels.
fn deepMerge(a: Allocator, x: Value, y: Value) Error!Value {
    assert(x == .object);
    assert(y == .object);
    const Level = struct { pairs: []const json.Pair, src: []const json.Pair, k: u32, key: Bytes };
    var stack: std.ArrayList(Level) = .empty;
    try stack.append(a, .{ .pairs = x.object, .src = y.object, .k = 0, .key = "" });
    assert(stack.items.len > 0);
    for (0..1 << 24) |_| {
        const top = &stack.items[stack.items.len - 1];
        if (top.k >= top.src.len) {
            const done = stack.pop().?;
            if (stack.items.len == 0) return .{ .object = done.pairs };
            const parent = &stack.items[stack.items.len - 1];
            parent.pairs = try withKey(a, parent.pairs, done.key, .{ .object = done.pairs });
            continue;
        }
        const p = top.src[top.k];
        top.k += 1;
        const old = (Value{ .object = top.pairs }).get(p.key);
        if (old != null and old.? == .object and p.value == .object) {
            try stack.append(
                a,
                .{ .pairs = old.?.object, .src = p.value.object, .k = 0, .key = p.key },
            );
            continue;
        }
        top.pairs = try withKey(a, top.pairs, p.key, p.value);
    }
    return error.Limit;
}

fn divide(a: Allocator, op: u8, x: Value, y: Value) Error!Result {
    assert(std.mem.findScalar(u8, "/%", op) != null);
    const verb = if (op == '/') "divided" else "divided";
    if (x == .number and y == .number) {
        if (op == '/') {
            const why = "{s} ({s}) and {s} ({s}) cannot be {s} because the divisor is zero";
            if (y.number.f == 0) return err(a, why, .{
                json.typeName(x), try brief(a, x), json.typeName(y), try brief(a, y), verb,
            });
            return .{ .ok = Value.num(x.number.f / y.number.f) };
        }
        const xi = toInt(x.number.f);
        assert(op == '%');
        const yi = toInt(y.number.f);
        const why = "{s} ({s}) and {s} ({s}) cannot be divided because the divisor is zero";
        if (yi == 0) return err(a, why, .{
            json.typeName(x), try brief(a, x), json.typeName(y), try brief(a, y),
        });
        const r = @rem(xi, if (yi < 0) -yi else yi);
        return .{ .ok = Value.num(@floatFromInt(r)) };
    }
    if (op == '/' and x == .string and y == .string) return .{
        .ok = try strings.split(a, x.string, y.string),
    };
    return err(a, "{s} ({s}) and {s} ({s}) cannot be {s}", .{
        json.typeName(x), try brief(a, x), json.typeName(y), try brief(a, y), verb,
    });
}

pub fn toInt(f: f64) i64 {
    if (std.math.isNan(f)) return 0;
    return @intFromFloat(std.math.clamp(@trunc(f), -9.2e18, 9.2e18));
}

/// Indexes a value with a key, a number or a slice object, as `.[k]` does.
pub fn index(a: Allocator, target: Value, key: Value) Error!Result {
    if (key == .object) switch (target) {
        .null => return .{ .ok = .null },
        .array, .string => {
            const ends = sliceEnds(key.object) orelse return err(a, bad_slice, .{});
            return slice(a, target, ends);
        },
        else => {},
    };
    switch (target) {
        .null => if (key == .string or key == .number or key == .null) return .{ .ok = .null },
        .object => |o| if (key == .string) {
            for (o) |p| if (std.mem.eql(u8, p.key, key.string)) return .{ .ok = p.value };
            return .{ .ok = .null };
        },
        .array => |xs| {
            if (key == .number) {
                var k = toInt(@floor(key.number.f));
                if (k < 0) k += @intCast(xs.len);
                assert(xs.len <= max_len);
                if (k < 0 or k >= xs.len) return .{ .ok = .null };
                assert(k >= 0);
                return .{ .ok = xs[@intCast(k)] };
            }
            if (key == .array) return .{ .ok = try subIndices(a, xs, key.array) };
        },
        else => {},
    }
    if (key == .string) return err(
        a,
        "Cannot index {s} with \"{s}\"",
        .{ json.typeName(target), key.string },
    );
    return err(a, "Cannot index {s} with {s}", .{ json.typeName(target), json.typeName(key) });
}

fn subIndices(a: Allocator, xs: []const Value, sub: []const Value) Error!Value {
    assert(xs.len <= max_len);
    assert(sub.len <= max_len);
    var out: std.ArrayList(Value) = .empty;
    if (sub.len == 0) return .null;
    var k: u32 = 0;
    while (k + sub.len <= xs.len) : (k += 1) {
        var all = true;
        for (sub, 0..) |s, j| all = all and try equal(a, xs[k + j], s);
        if (all) try out.append(a, Value.num(@floatFromInt(k)));
    }
    return .{ .array = out.items };
}

/// Resolves slice bounds against a length, as jq does: negatives count from the end, and
/// the start rounds down and the end up.
pub fn bounds(len: u32, from: Value, to: Value) [2]u32 {
    const n: f64 = @floatFromInt(len);
    var lo: f64 = if (from == .number) @floor(from.number.f) else 0;
    var hi: f64 = if (to == .number) @ceil(to.number.f) else n;
    if (lo < 0) lo += n;
    if (hi < 0) hi += n;
    lo = std.math.clamp(lo, 0, n);
    hi = std.math.clamp(hi, 0, n);
    if (hi < lo) hi = lo;
    assert(lo <= hi);
    assert(hi <= n);
    return .{ @intFromFloat(lo), @intFromFloat(hi) };
}

const bad_slice = "Array/string slice indices must be integers";

/// The `start` and `end` of an object that names a slice, as a path holds one. Each is a
/// number or null. Null when the object lacks one or holds another type there.
fn sliceEnds(pairs: []const json.Pair) ?[2]Value {
    var ends: [2]Value = undefined;
    for ([_]Bytes{ "start", "end" }, &ends) |name, *end| {
        end.* = for (pairs) |p| {
            if (std.mem.eql(u8, p.key, name)) break p.value;
        } else return null;
        if (end.* != .null and end.* != .number) return null;
    }
    assert(pairs.len >= ends.len);
    return ends;
}

fn slice(a: Allocator, target: Value, ends: [2]Value) Error!Result {
    switch (target) {
        .array => |xs| {
            const b = bounds(@intCast(xs.len), ends[0], ends[1]);
            assert(b[1] <= xs.len);
            return .{ .ok = .{ .array = xs[b[0]..b[1]] } };
        },
        .string => |s| {
            const len = std.unicode.utf8CountCodepoints(s) catch s.len;
            const b = bounds(@intCast(len), ends[0], ends[1]);
            assert(b[0] <= b[1]);
            return .{ .ok = .{ .string = s[strings.offset(s, b[0])..strings.offset(s, b[1])] } };
        },
        else => return err(a, "Cannot index {s} with object", .{json.typeName(target)}),
    }
}

/// The length of a value, as `length` reports it.
fn length(a: Allocator, v: Value) Error!Result {
    return switch (v) {
        .null => .{ .ok = Value.num(0) },
        .number => |n| .{ .ok = Value.num(@abs(n.f)) },
        .string => |s| .{
            .ok = Value.num(@floatFromInt(std.unicode.utf8CountCodepoints(s) catch s.len)),
        },
        .array => |xs| .{ .ok = Value.num(@floatFromInt(xs.len)) },
        .object => |o| .{ .ok = Value.num(@floatFromInt(o.len)) },
        else => err(a, "{s} ({s}) has no length", .{ json.typeName(v), try brief(a, v) }),
    };
}

/// Binds a destructuring pattern to a value. Returns null when the value has the wrong type.
pub fn destructure(m: *Machine, env: ?*const eval.Env, pat: u32, v: Value) Error!?*const eval.Env {
    assert(m.choices.items.len <= eval.max_choices);
    assert(m.next_id > 0);
    const Task = struct { pat: u32, v: Value };
    var stack: std.ArrayList(Task) = .empty;
    try stack.append(m.a, .{ .pat = pat, .v = v });
    assert(stack.items.len == 1);
    var e = env;
    while (stack.pop()) |t| {
        const p = m.tree.patterns[t.pat];
        switch (p.kind) {
            .variable => e = try m.bind(e, .{ .name = p.s, .kind = .value, .value = t.v }),
            .array => {
                if (t.v != .array and t.v != .null) return null;
                for (0..p.n) |k| {
                    const child = m.tree.lists[p.list + k];
                    const inside = t.v == .array and k < t.v.array.len;
                    const x: Value = if (inside) t.v.array[k] else .null;
                    try stack.append(m.a, .{ .pat = child, .v = x });
                }
            },
            .object => {
                if (t.v != .object and t.v != .null) return null;
                for (0..p.n) |k| {
                    const entry = m.tree.entries[m.tree.lists[p.list + k]];
                    const x: Value = if (t.v == .object) t.v.get(entry.key) orelse .null else .null;
                    if (entry.s.len > 0) e = try m.bind(
                        e,
                        .{ .name = entry.s, .kind = .value, .value = x },
                    );
                    if (entry.child != parse.none) try stack.append(
                        m.a,
                        .{ .pat = entry.child, .v = x },
                    );
                }
            },
        }
    }
    return e;
}

pub fn environment(m: *Machine) Error!Value {
    assert(m.choices.items.len <= eval.max_choices);
    assert(m.next_id > 0);
    return m.env;
}

/// Reads the value at a path, null where it is missing.
pub fn getpath(a: Allocator, v: Value, path: []const Value) Error!Result {
    assert(path.len <= max_len);
    var cur = v;
    for (path) |key| {
        if (cur == .null) return .{ .ok = .null };
        const r = try index(a, cur, key);
        switch (r) {
            .ok => |x| cur = x,
            .err => return r,
        }
    }
    return .{ .ok = cur };
}

/// Returns `v` with the value at `path` replaced, creating containers on the way.
pub fn setpath(a: Allocator, v: Value, path: []const Value, new: Value) Error!Result {
    assert(path.len <= max_len);
    const parents = try a.alloc(Value, path.len);
    assert(parents.len == path.len);
    var cur = v;
    for (path, 0..) |key, k| {
        parents[k] = cur;
        const r = try index(a, cur, key);
        cur = switch (r) {
            .ok => |x| x,
            .err => return r,
        };
    }
    var value = new;
    var k = path.len;
    while (k > 0) {
        k -= 1;
        const r = try put(a, parents[k], path[k], value);
        value = switch (r) {
            .ok => |x| x,
            .err => return r,
        };
    }
    return .{ .ok = value };
}

fn put(a: Allocator, container: Value, key: Value, v: Value) Error!Result {
    if (key == .string) {
        if (container != .object and container != .null)
            return err(
                a,
                "Cannot index {s} with \"{s}\"",
                .{ json.typeName(container), key.string },
            );
        const pairs = if (container == .object) container.object else &.{};
        return .{ .ok = .{ .object = try withKey(a, pairs, key.string, v) } };
    }
    if (key == .number) {
        if (container != .array and container != .null)
            return err(a, "Cannot index {s} with number", .{json.typeName(container)});
        const xs = if (container == .array) container.array else &.{};
        var i = toInt(@floor(key.number.f));
        if (i < 0) i += @intCast(xs.len);
        if (i < 0) return err(a, "Out of bounds negative array index", .{});
        if (i > 1 << 24) return err(a, "Array index too large", .{});
        const at: u32 = @intCast(i);
        const out = try a.alloc(Value, @max(xs.len, at + 1));
        @memcpy(out[0..xs.len], xs);
        for (out[xs.len..]) |*x| x.* = .null;
        out[at] = v;
        assert(out.len > at);
        return .{ .ok = .{ .array = out } };
    }
    if (key == .object and (container == .array or container == .null)) {
        const xs = if (container == .array) container.array else &.{};
        const ends = sliceEnds(key.object) orelse return err(a, bad_slice, .{});
        const b = bounds(@intCast(xs.len), ends[0], ends[1]);
        assert(b[0] <= b[1]);
        if (v != .array) return err(
            a,
            "A slice of an array can only be assigned another array",
            .{},
        );
        return .{
            .ok = .{
                .array = try std.mem.concat(a, Value, &.{ xs[0..b[0]], v.array, xs[b[1]..] }),
            },
        };
    }
    return err(a, "Invalid path component", .{});
}

/// Deletes the values at each path, the last in jq's order first.
pub fn delpaths(a: Allocator, v: Value, paths: []const Value) Error!Result {
    assert(paths.len <= max_len);
    const sorted = try a.dupe(Value, paths);
    assert(sorted.len == paths.len);
    const Ctx = struct {
        a: Allocator,
        fn less(ctx: @This(), p: Value, q: Value) bool {
            return (compare(ctx.a, p, q) catch 0) > 0;
        }
    };
    std.sort.block(Value, sorted, Ctx{ .a = a }, Ctx.less);
    var cur = v;
    for (sorted) |p| {
        if (p != .array) return err(a, "Path must be specified as an array", .{});
        const r = try delpath(a, cur, p.array);
        cur = switch (r) {
            .ok => |x| x,
            .err => return r,
        };
    }
    return .{ .ok = cur };
}

fn delpath(a: Allocator, v: Value, path: []const Value) Error!Result {
    assert(path.len <= max_len);
    if (path.len == 0) return .{ .ok = .null };
    const parent_r = try getpath(a, v, path[0 .. path.len - 1]);
    const parent = switch (parent_r) {
        .ok => |x| x,
        .err => return parent_r,
    };
    const key = path[path.len - 1];
    assert(path.len > 0);
    const changed: Value = switch (parent) {
        .null => return .{ .ok = v },
        .object => |o| blk: {
            if (key != .string) return err(a, "Cannot delete field at index of object", .{});
            var out: std.ArrayList(json.Pair) = .empty;
            for (o) |p| if (!std.mem.eql(u8, p.key, key.string)) try out.append(a, p);
            break :blk .{ .object = out.items };
        },
        .array => |xs| blk: {
            if (key == .object) {
                const ends = sliceEnds(key.object) orelse return err(a, bad_slice, .{});
                const b = bounds(@intCast(xs.len), ends[0], ends[1]);
                break :blk .{
                    .array = try std.mem.concat(a, Value, &.{ xs[0..b[0]], xs[b[1]..] }),
                };
            }
            if (key != .number) return err(a, "Cannot delete field at object index of array", .{});
            var i = toInt(@floor(key.number.f));
            if (i < 0) i += @intCast(xs.len);
            if (i < 0 or i >= xs.len) return .{ .ok = v };
            const at: u32 = @intCast(i);
            break :blk .{ .array = try std.mem.concat(a, Value, &.{ xs[0..at], xs[at + 1 ..] }) };
        },
        else => return err(a, "Cannot delete field at index of {s}", .{json.typeName(parent)}),
    };
    return setpath(a, v, path[0 .. path.len - 1], changed);
}

fn keys(a: Allocator, v: Value, sorted: bool) Error!Result {
    switch (v) {
        .object => |o| {
            const order = if (sorted) try json.sortedKeys(a, o) else null;
            const out = try a.alloc(Value, o.len);
            assert(out.len == o.len);
            for (out, 0..) |*x, k| x.* = .{ .string = o[if (order) |ord| ord[k] else k].key };
            return .{ .ok = .{ .array = out } };
        },
        .array => |xs| {
            const out = try a.alloc(Value, xs.len);
            assert(out.len == xs.len);
            for (out, 0..) |*x, k| x.* = Value.num(@floatFromInt(k));
            return .{ .ok = .{ .array = out } };
        },
        else => return err(a, "{s} ({s}) has no keys", .{ json.typeName(v), try brief(a, v) }),
    }
}

/// One check of `contains`: the pairs left to check, and the array whose elements it searches.
const Containment = struct {
    tasks: std.ArrayList([2]Value) = .empty,
    /// The elements of `y` that need a match, and the elements of `x` that may match them.
    wanted: []const Value = &.{},
    have: []const Value = &.{},
    e: u32 = 0,
    c: u32 = 0,
    scanning: bool = false,
};

const ContainmentStep = union(enum) { again, check: [2]Value, done: Result };

/// Reports whether `x` contains `y` as jq does. Each array element of `y` must be contained in
/// some element of `x`, and an error inside that search counts as no match.
fn contains(a: Allocator, x: Value, y: Value) Error!Result {
    var checks: std.ArrayList(Containment) = .empty;
    try checks.append(a, .{});
    assert(checks.items.len > 0);
    try checks.items[0].tasks.append(a, .{ x, y });
    var found: ?bool = null;
    for (0..1 << 24) |_| {
        assert(checks.items.len <= 1 << 20);
        const step = try containsStep(a, &checks.items[checks.items.len - 1], found);
        found = null;
        switch (step) {
            .again => {},
            .check => |pair| {
                var next: Containment = .{};
                try next.tasks.append(a, pair);
                try checks.append(a, next);
            },
            .done => |r| {
                _ = checks.pop();
                if (checks.items.len == 0) return r;
                found = r == .ok and r.ok == .true;
            },
        }
    }
    return error.Limit;
}

/// Advances one check. `found` holds the outcome of the element check it asked for last.
fn containsStep(a: Allocator, f: *Containment, found: ?bool) Error!ContainmentStep {
    assert(f.e <= f.wanted.len);
    assert(f.c <= f.have.len);
    if (f.scanning) {
        if (found) |hit| f.c = if (hit) @intCast(f.have.len + 1) else f.c + 1;
        if (f.c > f.have.len) {
            f.e += 1;
            f.c = 0;
        } else if (f.c == f.have.len) return .{ .done = .{ .ok = .false } };
        if (f.e < f.wanted.len) return .{ .check = .{ f.have[f.c], f.wanted[f.e] } };
        f.scanning = false;
        return .again;
    }
    const t = f.tasks.pop() orelse return .{ .done = .{ .ok = .true } };
    const p = t[0];
    const q = t[1];
    if (typeOrder(
        p,
    ) != typeOrder(q) and !(p == .true or p == .false) and !(q == .true or q == .false))
        return .{ .done = try err(a, "{s} ({s}) and {s} ({s}) cannot have their containment " ++
            "checked", .{ json.typeName(p), try brief(a, p), json.typeName(q), try brief(a, q) }) };
    switch (q) {
        .object => |qo| {
            if (p != .object) return .{ .done = .{ .ok = .false } };
            for (qo) |pair| {
                const have = p.get(pair.key) orelse return .{ .done = .{ .ok = .false } };
                try f.tasks.append(a, .{ have, pair.value });
                assert(f.tasks.items.len > 0);
            }
        },
        .array => |qs| {
            if (p != .array) return .{ .done = .{ .ok = .false } };
            f.* = .{ .tasks = f.tasks, .wanted = qs, .have = p.array, .scanning = qs.len > 0 };
            if (f.scanning and f.have.len == 0) return .{ .done = .{ .ok = .false } };
            if (f.scanning) return .{ .check = .{ f.have[0], f.wanted[0] } };
        },
        .string => |s| if (std.mem.find(u8, p.string, s) == null) {
            return .{ .done = .{ .ok = .false } };
        },
        else => if (!try equal(a, p, q)) return .{ .done = .{ .ok = .false } },
    }
    return .again;
}

fn sortValues(a: Allocator, xs: []const Value) Error![]Value {
    assert(xs.len <= max_len);
    const out = try a.dupe(Value, xs);
    assert(out.len == xs.len);
    const Ctx = struct {
        a: Allocator,
        fn less(ctx: @This(), p: Value, q: Value) bool {
            return sortsBefore(ctx.a, p, q);
        }
    };
    std.sort.block(Value, out, Ctx{ .a = a }, Ctx.less);
    return out;
}

/// Sorts `xs` by the parallel `ks`, stably.
fn sortBy(a: Allocator, xs: []const Value, ks: []const Value) Error![]u32 {
    assert(xs.len <= max_len);
    assert(ks.len <= max_len);
    const idx = try a.alloc(u32, xs.len);
    assert(idx.len == xs.len);
    assert(ks.len == xs.len);
    for (idx, 0..) |*x, k| x.* = @intCast(k);
    const Ctx = struct {
        a: Allocator,
        ks: []const Value,
        fn less(ctx: @This(), p: u32, q: u32) bool {
            assert(p < ctx.ks.len);
            assert(q < ctx.ks.len);
            return sortsBefore(ctx.a, ctx.ks[p], ctx.ks[q]);
        }
    };
    std.sort.block(u32, idx, Ctx{ .a = a, .ks = ks }, Ctx.less);
    return idx;
}

const names0: Bytes =
    " length utf8bytelength not keys keys_unsorted type tojson fromjson tostring" ++
    " tonumber ascii_downcase ascii_upcase explode implode sort unique reverse min" ++
    " max floor ceil round sqrt fabs log log2 log10 exp exp2 exp10 trunc infinite nan" ++
    " isinfinite isnan isnormal error input debug stderr input_filename halt now" ++
    " mktime gmtime localtime trim ltrim rtrim abs toarray builtins input_line_number" ++
    " significand env halt_error have_decnum have_literal_numbers" ++ " ";

const names1: Bytes =
    " has contains getpath delpaths error split ltrimstr rtrimstr startswith endswith" ++
    " indices _sort_by_impl _group_by_impl _min_by_impl _max_by_impl strftime" ++
    " strptime strflocaltime halt_error debug range" ++ " ";

const names2: Bytes =
    " setpath range pow atan2 split ldexp" ++ " ";

const names3: Bytes =
    " range _match_impl" ++ " ";

pub fn known(name: Bytes, n: u32) bool {
    assert(name.len > 0);
    assert(name.len <= max_len);
    const list: Bytes = switch (n) {
        1 => names1,
        2 => names2,
        3 => names3,
        else => names0,
    };
    var it = std.mem.tokenizeScalar(u8, list, ' ');
    while (it.next()) |x| if (std.mem.eql(u8, x, name)) return true;
    return false;
}

fn ok(v: Value, k: ?*const K) Step {
    return Machine.yield(.{ .v = v }, k);
}

fn result(r: Result, k: ?*const K) Step {
    return switch (r) {
        .ok => |v| ok(v, k),
        .err => |e| Machine.raiseStep(e),
    };
}

fn num(f: f64) Value {
    return Value.num(f);
}

/// Runs a builtin without arguments.
pub fn call0(m: *Machine, name: Bytes, input: Item, k: ?*const K) Error!Step {
    assert(name.len > 0);
    assert(m.choices.items.len <= eval.max_choices);
    assert(m.next_id > 0);
    const a = m.a;
    const v = input.v;
    const eql = std.mem.eql;
    if (eql(u8, name, "length")) return result(try length(a, v), k);
    if (eql(u8, name, "not")) return ok(Value.boolean(!v.truthy()), k);
    if (eql(u8, name, "type")) return ok(.{ .string = json.typeName(v) }, k);
    if (eql(u8, name, "keys") or eql(u8, name, "keys_unsorted")) return result(
        try keys(a, v, name.len == 4),
        k,
    );
    if (eql(u8, name, "tostring")) return ok(.{ .string = try tostring(a, v) }, k);
    if (eql(u8, name, "tojson")) return ok(.{ .string = try json.stringify(a, v) }, k);
    if (eql(u8, name, "error")) return Machine.raiseStep(v);
    if (eql(u8, name, "env")) return ok(m.env, k);
    if (eql(u8, name, "input")) {
        const next = m.host.input(m.host.context) orelse return Machine.raiseStep(
            .{ .string = "No more inputs" },
        );
        return ok(next, k);
    }
    if (eql(u8, name, "input_filename")) return ok(m.host.filename(m.host.context), k);
    if (eql(u8, name, "debug")) {
        const pairs = [_]Value{ .{ .string = "DEBUG:" }, v };
        const text = try json.stringify(a, .{ .array = &pairs });
        m.host.message(m.host.context, try std.mem.concat(a, u8, &.{ text, "\n" }));
        return ok(v, k);
    }
    if (eql(u8, name, "stderr")) {
        m.host.message(m.host.context, try json.stringify(a, v));
        return ok(v, k);
    }
    if (eql(u8, name, "halt")) {
        m.halt_status = 0;
        return error.Halt;
    }
    if (eql(u8, name, "halt_error")) return haltError(m, v, 5);
    if (eql(u8, name, "builtins")) return ok(.{ .array = &.{} }, k);
    if (eql(u8, name, "input_line_number")) return ok(num(0), k);
    if (eql(u8, name, "have_decnum")) return ok(.false, k);
    if (eql(u8, name, "have_literal_numbers")) return ok(.true, k);
    if (eql(u8, name, "now")) return ok(num(0), k);
    return call0b(m, name, input, k);
}

fn haltError(m: *Machine, v: Value, code: u8) Error!Step {
    assert(code > 0);
    assert(m.choices.items.len <= eval.max_choices);
    assert(m.next_id > 0);
    const text = if (v == .string) v.string else try std.mem.concat(
        m.a,
        u8,
        &.{ try json.stringify(m.a, v), "\n" },
    );
    m.host.message(m.host.context, text);
    m.halt_status = code;
    return error.Halt;
}

fn raisef(a: Allocator, comptime fmt: []const u8, v: Value) Error!Step {
    assert(fmt.len > 0);
    const text = try a.print(fmt, .{ json.typeName(v), try brief(a, v) });
    assert(text.len > 0);
    return Machine.raiseStep(.{ .string = text });
}

fn call0b(m: *Machine, name: Bytes, input: Item, k: ?*const K) Error!Step {
    assert(name.len > 0);
    assert(m.choices.items.len <= eval.max_choices);
    assert(m.next_id > 0);
    const a = m.a;
    const v = input.v;
    const eql = std.mem.eql;
    const unsortable = "{s} ({s}) cannot be sorted, as it is not an array";
    if (eql(u8, name, "sort")) {
        if (v != .array) return raisef(a, unsortable, v);
        return ok(.{ .array = try sortValues(a, v.array) }, k);
    }
    if (eql(u8, name, "unique")) {
        if (v != .array) return raisef(a, unsortable, v);
        const sorted = try sortValues(a, v.array);
        var out: std.ArrayList(Value) = .empty;
        for (sorted) |x| {
            const dup = out.items.len > 0 and try equal(a, out.items[out.items.len - 1], x);
            if (!dup) try out.append(a, x);
        }
        return ok(.{ .array = out.items }, k);
    }
    if (eql(u8, name, "min") or eql(u8, name, "max")) {
        if (v != .array) {
            const text = try a.print("Cannot use {s} as an array", .{json.typeName(v)});
            return Machine.raiseStep(.{ .string = text });
        }
        if (v.array.len == 0) return ok(.null, k);
        var best = v.array[0];
        assert(v.array.len > 0);
        for (v.array[1..]) |x| {
            const c = try compare(a, x, best);
            if ((name[1] == 'i' and c < 0) or (name[1] == 'a' and c >= 0)) best = x;
        }
        return ok(best, k);
    }
    if (eql(u8, name, "reverse")) {
        if (v == .string) return ok(.{ .string = try strings.reverse(a, v.string) }, k);
        if (v == .null) return ok(.{ .array = &.{} }, k);
        if (v != .array) return raisef(a, "Cannot reverse {s} ({s})", v);
        const out = try a.alloc(Value, v.array.len);
        assert(out.len == v.array.len);
        for (out, 0..) |*x, i| x.* = v.array[v.array.len - 1 - i];
        return ok(.{ .array = out }, k);
    }
    if (eql(u8, name, "toarray")) {
        return ok(if (v == .array) v else .{ .array = try a.dupe(Value, &.{v}) }, k);
    }
    return call0c(m, name, v, k);
}

fn call0c(m: *Machine, name: Bytes, v: Value, k: ?*const K) Error!Step {
    assert(name.len > 0);
    assert(m.choices.items.len <= eval.max_choices);
    assert(m.next_id > 0);
    const a = m.a;
    const eql = std.mem.eql;
    if (v == .number) if (math(name, v.number.f)) |f| return ok(num(f), k);
    if (math(name, 0) != null) return raisef(a, "{s} ({s}) number required", v);
    if (eql(u8, name, "infinite")) return ok(num(std.math.inf(f64)), k);
    if (eql(u8, name, "nan")) return ok(num(std.math.nan(f64)), k);
    if (eql(u8, name, "isinfinite") or eql(u8, name, "isnan") or eql(u8, name, "isnormal")) {
        if (v != .number) return Machine.raiseStep(.{ .string = "number required" });
        const f = v.number.f;
        const r = switch (name[3]) {
            'i' => std.math.isInf(f),
            'a' => std.math.isNan(f),
            else => std.math.isNormal(f),
        };
        return ok(Value.boolean(r), k);
    }
    if (eql(u8, name, "abs")) {
        if (v != .number) return raisef(a, "{s} ({s}) has no absolute value", v);
        return ok(if (v.number.f < 0) num(-v.number.f) else v, k);
    }
    return strings.call0(m, name, v, k);
}

/// Applies the one-argument math builtin `name`. Returns null for any other name.
fn math(name: Bytes, x: f64) ?f64 {
    assert(name.len <= max_len);
    const eql = std.mem.eql;
    assert(name.len > 0);
    if (eql(u8, name, "floor")) return @floor(x);
    if (eql(u8, name, "ceil")) return @ceil(x);
    if (eql(u8, name, "round")) return @round(x);
    if (eql(u8, name, "sqrt")) return @sqrt(x);
    if (eql(u8, name, "fabs")) return @abs(x);
    if (eql(u8, name, "log")) return @log(x);
    if (eql(u8, name, "log2")) return @log2(x);
    if (eql(u8, name, "log10")) return @log10(x);
    if (eql(u8, name, "exp")) return @exp(x);
    if (eql(u8, name, "exp2")) return @exp2(x);
    if (eql(u8, name, "exp10")) return std.math.pow(f64, 10, x);
    if (eql(u8, name, "trunc")) return @trunc(x);
    if (eql(u8, name, "significand")) {
        if (x == 0) return 0;
        assert(x != 0);
        return x / std.math.pow(f64, 2, @floor(@log2(@abs(x))));
    }
    return null;
}

/// Runs a builtin with argument values, `args[0]` the first.
pub fn callN(m: *Machine, name: Bytes, input: Item, args: []const Value, k: ?*const K) Error!Step {
    assert(args.len > 0);
    assert(m.choices.items.len <= eval.max_choices);
    assert(m.next_id > 0);
    const a = m.a;
    const v = input.v;
    const eql = std.mem.eql;
    if (eql(u8, name, "error")) return Machine.raiseStep(args[0]);
    if (eql(u8, name, "getpath")) {
        if (args[0] != .array) return Machine.raiseStep(
            .{ .string = "Path must be specified as an array" },
        );
        const r = try getpath(a, v, args[0].array);
        if (r == .err) return Machine.raiseStep(r.err);
        var path = input.path;
        for (args[0].array) |key| path = try m.extend(path, key);
        return Machine.yield(.{ .v = r.ok, .path = path }, k);
    }
    if (eql(u8, name, "setpath")) {
        if (args[0] != .array) return Machine.raiseStep(
            .{ .string = "Path must be specified as an array" },
        );
        return result(try setpath(a, v, args[0].array, args[1]), k);
    }
    if (eql(u8, name, "delpaths")) {
        if (args[0] != .array) return Machine.raiseStep(
            .{ .string = "Paths must be specified as an array" },
        );
        return result(try delpaths(a, v, args[0].array), k);
    }
    if (eql(u8, name, "has")) {
        const r = switch (v) {
            .object => if (args[0] == .string) Value.boolean(
                v.get(args[0].string) != null,
            ) else null,
            .array => if (args[0] == .number) Value.boolean(
                args[0].number.f >= 0 and args[0].number.f < @as(f64, @floatFromInt(v.array.len)),
            ) else null,
            else => null,
        } orelse return Machine.raiseStep(
            .{
                .string = try a.print(
                    "Cannot check whether {s} has a {s} key",
                    .{ json.typeName(v), json.typeName(args[0]) },
                ),
            },
        );
        return ok(r, k);
    }
    if (eql(u8, name, "contains")) return result(try contains(a, v, args[0]), k);
    if (eql(u8, name, "range")) {
        const nums = try a.alloc(f64, args.len);
        assert(nums.len == args.len);
        for (args, nums) |x, *f| {
            if (x != .number) return Machine.raiseStep(
                .{ .string = "Range bounds must be numeric" },
            );
            f.* = x.number.f;
        }
        if (args.len == 1) return m.range(0, nums[0], 1, k);
        return m.range(nums[0], nums[1], if (args.len == 3) nums[2] else 1, k);
    }
    if (eql(u8, name, "pow")) return ok(num(std.math.pow(f64, numOf(args[0]), numOf(args[1]))), k);
    if (eql(u8, name, "atan2")) return ok(num(std.math.atan2(numOf(args[0]), numOf(args[1]))), k);
    if (eql(u8, name, "ldexp")) return ok(
        num(numOf(args[0]) * std.math.pow(f64, 2, numOf(args[1]))),
        k,
    );
    return callBy(m, name, v, args, k);
}

fn numOf(v: Value) f64 {
    return if (v == .number) v.number.f else 0;
}

fn callBy(m: *Machine, name: Bytes, v: Value, args: []const Value, k: ?*const K) Error!Step {
    assert(args.len > 0);
    assert(m.choices.items.len <= eval.max_choices);
    assert(m.next_id > 0);
    const a = m.a;
    const eql = std.mem.eql;
    const by = eql(u8, name, "_sort_by_impl") or eql(u8, name, "_group_by_impl") or
        eql(u8, name, "_min_by_impl") or eql(u8, name, "_max_by_impl");
    if (!by) return strings.callN(m, name, v, args, k);
    if (v != .array or args[0] != .array or args[0].array.len != v.array.len)
        return Machine.raiseStep(
            .{ .string = try a.print("Cannot index {s} with number", .{json.typeName(v)}) },
        );
    const xs = v.array;
    const ks = args[0].array;
    assert(ks.len == xs.len);
    if (name[1] == 'm') {
        if (xs.len == 0) return ok(.null, k);
        var best: u32 = 0;
        for (1..xs.len) |i| {
            const c = try compare(a, ks[i], ks[best]);
            if ((name[2] == 'i' and c < 0) or (name[2] == 'a' and c >= 0)) best = @intCast(i);
        }
        return ok(xs[best], k);
    }
    const idx = try sortBy(a, xs, ks);
    assert(idx.len == xs.len);
    if (name[1] == 's') {
        const out = try a.alloc(Value, xs.len);
        for (out, idx) |*o, i| o.* = xs[i];
        return ok(.{ .array = out }, k);
    }
    var groups: std.ArrayList(Value) = .empty;
    var cur: std.ArrayList(Value) = .empty;
    for (idx, 0..) |i, j| {
        if (j > 0 and !try equal(a, ks[idx[j - 1]], ks[i])) {
            try groups.append(a, .{ .array = cur.items });
            cur = .empty;
        }
        try cur.append(a, xs[i]);
    }
    if (cur.items.len > 0) try groups.append(a, .{ .array = cur.items });
    return ok(.{ .array = groups.items }, k);
}

pub fn format(m: *Machine, name: Bytes, v: Value) Error!?Value {
    assert(name.len > 0);
    assert(m.choices.items.len <= eval.max_choices);
    assert(m.next_id > 0);
    return strings.format(m.a, name, v);
}

pub fn pathNative(m: *Machine, name: Bytes, input: Item, v: Value, k: ?*const K) Error!Step {
    assert(name.len > 0);
    assert(m.choices.items.len <= eval.max_choices);
    assert(m.next_id > 0);
    _ = input;
    return ok(v, k);
}
