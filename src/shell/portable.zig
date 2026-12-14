//! SH-009. One host reservation advances a bounded slice of one command group.
//! A trusted store binds the current digest to an owner generation. Restoring an intent
//! requires a receipt or the exact worker journal. A local volume must never retry it.
const std = @import("std");
const kernel = @import("kernel");
const files = @import("files");
const grammar = @import("parse.zig");
const runtime = @import("execute.zig");
const pipe = @import("pipeline.zig");
const frames = @import("frames.zig");
const Bytes = []const u8;
const Hash = std.crypto.hash.sha2.Sha256;
const Digest = [32]u8;
const capacity = 65536;
// Only the children accumulate input. Slot zero starts the pipeline and returns its status.
const programs = [_]kernel.Program{
    .{ .name = "sh", .run = pipe.poll, .state_bytes = 0 },
    .{ .name = "stage", .run = pipe.poll, .state_bytes = capacity },
};
pub const max_head = 4 << 20;
pub const Error = runtime.Error || error{ Syntax, InvalidHead, Uncertain };

pub const Head = struct {
    bytes: Bytes,
    // This value comes from the fenced store, not from an untrusted blob.
    digest: Digest,
};
pub const Receipt = struct {
    intent: Digest,
    slot: u32,
    id: u32,
    reply: kernel.Reply,
};
pub const Request = struct {
    tenant: Bytes,
    workspace: Bytes,
    job: Bytes,
    options: runtime.Options,
    pipe_bytes: u32 = 4096,
    polls: u32 = 64,
    previous: ?Head = null,
    receipt: ?Receipt = null,
    // Only a journal-backed driver may recover the exact request for lookup.
    journal: ?Digest = null,
};
pub const Intent = struct {
    slot: u32,
    file: kernel.File,
    access: files.Access,

    /// A scoped host may dispatch once after publication. Read bytes borrow the volume.
    pub fn apply(self: Intent, volume: *files.Volume) Error!kernel.Reply {
        return pipe.apply(volume, self.access, self.file);
    }
};
pub const Step = struct {
    head: Head,
    charged: u64,
    restored: bool = false,
    intent: ?Intent = null,
    result: ?pipe.Result = null,
};

fn field(h: *Hash, bytes: Bytes) void {
    var length: [8]u8 = undefined;
    std.mem.writeInt(u64, &length, bytes.len, .little);
    h.update(&length);
    h.update(bytes);
}

fn binding(req: Request) Digest {
    const options = req.options;
    var h = Hash.init(.{});
    h.update("ZSH00001");
    if (req.journal) |key| h.update(&key);
    for ([_]Bytes{ req.tenant, req.workspace, req.job, options.source, options.access.cwd, options.access.read, options.access.write }) |value| field(&h, value);
    var limits: [16]u8 = undefined;
    std.mem.writeInt(u64, limits[0..8], options.fuel, .little);
    std.mem.writeInt(u32, limits[8..12], options.memory, .little);
    std.mem.writeInt(u32, limits[12..16], req.pipe_bytes, .little);
    h.update(&limits);
    h.update(&.{@intFromBool(options.programs != null)});
    if (options.programs) |names| for (names) |name| field(&h, name);
    return h.finalResult();
}

fn hash(bytes: Bytes) Digest {
    var digest: Digest = undefined;
    Hash.hash(bytes, &digest, .{});
    return digest;
}

