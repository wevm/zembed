//! Explicit network driver for the cooperative kernel at os/jobs 8a84bbb0.
//! The registry grants no network access. Only submit receives a scoped handle and effect id.
const std = @import("std");
const assert = std.debug.assert;
const Bytes = []const u8;
const capacity = (64 << 10) - 12;

// Request and response bytes occupy the same space on opposite sides of the dispatch.
const State = extern struct {
    len: u32,
    sent: u32,
    status: u16,
    writing: u8,
    reserved: u8,
    bytes: [capacity]u8,
};

comptime {
    assert(@sizeOf(State) == 64 << 10);
    assert(@alignOf(State) <= 8);
}

/// Pass the jobs module and the type of a scoped SDK view's net handle.
pub fn Driver(comptime kernel: type, comptime Net: type) type {
    return struct {
        pub const Options = struct {
            net: Net,
            id: Bytes,
            arena: std.mem.Allocator,
            deadline: std.Io.Clock.Timestamp,
        };

        /// Register this callback for curl, wget or git. It can drain an existing reply only.
        pub fn run(ctx: *kernel.Context) kernel.Action {
            if (ctx.initial or ctx.state.len != @sizeOf(State) or ctx.broken) return .fail;
            const state: *State = @ptrCast(ctx.state.ptr);
            if (state.status == 0 or state.len > capacity or state.sent > state.len) return .fail;
            if (state.writing != 0) {
                if (ctx.count == 0 or ctx.count > state.len - state.sent) return .fail;
                state.sent += ctx.count;
            }
            assert(state.sent <= state.len);
            if (state.sent == state.len) return .{ .exit = 0 };
            state.writing = 1;
            assert(state.len <= state.bytes.len);
            return .{ .stdout = state.bytes[state.sent..state.len] };
        }

        /// Pair one Job.next context with one submit. Supply a stable, distinct id per invocation.
        /// After the yield the kernel can drain stdout without the arena, id or scoped handle.
        pub fn submit(job: *kernel.Job, ctx: *kernel.Context, options: Options) !void {
            errdefer job.submit(.fail, ctx.used);
            if (ctx.state.len != @sizeOf(State) or ctx.args.len >= 128) return error.Limit;
            const state: *State = @ptrCast(ctx.state.ptr);
            if (ctx.initial) {
                @memset(ctx.state, 0);
                return job.submit(.{ .read = capacity }, ctx.used);
            }
            if (state.status != 0) return job.submit(run(ctx), ctx.used);
            if (state.len > capacity or ctx.input.len > capacity - state.len) return error.Limit;
            @memcpy(state.bytes[state.len..][0..ctx.input.len], ctx.input);
            state.len += @intCast(ctx.input.len);
            // Even an exact fit needs a final read to distinguish EOF from overflow.
            if (!ctx.eof) return job.submit(.{ .read = capacity + 1 - state.len }, ctx.used);

            var argv: [128]Bytes = undefined;
            argv[0] = ctx.name;
            @memcpy(argv[1..][0..ctx.args.len], ctx.args);
            assert(state.len <= capacity);
            assert(ctx.args.len < argv.len);
            const response = try options.net.request(options.arena, .{
                .id = options.id,
                .deadline = options.deadline,
                .input = .{ .command = .{
                    .argv = argv[0 .. ctx.args.len + 1],
                    .stdin = state.bytes[0..state.len],
                } },
                .limits = .{ .response = capacity },
            });
            const reply = response.reply;
            if (reply.body.len > capacity) return error.Limit;
            if (reply.status < 100 or reply.status > 599) return error.Transport;
            @memmove(state.bytes[0..reply.body.len], reply.body);
            state.len = @intCast(reply.body.len);
            state.status = reply.status;
            job.submit(.yield, ctx.used);
        }
    };
}
