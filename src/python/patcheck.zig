//! Checks the patterns of a `match` statement as CPython's compiler does before it emits code:
//! each name binds once, alternatives bind the same names, an irrefutable pattern comes last,
//! a value pattern is a literal or an attribute lookup, and a mapping checks each key once.
const std = @import("std");
const assert = std.debug.assert;
const ast = @import("ast.zig");

const Allocator = std.mem.Allocator;
const Pattern = ast.Pattern;
const Expr = ast.Expr;

/// A refused pattern: CPython's message and the line it reports.
pub const Problem = struct { message: []const u8, line: u32 };

pub const Error = error{OutOfMemory};

const Names = std.ArrayList([]const u8);

/// The first problem among the cases' patterns, or null when they compile.
pub fn cases(gpa: Allocator, list: []const ast.Case) Error!?Problem {
    for (list, 0..) |case, i| {
        var names: Names = .empty;
        if (try pattern(gpa, case.pattern, &names)) |problem| return problem;
        const last = i + 1 == list.len;
        if (!last and case.guard == null and irrefutable(case.pattern)) {
            return try unreachable_(gpa, case.pattern);
        }
    }
    return null;
}

/// Whether `p` matches every subject.
fn irrefutable(p: *const Pattern) bool {
    return switch (p.kind) {
        .capture => true,
        .as => |a| if (a.pattern) |inner| irrefutable(inner) else true,
        .alternatives => |alts| irrefutable(alts[alts.len - 1]),
        else => false,
    };
}

/// The message for an irrefutable pattern that other patterns follow.
fn unreachable_(gpa: Allocator, p: *const Pattern) Error!Problem {
    assert(irrefutable(p));
    var at = p;
    while (true) switch (at.kind) {
        .as => |a| if (a.pattern) |inner| {
            at = inner;
        } else break,
        .alternatives => |alts| at = alts[alts.len - 1],
        else => break,
    };
    const name: ?[]const u8 = switch (at.kind) {
        .capture => |n| n,
        .as => |a| a.name,
        else => null,
    };
    assert(p.line >= 1);
    if (name) |n| {
        const text = try gpa.print("name capture '{s}' makes remaining patterns unreachable", .{n});
        return .{ .message = text, .line = p.line };
    }
    return .{ .message = "wildcard makes remaining patterns unreachable", .line = p.line };
}

fn bind(gpa: Allocator, names: *Names, name: ?[]const u8, line: u32) Error!?Problem {
    const n = name orelse return null;
    assert(n.len > 0);
    for (names.items) |seen| if (std.mem.eql(u8, seen, n)) {
        const text = try gpa.print("multiple assignments to name '{s}' in pattern", .{n});
        return .{ .message = text, .line = line };
    };
    try names.append(gpa, n);
    return null;
}

fn pattern(gpa: Allocator, p: *const Pattern, names: *Names) Error!?Problem {
    assert(p.line >= 1);
    switch (p.kind) {
        .capture => |n| return bind(gpa, names, n, p.line),
        .star => |n| return bind(gpa, names, n, p.line),
        .singleton => return null,
        .value => |e| return value(e, false),
        .as => |a| {
            if (a.pattern) |inner| if (try pattern(gpa, inner, names)) |problem| return problem;
            return bind(gpa, names, a.name, p.line);
        },
        .sequence => |items| {
            var stars: u32 = 0;
            for (items) |item| {
                if (item.kind == .star) stars += 1;
                if (stars > 1) return .{ .message = "multiple starred names in sequence pattern", .line = p.line };
                if (try pattern(gpa, item, names)) |problem| return problem;
            }
            return null;
        },
        .mapping => |m| return mapping(gpa, p, m.keys, m.patterns, m.rest, names),
        .class => |k| {
            for (k.names, 0..) |n, i| for (k.names[0..i]) |before| if (std.mem.eql(u8, n, before)) {
                const text = try gpa.print("attribute name repeated in class pattern: {s}", .{n});
                return .{ .message = text, .line = p.line };
            };
            for ([_][]*Pattern{ k.patterns, k.kw_patterns }) |group| for (group) |item| {
                if (try pattern(gpa, item, names)) |problem| return problem;
            };
            return null;
        },
        .alternatives => |alts| return alternatives(gpa, alts, names),
    }
}

fn alternatives(gpa: Allocator, alts: []const *Pattern, names: *Names) Error!?Problem {
    assert(alts.len >= 2);
    const base = names.items.len;
    var first: []const []const u8 = &.{};
    for (alts, 0..) |alt, i| {
        if (i + 1 < alts.len and irrefutable(alt)) return try unreachable_(gpa, alt);
        var own: Names = .empty;
        try own.appendSlice(gpa, names.items);
        if (try pattern(gpa, alt, &own)) |problem| return problem;
        const bound = own.items[base..];
        if (i == 0) {
            first = bound;
            continue;
        }
        const same = bound.len == first.len and for (bound) |n| {
            if (!contains(first, n)) break false;
        } else true;
        if (!same) return .{ .message = "alternative patterns bind different names", .line = alt.line };
    }
    try names.appendSlice(gpa, first);
    return null;
}

