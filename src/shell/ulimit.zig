//! The `ulimit` builtin over the limits each process holds. bash 5.3 Reference Manual,
//! section 4.2, and bash's `builtins/ulimit.def` for the labels, widths and parsing.
//!
//! The limits are state of the shell, not of a host process: a subshell or job copies its
//! shell's, and a change in one stays there. The defaults are the limits of the host the
//! goldens were recorded on, so `ulimit -a` matches it.
const std = @import("std");
const assert = std.debug.assert;
const interp = @import("interp.zig");
const Bytes = []const u8;
const Shell = interp.Shell;
const Error = interp.Error;

/// A limit with no bound.
pub const unlimited: u64 = std.math.maxInt(u64);

const Resource = struct { opt: u8, label: Bytes, unit: Bytes, default: u64 };

/// The resources in the order `ulimit -a` lists them.
pub const resources = [_]Resource{
    .{
        .opt = 'R',
        .label = "real-time non-blocking time",
        .unit = "microseconds",
        .default = unlimited,
    },
    .{
        .opt = 'c',
        .label = "core file size",
        .unit = "blocks",
        .default = 0,
    },
    .{
        .opt = 'd',
        .label = "data seg size",
        .unit = "kbytes",
        .default = unlimited,
    },
    .{
        .opt = 'e',
        .label = "scheduling priority",
        .unit = "",
        .default = 0,
    },
    .{
        .opt = 'f',
        .label = "file size",
        .unit = "blocks",
        .default = unlimited,
    },
    .{
        .opt = 'i',
        .label = "pending signals",
        .unit = "",
        .default = 31328,
    },
    .{
        .opt = 'l',
        .label = "max locked memory",
        .unit = "kbytes",
        .default = unlimited,
    },
    .{
        .opt = 'm',
        .label = "max memory size",
        .unit = "kbytes",
        .default = unlimited,
    },
    .{
        .opt = 'n',
        .label = "open files",
        .unit = "",
        .default = 1048576,
    },
    .{
        .opt = 'p',
        .label = "pipe size",
        .unit = "512 bytes",
        .default = 8,
    },
    .{
        .opt = 'q',
        .label = "POSIX message queues",
        .unit = "bytes",
        .default = 819200,
    },
    .{
        .opt = 'r',
        .label = "real-time priority",
        .unit = "",
        .default = 0,
    },
    .{
        .opt = 's',
        .label = "stack size",
        .unit = "kbytes",
        .default = 8192,
    },
    .{
        .opt = 't',
        .label = "cpu time",
        .unit = "seconds",
        .default = unlimited,
    },
    .{
        .opt = 'u',
        .label = "max user processes",
        .unit = "",
        .default = unlimited,
    },
    .{
        .opt = 'v',
        .label = "virtual memory",
        .unit = "kbytes",
        .default = unlimited,
    },
    .{
        .opt = 'x',
        .label = "file locks",
        .unit = "",
        .default = unlimited,
    },
};

pub const count = resources.len;

/// The index of the open files limit, `-n`.
pub const nofile: u32 = index('n').?;

/// The soft and hard limits of a process.
pub const Limits = struct {
    soft: [count]u64 = defaults(),
    hard: [count]u64 = hardDefaults(),
};

fn defaults() [count]u64 {
    comptime assert(count == 17);
    var out: [count]u64 = undefined;
    for (resources, 0..) |r, i| out[i] = r.default;
    assert(out[1] == 0);
    return out;
}

fn hardDefaults() [count]u64 {
    var out = defaults();
    assert(resources[1].opt == 'c');
    out[1] = unlimited;
    assert(out[0] == unlimited);
    return out;
}

fn index(opt: u8) ?u32 {
    assert(count == 17);
    assert(opt != 0);
    for (resources, 0..) |r, i| {
        if (r.opt == opt) return @intCast(i);
    }
    return null;
}

const usage = "ulimit: usage: ulimit [-SHabcdefiklmnpqrstuvxPRT] [limit]";

/// One resource an invocation names, with the value it sets, if any.
const Item = struct { res: u32, value: ?Bytes = null };

const Parsed = struct {
    items: [count * 2]Item = undefined,
    len: u32 = 0,
    soft: bool = false,
    hard: bool = false,
    all: bool = false,
};

fn invalid(sh: *Shell, opt: Bytes) u8 {
    assert(opt.len > 0);
    assert(sh.frames.items.len <= interp.max_frames);
    sh.report("ulimit: {s}: invalid option", .{opt});
    sh.write(2, usage ++ "\n") catch {};
    return 2;
}

fn add(p: *Parsed, item: Item) void {
    assert(item.res < count);
    if (p.len >= p.items.len) return;
    p.items[p.len] = item;
    p.len += 1;
    assert(p.len <= p.items.len);
}

