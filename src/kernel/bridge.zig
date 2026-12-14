//! Private Rust and Wasm driver. One exclusive handle owns each exchange buffer.
//! All integers use little endian. Strings and byte vectors start with a u32 length.
const std = @import("std");
const kernel = @import("kernel");
const network = @import("net_kernel");
const Network = network.Driver(kernel, void);
const utility_jobs = @import("utility_jobs");
const wasm = @import("builtin").cpu.arch.isWasm();
const gpa = if (wasm) std.heap.wasm_allocator else std.heap.smp_allocator;
const Bytes = []const u8;
const Invalid = error{Invalid};

const Handle = struct {
    job: ?*kernel.Job,
    file_slot: ?u32,
    dispatched: bool,
    network_cap: u32,
    timer: ?kernel.Timer,
    limits: kernel.Limits,
    buffer: [256 << 10]u8,
    names: [65536]u8,
    programs: [1024]kernel.Program,
    args: [16][128]Bytes,
    stages: [16]kernel.Stage,
};

const Reader = struct {
    rest: Bytes,

    fn word(self: *Reader) Invalid!u32 {
        if (self.rest.len < 4) return error.Invalid;
        const n = std.mem.readInt(u32, self.rest[0..4], .little);
        self.rest = self.rest[4..];
        return n;
    }

    fn bytes(self: *Reader) Invalid!Bytes {
        const len = try self.word();
        if (len > self.rest.len) return error.Invalid;
        const data = self.rest[0..len];
        self.rest = self.rest[len..];
        return data;
    }

    fn stage(self: *Reader, args: []Bytes) Invalid!kernel.Stage {
        const name = try self.bytes();
        const count = try self.word();
        if (count > args.len) return error.Invalid;
        for (args[0..count]) |*arg| arg.* = try self.bytes();
        return .{ .name = name, .args = args[0..count] };
    }

    fn action(self: *Reader, handle: *Handle) Invalid!kernel.Action {
        return switch (try self.word()) {
            0 => .yield,
            1 => .fail,
            2 => .{ .exit = std.math.cast(u8, try self.word()) orelse return error.Invalid },
            3 => .{ .read = try self.word() },
            4 => .{ .stdout = try self.bytes() },
            5 => .{ .stderr = try self.bytes() },
            6 => blk: {
                const count = try self.word();
                if (count > handle.stages.len) return error.Invalid;
                for (handle.stages[0..count], 0..) |*item, i| item.* = try self.stage(&handle.args[i]);
                break :blk .{ .pipeline = handle.stages[0..count] };
            },
            7 => .{ .file = .{
                .id = try self.word(),
                .kind = switch (try self.word()) {
                    0 => .read,
                    1 => .write,
                    2 => .append,
                    else => return error.Invalid,
                },
                .path = try self.bytes(),
                .data = try self.bytes(),
            } },
            else => error.Invalid,
        };
    }
};

const Writer = struct {
    rest: []u8,

    fn word(self: *Writer, n: u32) void {
        std.mem.writeInt(u32, self.rest[0..4], n, .little);
        self.rest = self.rest[4..];
    }

    fn bytes(self: *Writer, data: Bytes) void {
        self.word(@intCast(data.len));
        @memcpy(self.rest[0..data.len], data);
        self.rest = self.rest[data.len..];
    }
};

export fn jobs_new(fuel: f64, memory_bytes: u32) ?*Handle {
    if (!(fuel >= 0 and fuel <= 9007199254740991 and @floor(fuel) == fuel)) return null;
    if (memory_bytes < @sizeOf(Handle) + @sizeOf(kernel.Job)) return null;
    const handle = gpa.create(Handle) catch return null;
    handle.job = null;
    handle.network_cap = 0;
    handle.timer = null;
    handle.file_slot = null;
    handle.dispatched = false;
    handle.limits = .{ .fuel = @intFromFloat(fuel), .memory_bytes = memory_bytes };
    return handle;
}

export fn jobs_buffer(handle: *Handle) [*]u8 {
    return &handle.buffer;
}

export fn jobs_utilities(handle: *Handle) void {
    var w = Writer{ .rest = &handle.buffer };
    w.word(utility_jobs.names.len);
    for (utility_jobs.names) |name| w.bytes(name);
}