const Cursor = struct {
    first: u32 = 0,
    id: u32 = 1,
    enabled: bool = true,
    status: u8 = 0,
    remaining: u64,
    out: std.Io.Writer,
    err: std.Io.Writer,
    variables: std.StringHashMapUnmanaged(Bytes) = .empty,

    fn write(self: *Cursor, w: *frames.Encoder, active: bool) Error!pipe.Result {
        try w.number(self.first);
        try w.number(self.id);
        try w.number(@intFromBool(self.enabled));
        try w.number(self.status);
        try w.wide(self.remaining);
        const stdout = try w.span(self.out.buffered());
        const stderr = try w.span(self.err.buffered());
        try w.number(self.variables.count());
        var it = self.variables.iterator();
        while (it.next()) |item| {
            _ = try w.span(item.key_ptr.*);
            _ = try w.span(item.value_ptr.*);
        }
        try w.number(@intFromBool(active));
        return .{ .stdout = stdout, .stderr = stderr, .status = self.status };
    }

    fn read(self: *Cursor, gpa: std.mem.Allocator, r: *frames.Decoder, count: u32) Error!bool {
        self.first = try r.number(count);
        self.id = try r.number(1 << 30);
        self.enabled = try r.number(1) == 1;
        self.status = @intCast(try r.number(255));
        self.remaining = try r.wide(self.remaining);
        self.out.writeAll(try r.span(capacity)) catch return error.InvalidHead;
        self.err.writeAll(try r.span(capacity)) catch return error.InvalidHead;
        const vars = try r.number(8192);
        for (0..vars) |_| {
            const key = try r.span(capacity);
            const value = try r.span(capacity);
            try self.variables.put(gpa, key, value);
        }
        return try r.number(1) == 1;
    }
};

pub fn launch(state: *runtime.State, host: *pipe.Host, group: []const grammar.Command, width: u32) Error!*kernel.Job {
    const gpa = state.gpa;
    host.* = .{
        .pipeline = try gpa.alloc(kernel.Stage, group.len),
        .processes = try gpa.alloc(pipe.Process, group.len),
        .scratch = try runtime.buffer(gpa),
    };
    for (host.processes, host.pipeline, group) |*p, *stage, cmd| {
        const call = try state.stage(cmd, group.len > 1);
        p.* = .{
            .stage = call,
            .stdout = try runtime.buffer(gpa),
            .stderr = try runtime.buffer(gpa),
        };
        stage.* = .{ .name = "stage" };
    }
    const job = kernel.Job.init(gpa, &programs, .{ .name = "sh", .host = host }, .{
        .fuel = state.fuel,
        .pipe_bytes = width,
        .memory_bytes = state.options.memory,
    }) catch |err| switch (err) {
        error.Invalid => return error.InvalidHead,
        else => |failure| return failure,
    };
    if (!job.step() or job.image.status != null) return error.Limit;
    return job;
}

fn restore(job: *kernel.Job, host: *pipe.Host, req: Request, r: *frames.Decoder) Error!?Intent {
    try r.load(&job.image, host);
    const slot = try r.number(@intCast(host.processes.len));
    for (1..host.processes.len + 1) |i| {
        if ((job.image.processes[i].phase == .file) != (slot == i)) return error.InvalidHead;
    }
    if (slot == 0) {
        if (req.receipt != null) return error.InvalidHead;
        return null;
    }
    const frame = &job.image.processes[slot];
    const id = try r.number(host.id - 1);
    if (id + 1 != host.id) return error.InvalidHead;
    frame.id = id;
    frame.kind = @fromBackingInt(@intCast(try r.number(2)));
    const path = try r.span(4096);
    const data = try r.span(capacity);
    frame.path_len = @intCast(path.len);
    @memcpy(frame.path[0..path.len], path);
    frame.pending_bytes.len = @intCast(data.len);
    @memcpy(frame.pending_bytes.bytes[0..data.len], data);
    if (req.journal != null and req.receipt == null) {
        if (r.r.bufferedLen() != 0) return error.InvalidHead;
        return .{ .slot = slot, .access = req.options.access, .file = .{
            .id = id,
            .kind = frame.kind,
            .path = path,
            .data = data,
        } };
    }
    const receipt = req.receipt orelse return error.Uncertain;
    if (receipt.slot != slot or receipt.id != id or
        !std.mem.eql(u8, &receipt.intent, &req.previous.?.digest)) return error.InvalidHead;
    switch (receipt.reply) {
        .uncertain => return error.Uncertain,
        .missing => return error.NotFound,
        .denied => return error.Denied,
        .ok => |bytes| {
            if (bytes.len > capacity) return error.Limit;
            if (frame.kind != .read and bytes.len != 0) return error.InvalidHead;
        },
    }
    if (!job.complete(slot, id, receipt.reply)) return error.InvalidHead;
    return null;
}

