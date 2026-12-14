//! Move private file jobs between drivers at every poll and accept short writes.
const std = @import("std");
const kernel = @import("kernel");
const jobs = @import("utility_jobs");
const expect = std.testing.expect;
const equal = std.testing.expectEqualStrings;
const Bytes = []const u8;

const Case = struct {
    name: Bytes,
    args: []const Bytes,
    paths: []const Bytes = &.{ "a", "b" },
    left: Bytes = "a\nc\n",
    right: kernel.Reply = .{ .ok = "b\nc\n" },
    out: Bytes = "",
    err: Bytes = "",
    status: kernel.Status = .exited,
    code: ?u8 = 0,
    limits: kernel.Limits = .{ .portable = true, .write = false },
};

pub fn main(init: std.process.Init) !void {
    for ([_]kernel.Request{
        .{ .name = "cmp", .args = &.{"a"} },
        .{ .name = "cmp", .args = &.{ "-s", "a", "-" } },
        .{ .name = "diff", .args = &.{ "-q", "-", "a" } },
        .{ .name = "ls", .args = &.{ "a", "b", "c" } },
        .{ .name = "find", .args = &.{"/work/../a"} },
        .{ .name = "du", .args = &.{ "-b", "/work/" } },
        .{ .name = "date", .args = &.{"+%s"} },
        .{ .name = "env", .args = &.{"ls"} },
        .{ .name = "truncate", .args = &.{ "-s", "1", "a" } },
        .{ .name = "split", .args = &.{ "-l", "2", "a" } },
        .{ .name = "zip", .args = &.{ "-", "../a" } },
        .{ .name = "zip", .args = &.{ "-", "a", "b" } },
    }) |bad| {
        const registry = [_]kernel.Program{jobs.program(bad.name)};
        try std.testing.expectError(error.Invalid, kernel.Job.init(init.gpa, &registry, bad, .{}));
    }
    for ([_]Case{
        .{ .name = "env", .args = &.{}, .paths = &.{} },
        .{
            .name = "date",
            .args = &.{ "-u", "-d", "@86400", "+%F" },
            .paths = &.{},
            .out = "1970-01-02\n",
        },
        .{
            .name = "realpath",
            .args = &.{ "-ms", "/work/a/../b" },
            .paths = &.{},
            .out = "/work/b\n",
        },
        .{
            .name = "split",
            .args = &.{ "-n", "l/2/2", "a" },
            .paths = &.{"a"},
            .out = "c\n",
        },
        .{
            .name = "tar",
            .args = &.{ "-tf", "empty.tar", "member" },
            .paths = &.{"empty.tar"},
            .left = &@as([1024]u8, @splat(0)),
            .code = 2,
        },
        .{
            .name = "cmp",
            .args = &.{ "a", "b" },
            .out = "a b differ: char 1, line 1\n",
            .code = 1,
        },
        .{
            .name = "cmp",
            .args = &.{ "a", "b" },
            .left = "b\n",
            .err = "cmp: EOF on a after byte 2, line 1\n",
            .code = 1,
        },
        .{
            .name = "diff",
            .args = &.{ "-q", "a", "b" },
            .out = "Files a and b differ\n",
            .code = 1,
        },
        .{ .name = "diff", .args = &.{ "a", "a" }, .paths = &.{"a"} },
        .{ .name = "comm", .args = &.{ "a", "b" }, .out = "a\n\tb\n\t\tc\n" },
        .{
            .name = "join",
            .args = &.{ "a", "b" },
            .left = "b one\nb two\n",
            .right = .{ .ok = "b 1\nb 2\n" },
            .out = "b one 1\nb one 2\nb two 1\nb two 2\n",
        },
        .{
            .name = "stat",
            .args = &.{ "-c", "%n:%s", "/work/a" },
            .paths = &.{"/work/a"},
            .left = "a\x00b",
            .out = "/work/a:3\n",
        },
        .{ .name = "du", .args = &.{ "-b", "a", "a" }, .paths = &.{"a"}, .out = "4\ta\n" },
        .{ .name = "find", .args = &.{ "a", "b", "-print0" }, .out = "a\x00b\x00" },
        .{ .name = "ls", .args = &.{ "-r", "a", "b" }, .out = "b\na\n" },
    }) |case| try check(init.gpa, case);
    try limits(init.gpa);
}

fn limits(gpa: std.mem.Allocator) !void {
    const large: [16385]u8 = @splat('x');
    for ([_]Case{
        .{ .name = "ls", .args = &.{ "a", "b" }, .right = .missing, .code = 1 },
        .{ .name = "ls", .args = &.{"/tmp/missing"}, .paths = &.{}, .code = 1 },
        .{
            .name = "stat",
            .args = &.{ "-c", "%s", "a" },
            .paths = &.{},
            .limits = .{ .read = false },
            .status = .failed,
            .code = null,
        },
        .{
            .name = "cmp",
            .args = &.{ "a", "b" },
            .limits = .{ .fuel = 12 },
            .status = .limited,
            .code = null,
        },
        .{
            .name = "comm",
            .args = &.{ "a", "b" },
            .left = large[0..16384],
            .right = .{ .ok = "" },
            .code = 125,
        },
        .{ .name = "ls", .args = &.{ "a", "b" }, .right = .{ .ok = &large }, .code = 125 },
    }) |case| try check(gpa, case);
}

fn check(gpa: std.mem.Allocator, case: Case) !void {
    const program = jobs.program(case.name);
    const registry = [_]kernel.Program{program};
    const request: kernel.Request = .{ .name = case.name, .args = case.args, .stdin = "wrong" };
    const first = try kernel.Job.init(gpa, &registry, request, case.limits);
    defer first.deinit();
    const second = try kernel.Job.init(gpa, &registry, request, case.limits);
    defer second.deinit();
    var job = first;
    var reads: u32 = 0;
    for (0..128) |_| {
        var ctx = job.next() orelse break;
        const action = program.run(&ctx);
        // Capture only one byte per submit, even on the diagnostic channel.
        job.submit(switch (action) {
            .stdout => |bytes| .{ .stdout = bytes[0..1] },
            .stderr => |bytes| .{ .stderr = bytes[0..1] },
            .read => return error.UnexpectedStdin,
            else => action,
        }, ctx.used);
        const dest = if (job == first) second else first;
        @memcpy(std.mem.asBytes(&dest.image), std.mem.asBytes(&job.image));
        job = dest;
        if (job.pending(0)) |file| {
            try expect(file.kind == .read);
            try expect(file.id == reads + 1);
            try expect(reads < case.paths.len);
            try equal(case.paths[reads], file.path);
            const reply: kernel.Reply = if (reads == 0) .{ .ok = case.left } else case.right;
            try expect(job.complete(0, file.id, reply));
            reads += 1;
        }
    } else return error.Stalled;
    const result = job.wait();
    try expect(reads == case.paths.len);
    try std.testing.expectEqual(case.status, result.status);
    try std.testing.expectEqual(case.code, result.code);
    try equal(case.out, result.stdout);
    try equal(case.err, result.stderr);
}
