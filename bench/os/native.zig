//! Run the example twice over the same fleet. Each owner retains its private volume.
const std = @import("std");
const sdk = @import("sdk");
const workload = @import("workload");
const linux = std.os.linux;

fn usage() !struct { cpu: u64, rss: u64 } {
    var ru: linux.rusage = undefined;
    if (linux.getrusage(0, &ru) != 0) return error.NoUsage;
    const us = (ru.utime.sec + ru.stime.sec) * 1_000_000 + ru.utime.usec + ru.stime.usec;
    return .{ .cpu = @intCast(us * 1000), .rss = @intCast(ru.maxrss * 1024) };
}

pub fn main(init: std.process.Init) !void {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    if (args.len != 2) return error.ExpectedFleetSize;
    if (std.mem.eql(u8, args[1], "check")) return check(init);
    const count = try std.fmt.parseInt(u32, args[1], 10);
    if (count == 0 or count > 50) return error.BadFleetSize;
    var fleet: [50]sdk.Os = undefined;
    var live: u32 = 0;
    defer for (fleet[0..live]) |*os| os.deinit();
    for (0..2) |pass| {
        const before = try usage();
        const start = std.Io.Timestamp.now(init.io, .awake);
        while (live < count) : (live += 1) fleet[live] = try workload.create(init);
        var resume_ns: u64 = 0;
        var bytes: u64 = 0;
        var answer: [6]u8 = undefined;
        for (fleet[0..live]) |os| {
            if (pass != 0) {
                const reset = try os.fs.writeFile(.{ .path = "log", .mode = .replace, .data = "" });
                if (reset != .committed) return error.ResetFailed;
            }
            const result = try workload.run(init, os);
            resume_ns += result.resume_ns;
            bytes += result.snapshot_bytes;
            answer = result.answer;
        }
        const ns = std.Io.Timestamp.now(init.io, .awake).nanoseconds - start.nanoseconds;
        const after = try usage();
        var buf: [160]u8 = undefined;
        const line = try std.fmt.bufPrint(&buf, "{d},{d},{d},{d},{d},{s}\n", .{
            ns, after.cpu - before.cpu, resume_ns, after.rss, bytes, answer,
        });
        try std.Io.File.stdout().writeStreamingAll(init.io, line);
    }
}

fn check(init: std.process.Init) !void {
    const denied = std.testing.expectError;
    var os = try workload.create(init);
    defer os.deinit();
    _ = try workload.run(init, os);
    const reader = try os.scope(.{ .permissions = .{ .read = &.{"/work"} } });
    const restricted = try os.scope(.{ .programs = &.{ "fs", "sh" } });
    try denied(error.Denied, restricted.sh.exec(.{ .source = "cat log" }));
    try denied(error.Denied, os.sh.exec(.{ .source = "cat /etc/hosts" }));
    try denied(error.Unsupported, os.sh.exec(.{ .source = "/bin/echo hi" }));
    try denied(error.Denied, reader.sh.exec(.{ .source = "cat input.json >> log" }));
    for ([_][]const u8{ "open('log', 'a').write('X')", "open('/etc/hosts').read()" }) |source| {
        var result = try reader.py().exec(.{ .source = source });
        defer result.deinit();
        try std.testing.expect(result.code != 0);
        try std.testing.expect(std.mem.find(u8, result.stderr, "PermissionError") != null);
    }
    var guest = try os.js.exec(.{
        .source = "text([typeof process,typeof require,typeof fetch].join())",
    });
    defer guest.deinit();
    try std.testing.expect(guest.status == .exited);
    try std.testing.expect(guest.status.exited == 0);
    try std.testing.expectEqualStrings("undefined,undefined,undefined", guest.output[0].text);
    var buf: [32]u8 = undefined;
    const log = try reader.fs.readFile(.{ .path = "log", .buffer = &buf });
    try std.testing.expectEqualStrings("42B", log);
    try std.Io.File.stdout().writeStreamingAll(init.io, "ok\n");
}
