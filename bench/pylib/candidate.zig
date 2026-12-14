//! Run the reference programs inside the Python VM. Compare one fresh job per repetition.
const std = @import("std");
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
};

pub fn main(init: std.process.Init.Minimal) !void {
    if (@import("builtin").os.tag == .freestanding) return;
    const args = init.args.vector;
    if (args.len != 3) return error.Usage;
    const name = std.mem.span(args[1]);
    const count = try std.fmt.parseInt(u32, std.mem.span(args[2]), 10);
    if (count == 0) return error.Usage;
    const machine = try std.heap.page_allocator.create(vm.Machine);
    defer std.heap.page_allocator.destroy(machine);
    for (cases) |case| {
        if (!eq(u8, name, case.name)) continue;
        for (0..count) |_| try execute(machine, case);
        return;
    }
    return error.Usage;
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
    const plot = eq(u8, case.name, "plot");
    var wrote = false;
    for (0..3) |_| switch (machine.run(1000000)) {
        .paused => return error.UnexpectedPause,
        .request => |req| {
            if (!plot or wrote or req.kind != .write or !eq(u8, req.path, "line.svg"))
                return error.Denied;
            if (!std.mem.startsWith(u8, req.data, "<svg ") or
                !std.mem.endsWith(u8, req.data, "</svg>\n")) return error.BadFrame;
            if (std.mem.indexOf(u8, req.data, "M73.832727 295.488000L236.160000 53.568000" ++
                "L398.487273 214.848000") == null) return error.BadPoints;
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
