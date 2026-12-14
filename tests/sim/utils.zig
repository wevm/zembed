//! Run real utility stages with short pipes and transfer the job after each poll.
const std = @import("std");
const kernel = @import("kernel");
const jobs = @import("utility_jobs");
const expect = std.testing.expect;

fn pipeline(ctx: *kernel.Context) kernel.Action {
    if (!ctx.initial) return .{ .exit = ctx.code };
    return .{ .pipeline = &.{
        .{ .name = "jq", .args = &.{".[]"} },
        .{ .name = "sort", .args = &.{"-n"} },
        .{ .name = "cat" },
    } };
}

const programs = [_]kernel.Program{
    .{ .name = "pipeline", .run = pipeline, .portable = true },
    .{ .name = "parent", .run = parent, .portable = true },
    jobs.program("jq"),
    jobs.program("sort"),
    jobs.program("cat"),
    jobs.program("cp"),
    jobs.program("ls"),
    jobs.program("mv"),
    jobs.program("rm"),
    jobs.program("tee"),
    jobs.program("touch"),
    jobs.program("wc"),
    jobs.program("printenv"),
};

fn parent(ctx: *kernel.Context) kernel.Action {
    if (!ctx.initial) return .{ .exit = ctx.code };
    if (ctx.clock == null) return .{ .pipeline = &.{
        .{ .name = "tee", .args = &.{"/work/log"} },
        .{ .name = "cat", .args = &.{ "a", "b" } },
    } };
    ctx.child_args[0] = ctx.args[0];
    ctx.child.* = .{ .name = "sort", .args = ctx.child_args[0..1] };
    return .{ .pipeline = @as(*[1]kernel.Stage, ctx.child) };
}

fn admission(gpa: std.mem.Allocator) !void {
    for ([_]kernel.Request{
        .{ .name = "cp", .args = &.{ "src", "src" } },
        .{ .name = "mv", .args = &.{ "src", "src" } },
        .{ .name = "rm", .args = &.{"src"} },
        .{ .name = "rm", .args = &.{ "-f", "a", "b" } },
        .{ .name = "touch", .args = &.{ "a", "b" } },
    }) |bad| try std.testing.expectError(error.Invalid, kernel.Job.init(gpa, &programs, bad, .{}));
    // A late invalid operand must stop the first stage before its write.
    const invalid = try kernel.Job.init(gpa, &programs, .{ .name = "parent" }, .{});
    defer invalid.deinit();
    const refused = invalid.wait();
    try expect(refused.status == .failed);
    try expect(refused.fuel == 1);
    var clock: kernel.Timer = .{ .now_ns = 0, .ceiling_ns = 1 };
    const request: kernel.Request = .{
        .name = "parent",
        .clock = &clock,
        .args = &.{"-n"},
        .stdin = "11\n2\n",
    };
    try std.testing.expectError(error.Denied, kernel.Job.init(gpa, &programs, request, .{ .portable = true }));
    const job = try kernel.Job.init(gpa, &programs, request, .{});
    defer job.deinit();
    try std.testing.expectEqualStrings("2\n11\n", job.wait().stdout);
}

fn namespace(gpa: std.mem.Allocator) !void {
    const move: kernel.Request = .{ .name = "mv", .args = &.{ "src", "dst" } };
    const remove: kernel.Request = .{ .name = "rm", .args = &.{ "-f", "src" } };
    const list: kernel.Request = .{ .name = "ls" };
    for ([_]kernel.Request{ move, move, remove, list }, [_]kernel.Limits{
        .{ .read = false }, .{ .write = false }, .{ .write = false }, .{ .read = false },
    }) |request, limits| {
        const job = try kernel.Job.init(gpa, &programs, request, limits);
        defer job.deinit();
        try expect(job.step());
        try expect(job.pending(0) == null);
        try expect(job.wait().status == .failed);
    }
    // A lost response can hide a committed change, but a listing has no effect.
    for ([_]kernel.Request{ move, remove, list }) |request| {
        const job = try kernel.Job.init(gpa, &programs, request, .{ .portable = true });
        defer job.deinit();
        try expect(job.step());
        const file = job.pending(0) orelse return error.NoRequest;
        if (file.kind == .rename) try std.testing.expectEqualStrings("dst", file.data);
        const status: kernel.Status = if (request.args.len == 0) .cancelled else .uncertain;
        try expect(job.cancel().status == status);
    }
}

