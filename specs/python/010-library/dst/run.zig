//! Drive fresh jobs in reused storage. Compare sliced runs with the same uninterrupted source.
const std = @import("std");
const vm = @import("python_vm");
const eq = std.mem.eql;
const budget = 1000000;

const Program = struct {
    source: []const u8,
    output: []const u8,
    packages: []const []const u8 = &.{},
    writes: bool = false,
};

const programs = [_]Program{
    .{
        .source = "import numpy as np\nprint(np.dot([2, 5], [6, 6]))",
        .output = "42\n",
        .packages = &.{"numpy"},
    },
    .{
        .source =
        \\import pandas as pd
        \\frame = pd.DataFrame({'k':['b','a','b'],'v':[2,7,8]})
        \\print(frame.groupby('k').sum().to_dict())
        ,
        .output = "{'v': {'a': 7, 'b': 10}}\n",
        .packages = &.{"pandas"},
    },
    .{
        .source =
        \\import matplotlib.pyplot as plt
        \\plt.plot([0,1,2],[1,1.0000000000000002,1])
        \\plt.savefig('line.svg')
        ,
        .output = "",
        .packages = &.{"matplotlib"},
        .writes = true,
    },
    .{
        .source =
        \\import json
        \\print(json.dumps(json.loads('{"x":1,"x":[true,null,"é"]}')))
        ,
        .output = "{\"x\": [true, null, \"\\u00e9\"]}\n",
    },
    .{
        .source =
        \\import json
        \\import statistics
        \\import math
        \\print(math.floor(math.log10(json.loads('1e-308'))))
        \\print(statistics.mean(json.loads('[1e200,1e100,1.0,-1e100,-1e200]')))
        ,
        .output = "-308\n0.2\n",
    },
    .{
        .source = "import posixpath as p\nprint(p.normpath(p.join('ignored','//a/b','../c')))",
        .output = "//a/c\n",
    },
};

const Policy = enum { allow, no_package, no_write, uncertain, exhausted };

fn drive(machine: *vm.Machine, program: Program, policy: Policy, slice: u64) !u64 {
    const fuel: u64 = if (policy == .exhausted) 1 else budget;
    try machine.init(.{
        .argv = &.{ "python3", "-c", program.source },
        .stdin = "",
        .packages = if (policy == .no_package) &.{} else program.packages,
        .fuel = fuel,
    });
    var remaining = fuel;
    var requested = false;
    for (0..4096) |_| {
        const stop = machine.run(slice);
        if (machine.fuel > remaining) return error.Refilled;
        remaining = machine.fuel;
        switch (stop) {
            .paused => continue,
            .request => |req| {
                if (requested or !program.writes or policy == .no_package or policy == .exhausted)
                    return error.UnexpectedEffect;
                if (req.kind != .write or !eq(u8, req.path, "line.svg")) return error.WrongWrite;
                if (std.mem.count(u8, req.data, " 174.528000") != 3) return error.WrongAxis;
                requested = true;
                const reply: vm.Reply = switch (policy) {
                    .allow => .{ .ok = "" },
                    .no_write => .denied,
                    .uncertain => .uncertain,
                    else => unreachable,
                };
                try machine.@"resume"(req.id, reply);
            },
            .done => |result| {
                if (requested != (program.writes and policy != .no_package and policy != .exhausted))
                    return error.MissingWrite;
                if (policy == .allow) {
                    if (result.code != 0 or !eq(u8, program.output, result.stdout) or
                        result.stderr.len != 0) return error.WrongAnswer;
                } else {
                    const expected = switch (policy) {
                        .no_package => "ModuleNotFoundError\n",
                        .exhausted => "LimitExceeded\n",
                        .uncertain => "Uncertain\n",
                        .no_write => "PermissionError\n",
                        .allow => unreachable,
                    };
                    if (result.code != 1 or result.stdout.len != 0 or !eq(u8, result.stderr, expected))
                        return error.ExpectedRefusal;
                }
                return fuel - remaining;
            },
        }
    }
    return error.NoProgress;
}

fn simulate(machine: *vm.Machine, seed: u32) !void {
    var prng = std.Random.DefaultPrng.init(seed);
    const rand = prng.random();
    const program = programs[seed % programs.len];
    const slice = rand.intRangeAtMost(u64, 1, 47);
    const spent = try drive(machine, program, .allow, budget);
    if (spent == 0 or spent != try drive(machine, program, .allow, slice)) return error.FuelDrift;
    if (program.packages.len != 0) _ = try drive(machine, program, .no_package, slice);
    if (program.writes) {
        _ = try drive(machine, program, .no_write, slice);
        _ = try drive(machine, program, .uncertain, slice);
    }
    _ = try drive(machine, program, .exhausted, slice);
}

export fn check(seed: u32) u32 {
    const State = struct {
        var machine: vm.Machine = undefined;
    };
    simulate(&State.machine, seed) catch |err| return @intFromError(err);
    return 0;
}

pub fn main() !void {
    if (@import("builtin").os.tag == .freestanding) return;
    const machine = try std.heap.page_allocator.create(vm.Machine);
    defer std.heap.page_allocator.destroy(machine);
    for (0..600) |seed| {
        errdefer std.debug.print("seed {d}\n", .{seed});
        try simulate(machine, @intCast(seed));
    }
}
