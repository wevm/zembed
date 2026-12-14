//! Calls either return a value or install one continuation before the next instruction.
//! Text files use a finite read snapshot and ordered writes through the host.
const std = @import("std");
const v = @import("value.zig");
const ops = @import("ops.zig");
const stream = @import("stream.zig");
const lib = @import("lib/root.zig");
const Value = v.Value;
const Error = v.Error;
const Bytes = []const u8;

fn eq(a: Bytes, b: Bytes) bool {
    return std.mem.eql(u8, a, b);
}

pub fn available(ctx: anytype, name: Bytes) Error!bool {
    if (eq(name, "sys") or eq(name, "os") or eq(name, "os.path")) return true;
    const root = std.mem.sliceTo(name, '.');
    if (eq(root, "numpy") or eq(root, "pandas") or eq(root, "matplotlib")) {
        for (ctx.packages) |package| {
            if (eq(root, package)) return lib.has(name);
        }
        return error.ModuleNotFoundError;
    }
    return lib.has(name);
}

pub fn lookup(name: Bytes) Error!Value {
    const names = [_]Bytes{
        "abs", "all", "any", "bool", "dict", "float", "input", "int",   "len",  "list",
        "map", "max", "min", "next", "open", "pow",   "print", "range", "repr", "str",
        "sum",
    };
    for (names) |key| if (eq(key, name)) return .{ .builtin = name };
    const errors = [_]Error{ error.ValueError, error.TypeError, error.RuntimeError, error.IndexError, error.KeyError, error.FileNotFoundError, error.PermissionError, error.AssertionError, error.ZeroDivisionError, error.ImportError, error.NameError, error.OverflowError };
    for (errors) |err| if (eq(name, @errorName(err))) return .{ .exception = err };
    return error.NameError;
}

pub fn invoke(ctx: anytype, target: Value, args: []const Value, keyword: Bytes) Error!void {
    if (keyword.len != 0 and (target != .builtin or !eq(target.builtin, "print"))) return error.TypeError;
    switch (target) {
        .dict_get => |entries| return ctx.push(try ops.method(ctx, .{ .dict = entries }, "get", args)),
        .method => |bound| return method(ctx, bound.receiver, bound.name, args),
        .exception => return ctx.push(target),
        .builtin => {},
        else => return error.TypeError,
    }
    const name = target.builtin;
    if (eq(name, "print")) {
        var out = &ctx.stdout;
        const n = args.len - @as(u32, @intFromBool(keyword.len != 0));
        if (n != args.len) {
            if (args[n] != .stream or eq(args[n].stream, "stdin")) return error.TypeError;
            if (eq(args[n].stream, "stderr")) out = &ctx.stderr;
        }
        for (args[0..n], 0..) |value, i| {
            if (i > 0) try out.write(" ");
            try out.write(try ops.format(ctx, value, false));
        }
        try out.write("\n");
        return ctx.push(.none);
    }
    if (eq(name, "open")) return open(ctx, args);
    if (eq(name, "next")) {
        if (args.len < 1 or args.len > 2) return error.TypeError;
        const line = try stream.line(ctx, try stream.cursor(ctx, args[0]));
        if (line.len != 0) return ctx.push(.{ .str = line });
        if (args.len == 2) return ctx.push(args[1]);
        return error.StopIteration;
    }
    if (eq(name, "list") and args.len == 1 and (args[0] == .file or args[0] == .stream)) {
        return ctx.push(try stream.read(ctx, try stream.cursor(ctx, args[0]), "readlines", &.{}));
    }
    if (eq(name, "input")) {
        if (args.len > 1) return error.TypeError;
        if (args.len == 1) {
            const prompt = try ops.format(ctx, args[0], false);
            try ctx.charge(prompt.len);
            try ctx.stdout.write(prompt);
        }
        const line = try stream.line(ctx, &ctx.stdin);
        if (line.len == 0) return error.EOFError;
        return ctx.push(.{ .str = std.mem.trimEnd(u8, line, "\n") });
    }
    if (eq(name, "sum")) {
        if (args.len == 0 or args.len > 2) return error.TypeError;
        ctx.reduction = .{ .input = args[0], .pos = 0, .len = try ops.len(args[0]), .total = if (args.len == 2) args[1] else .{ .int = 0 } };
        return;
    }
    if (eq(name, "map")) {
        if (args.len != 2 or args[0] != .builtin or args[1] != .list) return error.TypeError;
        const values = try ctx.alloc.alloc(Value, args[1].list.len);
        try ctx.charge(values.len);
        for (values, args[1].list) |*dst, src| dst.* = try ops.builtin(ctx, args[0].builtin, &.{src});
        return ctx.push(.{ .list = values });
    }
    try ctx.push(try ops.builtin(ctx, name, args));
}

