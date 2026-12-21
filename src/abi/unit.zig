//! The boundary between a native core's compile units. The SDK, the shell and Python compile
//! as three units, so LLVM builds them side by side instead of as one module on one thread.
//! The units share Zig types compiled from the same source, target and mode, and call each
//! other through C functions that pass those types by pointer (src/shell/unit.zig,
//! src/sdk/python_unit.zig).
//!
//! Zig numbers errors per compilation, so no Zig error crosses between units. The shell and
//! Python reach the SDK's volume through `src/files/split.zig`, whose calls land here and
//! carry a volume error as its place in `volume_errors`. The shell's host writes through
//! writers of its own unit (src/shell/split.zig). Every run checks its caller's `Layout`
//! against its own, so units built from different sources stop at the first script.
const std = @import("std");
const assert = std.debug.assert;
const volume = @import("files");
const Allocator = std.mem.Allocator;

/// The type layouts one unit compiled.
pub const Layout = extern struct { types: u64 };

/// A call's outcome across the boundary.
pub const Status = enum(u8) { ok, out_of_memory, limit, mismatch };

/// This unit's layouts of `types`, the types its calls pass by pointer.
pub fn layout(comptime types: []const type) Layout {
    comptime assert(types.len > 0);
    return .{ .types = comptime fingerprint(types) };
}

fn fingerprint(comptime types: []const type) u64 {
    @setEvalBranchQuota(100_000);
    var hash = std.hash.Wyhash.init(0);
    for (types) |T| {
        hash.update(std.mem.asBytes(&[2]u64{ @sizeOf(T), @alignOf(T) }));
        if (@typeInfo(T) != .@"struct") continue;
        for (@typeInfo(T).@"struct".field_names, @typeInfo(T).@"struct".field_types) |name, F| {
            const offset: u64 = if (@sizeOf(F) == 0) 0 else @offsetOf(T, name);
            hash.update(name);
            hash.update(std.mem.asBytes(&[2]u64{ offset, @sizeOf(F) }));
        }
    }
    return hash.final();
}

/// Whether two units laid out every shared type alike.
pub fn same(a: *const Layout, b: *const Layout) bool {
    assert(a.types != 0);
    assert(b.types != 0);
    return a.types == b.types;
}

/// The status that carries `err` across.
pub fn status(err: error{ OutOfMemory, Limit }) Status {
    return switch (err) {
        error.OutOfMemory => .out_of_memory,
        error.Limit => .limit,
    };
}

/// The error a status carries back, or nothing for `ok`. A mismatch stops the process, since
/// the units disagree on what their shared memory means.
pub fn check(result: Status) error{ OutOfMemory, Limit }!void {
    return switch (result) {
        .ok => {},
        .out_of_memory => error.OutOfMemory,
        .limit => error.Limit,
        .mismatch => @panic("core units disagree on type layouts"),
    };
}

/// `volume.Error` by name, in the order its codes count from 1. Code 0 is success.
const volume_errors = [_][]const u8{
    "OutOfMemory", "Limit",    "InvalidText", "InvalidRange", "Storage",     "Denied",
    "InvalidPath", "NotFound", "Unsupported", "NotDirectory", "IsDirectory", "NotEmpty",
    "Exists",      "Loop",     "CrossDevice", "Busy",         "Pending",
};

comptime {
    assert(volume_errors.len == @typeInfo(volume.Error).error_set.error_names.?.len);
    for (volume_errors) |name| _ = @intFromError(@field(volume.Error, name));
}

/// The code that carries `err` across.
pub fn encode(err: volume.Error) u8 {
    inline for (volume_errors, 1..) |name, code| if (err == @field(volume.Error, name)) return code;
    unreachable;
}

/// The error a code carries back, or nothing for 0.
pub fn decode(code: u8) volume.Error!void {
    assert(code <= volume_errors.len);
    inline for (volume_errors, 1..) |name, value| if (code == value) return @field(volume.Error, name);
}

/// A trace hook that another unit installs: its own context and C functions.
pub const Trace = extern struct {
    context: *anyopaque,
    before: *const fn (*anyopaque, *const volume.Access, *const volume.Request, *volume.Reply, *bool) callconv(.c) u8,
    after: *const fn (*anyopaque, u8, *const volume.Reply) callconv(.c) u8,
};

/// The SDK unit's volume functions behind `src/files/split.zig`. The SDK's facades of the
/// shell and Python reference this, so only the SDK unit links them.
pub const host = struct {
    comptime {
        for (.{
            .{ "zembed_volume_create", &create },
            .{ "zembed_volume_destroy", &destroy },
            .{ "zembed_volume_apply", &apply },
            .{ "zembed_volume_permits", &permits },
            .{ "zembed_volume_time", &currentTime },
            .{ "zembed_volume_root", &rootPath },
            .{ "zembed_volume_trace", &trace },
        }) |entry| @export(entry[1], .{ .name = entry[0], .visibility = .hidden });
    }

    fn create(gpa: *const Allocator) callconv(.c) ?*volume.Volume {
        return volume.Volume.create(gpa.*) catch null;
    }

    fn destroy(self: *volume.Volume) callconv(.c) void {
        self.destroy();
    }

    fn apply(self: *volume.Volume, access: *const volume.Access, request: *const volume.Request, out: *volume.Reply) callconv(.c) u8 {
        out.* = self.apply(access.*, request.*) catch |err| return encode(err);
        return 0;
    }

    fn permits(self: *const volume.Volume, access: *const volume.Access, op: volume.Operation, path: [*]const u8, len: u64) callconv(.c) u8 {
        assert(len <= std.math.maxInt(u32));
        self.permits(access.*, op, path[0..@intCast(len)]) catch |err| return encode(err);
        return 0;
    }

    fn currentTime(self: *const volume.Volume) callconv(.c) i64 {
        return self.currentTime();
    }

    fn rootPath(self: *const volume.Volume, len: *u64) callconv(.c) [*]const u8 {
        const root = self.rootPath();
        len.* = root.len;
        return root.ptr;
    }

    fn trace(self: *volume.Volume, hook: ?*const Trace) callconv(.c) void {
        const own: ?volume.Volume.Trace = if (hook) |h| .{ .context = @constCast(h), .before = before, .after = after } else null;
        self.setTrace(if (own) |*t| t else null);
    }

    fn before(context: *anyopaque, access: volume.Access, request: volume.Request) volume.Error!?volume.Reply {
        const hook: *const Trace = @ptrCast(@alignCast(context));
        var reply: volume.Reply = .{};
        var replied = false;
        try decode(hook.before(hook.context, &access, &request, &reply, &replied));
        return if (replied) reply else null;
    }

    fn after(context: *anyopaque, result: volume.Error!volume.Reply) volume.Error!void {
        const hook: *const Trace = @ptrCast(@alignCast(context));
        const reply = result catch |err| return decode(hook.after(hook.context, encode(err), &.{}));
        return decode(hook.after(hook.context, 0, &reply));
    }
};
