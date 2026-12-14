//! Canonical continuations for the closed cat and pipe registry, version 2.
//! No program can change bytes. Every live span refers to the immutable initial stdin.
const std = @import("std");
const kernel = @import("kernel");
const utility = @import("utility_jobs");
const gpa = if (@import("builtin").cpu.arch.isWasm()) std.heap.wasm_allocator else std.heap.smp_allocator;
const limits: kernel.Limits = .{ .portable = true, .read = false, .write = false };
const registry = [_]kernel.Program{
    .{ .name = "cat", .run = cat, .portable = true },
    .{ .name = "pipe", .run = pipeline, .portable = true },
};

fn pipeline(ctx: *kernel.Context) kernel.Action {
    if (!ctx.initial) return .{ .exit = ctx.code };
    return .{ .pipeline = &.{ .{ .name = "cat" }, .{ .name = "cat" } } };
}

fn cat(ctx: *kernel.Context) kernel.Action {
    const action = utility.pollCat(ctx);
    if (action != .read) return action;
    const limit: u32 = if (ctx.slot == 2 and ctx.initial) 1 else 4096;
    return .{ .read = @min(action.read, limit) };
}

const Word = [2]u8;
fn get(bytes: Word) u16 {
    return std.mem.readInt(u16, &bytes, .little);
}
fn put(n: u64) Word {
    std.debug.assert(n <= 65535);
    var bytes: Word = undefined;
    std.mem.writeInt(u16, &bytes, @intCast(n), .little);
    return bytes;
}

// The parent has no arguments. Its children share a single edge from slot 1 to 2.
const Frame = extern struct {
    phase: u8,
    initial: u8,
    pc: u8,
    eof: u8,
    count: Word,
    input: Word,
};
const Image = extern struct {
    cursor: u8,
    fuel: Word,
    transferred: Word,
    offset: Word,
    stdout: Word,
    pipe_head: Word,
    pipe_len: Word,
    frames: [3]Frame,
};
const fixed = @sizeOf(Image);
const Phase = @FieldType(std.meta.Elem(@FieldType(kernel.Image, "processes")), "phase");

pub fn valid(body: []const u8, pipe: bool, charge: u32, exited: bool) bool {
    if (body.len < fixed or body.len > fixed + 4096) return false;
    const im: *const Image = @ptrCast(body.ptr);
    const n = body.len - fixed;
    if (im.cursor > 3 or get(im.fuel) > 32 or get(im.transferred) > 4 * n or
        get(im.offset) > n or get(im.stdout) > get(im.offset)) return false;
    const children = im.frames[0].phase == @backingInt(Phase.children);
    if (get(im.fuel) > charge or exited != (im.frames[0].phase == @backingInt(Phase.done))) return false;
    if (exited and get(im.stdout) != n) return false;
    if (children and !pipe) return false;
    const head = get(im.pipe_head);
    const len = get(im.pipe_len);
    if (head >= 4096 or head +| len > n or (!children and head +| len != 0)) return false;
    for (im.frames, 0..) |f, i| {
        const phase = std.enums.fromInt(Phase, f.phase) orelse return false;
        if (f.initial > 1 or f.pc > 1 or f.eof > 1 or get(f.count) > 4096) return false;
        const end = if (i != 2) get(im.offset) else if (head == 0) n else head;
        if (get(f.input) > end) return false;
        if (f.pc == 1 and (phase != .ready or f.initial != 0 or f.eof != 0 or
            get(f.input) == 0 or get(f.input) != get(f.count))) return false;
        if (i == 0 and pipe and (f.pc != 0 or get(f.input) != 0)) return false;
        if (i == 0) {
            if (phase != .ready and phase != .children and phase != .done) return false;
        } else if (!children) {
            if (phase != .free) return false;
        } else if (phase != .ready and phase != .done and !(i == 2 and phase == .reading)) return false;
    }
    return true;
}

pub fn output(body: []const u8) ?[]const u8 {
    const im: *const Image = @ptrCast(body.ptr);
    return body[fixed..][0..get(im.stdout)];
}