pub fn main(init: std.process.Init) !void {
    try @import("utility_inspect.zig").main(init);
    try namespace(init.gpa);
    try admission(init.gpa);
    for (1..17) |capacity| {
        const first = try kernel.Job.init(init.gpa, &programs, .{
            .name = "pipeline",
            .stdin = "[31,11,2]",
        }, .{ .pipe_bytes = @intCast(capacity), .portable = true });
        defer first.deinit();
        const second = try kernel.Job.init(init.gpa, &programs, .{
            .name = "pipeline",
        }, .{ .pipe_bytes = @intCast(capacity), .portable = true });
        defer second.deinit();
        var job = first;
        for (0..128) |_| {
            if (!job.step()) break;
            const dest = if (job == first) second else first;
            @memcpy(std.mem.asBytes(&dest.image), std.mem.asBytes(&job.image));
            job = dest;
        } else return error.Stalled;
        const result = job.wait();
        try expect(result.status == .exited);
        try expect(result.code == 0);
        try std.testing.expectEqualStrings("2\n11\n31\n", result.stdout);
    }
    const denied = try kernel.Job.init(init.gpa, &programs, .{
        .name = "cat",
        .args = &.{"/work/log"},
    }, .{});
    defer denied.deinit();
    try expect(denied.wait().status == .failed);
    try files(init.gpa);
    try copy(init.gpa);
    try touch(init.gpa);
    try count(init.gpa);
    try environment(init.gpa);
    try streams(init.gpa);
}

fn streams(gpa: std.mem.Allocator) !void {
    const registry = [_]kernel.Program{
        jobs.program("truncate"), jobs.program("zip"), jobs.program("unzip"), jobs.program("envsubst"),
    };
    const clear = try kernel.Job.init(gpa, &registry, .{
        .name = "truncate",
        .args = &.{ "-s", "0", "a" },
    }, .{ .read = false });
    defer clear.deinit();
    try expect(clear.step());
    const write = clear.pending(0) orelse return error.MissingWrite;
    try expect(write.kind == .write);
    try expect(write.data.len == 0);
    try std.testing.expectEqualStrings("a", write.path);
    try expect(clear.complete(0, write.id, .{ .ok = "" }));
    try expect(clear.wait().code == 0);

    const zip = try kernel.Job.init(gpa, &registry, .{
        .name = "zip",
        .args = &.{ "-0", "-", "a" },
    }, .{ .write = false });
    defer zip.deinit();
    try expect(zip.step());
    const read = zip.pending(0) orelse return error.MissingRead;
    try expect(read.kind == .read);
    try std.testing.expectEqualStrings("a", read.path);
    try expect(zip.complete(0, read.id, .{ .ok = "x\x00y" }));
    const archive = zip.wait();
    try expect(archive.code == 0);
    const unzip = try kernel.Job.init(gpa, &registry, .{
        .name = "unzip",
        .args = &.{ "-p", "-", "a" },
        .stdin = archive.stdout,
    }, .{ .write = false, .read = false });
    defer unzip.deinit();
    const result = unzip.wait();
    try expect(result.code == 0);
    try std.testing.expectEqualStrings("x\x00y", result.stdout);

    const subst = try kernel.Job.init(gpa, &registry, .{
        .name = "envsubst",
        .stdin = "[$HOME]",
    }, .{});
    defer subst.deinit();
    try std.testing.expectEqualStrings("[]", subst.wait().stdout);
}

fn count(gpa: std.mem.Allocator) !void {
    const job = try kernel.Job.init(gpa, &programs, .{
        .name = "wc",
        .args = &.{ "-l", "/work/f" },
        .stdin = "wrong source",
    }, .{ .read = true, .write = false });
    defer job.deinit();
    try expect(job.step());
    const file = job.pending(0) orelse return error.MissingRead;
    try expect(file.kind == .read);
    try std.testing.expectEqualStrings("/work/f", file.path);
    try expect(job.complete(0, file.id, .{ .ok = "a\nb\n" }));
    const result = job.wait();
    try expect(result.code == 0);
    try std.testing.expectEqualStrings("2 /work/f\n", result.stdout);
}

