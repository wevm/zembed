//! The native host of the shell benchmark: Zembed's shell through the public Zig SDK.
//!
//! bench-shell-host DIR SCRIPT REPORT [RUNS]
//!
//! Each run creates a sandbox with `sh()` and an `fs` backend that shows DIR at `/work`, then
//! runs SCRIPT with `sandbox.sh.exec` at the SDK's ceilings: 10 billion fuel and a 64 MiB heap.
//! The backend is read-only, so the sandbox keeps the script's edits in its overlay and DIR
//! stays unchanged, as a native shell's copy would. It reads a file when the script does.
//! DIR `-` mounts nothing and starts in an empty private `/work`. The first run's stdout and
//! stderr go to this process's, and its status becomes the exit code. REPORT receives one line
//! per run: the nanoseconds of creation and of the script. The runner times the process and
//! discards stderr. The process starts as `zembed-cell` does.
const std = @import("std");
const assert = std.debug.assert;
const sdk = @import("sdk");

// Skip the 256 KiB signal stack that startup clears, as `zembed-cell` does.
pub const std_options: std.Options = .{ .signal_stack_size = null };

/// The largest file the backend reads, the volume's own bound on one file.
const max_file = 256 << 20;
/// The most runs one process makes, for warm starts.
const max_runs = 1000;

// The host reads argv and one variable. Skip the environment map and worker pool, as
// `zembed-cell` does.
pub fn main(init: std.process.Init.Minimal) !void {
    const io = std.Io.Threaded.global_single_threaded.io();
    var arena_state = std.heap.ArenaAllocator.init(std.heap.smp_allocator);
    const arena = arena_state.allocator();
    const args = try init.args.toSlice(arena);
    if (args.len != 4 and args.len != 5) return error.Usage;
    const runs: u32 = if (args.len == 5) try std.fmt.parseInt(u32, args[4], 10) else 1;
    if (runs == 0 or runs > max_runs) return error.Usage;
    const cwd = std.Io.Dir.cwd();
    const script = try cwd.readFileAlloc(io, args[2], arena, .limited(64 << 20));
    const empty = std.mem.eql(u8, args[1], "-");
    const dir = if (empty) undefined else try cwd.openDir(io, args[1], .{});
    var disk: Disk = .{ .io = io, .dir = dir };
    const tools: []const sdk.Sandbox.Tool = if (empty)
        &.{sdk.sh()}
    else
        &.{ sdk.sh(), sdk.fs(.{ .backend = disk.backend() }) };

    var report: std.Io.Writer.Allocating = .init(arena);
    var status: u8 = 0;
    var stdout: []const u8 = "";
    var stderr: []const u8 = "";
    for (0..runs) |run| {
        const start = now(io);
        // The allocator `zembed-cell` ships with, not the checking one ReleaseSafe hands `main`.
        var sandbox = try sdk.Sandbox.create(std.heap.smp_allocator, io, .{
            .limits = .{ .fuel = 10_000_000_000 },
            .tools = tools,
        });
        defer sandbox.deinit();
        const created = now(io);
        var result = try sandbox.sh.exec(script);
        defer result.deinit();
        const done = now(io);
        try report.writer.print("{d} {d}\n", .{ created - start, done - created });
        if (run != 0) continue;
        status = result.exit_code;
        // A single run writes its streams before its sandbox goes, so they need no copy.
        if (runs == 1) {
            try finish(io, init.environ, args[3], report.written(), result.stdout, result.stderr);
            continue;
        }
        stdout = try arena.dupe(u8, result.stdout);
        stderr = try arena.dupe(u8, result.stderr);
    }
    if (runs > 1) try finish(io, init.environ, args[3], report.written(), stdout, stderr);
    std.process.exit(status);
}

/// Writes the report, holds the process for bench/shells/trace.py, then writes the streams.
/// The shell's sleep advances the volume's clock without waiting, so the hold is the host's.
fn finish(
    io: std.Io,
    environ: std.process.Environ,
    path: []const u8,
    report: []const u8,
    stdout: []const u8,
    stderr: []const u8,
) !void {
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = report });
    if (environ.getPosix("ZEMBED_BENCH_IDLE_MS")) |text| {
        const idle_ms = try std.fmt.parseInt(i64, text, 10);
        try io.sleep(.fromMilliseconds(idle_ms), .awake);
    }
    try std.Io.File.stdout().writeStreamingAll(io, stdout);
    try std.Io.File.stderr().writeStreamingAll(io, stderr);
}

/// A read-only backend over one host directory. Each call opens the entry it names, so the
/// sandbox reads only what the script touches, and the host's page cache holds the bytes.
const Disk = struct {
    io: std.Io,
    dir: std.Io.Dir,
    const Failure = sdk.Sandbox.Filesystem.Failure;
    const Entries = sdk.Sandbox.Filesystem.Entries;

    fn backend(self: *Disk) sdk.Sandbox.Filesystem.Backend {
        return .{ .context = self, .read = read, .list = list, .stat = stat };
    }

    fn from(context: ?*anyopaque) *Disk {
        return @ptrCast(@alignCast(context.?));
    }

    /// The path below the directory: the backend's `/` is `.`, and `/src/a.ts` is `src/a.ts`.
    fn relative(path: []const u8) []const u8 {
        assert(path.len > 0);
        assert(path[0] == '/');
        return if (path.len == 1) "." else path[1..];
    }

    fn failure(err: anyerror) Failure { // tidy: vtable
        return switch (err) {
            error.FileNotFound => error.NotFound,
            error.NotDir => error.NotDirectory,
            error.IsDir => error.IsDirectory,
            error.AccessDenied, error.PermissionDenied => error.Denied,
            else => error.Storage,
        };
    }

    fn read(context: ?*anyopaque, path: []const u8, out: *std.Io.Writer) Failure!void {
        const self = from(context);
        const file = self.dir.openFile(self.io, relative(path), .{}) catch |err|
            return failure(err);
        defer file.close(self.io);
        const st = file.stat(self.io) catch |err| return failure(err);
        if (st.kind == .directory) return error.IsDirectory;
        if (st.size > max_file) return error.Storage;
        const size: usize = @intCast(st.size);
        // The slice counts as written, so a short read fails the call.
        const dest = out.writableSlice(size) catch return error.Storage;
        const n = file.readPositionalAll(self.io, dest, 0) catch |err| return failure(err);
        if (n != size) return error.Storage;
    }

    fn list(context: ?*anyopaque, path: []const u8, entries: *Entries) Failure!void {
        const self = from(context);
        const options: std.Io.Dir.OpenOptions = .{ .iterate = true };
        var dir = self.dir.openDir(self.io, relative(path), options) catch |err|
            return failure(err);
        defer dir.close(self.io);
        var it = dir.iterateAssumeFirstIteration();
        while (it.next(self.io) catch |err| return failure(err)) |entry| {
            try entries.add(entry.name, switch (entry.kind) {
                .directory => .directory,
                .sym_link => .link,
                else => .file,
            });
        }
    }

    fn stat(context: ?*anyopaque, path: []const u8) Failure!sdk.Sandbox.Filesystem.Stat {
        const self = from(context);
        const st = self.dir.statFile(self.io, relative(path), .{}) catch |err| return failure(err);
        return switch (st.kind) {
            .directory => .{ .kind = .directory },
            .file => .{ .kind = .file, .size = st.size },
            else => error.Storage,
        };
    }
};

fn now(io: std.Io) u64 {
    return @intCast(std.Io.Timestamp.now(io, .awake).nanoseconds);
}