fn contains(list: []const []const u8, name: []const u8) bool {
    for (list) |n| if (std.mem.eql(u8, n, name)) return true;
    return false;
}

fn mapping(
    gpa: Allocator,
    p: *const Pattern,
    keys: []const *Expr,
    patterns: []const *Pattern,
    rest: ?[]const u8,
    names: *Names,
) Error!?Problem {
    assert(keys.len == patterns.len);
    for (keys, 0..) |k, i| {
        if (value(k, true)) |problem| return problem;
        const key = literalKey(k) orelse continue;
        for (keys[0..i]) |before| {
            const other = literalKey(before) orelse continue;
            if (!key.eql(other)) continue;
            const text = try gpa.print("mapping pattern checks duplicate key ({s})", .{key.repr});
            return .{ .message = text, .line = p.line };
        }
    }
    for (patterns) |item| if (try pattern(gpa, item, names)) |problem| return problem;
    return bind(gpa, names, rest, p.line);
}

/// A literal key's value for equality: numbers compare as CPython compares them across int,
/// float, complex and bool, and texts compare by kind and bytes.
const Key = struct {
    tag: enum { number, str, bytes, none },
    re: f64 = 0,
    im: f64 = 0,
    text: []const u8 = "",
    repr: []const u8,

    fn eql(a: Key, b: Key) bool {
        if (a.tag != b.tag) return false;
        return switch (a.tag) {
            .number => a.re == b.re and a.im == b.im,
            .str, .bytes => std.mem.eql(u8, a.text, b.text),
            .none => true,
        };
    }
};

fn literalKey(e: *const Expr) ?Key {
    switch (e.kind) {
        .constant => |k| return switch (k) {
            .none => .{ .tag = .none, .repr = "None" },
            .true => .{ .tag = .number, .re = 1, .repr = "True" },
            .false => .{ .tag = .number, .re = 0, .repr = "False" },
            .int => |digits| .{ .tag = .number, .re = intValue(digits) orelse return null, .repr = digits },
            .float => |f| .{ .tag = .number, .re = f, .repr = "float" },
            .imag => |f| .{ .tag = .number, .im = f, .repr = "complex" },
            .str => |s| .{ .tag = .str, .text = s, .repr = s },
            .bytes => |s| .{ .tag = .bytes, .text = s, .repr = s },
            .ellipsis => null,
        },
        .unary => |u| {
            if (u.op != .neg) return null;
            var key = literalKey(u.operand) orelse return null;
            if (key.tag != .number) return null;
            key.re = -key.re;
            key.im = -key.im;
            return key;
        },
        .binop => |b| {
            const left = literalKey(b.left) orelse return null;
            const right = literalKey(b.right) orelse return null;
            if (left.tag != .number or right.tag != .number) return null;
            const sign: f64 = if (b.op == .sub) -1 else 1;
            return .{ .tag = .number, .re = left.re, .im = sign * right.im, .repr = "complex" };
        },
        else => return null,
    }
}

/// The value of a decimal integer literal, or null for another base or a long one.
fn intValue(digits: []const u8) ?f64 {
    assert(digits.len > 0);
    var v: f64 = 0;
    for (digits) |d| switch (d) {
        '0'...'9' => v = v * 10 + @as(f64, @floatFromInt(d - '0')),
        '_' => {},
        else => return null,
    };
    return v;
}

/// Refuses a value pattern or a mapping key that is not a literal or an attribute lookup.
fn value(e: *const Expr, key: bool) ?Problem {
    assert(e.line >= 1);
    const what: Problem = .{
        .message = if (key)
            "mapping pattern keys may only match literals and attribute lookups"
        else
            "patterns may only match literals and attribute lookups",
        .line = e.line,
    };
    switch (e.kind) {
        .constant => return null,
        .attribute => return null,
        .unary => |u| return if (u.op == .neg and isNumber(u.operand)) null else what,
        .binop => |b| {
            if (b.op != .add and b.op != .sub) return what;
            if (!isReal(b.left)) return .{ .message = "real number required in complex literal", .line = e.line };
            if (!isImag(b.right)) return .{ .message = "imaginary number required in complex literal", .line = e.line };
            return null;
        },
        else => return what,
    }
}

fn isNumber(e: *const Expr) bool {
    if (e.kind != .constant) return false;
    return switch (e.kind.constant) {
        .int, .float, .imag => true,
        else => false,
    };
}

fn isReal(e: *const Expr) bool {
    const inner = if (e.kind == .unary and e.kind.unary.op == .neg) e.kind.unary.operand else e;
    if (inner.kind != .constant) return false;
    return inner.kind.constant == .int or inner.kind.constant == .float;
}

fn isImag(e: *const Expr) bool {
    return e.kind == .constant and e.kind.constant == .imag;
}
