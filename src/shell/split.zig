//! The shell as the SDK's unit of a split core sees it (src/abi/unit.zig). Types come from
//! `root.zig` itself, so both units lay them out alike, and every call that runs shell code
//! goes to the shell's own unit (src/shell/unit.zig) through a C function. The shell's unit
//! sends each host command back through `command`, which hands the host writers of this unit,
//! so a write error never crosses.
const std = @import("std");
const assert = std.debug.assert;
const real = @import("shell_impl");
const unit = @import("unit");
const Bytes = []const u8;
const Allocator = std.mem.Allocator;

pub const Error = real.Error;
pub const Execution = real.Execution;
pub const Entry = real.Entry;
pub const Call = real.Call;
pub const Host = real.Host;
pub const Invocation = real.Invocation;
pub const Reached = real.Reached;
pub const Report = real.Report;
pub const InspectOptions = real.InspectOptions;
pub const Kind = real.Kind;
pub const pythonCommand = real.pythonCommand;
pub const Curl = real.Curl;
pub const curlCommand = real.curlCommand;
pub const Inspection = real.Inspection;

/// The layout the shell's unit checks on every run it starts.
pub const layout = unit.layout(&real.unit_types);

comptime {
    _ = unit.host;
    @export(&command, .{ .name = "zembed_shell_command", .visibility = .hidden });
}

/// Appends bytes to one of the shell unit's writers, or returns false when it fails.
pub const Write = *const fn (*anyopaque, [*]const u8, u64) callconv(.c) bool;

/// Runs `host`'s command for the shell's unit. Returns its status, or 256 when the host
/// reports the command missing.
fn command(host: *const Host, call: *const Call, out: *anyopaque, err: *anyopaque, write: Write) callconv(.c) u16 {
    var forward_out: Forward = .{ .target = out, .write = write };
    var forward_err: Forward = .{ .target = err, .write = write };
    const status = host.command(host.context, call.*, &forward_out.writer, &forward_err.writer);
    return status orelse 256;
}

/// A writer of this unit that passes every byte to a writer of the shell's unit.
const Forward = struct {
    target: *anyopaque,
    write: Write,
    writer: std.Io.Writer = .{ .vtable = &.{ .drain = drain }, .buffer = &.{} },

    fn drain(w: *std.Io.Writer, data: []const []const u8, splat: usize) std.Io.Writer.Error!usize {
        const self: *Forward = @fieldParentPtr("writer", w);
        assert(data.len > 0);
        assert(w.end == 0);
        var written: usize = 0;
        for (data[0 .. data.len - 1]) |bytes| {
            if (!self.write(self.target, bytes.ptr, bytes.len)) return error.WriteFailed;
            written += bytes.len;
        }
        const last = data[data.len - 1];
        for (0..splat) |_| {
            if (!self.write(self.target, last.ptr, last.len)) return error.WriteFailed;
            written += last.len;
        }
        return written;
    }
};

extern fn zembed_shell_create(*const unit.Layout, *const Allocator, *const Invocation, *?*Running) unit.Status;
extern fn zembed_shell_advance(*Running, u64, bool) bool;
extern fn zembed_shell_finish(*Running, *Execution) unit.Status;
extern fn zembed_shell_fuel(*const Running) u64;
extern fn zembed_shell_destroy(*Running) void;
extern fn zembed_shell_inspect(*const unit.Layout, *const Allocator, *const Invocation, [*]const u8, u64, *const InspectOptions, *Inspection) unit.Status;

/// Reports each command `source` can run, as `root.zig`'s `inspect` does.
pub fn inspect(allocator: Allocator, invocation: Invocation, source: Bytes, options: InspectOptions) Error!Inspection {
    assert(invocation.fuel > 0);
    var out: Inspection = undefined;
    const own = layout;
    try unit.check(zembed_shell_inspect(&own, &allocator, &invocation, source.ptr, source.len, &options, &out));
    assert(out.report.commands.len <= std.math.maxInt(u32));
    return out;
}

/// Runs a shell process to its end, as `root.zig`'s `process` does.
pub fn process(allocator: Allocator, invocation: Invocation) Error!Execution {
    const running = try Running.create(allocator, invocation);
    defer running.destroy();
    const ended = running.advance(null);
    assert(ended);
    return running.finish();
}

/// A shell process in the shell's unit, stepped as `root.zig`'s `Running` is.
pub const Running = opaque {
    pub fn create(allocator: Allocator, invocation: Invocation) Error!*Running {
        assert(invocation.fuel > 0);
        var out: ?*Running = null;
        const own = layout;
        try unit.check(zembed_shell_create(&own, &allocator, &invocation, &out));
        assert(out != null);
        return out.?;
    }

    pub fn advance(self: *Running, steps: ?u64) bool {
        assert(steps == null or steps.? > 0);
        return zembed_shell_advance(self, steps orelse 0, steps == null);
    }

    pub fn finish(self: *Running) Error!Execution {
        var out: Execution = undefined;
        try unit.check(zembed_shell_finish(self, &out));
        assert(out.stdout.len <= out.storage.bytes.len);
        return out;
    }

    pub fn fuelLeft(self: *const Running) u64 {
        return zembed_shell_fuel(self);
    }

    pub fn destroy(self: *Running) void {
        zembed_shell_destroy(self);
    }
};