fn open(ctx: anytype, args: []const Value) Error!void {
    if (args.len < 1 or args.len > 2 or args[0] != .str) return error.TypeError;
    if (args.len == 2 and args[1] != .str) return error.TypeError;
    const mode = if (args.len == 2) args[1].str else "r";
    const file = try ctx.alloc.create(v.File);
    file.* = .{ .path = args[0].str, .mode = mode };
    if (eq(mode, "r")) return ctx.issue(.read, file.path, "", .{ .read = file });
    if (!eq(mode, "w") and !eq(mode, "a")) return error.ValueError;
    const result = Value{ .file = file };
    try ctx.issue(if (eq(mode, "w")) .write else .append, file.path, "", .{ .result = result });
}

fn method(ctx: anytype, a: Value, name: Bytes, args: []const Value) Error!void {
    switch (a) {
        .module => |module| return moduleCall(ctx, module, name, args),
        .file => |file| {
            if (file.closed) return error.ValueError;
            // The host acknowledges each write before the guest can call flush.
            if (eq(name, "flush") and args.len == 0) return ctx.push(.none);
            if (eq(name, "close") and args.len == 0) {
                file.closed = true;
                return ctx.push(.none);
            }
            if (eq(file.mode, "r")) return ctx.push(try stream.read(ctx, &file.data, name, args));
            if (!eq(name, "write")) return error.OSError;
            if (args.len != 1 or args[0] != .str) return error.TypeError;
            const result = Value{ .int = try ops.len(args[0]) };
            return ctx.issue(.append, file.path, args[0].str, .{ .result = result });
        },
        .stream => |channel| {
            if (eq(channel, "stdin")) return ctx.push(try stream.read(ctx, &ctx.stdin, name, args));
            if (!eq(name, "write")) return error.OSError;
            if (args.len != 1 or args[0] != .str) return error.TypeError;
            const out = if (eq(channel, "stderr")) &ctx.stderr else &ctx.stdout;
            try out.write(args[0].str);
            return ctx.push(.{ .int = try ops.len(args[0]) });
        },
        .frame => |data| {
            if (!eq(name, "groupby") or args.len != 1) return error.AttributeError;
            return ctx.push(.{ .grouped = try ctx.alloc.dupe(Value, &.{ data.*, args[0] }) });
        },
        .grouped => |group| {
            if (!eq(name, "sum") or args.len != 0) return error.AttributeError;
            const table = try ctx.alloc.create(Value);
            table.* = try lib.call(ctx, "pandas", "group_sum", group);
            return ctx.push(.{ .table = table });
        },
        .table => |table| {
            if (!eq(name, "to_dict") or args.len != 0) return error.AttributeError;
            return ctx.push(table.*);
        },
        else => try ctx.push(try ops.method(ctx, a, name, args)),
    }
}

fn moduleCall(ctx: anytype, module: Bytes, name: Bytes, args: []const Value) Error!void {
    // The embedded os namespace exposes path operations only, never the host environment.
    if (eq(module, "os")) return error.AttributeError;
    if (eq(module, "os.path") and eq(name, "exists")) {
        if (args.len != 1 or args[0] != .str) return error.TypeError;
        return ctx.issue(.read, args[0].str, "", .exists);
    }
    if (eq(module, "sys")) {
        if (!eq(name, "exit")) return error.AttributeError;
        if (args.len > 1) return error.TypeError;
        if (args.len == 0 or args[0] == .none) {
            ctx.status = 0;
            return;
        }
        if (args[0] == .int) {
            ctx.status = @intCast(@mod(args[0].int, 256));
            return;
        }
        try ctx.stderr.write(try ops.format(ctx, args[0], false));
        try ctx.stderr.write("\n");
        ctx.status = 1;
        return;
    }
    if (eq(module, "pandas")) {
        if (!eq(name, "DataFrame") or args.len != 1) return error.AttributeError;
        const data = try ctx.alloc.create(Value);
        data.* = args[0];
        return ctx.push(.{ .frame = data });
    }
    if (eq(module, "matplotlib.pyplot")) {
        if (eq(name, "plot") and args.len == 2) {
            ctx.plot = try ctx.alloc.dupe(Value, args);
            return ctx.push(.none);
        }
        if (!eq(name, "savefig") or args.len != 1 or args[0] != .str) return error.AttributeError;
        const plot = ctx.plot orelse return error.ValueError;
        const svg = try lib.call(ctx, module, "svg", plot);
        if (svg != .str) return error.TypeError;
        return ctx.issue(.write, args[0].str, svg.str, .{ .result = .none });
    }
    try ctx.push(try lib.call(ctx, module, name, args));
}
