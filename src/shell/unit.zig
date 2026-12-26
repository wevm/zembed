//! The shell's unit of a split core (src/abi/unit.zig): the C functions behind `split.zig`,
//! which the SDK's unit calls in place of `root.zig`'s. A run's host command goes back to the
//! SDK's unit through `zembed_shell_command`, which writes through `write`, so no Zig error
//! crosses between the units.
const std = @import("std");
const assert = std.debug.assert;
const shell = @import("shell");
const unit = @import("unit");
const Allocator = std.mem.Allocator;
const Writer = std.Io.Writer;

const layout = unit.layout(&shell.unit_types);

// Hidden: the units link these to each other, and no host sees them.
comptime {
    for (.{
        .{ "zembed_shell_create", &create },
        .{ "zembed_shell_advance", &advance },
        .{ "zembed_shell_finish", &finish },
        .{ "zembed_shell_fuel", &fuel },
        .{ "zembed_shell_destroy", &destroy },
        .{ "zembed_shell_inspect", &inspect },
    }) |entry| @export(entry[1], .{ .name = entry[0], .visibility = .hidden });
}

extern fn zembed_shell_command(*const shell.Host, *const shell.Call, *anyopaque, *anyopaque, Write) u16;
const Write = *const fn (*anyopaque, [*]const u8, u64) callconv(.c) bool;

/// A run and the SDK's host it answers commands with, which the run's own host forwards to.
const Run = struct {
    allocator: Allocator,
    running: *shell.Running,
    host: shell.Host,

    fn command(context: ?*anyopaque, call: shell.Call, out: *Writer, err: *Writer) ?u8 {
        const self: *Run = @ptrCast(@alignCast(context.?));
        const status = zembed_shell_command(&self.host, &call, out, err, write);
        assert(status <= 256);
        return if (status == 256) null else @intCast(status);
    }

    fn write(target: *anyopaque, bytes: [*]const u8, len: u64) callconv(.c) bool {
        const w: *Writer = @ptrCast(@alignCast(target));
        assert(len <= std.math.maxInt(u32));
        w.writeAll(bytes[0..@intCast(len)]) catch return false;
        return true;
    }
};

fn create(theirs: *const unit.Layout, allocator: *const Allocator, invocation: *const shell.Invocation, out: *?*Run) callconv(.c) unit.Status {
    const own = layout;
    if (!unit.same(theirs, &own)) return .mismatch;
    const run = allocator.create(Run) catch return .out_of_memory;
    run.* = .{ .allocator = allocator.*, .running = undefined, .host = undefined };
    var local = invocation.*;
    if (invocation.host) |host| {
        run.host = host;
        local.host = .{ .context = run, .command = Run.command, .stopped = host.stopped, .waiting = host.waiting };
    }
    run.running = shell.Running.create(allocator.*, local) catch |err| {
        allocator.destroy(run);
        return unit.status(err);
    };
    out.* = run;
    return .ok;
}

fn advance(run: *Run, steps: u64, all: bool) callconv(.c) bool {
    assert(all or steps > 0);
    assert(!all or steps == 0);
    return run.running.advance(if (all) null else steps);
}

fn finish(run: *Run, out: *shell.Execution) callconv(.c) unit.Status {
    out.* = run.running.finish() catch |err| return unit.status(err);
    assert(out.stdout.len <= out.storage.bytes.len);
    return .ok;
}

fn fuel(run: *const Run) callconv(.c) u64 {
    return run.running.fuelLeft();
}

fn destroy(run: *Run) callconv(.c) void {
    const allocator = run.allocator;
    run.running.destroy();
    allocator.destroy(run);
}

// An inspection runs no command, so its invocation keeps the SDK's host unused.
fn inspect(
    theirs: *const unit.Layout,
    allocator: *const Allocator,
    invocation: *const shell.Invocation,
    source: [*]const u8,
    len: u64,
    options: *const shell.InspectOptions,
    out: *shell.Inspection,
) callconv(.c) unit.Status {
    const own = layout;
    if (!unit.same(theirs, &own)) return .mismatch;
    assert(len <= std.math.maxInt(u32));
    assert(invocation.host == null);
    out.* = shell.inspect(allocator.*, invocation.*, source[0..@intCast(len)], options.*) catch |err|
        return unit.status(err);
    return .ok;
}
