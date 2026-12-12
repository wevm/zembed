//! Runs ES module graphs on zjs and on quickjs-ng and compares what each printed:
//! `zig build jsmod`, differential (2). zjs links and evaluates through its module host
//! (`src/module.zig`), and quickjs-ng through its own loader (`tools/jsmod_qjs.c`).
//!
//! `tests/js/modules.txt` holds the cases. A line `=== NAME` starts a case and `--- FILE`
//! starts one of its files, and each case runs `main.js`. A specifier that starts with `.`
//! resolves against the importing file's directory, as quickjs-ng's default normalization
//! does, and any other names a file as written. A graph prints with `print`, and the
//! harness adds `fulfilled` or `rejected NAME` for the entry's promise, or `threw NAME` when
//! it fails to load or link.
//!
//! A case with a file `expect` runs on zjs alone, and what it prints must equal that file.
//! It records ECMA-262's result where quickjs-ng departs from it, and a comment in the case
//! cites the section. djs has no module host to record from (`src/module.zig`).
//!
//! jsmod CASES [--only NAME] [--show]

const std = @import("std");
const assert = std.debug.assert;
const js = @import("js");
const cell_mod = @import("cell");

/// The harness loads modules through zjs's linker (`src/compiler.zig`, `modules`).
pub const zjs_modules = true;

const Value = js.heap.Value;

/// The prelude both engines run as a script before the graph.
const prelude =
    \\globalThis.__out = []
    \\globalThis.print = (...a) => { __out.push(a.map(String).join(' ')) }
    \\globalThis.__threw = (e) => { __out.push('threw ' + (e && e.name)) }
    \\globalThis.__watch = (p) => p.then(() => __out.push('fulfilled'), (e) => __out.push('rejected ' + (e && e.name)))
;

extern fn jsmod_qjs_run(load: *const fn (?*anyopaque, [*:0]const u8, *usize) callconv(.c) ?[*]const u8, ctx: ?*anyopaque, prelude: [*]const u8, prelude_len: usize, out: [*]u8, cap: usize) usize;

const File = struct { name: []const u8, text: []const u8 };
const Case = struct { name: []const u8, files: []const File };

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    if (args.len < 2) {
        std.debug.print("usage: jsmod CASES [--only NAME] [--show]\n", .{});
        std.process.exit(2);
    }
    var only: ?[]const u8 = null;
    var show = false;
    var i: u32 = 2;
    while (i < args.len) : (i += 1) {
        if (std.mem.eql(u8, args[i], "--show")) show = true;
        if (std.mem.eql(u8, args[i], "--only") and i + 1 < args.len) only = args[i + 1];
    }
    const text = try std.Io.Dir.cwd().readFileAlloc(init.io, args[1], arena, .limited(4 << 20));
    const cases = try parse(arena, text);
    var failed: u32 = 0;
    var ran: u32 = 0;
    for (cases) |case| {
        if (only) |name| if (!std.mem.eql(u8, name, case.name)) continue;
        ran += 1;
        const expect = source(&case, "expect");
        const want = if (expect) |e| std.mem.trimEnd(u8, e, "\n") else try runQuickjs(arena, case);
        const got = try runZjs(arena, case);
        if (show) std.debug.print("=== {s}\n{s}\n", .{ case.name, got });
        if (std.mem.eql(u8, want, got)) continue;
        failed += 1;
        const oracle = if (expect != null) "expect" else "quickjs-ng";
        const fmt = "jsmod: {s} differs\n--- {s}\n{s}\n--- zjs\n{s}\n";
        std.debug.print(fmt, .{ case.name, oracle, want, got });
    }
    std.debug.print("jsmod: {d} cases, {d} differ\n", .{ ran, failed });
    if (only != null and ran == 0) std.process.exit(2);
    if (failed > 0) std.process.exit(1);
}

/// Splits the cases file into cases and their files.
fn parse(a: std.mem.Allocator, text: []const u8) ![]const Case {
    var cases: std.ArrayList(Case) = .empty;
    var files: std.ArrayList(File) = .empty;
    var name: ?[]const u8 = null;
    var file: ?[]const u8 = null;
    var start: u32 = 0;
    var lines = std.mem.splitScalar(u8, text, '\n');
    var at: u32 = 0;
    while (lines.next()) |line| : (at += @intCast(line.len + 1)) {
        const is_case = std.mem.startsWith(u8, line, "=== ");
        if (!is_case and !std.mem.startsWith(u8, line, "--- ")) continue;
        if (file) |f| try files.append(a, .{ .name = f, .text = text[start..at] });
        file = null;
        if (is_case) {
            if (name) |n| try cases.append(a, .{ .name = n, .files = try files.toOwnedSlice(a) });
            name = line[4..];
        } else file = line[4..];
        start = at + @as(u32, @intCast(line.len)) + 1;
    }
    if (file) |f| try files.append(a, .{ .name = f, .text = text[start..@min(at, text.len)] });
    if (name) |n| try cases.append(a, .{ .name = n, .files = try files.toOwnedSlice(a) });
    return cases.items;
}

