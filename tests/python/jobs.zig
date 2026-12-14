//! Exercise Python through the kernel's scheduler, pipes and file scopes.
const std = @import("std");
const kernel = @import("kernel");
const python = @import("python_job");
const expect = std.testing.expect;
const equal = std.testing.expectEqualStrings;

fn pipeline(ctx: *kernel.Context) kernel.Action {
    if (!ctx.initial) return .{ .exit = ctx.code };
    return .{ .pipeline = &.{
        .{ .name = "python", .args = &.{ "-c", "print('abcde\\nfghij\\n\\nlast')" } },
        .{ .name = "python3", .args = &.{
            "-c",
            \\import sys
            \\print(sys.stdin.read(2), input('rest: '))
            \\sys.stdout.write(sys.stdin.readline(2))
            \\for line in sys.stdin:
            \\    sys.stdout.write(line)
            \\print(len(sys.stdin.readlines()))
            \\try:
            \\    input('end: ')
            \\except EOFError:
            \\    print('eof')
            \\sys.stderr.write(sys.argv[1])
            \\sys.exit(7)
            ,
            "note",
        } },
    } };
}

const Case = struct {
    request: kernel.Request,
    limits: kernel.Limits = .{},
    status: kernel.Status = .exited,
    code: ?u8 = 0,
    stdout: []const u8 = "",
    stderr: []const u8 = "",
};

fn run(gpa: std.mem.Allocator, case: Case) !void {
    var host: python.Host = .{ .allocator = gpa };
    defer host.deinit();
    const programs = [_]kernel.Program{
        host.program(), host.python3(), .{ .name = "pipe", .run = pipeline },
    };
    const job = try kernel.Job.init(gpa, &programs, case.request, case.limits);
    defer job.deinit();
    const result = job.wait();
    try std.testing.expectEqual(case.status, result.status);
    try std.testing.expectEqual(case.code, result.code);
    try equal(case.stdout, result.stdout);
    try equal(case.stderr, result.stderr);
    try expect(!result.truncated);
}

fn cancellation(gpa: std.mem.Allocator) !void {
    var host: python.Host = .{ .allocator = gpa };
    defer host.deinit();
    const programs = [_]kernel.Program{host.program()};
    const request: kernel.Request = .{ .name = "python", .args = &.{"script.py"} };
    try std.testing.expectError(error.Denied, kernel.Job.init(gpa, &programs, request, .{
        .portable = true,
    }));
    const job = try kernel.Job.init(gpa, &programs, request, .{});
    defer job.deinit();
    for (0..10) |_| if (!job.step()) break;
    const file = job.pending(0) orelse return error.ExpectedRead;
    try expect(file.kind == .read);
    try equal("script.py", file.path);
    try expect(job.cancel().status == .cancelled);
    try expect(!job.complete(0, file.id, .{ .ok = "print(1)" }));
    try expect(!job.step());
    try equal("", job.wait().stdout);
}

pub fn main(init: std.process.Init) !void {
    const gpa = init.gpa;
    // A three-byte pipe splits lines across reads.
    try run(gpa, .{
        .request = .{ .name = "pipe" },
        .limits = .{ .pipe_bytes = 3 },
        .stdout = "rest: ab cde\nfghij\n\nlast\n0\nend: eof\n",
        .stderr = "note",
        .code = 7,
    });
    const files: kernel.Request = .{ .name = "python3", .stdin =
        \\open('/tmp/a', 'w').write('a')
        \\open('/tmp/a', 'a').write('b')
        \\print(open('/tmp/a').read())
    };
    try run(gpa, .{ .request = files, .stdout = "ab\n" });
    try run(gpa, .{
        .request = .{ .name = "python", .stdin =
        \\open('/tmp/lines', 'w').write('abc\n\nlast')
        \\f = open('/tmp/lines')
        \\print(f.readline(1), f.read(1))
        \\for line in f:
        \\    print('line:', line)
        \\print(len(f.readlines()))
        },
        .stdout = "a b\nline: c\n\nline: \n\nline: last\n0\n",
    });
    for ([_]kernel.Limits{ .{ .read = false }, .{ .write = false } }) |limits| {
        try run(gpa, .{
            .request = files,
            .limits = limits,
            .code = 1,
            .stderr = "PermissionError\n",
        });
    }
    // The first poll costs one unit. Compiling the source spends the rest.
    const source = "print(42)";
    try run(gpa, .{
        .request = .{ .name = "python", .args = &.{ "-c", source } },
        .limits = .{ .fuel = 1 + source.len },
        .status = .limited,
        .code = null,
    });
    const reduction: kernel.Request = .{
        .name = "python",
        .args = &.{ "-c", "print(sum(range(20000)))" },
    };
    try run(gpa, .{ .request = reduction, .stdout = "199990000\n" });
    // A second slice may spend only what remains after the first 10,000 steps.
    try run(gpa, .{
        .request = reduction,
        .limits = .{ .fuel = 15_000 },
        .status = .limited,
        .code = null,
    });
    try cancellation(gpa);
}
