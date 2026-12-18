//! The native host of the shell benchmark: Zembed's shell through the public Zig SDK.
//!
//! bench-shell-host DIR SCRIPT REPORT [RUNS]
//!
//! Each run creates a sandbox with `sh()` whose private files hold every file below DIR under
//! `/work`, then runs SCRIPT with `sandbox.sh.exec` at the SDK's ceilings: 10 billion fuel and
//! a 64 MiB heap. DIR `-` seeds no files. The first run's stdout and stderr go to this process's,
//! and its status becomes the exit code. REPORT receives one line per run: the nanoseconds of
//! creation and of the script. The runner times the process and discards stderr.
const std = @import("std");
const assert = std.debug.assert;
const sdk = @import("sdk");

/// The most files a fixture holds, a bound on the seed list.
const max_files = 1 << 16;
/// The most runs one process makes, for warm starts.
const max_runs = 1000;

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    if (args.len != 4 and args.len != 5) return error.Usage;
    const runs: u32 = if (args.len == 5) try std.fmt.parseInt(u32, args[4], 10) else 1;
    if (runs == 0 or runs > max_runs) return error.Usage;
    const cwd = std.Io.Dir.cwd();
    const script = try cwd.readFileAlloc(io, args[2], arena, .limited(64 << 20));
    const seeds = if (std.mem.eql(u8, args[1], "-")) &.{} else try fixture(io, arena, args[1]);
    assert(seeds.len <= max_files);

    var report: std.Io.Writer.Allocating = .init(arena);
    var status: u8 = 0;
    var stdout: []const u8 = "";
    var stderr: []const u8 = "";
    for (0..runs) |run| {
        const start = now(io);
        // The allocator `zembed-cell` ships with, not the checking one ReleaseSafe hands `main`.
        var sandbox = try sdk.Sandbox.create(std.heap.smp_allocator, io, .{
            .files = seeds,
            .limits = .{ .fuel = 10_000_000_000 },
            .tools = &.{sdk.sh()},
        });
        defer sandbox.deinit();
        const created = now(io);
        var result = try sandbox.sh.exec(script);
        defer result.deinit();
        const done = now(io);
        try report.writer.print("{d} {d}\n", .{ created - start, done - created });
        if (run == 0) {
            status = result.exit_code;
            stdout = try arena.dupe(u8, result.stdout);
            stderr = try arena.dupe(u8, result.stderr);
        }
    }
    try cwd.writeFile(io, .{ .sub_path = args[3], .data = report.written() });
    // bench/shells/trace.py holds the process after the work, since the shell's sleep advances
    // the volume's clock without waiting.
    if (init.environ_map.get("ZEMBED_BENCH_IDLE_MS")) |text| {
        const idle_ms = try std.fmt.parseInt(i64, text, 10);
        try io.sleep(.fromMilliseconds(idle_ms), .awake);
    }
    var buffer: [64 * 1024]u8 = undefined;
    var out = std.Io.File.stdout().writerStreaming(io, &buffer);
    try out.interface.writeAll(stdout);
    try out.interface.flush();
    var err = std.Io.File.stderr().writerStreaming(io, &buffer);
    try err.interface.writeAll(stderr);
    try err.interface.flush();
    std.process.exit(status);
}

/// Every file below `root`, as seeds under `/work`.
fn fixture(io: std.Io, arena: std.mem.Allocator, root: []const u8) ![]const sdk.Sandbox.Seed {
    assert(root.len > 0);
    var seeds: std.ArrayList(sdk.Sandbox.Seed) = .empty;
    var dir = try std.Io.Dir.cwd().openDir(io, root, .{ .iterate = true });
    defer dir.close(io);
    var walker = try dir.walk(arena);
    defer walker.deinit();
    while (try walker.next(io)) |entry| {
        if (entry.kind != .file) continue;
        if (seeds.items.len == max_files) return error.TooManyFiles;
        try seeds.append(arena, .{
            .path = try arena.print("/work/{s}", .{entry.path}),
            .data = try load(io, entry.dir, entry.basename),
        });
    }
    assert(seeds.items.len <= max_files);
    return seeds.items;
}

/// The bytes of `name` in `dir`, mapped from the page cache. The SDK copies each seed into
/// its volume, so a read into a buffer would copy and fault every page twice. The mapping
/// lives until the process exits.
fn load(io: std.Io, dir: std.Io.Dir, name: []const u8) ![]const u8 {
    assert(name.len > 0);
    const file = try dir.openFile(io, name, .{});
    defer file.close(io);
    const size = (try file.stat(io)).size;
    if (size == 0) return "";
    if (size > 256 << 20) return error.FileTooBig;
    const bytes = try std.posix.mmap(
        null,
        @intCast(size),
        .{ .READ = true },
        .{ .TYPE = .PRIVATE, .POPULATE = true },
        file.handle,
        0,
    );
    assert(bytes.len == size);
    return bytes;
}

fn now(io: std.Io) u64 {
    return @intCast(std.Io.Timestamp.now(io, .awake).nanoseconds);
}
