//! The `awk` command, as GNU awk 5.3 behaves: its options, the order of BEGIN, the
//! records and END, and its exit statuses. The program compiles once (`compile.zig`) and
//! runs on the machine in `vm.zig`, with every value in one arena that ends with the
//! command.
const std = @import("std");
const assert = std.debug.assert;
/// The longest slice the shell holds: its offsets and lengths fit in 32 bits.
const max_len = std.math.maxInt(u32);
const Bytes = []const u8;
const interp = @import("../interp.zig");
const code = @import("code.zig");
const compile = @import("compile.zig");
const value = @import("value.zig");
const lex = @import("lex.zig");
const io = @import("io.zig");
const vmod = @import("vm.zig");
const Vm = vmod.Vm;
const Value = value.Value;
const Shell = interp.Shell;
const slot = code.slot;

const Options = struct {
    fs: ?Bytes = null,
    assigns: std.ArrayList(Bytes) = .empty,
    files: std.ArrayList(Bytes) = .empty,
    program: ?Bytes = null,
    operands: []const Bytes = &.{},
};

fn usage(sh: *Shell, comptime fmt: []const u8, args: anytype) u8 {
    assert(sh.frames.items.len <= interp.max_frames);
    assert(sh.timeout_count <= interp.max_timeouts);
    const text = sh.alloc().print("awk: " ++ fmt ++ "\n", args) catch return 1;
    sh.write(2, text) catch {};
    sh.write(2, "Usage: awk [POSIX or GNU style options] -f progfile [--] file ...\n" ++
        "Usage: awk [POSIX or GNU style options] [--] 'program' file ...\n") catch {};
    return 1;
}

fn parseArgs(sh: *Shell, a: std.mem.Allocator, argv: []const Bytes, o: *Options) !?u8 {
    assert(sh.frames.items.len <= interp.max_frames);
    var i: u32 = 1;
    while (i < argv.len) : (i += 1) {
        const arg = argv[i];
        if (std.mem.eql(u8, arg, "--")) {
            i += 1;
            break;
        }
        if (arg.len < 2 or arg[0] != '-') break;
        const c = arg[1];
        if (c != 'F' and c != 'v' and c != 'f' and c != 'e') {
            if (std.mem.eql(u8, arg, "--version")) {
                try sh.write(1, "GNU Awk 5.3.2, API 4.0\n");
                return 0;
            }
            return usage(sh, "{s}: unknown option", .{arg});
        }
        const val = if (arg.len > 2) arg[2..] else blk: {
            i += 1;
            if (i >= argv.len) return usage(sh, "option requires an argument -- {c}", .{c});
            break :blk argv[i];
        };
        switch (c) {
            'F' => o.fs = val,
            'v' => try o.assigns.append(a, val),
            'f' => try o.files.append(a, val),
            else => o.program = val,
        }
    }
    if (o.files.items.len == 0 and o.program == null) {
        if (i >= argv.len) return usage(sh, "no program text", .{});
        o.program = argv[i];
        i += 1;
    }
    o.operands = argv[i..];
    assert(i <= argv.len);
    return null;
}

/// Runs `awk` with its arguments.
pub fn awk(sh: *Shell, argv: []const Bytes) interp.Error!u8 {
    assert(sh.frames.items.len <= interp.max_frames);
    assert(argv.len > 0);
    var arena: std.heap.ArenaAllocator = .init(sh.gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var o: Options = .{};
    if (try parseArgs(sh, a, argv, &o)) |status| return status;
    var src: std.ArrayList(u8) = .empty;
    for (o.files.items) |f| {
        const text = sh.readPath(a, f) catch {
            const msg = try a.print("awk: fatal: can't open source file `{s}' for reading: " ++
                "No such file or directory\n", .{f});
            try sh.write(2, msg);
            return 2;
        };
        try src.appendSlice(a, text);
        assert(src.items.len >= text.len);
        try src.append(a, '\n');
    }
    if (o.program) |p| try src.appendSlice(a, p);
    const prog = compile.compile(a, src.items) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        error.Syntax => {
            const msg = try a.print("awk: cmd. line:1: {s}\nawk: cmd. line:1: syntax error\n", .{
                firstLine(src.items),
            });
            try sh.write(2, msg);
            return 1;
        },
        error.DivZero, error.ModZero => {
            const at: Bytes = if (e == error.ModZero) " in `%'" else "";
            const msg = try a.print("awk: cmd. line:1: error: division by zero attempted{s}\n", .{
                at,
            });
            try sh.write(2, msg);
            return 1;
        },
    };
    return execute(sh, a, &prog, &o) catch |e| switch (e) {
        error.Fatal => 2,
        error.OutOfMemory => error.OutOfMemory,
        error.Limit => error.Limit,
    };
}

fn firstLine(s: Bytes) Bytes {
    assert(s.len <= max_len);
    return s[0 .. std.mem.findScalar(u8, s, '\n') orelse s.len];
}