export fn jobs_limits(handle: *Handle, pipe: u32, output: u32, io: f64, read: u32, write: u32) u32 {
    if (handle.job != null or pipe == 0 or pipe > 4096 or output > 65536) return 1;
    if (!(io >= 0 and io <= 9007199254740991 and @floor(io) == io)) return 1;
    if (read > 1 or write > 1) return 1;
    handle.limits.pipe_bytes = pipe;
    handle.limits.output_bytes = output;
    handle.limits.io_bytes = @intFromFloat(io);
    handle.limits.scratch_read = read == 1;
    handle.limits.scratch_write = write == 1;
    return 0;
}

export fn jobs_clock(handle: *Handle, granted: u32, timer_ms: u32) u32 {
    if (handle.job != null or granted > 1 or timer_ms > 86400000) return 1;
    handle.timer = if (granted == 1) .{
        .now_ns = 0,
        .ceiling_ns = @as(u64, timer_ms) * std.time.ns_per_ms,
    } else null;
    return 0;
}

export fn jobs_wake(handle: *Handle) void {
    if (handle.timer) |*timer| timer.advance(timer.wake_ns orelse return) catch unreachable;
}

// Host callbacks run outside this module between next and reply.
fn external(_: *kernel.Context) kernel.Action {
    return .fail;
}

export fn jobs_start(handle: *Handle, len: u32) u32 {
    if (handle.job != null or len > handle.buffer.len) return 1;
    var r = Reader{ .rest = handle.buffer[0..len] };
    const count = r.word() catch return 1;
    if (count > handle.programs.len) return 3;
    var names: []u8 = &handle.names;
    for (handle.programs[0..count]) |*program| {
        const kind = r.word() catch return 1;
        const name = r.bytes() catch return 1;
        if (name.len > names.len) return 3;
        @memcpy(names[0..name.len], name);
        const owned = names[0..name.len];
        // Only a host-selected utility slot can run native code, even for a known name.
        program.* = switch (kind) {
            0 => .{ .name = owned, .run = external },
            1 => if (utility_jobs.supports(owned))
                utility_jobs.program(owned)
            else
                return 2,
            4 => if (network.supports(owned))
                .{ .name = owned, .run = Network.run, .portable = false }
            else
                return 2,
            else => return 1,
        };
        names = names[name.len..];
    }
    const stage = r.stage(&handle.args[0]) catch return 1;
    const stdin = r.bytes() catch return 1;
    if (r.rest.len != 0) return 1;
    handle.job = kernel.Job.init(gpa, handle.programs[0..count], .{
        .name = stage.name,
        .args = stage.args,
        .stdin = stdin,
        .clock = if (handle.timer) |*timer| timer else null,
    }, handle.limits) catch |err| return switch (err) {
        error.Denied => 4,
        error.Missing => 2,
        error.Limit, error.OutOfMemory => 3,
        else => 1,
    };
    return 0;
}