fn save(job: *kernel.Job, host: *pipe.Host, w: *frames.Encoder, access: files.Access) Error!?Intent {
    try w.save(&job.image, host);
    try w.number(host.pending orelse 0);
    const slot = host.pending orelse return null;
    const file = job.pending(slot) orelse return error.Limit;
    if (@as(u32, @backingInt(file.kind)) > 2) return error.Unsupported;
    try w.number(file.id);
    try w.number(@backingInt(file.kind));
    const path = try w.span(file.path);
    const data = try w.span(file.data);
    return .{ .slot = slot, .access = access, .file = .{
        .id = file.id,
        .kind = file.kind,
        .path = path,
        .data = data,
    } };
}

fn finish(c: *Cursor, group: []const grammar.Command, state: *runtime.State, job: *kernel.Job) Error!bool {
    const result = job.wait();
    if (result.truncated or result.status != .exited) return error.Limit;
    c.out.writeAll(result.stdout) catch return error.Limit;
    c.err.writeAll(result.stderr) catch return error.Limit;
    c.remaining = state.fuel - result.fuel;
    c.variables = state.variables;
    const words = group[0].words;
    const exit = group.len == 1 and words.len != 0 and std.mem.eql(u8, words[0].text, "exit");
    if (!exit or words.len > 1) c.status = result.code.?;
    return exit;
}

fn step(c: *Cursor, gpa: std.mem.Allocator, cmds: []const grammar.Command, req: Request, active: bool, r: *frames.Decoder, w: *frames.Encoder) Error!Step {
    var end = c.first;
    while (end < cmds.len) {
        end += 1;
        if (cmds[end - 1].next != .pipe) break;
    }
    const group = cmds[c.first..end];
    if (active and (!c.enabled or group.len == 0)) return error.InvalidHead;
    if (!active and req.receipt != null) return error.InvalidHead;
    var exit = false;
    if (c.enabled and group.len != 0) {
        // Keep the pre-expansion variables until exit. Rebinding a stage is pure.
        var state: runtime.State = .{
            .gpa = gpa,
            .options = req.options,
            .fuel = c.remaining,
            .status = c.status,
            .variables = try c.variables.clone(gpa),
            .out = .fixed(&.{}),
            .err = .fixed(&.{}),
            .stdout = &.{},
            .stderr = &.{},
            .scratch = &.{},
        };
        var host: pipe.Host = undefined;
        const job = try launch(&state, &host, group, req.pipe_bytes);
        defer job.deinit();
        host.id = c.id;
        if (req.journal != null) for (host.processes) |*p| {
            const stage = p.stage;
            if (stage.redirects.len != 1) continue;
            const redirect = stage.redirects[0];
            if (redirect.op != .write and redirect.op != .append) continue;
            if (runtime.contains(&.{ ":", "exit" }, stage.name)) continue;
            if (std.mem.eql(u8, stage.name, "cat") and stage.args.len != 0) continue;
            p.publish = redirect;
            p.next = 1;
        };
        if (active) if (try restore(job, &host, req, r)) |pending| return .{
            .head = req.previous.?,
            .charged = req.options.fuel - state.fuel + job.image.fuel,
            .intent = pending,
            .restored = true,
        };
        if (r.r.bufferedLen() != 0) return error.InvalidHead;
        for (0..req.polls) |_| {
            if (!job.step()) break;
            if (host.failure) |failure| return failure;
            if (job.image.truncated) return error.Limit;
            if (host.pending != null or job.image.processes[0].phase == .ready) break;
        }
        c.id = host.id;
        if (job.image.status == null and job.image.processes[0].phase == .children) {
            _ = try c.write(w, true);
            const intent = try save(job, &host, w, req.options.access);
            return seal(w, req.options.fuel - state.fuel + job.image.fuel, intent, null);
        }
        exit = try finish(c, group, &state, job);
    }
    if (r.r.bufferedLen() != 0) return error.InvalidHead;
    c.first = if (exit) @intCast(cmds.len) else end;
    if (end != 0) c.enabled = switch (cmds[end - 1].next) {
        .and_if => c.status == 0,
        .or_if => c.status != 0,
        else => true,
    };
    const result = try c.write(w, false);
    return seal(w, req.options.fuel - c.remaining, null, if (c.first == cmds.len) result else null);
}

