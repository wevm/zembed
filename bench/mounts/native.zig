//! Time only the second batch for warm measurements.
const std = @import("std");
const worker = @import("worker.zig");

pub fn main(init: std.process.Init) !void {
    const argv = try init.minimal.args.toSlice(init.arena.allocator());
    const count = try std.fmt.parseInt(u32, argv[1], 10);
    const cycles = try std.fmt.parseInt(u32, argv[2], 10);
    if (count == 0 or count > 50 or cycles > 1000000) return error.BadWorkload;
    worker.prepare(count);
    if (cycles > 0 and worker.run(count, cycles / count) == 0) return error.WarmupFailed;
    const io = init.io;
    const now = std.Io.Timestamp.now;
    const start = now(io, .awake);
    const cpu = now(io, .cpu_process);
    const sum = worker.run(count, @max(1, cycles / count));
    const cpu_ns = now(io, .cpu_process).nanoseconds - cpu.nanoseconds;
    const wall_ns = now(io, .awake).nanoseconds - start.nanoseconds;
    var buf: [128]u8 = undefined;
    try std.Io.File.stdout().writeStreamingAll(io, try std.fmt.bufPrint(&buf, "{d},{d},{d}\n", .{
        sum, wall_ns, cpu_ns,
    }));
}
