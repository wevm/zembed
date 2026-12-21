//! Python's unit of a split core (src/abi/unit.zig): the C functions behind `python.zig`'s
//! `Remote`, which run `Local` on this unit's machine.
const std = @import("std");
const assert = std.debug.assert;
const python = @import("sdk_python");
const unit = @import("unit");
const Allocator = std.mem.Allocator;
const Running = python.Running;

const layout = unit.layout(&python.unit_types);

// Hidden: the units link these to each other, and no host sees them.
comptime {
    for (.{
        .{ "zembed_python_create", &create },
        .{ "zembed_python_advance", &advance },
        .{ "zembed_python_finish", &finish },
        .{ "zembed_python_fuel", &fuel },
        .{ "zembed_python_missing", &missing },
        .{ "zembed_python_destroy", &destroy },
    }) |entry| @export(entry[1], .{ .name = entry[0], .visibility = .hidden });
}

fn create(theirs: *const unit.Layout, gpa: *const Allocator, invocation: *const python.Invocation, out: *?*Running) callconv(.c) unit.Status {
    const own = layout;
    if (!unit.same(theirs, &own)) return .mismatch;
    out.* = Running.create(gpa.*, invocation.*) catch |err| return unit.status(err);
    assert(out.* != null);
    return .ok;
}

fn advance(running: *Running) callconv(.c) bool {
    return running.advance();
}

fn finish(running: *Running, out: *python.Execution) callconv(.c) unit.Status {
    out.* = running.finish() catch |err| return unit.status(err);
    assert(out.stdout.len + out.stderr.len <= out.bytes.len);
    return .ok;
}

fn fuel(running: *const Running) callconv(.c) u64 {
    return running.fuelLeft();
}

fn missing(running: *Running, arena: *const Allocator, source: [*]const u8, len: u64, out: *?[]const []const u8) callconv(.c) unit.Status {
    assert(len <= std.math.maxInt(u32));
    out.* = running.missing(arena.*, source[0..@intCast(len)]) catch |err| return unit.status(err);
    return .ok;
}

fn destroy(running: *Running) callconv(.c) void {
    running.destroy();
}