fn execute(
    sh: *Shell,
    a: std.mem.Allocator,
    p: *const code.Program,
    o: *const Options,
) vmod.Error!u8 {
    assert(sh.frames.items.len <= interp.max_frames);
    assert(sh.timeout_count <= interp.max_timeouts);
    var scratch: std.heap.ArenaAllocator = .init(sh.gpa);
    defer scratch.deinit();
    var vm: Vm = .{
        .a = scratch.allocator(),
        .keep = a,
        .scratch = &scratch,
        .sh = sh,
        .p = p,
        .globals = try a.alloc(vmod.Cell, p.globals.len),
        .ranges = try a.alloc(bool, p.rules.len),
        .statics = try a.alloc(?@import("../regex.zig").Regex, p.regexes.len),
        .search = .init(sh.gpa),
    };
    defer vm.search.deinit();
    @memset(vm.globals, .{ .val = .{} });
    @memset(vm.ranges, false);
    @memset(vm.statics, null);
    try setup(&vm, o);
    for (o.assigns.items) |s| if (!try io.assignment(&vm, s))
        return usage(sh, "`{s}' argument to `-v' not in `var=value' form", .{s});
    const status = try body(&vm);
    try io.closeAll(&vm);
    return status;
}

fn setup(vm: *Vm, o: *const Options) vmod.Error!void {
    assert(vm.globals.len <= max_len);
    const a = vm.keep;
    const g = vm.globals;
    g[slot.fs] = .{ .val = Value.str(if (o.fs) |f| try fieldSep(a, f) else " ") };
    g[slot.ofs] = .{ .val = Value.str(" ") };
    g[slot.ors] = .{ .val = Value.str("\n") };
    g[slot.rs] = .{ .val = Value.str("\n") };
    g[slot.subsep] = .{ .val = Value.str("\x1c") };
    g[slot.convfmt] = .{ .val = Value.str("%.6g") };
    g[slot.ofmt] = .{ .val = Value.str("%.6g") };
    g[slot.nr] = .{ .val = Value.num(0) };
    g[slot.fnr] = .{ .val = Value.num(0) };
    g[slot.rstart] = .{ .val = Value.num(0) };
    g[slot.rlength] = .{ .val = Value.num(-1) };
    g[slot.filename] = .{ .val = Value.str("") };
    const env = try a.create(vmod.Array);
    env.* = .empty;
    const exported = vm.sh.exported(a) catch return error.OutOfMemory;
    for (exported) |e| try env.put(a, e.name, Value.input(e.value));
    g[slot.environ] = .{ .arr = env };
    const args = try a.create(vmod.Array);
    args.* = .empty;
    try args.put(a, "0", Value.str("awk"));
    for (o.operands, 1..) |op, k| try args.put(a, try a.print("{d}", .{k}), Value.input(op));
    g[slot.argv] = .{ .arr = args };
    g[slot.argc] = .{ .val = Value.num(@floatFromInt(o.operands.len + 1)) };
    assert(g.len >= code.specials.len);
}

/// The FS an `-F` option names, with escapes decoded as in a string. As in gawk outside
/// POSIX mode, `-Ft` names the letter.
fn fieldSep(a: std.mem.Allocator, f: Bytes) !Bytes {
    assert(f.len <= max_len);
    var out: std.ArrayList(u8) = .empty;
    var i: u32 = 0;
    while (i < f.len) {
        if (f[i] == '\\' and i + 1 < f.len) {
            i += 1 + try lex.escape(a, &out, f[i + 1 ..]);
            continue;
        }
        try out.append(a, f[i]);
        assert(out.items.len > 0);
        i += 1;
    }
    return out.items;
}

/// Runs BEGIN, the records and END. An `exit` skips to END, and one in END ends the run.
fn body(vm: *Vm) vmod.Error!u8 {
    assert(vm.globals.len <= max_len);
    assert(vm.pc <= vm.p.code.len);
    var exited = false;
    for (vm.p.begins) |entry| if (try vm.run(entry) == .exit) {
        exited = true;
        break;
    };
    if (!exited and vm.p.reads) exited = try records(vm);
    for (vm.p.ends) |entry| if (try vm.run(entry) == .exit) break;
    return vm.status;
}

/// Runs the rules on every record. Returns whether a rule ran `exit`.
fn records(vm: *Vm) vmod.Error!bool {
    assert(vm.globals.len <= max_len);
    assert(vm.pc <= vm.p.code.len);
    for (0..std.math.maxInt(u32)) |_| {
        assert(vm.stack.items.len == 0);
        assert(vm.frames.items.len == 0);
        // The last record stays `$0` in END, and a rule may have built it or its fields in
        // the scratch, so the scratch goes only once another record replaces it. The next
        // record's own bytes are the input's, which `keep` holds.
        const rec = try io.nextMain(vm) orelse return false;
        vm.resetScratch();
        try vm.setRecord(rec);
        for (vm.p.rules, 0..) |rule, k| {
            const out = try apply(vm, rule, @intCast(k)) orelse continue;
            switch (out) {
                .done => continue,
                .next => break,
                .nextfile => {
                    vm.input.src = null;
                    break;
                },
                .exit => return true,
            }
        }
    }
    unreachable;
}

/// Runs one rule on the record. Returns the action's outcome, or null when it did not run.
fn apply(vm: *Vm, rule: code.Rule, k: u32) vmod.Error!?vmod.Outcome {
    assert(vm.globals.len <= max_len);
    assert(vm.pc <= vm.p.code.len);
    switch (rule.kind) {
        .always => {},
        .expr => switch (try vm.matched(rule.pat1)) {
            .out => |o| return o,
            .yes => |y| if (!y) return null,
        },
        .range => {
            if (!vm.ranges[k]) {
                switch (try vm.matched(rule.pat1)) {
                    .out => |o| return o,
                    .yes => |y| if (!y) return null,
                }
                vm.ranges[k] = true;
            }
            switch (try vm.matched(rule.pat2)) {
                .out => |o| return o,
                .yes => |y| if (y) {
                    vm.ranges[k] = false;
                },
            }
        },
    }
    return try vm.run(rule.action);
}
