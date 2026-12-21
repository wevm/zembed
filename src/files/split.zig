//! The volume as a split core's shell and Python units see it (src/abi/unit.zig). Types come
//! from `volume.zig` itself, and every volume lives in the SDK's unit, which these calls
//! reach through C functions. A volume error crosses as its code, so each unit keeps its own
//! error numbers.
const std = @import("std");
const assert = std.debug.assert;
const real = @import("files_impl");
const unit = @import("unit");
const Allocator = std.mem.Allocator;
const Bytes = []const u8;

pub const Access = real.Access;
pub const Error = real.Error;
pub const Operation = real.Operation;
pub const Reply = real.Reply;
pub const Request = real.Request;
pub const Meta = real.Meta;
pub const Reserve = real.Reserve;
pub const allows = real.allows;
pub const max_file = real.max_file;
pub const mode_directory = real.mode_directory;
pub const mode_fifo = real.mode_fifo;
pub const mode_file = real.mode_file;
pub const mode_link = real.mode_link;
pub const mode_type = real.mode_type;

extern fn zembed_volume_create(*const Allocator) ?*Volume;
extern fn zembed_volume_destroy(*Volume) void;
extern fn zembed_volume_apply(*Volume, *const Access, *const Request, *Reply) u8;
extern fn zembed_volume_permits(*const Volume, *const Access, Operation, [*]const u8, u64) u8;
extern fn zembed_volume_time(*const Volume) i64;
extern fn zembed_volume_root(*const Volume, *u64) [*]const u8;
extern fn zembed_volume_trace(*Volume, ?*const unit.Trace) void;

/// A volume in the SDK's unit, with `volume.zig`'s methods that the shell and Python call.
pub const Volume = opaque {
    /// `volume.zig`'s hook, with the C form that the SDK's unit calls.
    pub const Trace = struct {
        context: *anyopaque,
        before: *const fn (*anyopaque, Access, Request) Error!?Reply,
        after: *const fn (*anyopaque, Error!Reply) Error!void,
        own: unit.Trace = undefined,
    };

    pub fn create(gpa: Allocator) Allocator.Error!*Volume {
        return zembed_volume_create(&gpa) orelse error.OutOfMemory;
    }

    pub fn destroy(self: *Volume) void {
        zembed_volume_destroy(self);
    }

    pub fn apply(self: *Volume, access: Access, request: Request) Error!Reply {
        var reply: Reply = .{};
        try unit.decode(zembed_volume_apply(self, &access, &request, &reply));
        return reply;
    }

    pub fn permits(self: *const Volume, access: Access, op: Operation, path: Bytes) Error!void {
        assert(path.len <= std.math.maxInt(u32));
        return unit.decode(zembed_volume_permits(self, &access, op, path.ptr, path.len));
    }

    pub fn currentTime(self: *const Volume) i64 {
        return zembed_volume_time(self);
    }

    pub fn rootPath(self: *const Volume) Bytes {
        var len: u64 = 0;
        const root = zembed_volume_root(self, &len);
        assert(len > 0);
        return root[0..@intCast(len)];
    }

    /// Installs `trace`, or removes the hook for null. `trace` must outlive the hook.
    pub fn setTrace(self: *Volume, trace: ?*Trace) void {
        const t = trace orelse return zembed_volume_trace(self, null);
        t.own = .{ .context = t, .before = before, .after = after };
        zembed_volume_trace(self, &t.own);
    }

    fn before(context: *anyopaque, access: *const Access, request: *const Request, out: *Reply, replied: *bool) callconv(.c) u8 {
        const t: *const Trace = @ptrCast(@alignCast(context));
        const reply = t.before(t.context, access.*, request.*) catch |err| return unit.encode(err);
        replied.* = reply != null;
        if (reply) |r| out.* = r;
        return 0;
    }

    fn after(context: *anyopaque, code: u8, reply: *const Reply) callconv(.c) u8 {
        const t: *const Trace = @ptrCast(@alignCast(context));
        const result: Error!Reply = if (unit.decode(code)) reply.* else |err| err;
        t.after(t.context, result) catch |err| return unit.encode(err);
        return 0;
    }
};
