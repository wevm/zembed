//! Run one paid step per Wasm instance. The test host owns the private volume and journal.
const py = @import("py");
const std = @import("std");
const policy: py.Policy = .{ .binding = @splat(7), .fuel = 100, .read = true, .write = true };
var body: [py.capacity]u8 = undefined;
var data: [4096]u8 = undefined;

export fn image() [*]u8 {
    return &body;
}

export fn buffer() [*]u8 {
    return &data;
}

export fn start(len: u32) u32 {
    return py.startFiles(&body, data[0..len], policy) orelse 0;
}

export fn id(len: u32) u32 {
    return (py.pending(body[0..len]) orelse return 0).id;
}

export fn advance(len: u32, ticket: u32, answer: i32) u32 {
    const receipt: ?py.Receipt = if (answer == -1) null else .{
        .binding = policy.binding,
        .request = blk: {
            var request = py.pending(body[0..len]) orelse return 0;
            request.id = ticket;
            break :blk request;
        },
        .reply = if (answer == -2) .uncertain else .{ .ok = data[0..@intCast(answer)] },
    };
    const step = py.advanceFiles(&body, len, policy, receipt) orelse return 0;
    return step.len;
}

export fn inspect(len: u32) i32 {
    const bytes = body[0..len];
    const view = py.inspectFiles(bytes) orelse return -1;
    if (!std.meta.eql(view.policy, policy)) return -1;
    if (view.exited) {
        const result = py.result(bytes) orelse return -1;
        const text = if (result.code == 0) result.stdout else result.stderr;
        @memcpy(data[0..text.len], text);
        return -1 - @as(i32, @intCast(text.len));
    }
    const request = view.request orelse return 0;
    if (!std.mem.eql(u8, request.path, "log")) return -1;
    if (request.kind == .read) return 1;
    if (request.kind != .append) return -1;
    @memcpy(data[0..request.data.len], request.data);
    return 2 + @as(i32, @intCast(request.data.len));
}