fn copy(gpa: std.mem.Allocator) !void {
    const request: kernel.Request = .{
        .name = "cp",
        .args = &.{ "src", "dst" },
        .stdin = "not the source",
    };
    for ([_]bool{ false, true }) |read| {
        for ([_]bool{ false, true }) |write| {
            const limits: kernel.Limits = .{ .read = read, .write = write };
            const job = try kernel.Job.init(gpa, &programs, request, limits);
            defer job.deinit();
            try expect(job.step());
            if (read) {
                const source = job.pending(0) orelse return error.MissingRead;
                try expect(source.kind == .read);
                try std.testing.expectEqualStrings("src", source.path);
                try expect(job.complete(0, source.id, .{ .ok = "a\x00\xff" }));
                try expect(job.step());
            }
            if (!read or !write) {
                try expect(job.pending(0) == null);
                try expect(job.wait().status == .failed);
                continue;
            }
            const dest = job.pending(0) orelse return error.MissingWrite;
            try expect(dest.kind == .write);
            try std.testing.expectEqualStrings("dst", dest.path);
            try std.testing.expectEqualStrings("a\x00\xff", dest.data);
            try expect(job.complete(0, dest.id, .{ .ok = "" }));
            const result = job.wait();
            try expect(result.code == 0);
            try expect(result.stdout.len == 0);
        }
    }
}

fn touch(gpa: std.mem.Allocator) !void {
    const job = try kernel.Job.init(gpa, &programs, .{
        .name = "touch",
        .args = &.{"log"},
        .stdin = "ignore",
    }, .{ .read = false, .write = true });
    defer job.deinit();
    try expect(job.step());
    const file = job.pending(0) orelse return error.MissingWrite;
    try expect(file.kind == .append);
    try std.testing.expectEqualStrings("log", file.path);
    try expect(file.data.len == 0);
    try expect(job.complete(0, file.id, .{ .ok = "" }));
    try expect(job.wait().code == 0);
}

fn files(gpa: std.mem.Allocator) !void {
    for ([_]bool{ false, true }) |allowed| {
        const job = try kernel.Job.init(gpa, &programs, .{
            .name = "sort",
            .args = &.{ "-n", "log" },
            .stdin = "wrong source",
        }, .{ .read = allowed });
        defer job.deinit();
        try expect(job.step());
        if (!allowed) {
            try expect(job.pending(0) == null);
            try expect(job.wait().status == .failed);
            continue;
        }
        const read = job.pending(0) orelse return error.MissingRead;
        try expect(read.kind == .read);
        try std.testing.expectEqualStrings("log", read.path);
        try expect(job.complete(0, read.id, .{ .ok = "10\n3" }));
        try std.testing.expectEqualStrings("3\n10\n", job.wait().stdout);
    }
    const slot = try gpa.create(kernel.Job.Storage);
    defer gpa.destroy(slot);
    slot.* = .{};
    for ([_]bool{ false, true }) |confirmed| {
        const job = try slot.open(&programs, .{
            .name = "tee",
            .args = &.{ "-a", "log" },
            .stdin = "B",
        }, .{});
        defer job.deinit();
        try std.testing.expectError(error.OutOfMemory, slot.open(&programs, .{ .name = "cat" }, .{}));
        for (0..8) |_| {
            if (!job.step()) break;
        } else return error.Stalled;
        const write = job.pending(0) orelse return error.MissingWrite;
        try expect(write.kind == .append);
        try std.testing.expectEqualStrings("B", write.data);
        if (!confirmed) {
            try expect(job.cancel().status == .uncertain);
            continue;
        }
        try expect(job.complete(0, write.id, .{ .ok = "" }));
        try expect(!job.complete(0, write.id, .{ .ok = "" }));
        try std.testing.expectEqualStrings("B", job.wait().stdout);
    }
}

fn environment(gpa: std.mem.Allocator) !void {
    for ([_]bool{ true, false }) |allowed| {
        const job = try kernel.Job.init(gpa, &programs, .{
            .name = "printenv",
            .args = &.{"COLOR"},
        }, .{});
        defer job.deinit();
        var ctx = job.next() orelse return error.MissingPoll;
        const action = if (allowed)
            jobs.pollWithEnv(&ctx, &.{.{ .name = "COLOR", .value = "red" }})
        else
            jobs.poll(&ctx);
        job.submit(action, ctx.used);
        const result = job.wait();
        try std.testing.expectEqualStrings(if (allowed) "red\n" else "", result.stdout);
        try expect(result.status == if (allowed) kernel.Status.exited else kernel.Status.failed);
    }
}