/// Reads the options: each resource takes a value attached or in the next operand that
/// does not start with `-`, and after `--` the first operand sets the last resource named.
fn parse(sh: *Shell, argv: []const Bytes, p: *Parsed) ?u8 {
    assert(argv.len > 0);
    assert(p.len == 0);
    var i: u32 = 1;
    while (i < argv.len) : (i += 1) {
        const arg = argv[i];
        if (std.mem.eql(u8, arg, "--")) {
            i += 1;
            break;
        }
        if (arg.len < 2 or arg[0] != '-') break;
        if (arg[1] == '-') return invalid(sh, "--");
        var k: u32 = 1;
        while (k < arg.len) : (k += 1) {
            const c = arg[k];
            switch (c) {
                'S' => p.soft = true,
                'H' => p.hard = true,
                'a' => p.all = true,
                else => {
                    const res = index(c) orelse {
                        const opt = sh.alloc().print("-{c}", .{c}) catch "-";
                        return invalid(sh, opt);
                    };
                    if (k + 1 < arg.len and std.ascii.isDigit(arg[k + 1])) {
                        add(p, .{ .res = res, .value = arg[k + 1 ..] });
                        break;
                    }
                    const next = if (i + 1 < argv.len) argv[i + 1] else "";
                    if (next.len > 0 and next[0] != '-') {
                        add(p, .{ .res = res, .value = next });
                        i += 1;
                        break;
                    }
                    if (next.len > 1 and next[0] == '-' and std.ascii.isDigit(next[1])) {
                        return invalid(sh, next);
                    }
                    add(p, .{ .res = res });
                },
            }
        }
    }
    if (i < argv.len) {
        if (p.len == 0) add(p, .{ .res = index('f').? });
        if (p.items[p.len - 1].value == null) p.items[p.len - 1].value = argv[i];
    }
    if (p.len == 0 and !p.all) add(p, .{ .res = index('f').? });
    return null;
}

/// The `ulimit` builtin.
pub fn ulimit(sh: *Shell, at: u32, argv: []const Bytes) Error!?u8 {
    assert(argv.len > 0);
    assert(at < sh.frames.items.len);
    var p: Parsed = .{};
    if (parse(sh, argv, &p)) |status| return status;
    const limits = &sh.env.limits;
    if (p.all) {
        for (0..count) |r| try show(sh, limits, p.hard, @intCast(r), true);
    }
    const labeled = p.len > 1 or p.all;
    var status: u8 = 0;
    for (p.items[0..p.len]) |item| {
        if (item.value) |v| {
            if (!try set(sh, limits, p, item.res, v)) status = 1;
        } else if (!p.all) try show(sh, limits, p.hard and !p.soft, item.res, labeled);
    }
    assert(status <= 1);
    return status;
}

fn set(sh: *Shell, limits: *Limits, p: Parsed, res: u32, text: Bytes) Error!bool {
    assert(res < count);
    assert(text.len <= std.math.maxInt(u32));
    const value: u64 = if (std.mem.eql(u8, text, "unlimited"))
        unlimited
    else if (std.mem.eql(u8, text, "soft"))
        limits.soft[res]
    else if (std.mem.eql(u8, text, "hard"))
        limits.hard[res]
    else
        std.fmt.parseInt(u64, text, 10) catch {
            sh.report("ulimit: {s}: invalid number", .{text});
            return false;
        };
    // bash scales a size to bytes and refuses a value that overflows (ulimit.def).
    const unit = resources[res].unit;
    const scaled = std.mem.eql(u8, unit, "kbytes") or std.mem.eql(u8, unit, "blocks");
    if (scaled and value != unlimited and @mulWithOverflow(value, @as(u64, 1024))[1] == 1) {
        sh.report("ulimit: {s}: limit out of range", .{text});
        return false;
    }
    const both = !p.soft and !p.hard;
    if ((p.hard or both) and value > limits.hard[res]) {
        sh.report("ulimit: {s}: cannot modify limit: Operation not permitted", .{
            resources[res].label,
        });
        return false;
    }
    if ((p.soft or both) and value > limits.hard[res] and !(p.hard or both)) {
        sh.report("ulimit: {s}: cannot modify limit: Invalid argument", .{
            resources[res].label,
        });
        return false;
    }
    if (p.hard or both) limits.hard[res] = value;
    if (p.soft or both) limits.soft[res] = value;
    return true;
}

fn show(sh: *Shell, limits: *const Limits, hard: bool, res: u32, labeled: bool) Error!void {
    assert(res < count);
    assert(sh.frames.items.len <= interp.max_frames);
    const v = if (hard) limits.hard[res] else limits.soft[res];
    const a = sh.alloc();
    const value = if (v == unlimited) "unlimited" else try a.print("{d}", .{v});
    if (!labeled) return sh.print(1, "{s}\n", .{value});
    const r = resources[res];
    const unit = if (r.unit.len > 0)
        try a.print("({s}, -{c}) ", .{ r.unit, r.opt })
    else
        try a.print("(-{c}) ", .{r.opt});
    try sh.print(1, "{s: <20} {s: >20}{s}\n", .{ r.label, unit, value });
}