fn seal(w: *frames.Encoder, charged: u64, intent: ?Intent, result: ?pipe.Result) Step {
    const bytes = w.w.buffered();
    return .{ .head = .{ .bytes = bytes, .digest = hash(bytes) }, .charged = charged, .intent = intent, .result = result };
}

/// Restored intents borrow the previous head. New spans borrow output, access borrows options.
pub fn advance(gpa: std.mem.Allocator, commands: []const grammar.Command, req: Request, output: []u8) Error!Step {
    if (req.polls == 0 or req.polls > 4096 or req.pipe_bytes == 0 or req.pipe_bytes > 4096)
        return error.Limit;
    if (req.tenant.len == 0 or req.workspace.len == 0 or req.job.len == 0) return error.Denied;
    if (req.tenant.len > 4096 or req.workspace.len > 4096 or req.job.len > 4096) return error.Limit;
    const access = req.options.access;
    for ([_]Bytes{ access.cwd, access.read, access.write }) |path| {
        if (path.len > files.max_path) return error.Limit;
    }
    const fs = runtime.contains(req.options.programs.?, "fs");
    var width: u32 = 1;
    for (commands) |command| {
        if (width >= 16) return error.Limit;
        // The delayed-file protocol has no namespace operations.
        if (command.words.len != 0 and runtime.workspace(command.words[0].text)) return error.Unsupported;
        for (command.redirects) |redirect| {
            if (redirect.op != .merge and !fs) return error.Denied;
            if (redirect.target.text.len > files.max_path) return error.Limit;
        }
        if (command.words.len > 1 and std.mem.eql(u8, command.words[0].text, "cat")) {
            for (command.words[1..]) |word| {
                if (!fs and !std.mem.eql(u8, word.text, "-")) return error.Denied;
                if (word.text.len > files.max_path) return error.Limit;
            }
        }
        width = if (command.next == .pipe) width + 1 else 1;
    }
    const key = binding(req);
    var w: frames.Encoder = .{ .w = .fixed(output[0..@min(output.len, max_head)]) };
    _ = try w.span("ZSH00001");
    _ = try w.span(&key);
    var c: Cursor = .{
        .remaining = req.options.fuel - req.options.source.len,
        .out = .fixed(try runtime.buffer(gpa)),
        .err = .fixed(try runtime.buffer(gpa)),
    };
    var r: frames.Decoder = .{ .r = .fixed("") };
    if (req.previous) |head| {
        if (head.bytes.len > max_head or !std.mem.eql(u8, &hash(head.bytes), &head.digest))
            return error.InvalidHead;
        r.r = .fixed(head.bytes);
        if (!std.mem.eql(u8, try r.span(8), "ZSH00001")) return error.InvalidHead;
        if (!std.mem.eql(u8, try r.span(32), &key)) return error.Denied;
        const active = try c.read(gpa, &r, @intCast(commands.len));
        if (c.id == 0) return error.InvalidHead;
        if (c.first == commands.len) {
            if (req.journal == null or active or r.r.bufferedLen() != 0 or req.receipt != null)
                return error.InvalidHead;
            return .{ .head = head, .charged = req.options.fuel - c.remaining, .restored = true, .result = try c.write(&w, false) };
        }
        return step(&c, gpa, commands, req, active, &r, &w);
    }
    if (req.receipt != null) return error.InvalidHead;
    const result = try c.write(&w, false);
    return seal(&w, req.options.source.len, null, if (commands.len == 0) result else null);
}
