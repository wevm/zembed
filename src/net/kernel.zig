//! Live network jobs. The SDK and the native and Wasm bridges share this continuation.
//! The registry grants no network access. Only submit receives a scoped handle and effect id.
const std = @import("std");
const assert = std.debug.assert;
const Bytes = []const u8;
const capacity = (64 << 10) - 12;

pub fn supports(name: Bytes) bool {
    for ([_]Bytes{ "curl", "wget", "git" }) |program| {
        if (std.mem.eql(u8, name, program)) return true;
    }
    return false;
}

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
            used: ?*bool = null,
            cancel: ?*std.Io.Event = null,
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

        pub const Input = struct { stdin: Bytes, cap: u32 };

        /// A null result means this poll already submitted a read or a write.
        pub fn prepare(job: *kernel.Job, ctx: *kernel.Context) error{Limit}!?Input {
            if (ctx.state.len != @sizeOf(State) or ctx.args.len >= 128) return error.Limit;
            const state: *State = @ptrCast(ctx.state.ptr);
            if (ctx.initial) {
                @memset(ctx.state, 0);
                job.submit(.{ .read = capacity }, ctx.used);
                return null;
            }
            if (state.status != 0) {
                job.submit(run(ctx), ctx.used);
                return null;
            }
            if (state.len > capacity or ctx.input.len > capacity - state.len) return error.Limit;
            @memcpy(state.bytes[state.len..][0..ctx.input.len], ctx.input);
            state.len += @intCast(ctx.input.len);
            // Even an exact fit needs a final read to distinguish EOF from overflow.
            if (!ctx.eof) {
                job.submit(.{ .read = capacity + 1 - state.len }, ctx.used);
                return null;
            }
            // Reserve both body budgets before dispatch. Leave one share for stdout.
            const room = job.image.limits.io_bytes - job.image.transferred;
            const cap: u32 = @intCast(@min(capacity, room / 3));
            if (cap == 0 or !job.charge(2 * cap)) return error.Limit;
            return .{ .stdin = state.bytes[0..state.len], .cap = cap };
        }

        pub fn finish(job: *kernel.Job, status: u32, bytes: Bytes) void {
            const slot = job.active orelse return;
            const state: *State = @ptrCast(&job.image.processes[slot].state);
            if (bytes.len > capacity) return job.stop(.limited);
            if (status < 100 or status > 599) return job.submit(.fail, 1);
            @memmove(state.bytes[0..bytes.len], bytes);
            state.len = @intCast(bytes.len);
            state.status = @intCast(status);
            job.submit(.yield, 1);
        }

        /// Only a live host can turn the prepared input into a journaled exchange.
        pub fn submit(job: *kernel.Job, ctx: *kernel.Context, options: Options) !void {
            dispatch(job, ctx, options) catch |err| {
                switch (err) {
                    error.Limit => job.stop(.limited),
                    error.Uncertain => job.stop(.uncertain),
                    error.Closed, error.Canceled => job.stop(.cancelled),
                    else => job.submit(.fail, ctx.used),
                }
                return err;
            };
        }

        fn dispatch(job: *kernel.Job, ctx: *kernel.Context, options: Options) !void {
            const input = try prepare(job, ctx) orelse return;
            if (options.used) |used| {
                if (used.*) return error.Limit;
                used.* = true;
            }
            var argv: [128]Bytes = undefined;
            argv[0] = ctx.name;
            @memcpy(argv[1..][0..ctx.args.len], ctx.args);
            assert(input.stdin.len <= capacity);
            assert(ctx.args.len < argv.len);
            const response = try options.net.request(options.arena, .{
                .id = options.id,
                .deadline = options.deadline,
                .cancel = options.cancel,
                .input = .{ .command = .{
                    .argv = argv[0 .. ctx.args.len + 1],
                    .stdin = input.stdin,
                } },
                .limits = .{ .request = input.cap, .response = input.cap },
            });
            const reply = response.reply;
            finish(job, reply.status, reply.body);
        }
    };
}
