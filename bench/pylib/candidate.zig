//! Run the reference programs inside the Python VM. Compare one fresh job per repetition.
const std = @import("std");
const linux = std.os.linux;
const vm = @import("python_vm");
const eq = std.mem.eql;
const Case = struct {
    name: []const u8,
    source: []const u8,
    stdout: []const u8 = "",
    packages: []const []const u8 = &.{},
};
const cases = [_]Case{
    .{ .name = "dot", .source = @embedFile("dot.py"), .packages = &.{"numpy"}, .stdout = "42\n" },
    .{
        .name = "group",
        .source = @embedFile("group.py"),
        .packages = &.{"pandas"},
        .stdout = "{'v': {'a': 7, 'b': 10}}\n",
    },
    .{ .name = "plot", .source = @embedFile("plot.py"), .packages = &.{"matplotlib"} },
    .{ .name = "json", .source = @embedFile("json.py"), .stdout = "{\"a\": [2, 5]}\n" },
    .{
        .name = "vectors",
        .source = @embedFile("vectors.py"),
        .packages = &.{"numpy"},
        .stdout = "11453245440\n",
    },
    .{
        .name = "rows",
        .source = @embedFile("rows.py"),
        .packages = &.{"pandas"},
        .stdout = "{'v': {'east': 523776, 'west': 1572352}, 'n': {'east': 512, 'west': 1536}}\n",
    },
    .{ .name = "line", .source = @embedFile("line.py"), .packages = &.{"matplotlib"} },
    .{ .name = "records", .source = @embedFile("records.py"), .stdout = "True\n" },
};

pub fn main(init: std.process.Init.Minimal) !void {
    if (@import("builtin").os.tag == .freestanding) return;
    const args = init.args.vector;
    const warm = args.len == 4 and eq(u8, std.mem.span(args[3]), "warm");
    if (args.len != 3 and !warm) return error.Usage;
    const name = std.mem.span(args[1]);
    const count = try std.fmt.parseInt(u32, std.mem.span(args[2]), 10);
    if (count == 0) return error.Usage;
    const machine = try std.heap.page_allocator.create(vm.Machine);
    defer std.heap.page_allocator.destroy(machine);
    for (cases) |case| {
        if (!eq(u8, name, case.name)) continue;
        if (warm) for (0..50) |_| try execute(machine, case);
        const start = if (warm) try nanos(.MONOTONIC) else 0;
        const cpu = if (warm) try nanos(.PROCESS_CPUTIME_ID) else 0;
        for (0..count) |_| try execute(machine, case);
        if (warm) {
            const spent = try nanos(.PROCESS_CPUTIME_ID) - cpu;
            const elapsed = try nanos(.MONOTONIC) - start;
            std.debug.assert(elapsed >= 0);
            std.debug.assert(spent >= 0);
            var buf: [64]u8 = undefined;
            const row = try std.fmt.bufPrint(&buf, "{d} {d}\n", .{ elapsed, spent });
            if (linux.write(1, row.ptr, row.len) != row.len) return error.Write;
        }
        return;
    }
    return error.Usage;
}

fn nanos(clock: linux.clockid_t) !i64 {
    var ts: linux.timespec = undefined;
    if (linux.clock_gettime(clock, &ts) != 0) return error.Clock;
    std.debug.assert(ts.nsec >= 0);
    std.debug.assert(ts.nsec < std.time.ns_per_s);
    return ts.sec * std.time.ns_per_s + ts.nsec;
}

export fn sample(index: u32, count: u32) u32 {
    if (index >= cases.len or count == 0 or count > 50) return 1;
    const State = struct {
        var machine: vm.Machine = undefined;
    };
    for (0..count) |_| execute(&State.machine, cases[index]) catch return 2;
    return 0;
}

fn execute(machine: *vm.Machine, case: Case) !void {
    try machine.init(.{
        .argv = &.{ "python3", "-c", case.source },
        .stdin = "",
        .fuel = 1000000,
        .packages = case.packages,
    });
    const line = eq(u8, case.name, "line");
    const plot = line or eq(u8, case.name, "plot");
    var wrote = false;
    for (0..3) |_| switch (machine.run(1000000)) {
        .paused => return error.UnexpectedPause,
        .request => |req| {
            if (!plot or wrote or req.kind != .write or !eq(u8, req.path, "line.svg"))
                return error.Denied;
            if (!std.mem.startsWith(u8, req.data, "<svg ") or
                !std.mem.endsWith(u8, req.data, "</svg>\n")) return error.BadFrame;
            const points = "73.832727 295.488000L236.160000 53.568000L398.487273 214.848000";
            const start = std.mem.indexOf(u8, req.data, "M" ++ points) orelse return error.BadPoints;
            var rest = req.data[start + points.len + 1 ..];
            if (line) for (1..128) |_| {
                if (!std.mem.startsWith(u8, rest, "L" ++ points)) return error.BadPoints;
                rest = rest[points.len + 1 ..];
            };
            if (!eq(u8, rest, "\"/>\n</svg>\n")) return error.BadPoints;
            wrote = true;
            try machine.@"resume"(req.id, .{ .ok = "" });
        },
        .done => |result| {
            if (result.code != 0 or result.stderr.len != 0 or wrote != plot or
                !eq(u8, result.stdout, case.stdout))
            {
                if (@import("builtin").os.tag != .freestanding)
                    std.debug.print("{s}: {s}{s}", .{ case.name, result.stderr, result.stdout });
                return error.UnexpectedResult;
            }
            return;
        },
    };
    return error.TooManyStops;
}