fn source(case: *const Case, name: []const u8) ?[]const u8 {
    for (case.files) |f| if (std.mem.eql(u8, f.name, name)) return f.text;
    return null;
}

fn qjsLoad(ctx: ?*anyopaque, name: [*:0]const u8, len: *usize) callconv(.c) ?[*]const u8 {
    const case: *const Case = @ptrCast(@alignCast(ctx.?));
    const text = source(case, std.mem.span(name)) orelse return null;
    len.* = text.len;
    return text.ptr;
}

fn runQuickjs(a: std.mem.Allocator, case: Case) ![]const u8 {
    const out = try a.alloc(u8, 64 << 10);
    var c = case;
    const n = jsmod_qjs_run(qjsLoad, &c, prelude.ptr, prelude.len, out.ptr, out.len);
    return out[0..n];
}

/// The loader of a case for zjs: keys are file names, normalized as quickjs-ng does.
const Loader = struct {
    a: std.mem.Allocator,
    case: *const Case,

    fn resolve(ctx: *anyopaque, specifier: []const u8, referrer: ?[]const u8) ?[]const u8 {
        const l: *Loader = @ptrCast(@alignCast(ctx));
        if (specifier.len == 0 or specifier[0] != '.') return specifier;
        const dir = std.fs.path.dirnamePosix(referrer orelse "main.js") orelse "";
        return normalize(l.a, dir, specifier) catch null;
    }

    fn load(ctx: *anyopaque, key: []const u8) ?[]const u8 {
        const l: *Loader = @ptrCast(@alignCast(ctx));
        return source(l.case, key);
    }
};

/// `specifier` against directory `dir`, with each `.` and `..` part folded.
fn normalize(a: std.mem.Allocator, dir: []const u8, specifier: []const u8) ![]const u8 {
    var parts: std.ArrayList([]const u8) = .empty;
    var it = std.mem.splitScalar(u8, dir, '/');
    while (it.next()) |p| if (p.len > 0) try parts.append(a, p);
    var rest = std.mem.splitScalar(u8, specifier, '/');
    while (rest.next()) |p| {
        if (std.mem.eql(u8, p, ".") or p.len == 0) continue;
        if (std.mem.eql(u8, p, "..")) {
            _ = parts.pop();
            continue;
        }
        try parts.append(a, p);
    }
    return std.mem.join(a, "/", parts.items);
}

fn runZjs(a: std.mem.Allocator, case: Case) ![]const u8 {
    var c = cell_mod.Cell.open(.{ .memory_bytes = 64 << 20, .seed = 1 }) catch return "zjs: out of memory at open";
    defer c.close();
    const vm = c.vm;
    vm.fuel = std.math.maxInt(u64);
    if (js.module.enable(vm, a) != .value) return "zjs: modules failed to start";
    if (js.evaluate(vm, a, prelude, .script, 1) != .value) return "zjs: prelude failed";
    var l: Loader = .{ .a = a, .case = &case };
    const loader: js.module.Loader = .{ .ctx = &l, .resolve = Loader.resolve, .load = Loader.load };
    const loaded = js.module.load(vm, a, &loader, "main.js");
    switch (loaded) {
        .value => {
            const promise = js.module.evaluate(vm, a, "main.js");
            try report(vm, "__watch", promise);
        },
        else => try report(vm, "__threw", loaded),
    }
    _ = js.runJobs(vm);
    const g = Value.object(vm.realm.global);
    const out = try js.vm.getProp(vm, g, try vm.key("__out"));
    const sep = Value.string(try vm.key("\n"));
    const joined = try js.vm.joinArray(vm, out, sep.payload());
    var aw: std.Io.Writer.Allocating = .init(a);
    try vm.heap.writeUtf8(joined, &aw.writer);
    return aw.written();
}

/// Calls the prelude's `fn` with the value `outcome` holds.
fn report(vm: *js.vm.Vm, comptime name: []const u8, outcome: js.Outcome) !void {
    const v: Value = switch (outcome) {
        .value, .threw => |x| x,
        else => .undefined,
    };
    vm.extra_roots[0] = v;
    const f = try js.vm.getProp(vm, Value.object(vm.realm.global), try vm.key(name));
    _ = js.call(vm, f, .undefined, &.{vm.extra_roots[0]});
}
