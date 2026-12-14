//! A tiny Linux parent keeps the Python driver's heap out of the child's RSS peak.
const std = @import("std");
const linux = std.os.linux;

fn nanos() !i64 {
    var ts: linux.timespec = undefined;
    if (linux.clock_gettime(.MONOTONIC, &ts) != 0) return error.Clock;
    std.debug.assert(ts.nsec >= 0);
    std.debug.assert(ts.nsec < 1_000_000_000);
    return ts.sec * 1_000_000_000 + ts.nsec;
}

pub fn main(init: std.process.Init.Minimal) !void {
    const args = init.args.vector;
    if (args.len < 2) return error.MissingCommand;
    const argv: [*:null]const ?[*:0]const u8 = @ptrCast(args[1..].ptr);
    const start = try nanos();
    const pid = linux.fork();
    if (linux.errno(pid) != .SUCCESS) return error.Fork;
    if (pid == 0) {
        // The driver opens stdin as read-write /dev/null.
        if (linux.dup2(0, 1) != 1) linux.exit(126);
        _ = linux.execve(args[1], argv, init.environ.block.slice.ptr);
        linux.exit(127);
    }
    var usage: linux.rusage = undefined;
    var status: i32 = undefined;
    if (linux.wait4(@intCast(pid), &status, 0, &usage) != pid) return error.Wait;
    const elapsed = try nanos() - start;
    if (status != 0) {
        std.debug.print("Child wait status: {d}\n", .{status});
        return error.ChildFailed;
    }
    std.debug.assert(elapsed >= 0);
    std.debug.assert(usage.maxrss >= 0);
    var buf: [128]u8 = undefined;
    const row = try std.fmt.bufPrint(&buf, "{d} {d} {d} {d}\n", .{
        elapsed,
        usage.utime.sec * 1_000_000 + usage.utime.usec,
        usage.stime.sec * 1_000_000 + usage.stime.usec,
        usage.maxrss,
    });
    if (linux.write(1, row.ptr, row.len) != row.len) return error.Write;
}