fn save(body: []u8, state: *const kernel.Image) ?u32 {
    const im: *Image = @ptrCast(body.ptr);
    @memset(body[0..fixed], 0);
    im.cursor = @intCast(state.cursor);
    im.fuel = put(state.fuel);
    im.transferred = put(state.transferred);
    im.offset = put(state.offset);
    im.stdout = put(state.stdout.len);
    const input = state.stdin.bytes[0..state.stdin.len];
    if (!std.mem.startsWith(u8, input, state.stdout.bytes[0..state.stdout.len])) return null;
    if (state.processes[0].phase == .children) {
        const p = &state.pipes[1];
        im.pipe_head = put(p.head);
        im.pipe_len = put(p.len);
        if (p.head + p.len > input.len) return null;
        if (!std.mem.eql(u8, input[p.head..][0..p.len], p.storage[p.head..][0..p.len])) return null;
    }
    for (state.processes[0..3], &im.frames) |*p, *frame| {
        if (p.phase == .free) continue;
        const bytes = p.input.bytes[0..p.input.len];
        const stage = if (p.program == 0) utility.catStage(&p.state, bytes) orelse return null else 0;
        frame.* = .{
            .phase = @backingInt(p.phase),
            .initial = @intFromBool(p.initial),
            .pc = stage,
            .eof = @intFromBool(p.eof),
            .count = put(p.count),
            .input = put(p.input.len),
        };
    }
    @memcpy(body[fixed..][0..input.len], input);
    return fixed + state.stdin.len;
}

fn load(job: *kernel.Job, body: []const u8, pipeline_job: bool) void {
    const im: *const Image = @ptrCast(body.ptr);
    job.allocator = gpa;
    job.programs = &registry;
    job.host = null;
    job.active = null;
    const state = &job.image;
    state.limits = limits;
    state.files = 0;
    state.status = null;
    state.truncated = false;
    state.stderr.len = 0;
    state.stdin.len = @intCast(body.len - fixed);
    @memcpy(state.stdin.bytes[0..state.stdin.len], body[fixed..]);
    for (&state.processes) |*p| {
        p.phase = .free;
        p.generation = 0;
    }
    state.cursor = im.cursor;
    state.fuel = get(im.fuel);
    state.transferred = get(im.transferred);
    state.offset = get(im.offset);
    state.stdout.len = get(im.stdout);
    const src = state.stdin.bytes[0..state.stdin.len];
    @memcpy(state.stdout.bytes[0..state.stdout.len], src[0..state.stdout.len]);
    for (im.frames, state.processes[0..3], 0..) |frame, *p, i| {
        if (frame.phase == @backingInt(Phase.free)) continue;
        p.program = @intFromBool(i == 0 and pipeline_job);
        p.parent = if (i == 0) state.processes.len else 0;
        p.generation = 1;
        p.last = i == 2;
        p.reader = if (i == 2) 1 else state.pipes.len;
        p.writer = if (i == 1) 1 else state.pipes.len;
        p.argc = 0;
        p.code = 0;
        p.broken = false;
        p.id = null;
        p.response = null;
        p.pending_bytes.len = 0;
        p.path_len = 0;
        p.kind = .read;
        p.phase = std.enums.fromInt(Phase, frame.phase).?;
        p.initial = frame.initial == 1;
        p.eof = frame.eof == 1;
        p.count = get(frame.count);
        p.input.len = get(frame.input);
        const end = if (i != 2) state.offset else if (get(im.pipe_head) == 0) src.len else get(im.pipe_head);
        @memcpy(p.input.bytes[0..p.input.len], src[end - p.input.len .. end]);
        if (p.program == 0) utility.resumeCat(&p.state, frame.pc, p.input.bytes[0..p.input.len]);
    }
    if (state.processes[0].phase != .children) return;
    const pipe = &state.pipes[1];
    pipe.* = .{
        .head = get(im.pipe_head),
        .len = get(im.pipe_len),
        .writer_closed = state.processes[1].phase == .done,
        .reader_closed = state.processes[2].phase == .done,
    };
    @memcpy(pipe.storage[pipe.head..][0..pipe.len], src[pipe.head..][0..pipe.len]);
}

pub fn start(body: []u8, stdin: []const u8, pipe: bool) ?u32 {
    const job = kernel.Job.init(gpa, &registry, .{
        .name = if (pipe) "pipe" else "cat",
        .stdin = stdin,
    }, limits) catch return null;
    defer job.deinit();
    return save(body, &job.image);
}

pub const Progress = struct { length: u32, status: u8 };
pub fn advance(body: []u8, len: u32, pipe: bool) ?Progress {
    // Allocator.create poisons every inactive slot in safe builds. Initialize only live spans.
    const bytes = gpa.rawAlloc(@sizeOf(kernel.Job), .of(kernel.Job), @returnAddress()) orelse return null;
    const job: *kernel.Job = @ptrCast(@alignCast(bytes));
    load(job, body[0..len], pipe);
    defer job.deinit();
    if (!job.step()) return null;
    if (job.image.status != null and job.image.status != .exited) return null;
    return .{ .length = save(body, &job.image) orelse return null, .status = @intFromBool(job.image.status != null) };
}
