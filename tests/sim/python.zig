//! Compare single instructions with metered batches and exercise stale and duplicate replies.
const std = @import("std");
const py = @import("python_vm");
const equal = std.testing.expectEqual;
const same = std.testing.expectEqualStrings;

const scripts = [_][]const u8{
    "print([x*x for x in range(-10,40)])",
    "print(sum([i for i in list(range(-31,40)) if i%3]))",
    "print(sum([x+2 for x in [1,3,-5,2.5]]))",
    "try:\n    print([x*x for x in [1,3037000500]])\nexcept OverflowError: print(42)",
    "print({str(i%9):i for i in range(35) if i})",
    "print([[x+y for y in range(x) if y] for x in range(5)])",
    "print([int(open('value').read()) for i in range(3) if i==1])",
    "import sys\ns=3\nfor line in sys.stdin:\n    s+=int(line)\nprint(s,line)",
    "import sys\nfor line in sys.stdin:\n    print(line,sys.stdin.read(1))",
    "import sys\ns=9223372036854775790\ntry:\n    for line in sys.stdin:\n        s+=int(line)\nexcept OverflowError:\n    print(s,line,input())",
    "import sys\ns=0\nint=len\nfor line in sys.stdin:\n    s+=int(line)\nprint(s,line)",
    "for line in open('value'):\n    print(line)",
    "s=3\nfor i in range(31,-50,-3):\n    s += i\nprint(s,i)",
    "s=0\nfor i in range(-2,40):\n    s=s+i\nprint(s,i)",
    "s=0\nfor s in range(5):\n    s+=s\nprint(s)",
    "print(sum(range(-11,89,3), 41))",
    "print(sum(range(9223372036854775806,9223372036854775807,2)))",
    "try:\n    s=9223372036854775804\n    for i in range(7):\n        s+=i\nexcept OverflowError:\n    print(s,i)",
    "print(sum(range(100), 9223372036854775800))",
    "print(sum([2,7,19])+int(open('value').read()))",
    "print(sum(range(2,2)))",
    "s=5\nfor n in '11 31 -7 13'.split():\n    s+=int(n)\nprint(s,n)",
    "s=7\nint=len\nfor n in ['11','31']:\n    s+=int(n)\nprint(s,n)",
    "try:\n    s=1\n    for n in ['10','-9','x']:\n        s+=int(n)\nexcept ValueError:\n    print(s,n)",
};

fn run(vm: *py.Machine, options: py.Options, slice: u64) !py.Result {
    try vm.init(options);
    var reads: u32 = 0;
    for (0..4096) |_| switch (vm.run(slice)) {
        .paused => continue,
        .request => |request| {
            try equal(0, reads);
            try equal(.read, request.kind);
            try same("value", request.path);
            try std.testing.expectError(error.Stale, vm.@"resume"(request.id + 1, .denied));
            try vm.@"resume"(request.id, .{ .ok = "14" });
            try std.testing.expectError(error.Stale, vm.@"resume"(request.id, .denied));
            reads += 1;
        },
        .done => |result| return result,
    };
    return error.Stalled;
}

pub fn main(init: std.process.Init) !void {
    const slow = try init.gpa.create(py.Machine);
    defer init.gpa.destroy(slow);
    const fast = try init.gpa.create(py.Machine);
    defer init.gpa.destroy(fast);
    for (0..512) |seed| {
        var rng = std.Random.DefaultPrng.init(seed);
        const random = rng.random();
        const slice = random.intRangeAtMost(u64, 2, 500);
        const fuel = if (seed % 2 == 0) 2048 else random.intRangeAtMost(u64, 1, 410);
        for (scripts) |script| {
            const options: py.Options = .{
                .argv = &.{ "python3", "-c", script },
                .fuel = fuel,
                .stdin = "11\n31\n-9",
            };
            const reference = try run(slow, options, 1);
            const candidate = try run(fast, options, slice);
            errdefer std.debug.print("seed {d}, script {s}\n", .{ seed, script });
            if (fuel == 2048 and !std.mem.startsWith(u8, script, "print(sum(range(100),"))
                try equal(0, reference.code);
            try equal(reference.code, candidate.code);
            try same(reference.stdout, candidate.stdout);
            try same(reference.stderr, candidate.stderr);
            try equal(slow.fuel, fast.fuel);
            try equal(slow.ticket.id, fast.ticket.id);
        }
    }
}