export fn jobs_next(handle: *Handle) u32 {
    const job = handle.job orelse return 2;
    if (job.active != null or handle.dispatched) return 2;
    var w = Writer{ .rest = &handle.buffer };
    // Return control between batches even when every stage runs inside Wasm.
    for (0..64) |_| {
        if (handle.file_slot) |slot| {
            const file = job.pending(slot) orelse return 2;
            handle.dispatched = true;
            w.word(slot);
            w.word(file.id);
            w.word(@backingInt(file.kind));
            w.bytes(file.path);
            w.bytes(file.data);
            return 3;
        }
        var ctx = job.next() orelse {
            if (handle.timer) |timer| {
                if (timer.wake_ns) |end| {
                    const delay = end - timer.now_ns;
                    w.word(@intCast(std.math.divCeil(u64, delay, std.time.ns_per_ms) catch unreachable));
                    return 6;
                }
            }
            break;
        };
        const program = job.programs[job.image.processes[ctx.slot].program];
        if (program.run == Network.run) {
            const input = Network.prepare(job, &ctx) catch {
                job.stop(.limited);
                break;
            } orelse continue;
            // One job identity covers one exchange, including across pipeline stages.
            if (handle.network_cap != 0) {
                job.stop(.limited);
                break;
            }
            handle.network_cap = input.cap;
            w.word(input.cap);
            w.bytes(ctx.name);
            w.word(@intCast(ctx.args.len));
            for (ctx.args) |arg| w.bytes(arg);
            w.bytes(input.stdin);
            return 5;
        }
        if (program.run != external) {
            const action = program.run(&ctx);
            job.submit(action, ctx.used);
            if (job.pending(ctx.slot) != null) handle.file_slot = ctx.slot;
            continue;
        }
        w.word(ctx.slot);
        w.word(@intFromBool(ctx.initial));
        w.word(ctx.count);
        w.word(ctx.code);
        w.word(@intFromBool(ctx.eof));
        w.word(@intFromBool(ctx.broken));
        w.bytes(ctx.name);
        w.word(@intCast(ctx.args.len));
        for (ctx.args) |arg| w.bytes(arg);
        w.bytes(ctx.input);
        if (ctx.reply) |reply| switch (reply) {
            .ok => |data| {
                w.word(1);
                w.bytes(data);
            },
            .missing => w.word(2),
            .denied => w.word(3),
            .uncertain => w.word(4),
        } else w.word(0);
        return 1;
    } else return 4;
    const result = job.wait();
    w.word(@backingInt(result.status));
    w.word(result.code orelse 0);
    w.word(@intFromBool(result.truncated));
    const fuel: f64 = @floatFromInt(result.fuel);
    std.mem.writeInt(u64, w.rest[0..8], @bitCast(fuel), .little);
    w.rest = w.rest[8..];
    w.bytes(result.stdout);
    w.bytes(result.stderr);
    return 0;
}

export fn jobs_state(handle: *Handle) ?[*]u8 {
    const job = handle.job orelse return null;
    const slot = job.active orelse return null;
    return &job.image.processes[slot].state;
}

export fn jobs_reply(handle: *Handle, len: u32) void {
    const job = handle.job orelse return;
    if (len > handle.buffer.len) return job.submit(.fail, 1);
    var r = Reader{ .rest = handle.buffer[0..len] };
    const slot = job.active orelse return;
    if (job.programs[job.image.processes[slot].program].run == Network.run) {
        const tag = r.word() catch return job.submit(.fail, 1);
        if (tag == 9) return job.stop(.limited);
        if (tag == 10) return job.stop(.uncertain);
        if (tag != 8) return job.submit(.fail, 1);
        const status = r.word() catch return job.submit(.fail, 1);
        const body = r.bytes() catch return job.submit(.fail, 1);
        if (r.rest.len != 0 or body.len > handle.network_cap) return job.stop(.limited);
        return Network.finish(job, status, body);
    }
    const action = r.action(handle) catch return job.submit(.fail, 1);
    job.submit(if (r.rest.len == 0) action else .fail, 1);
    // Host callbacks have no private volume binding, even beside a registered utility.
    if (job.pending(slot)) |file| {
        const resumed = job.complete(slot, file.id, .denied);
        std.debug.assert(resumed);
    }
}

export fn jobs_complete(handle: *Handle, slot: u32, id: u32, tag: u32, len: u32) u32 {
    const job = handle.job orelse return 1;
    // One extra byte lets the kernel report the same limited receipt as the Zig driver.
    if (!handle.dispatched or handle.file_slot != slot or len > 65537) return 1;
    if (tag != 1 and len != 0) return 1;
    const reply: kernel.Reply = switch (tag) {
        1 => .{ .ok = handle.buffer[0..len] },
        2 => .missing,
        3 => .denied,
        4 => .uncertain,
        else => return 1,
    };
    if (!job.complete(slot, id, reply)) return 1;
    handle.file_slot = null;
    handle.dispatched = false;
    return 0;
}

export fn jobs_cancel(handle: *Handle) void {
    if (handle.job) |job| _ = job.cancel();
    handle.file_slot = null;
    handle.dispatched = false;
}

export fn jobs_free(handle: *Handle) void {
    if (handle.job) |job| job.deinit();
    gpa.destroy(handle);
}
