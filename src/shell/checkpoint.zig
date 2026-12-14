//! SH-009. A trusted CAS store owns the head. A journal owns exact worker replies.
//! Unlike a one-shot workspace call, replace commits its observed revision before use.
const std = @import("std");
const shell = @import("shell");
const mount = @import("mount");
const Bytes = []const u8;
const Hash = std.crypto.hash.sha2.Sha256;
const header = 36;
pub const capacity = shell.max_head + header;
const pages = if (@import("builtin").cpu.arch.isWasm()) std.heap.wasm_allocator else std.heap.page_allocator;

pub const Input = struct {
    job: Bytes,
    source: Bytes,
    programs: []const Bytes,
    cwd: Bytes,
    read: Bytes,
    write: Bytes,
    fuel: u64,
    memory: u32,
    pipeBytes: u32 = 4096,
    tenant: Bytes,
    provider: Bytes,
    workspace: Bytes,
    incarnation: Bytes,
    rights: u8,
    maxBytes: u32,
    reply: ?Bytes = null,
    revision: ?u32 = null,
    missing: bool = false,

    fn request(self: Input) !shell.Slice {
        if (self.job.len == 0 or self.job.len > 64) return error.InvalidHead;
        for (self.job) |c| if (!std.ascii.isAlphanumeric(c) and c != '-' and c != '_')
            return error.InvalidHead;
        if (self.source.len > 65536 or self.programs.len > 256) return error.Limit;
        if (self.rights != 1 and self.rights != 3) return error.Denied;
        if (self.maxBytes == 0 or self.maxBytes > mount.max_bytes) return error.Limit;
        var hash = Hash.init(.{});
        hash.update("ZSH-WORKER-1");
        hash.update(&.{self.rights});
        var n: [4]u8 = undefined;
        std.mem.writeInt(u32, &n, self.maxBytes, .little);
        hash.update(&n);
        for ([_]Bytes{ self.provider, self.incarnation }) |value| {
            if (value.len == 0 or value.len > 4096) return error.Denied;
            std.mem.writeInt(u32, &n, @intCast(value.len), .little);
            hash.update(&n);
            hash.update(value);
        }
        return .{
            .job = self.job,
            .tenant = self.tenant,
            .workspace = self.workspace,
            .journal = hash.finalResult(),
            .pipe_bytes = self.pipeBytes,
            .options = .{
                .source = self.source,
                .programs = self.programs,
                .rights = self.rights,
                .fuel = self.fuel,
                .memory = self.memory,
                .access = .{ .cwd = self.cwd, .read = self.read, .write = self.write },
            },
        };
    }
};

pub const Effect = struct {
    request: shell.Slice,
    slot: u32,
    file_id: u32,
    id: Bytes,
    op: enum(u32) { read, append, replace, create },
    lookup: bool,
    path: Bytes,
    bytes: Bytes,
    expectedRevision: ?u32 = null,
};
const Result = struct { stdout: Bytes, stderr: Bytes, exitCode: u8 };
pub const Output = struct {
    head: Bytes = "",
    effect: ?Effect = null,
    result: ?Result = null,
};

fn digest(bytes: Bytes) [32]u8 {
    var value: [32]u8 = undefined;
    Hash.hash(bytes, &value, .{});
    return value;
}

fn seal(output: []u8, len: u32, revision: u32) Bytes {
    const head = output[0 .. header + len];
    std.mem.writeInt(u32, head[32..36], revision, .little);
    head[0..32].* = digest(head[32..]);
    return head;
}

/// A returned request borrows the old head and arena. Other spans borrow output.
pub fn advance(arena: std.mem.Allocator, input: Input, old: Bytes, output: []u8) !Output {
    var req = try input.request();
    var expected: u32 = 0;
    // A portable head starts with the length 8. Prefix only a confirmed absence
    // with 'C', keeping every revision and all existing effect IDs available.
    const create = old.len > header and old[header] == 'C';
    if (old.len != 0) {
        if (old.len <= header or old.len > capacity) return error.InvalidHead;
        if (!std.mem.eql(u8, &digest(old[32..]), old[0..32])) return error.InvalidHead;
        expected = std.mem.readInt(u32, old[32..36], .little);
        if (create and expected != 0) return error.InvalidHead;
        const saved = old[header + @as(u32, @intFromBool(create)) ..];
        req.previous = .{ .bytes = saved, .digest = digest(saved) };
    }
    const body = output[header..];
    const step = try shell.advance(arena, req, body);
    if (step.restored and step.intent != null) {
        const intent = step.intent.?;
        const file = intent.file;
        if (file.kind != .write and (create or expected != 0)) return error.InvalidHead;
        if (file.kind != .read and input.rights != 3) return error.Denied;
        if (file.data.len > input.maxBytes) return error.Limit;
        const lookup = file.kind == .write and expected == 0 and !create;
        const effect: Effect = .{
            .request = req,
            .slot = intent.slot,
            .file_id = file.id,
            .lookup = lookup,
            .id = try arena.dupe(u8, &std.fmt.bytesToHex(old[0..32].*, .lower)),
            .op = switch (@as(u32, @backingInt(file.kind))) {
                0 => .read,
                1 => if (lookup) .read else if (create) .create else .replace,
                2 => .append,
                else => return error.Unsupported,
            },
            .path = file.path,
            .bytes = if (lookup) "" else file.data,
            .expectedRevision = if (expected == 0) null else expected,
        };
        if (mount.check(
            file.path,
            @backingInt(effect.op),
            input.rights,
            @intCast(effect.bytes.len),
            input.maxBytes,
            expected,
        ) != 0) return error.Denied;
        if (!input.missing and input.reply == null) return .{ .effect = effect };
        return complete(arena, effect, input, old, output);
    } else if (create or expected != 0 or input.reply != null or input.missing) return error.InvalidHead;
    return publish(step, output);
}

/// Only the synchronous owner can carry a validated wait across its worker callback.
/// A new host call must load the head and run advance again.
pub fn complete(arena: std.mem.Allocator, effect: Effect, input: Input, old: Bytes, output: []u8) !Output {
    const body = output[header..];
    if (input.missing) {
        if (!effect.lookup or input.reply != null or input.revision != null) return error.InvalidHead;
        if (old.len == capacity) return error.Limit;
        body[0] = 'C';
        @memcpy(body[1..][0 .. old.len - header], old[header..]);
        return .{ .head = seal(output, @intCast(old.len - header + 1), 0) };
    }
    const bytes = input.reply orelse return error.InvalidHead;
    const revision = input.revision orelse return error.InvalidHead;
    if (revision == 0 or bytes.len > input.maxBytes) return error.InvalidHead;
    if (effect.lookup) {
        @memcpy(body[0 .. old.len - header], old[header..]);
        return .{ .head = seal(output, @intCast(old.len - header), revision) };
    }
    if ((effect.op == .replace or effect.op == .create) and
        (!std.mem.eql(u8, bytes, effect.bytes) or revision <= (effect.expectedRevision orelse 0)))
        return error.InvalidHead;
    if (effect.op == .append and !std.mem.endsWith(u8, bytes, effect.bytes)) return error.InvalidHead;
    var req = effect.request;
    req.receipt = .{
        .slot = effect.slot,
        .id = effect.file_id,
        .intent = req.previous.?.digest,
        .reply = .{ .ok = if (effect.op == .read) bytes else "" },
    };
    return publish(try shell.advance(arena, req, body), output);
}

fn publish(step: shell.Step, output: []u8) Output {
    return .{
        .head = if (step.restored) "" else seal(output, @intCast(step.head.bytes.len), 0),
        .result = if (step.result) |r| .{ .stdout = r.stdout, .stderr = r.stderr, .exitCode = r.status } else null,
    };
}

export fn zsh_alloc(n: u32) ?[*]u8 {
    if (n > 6 << 20) return null;
    return (pages.alloc(u8, n) catch return null).ptr;
}

export fn zsh_free(p: [*]u8, n: u32) void {
    pages.free(p[0..n]);
}

export fn zsh_step(p: [*]const u8, n: u32, out: [*]u8, cap: u32) i32 {
    if (n < 4 or n > 6 << 20 or cap < 4) return -1;
    const len = std.mem.readInt(u32, p[0..4], .little);
    if (len > n - 4 or len > 1 << 20) return -1;
    var arena = std.heap.ArenaAllocator.init(pages);
    defer arena.deinit();
    const gpa = arena.allocator();
    const input = std.json.parseFromSliceLeaky(Input, gpa, p[4..][0..len], .{}) catch return -1;
    const buffer = pages.alloc(u8, capacity) catch return -3;
    defer pages.free(buffer);
    const result = advance(gpa, input, p[4 + len .. n], buffer) catch |err| return switch (err) {
        error.Denied => -2,
        error.Limit, error.OutOfMemory => -3,
        error.Unsupported => -4,
        error.Syntax => -5,
        else => -1,
    };
    var w: std.Io.Writer = .fixed(out[4..cap]);
    const arrays: std.json.Stringify.Options = .{ .emit_strings_as_arrays = true };
    if (result.effect) |e| {
        w.print("{{\"effect\":{{\"id\":\"{s}\",\"op\":\"{s}\",\"path\":{f},\"bytes\":{f}", .{
            e.id, @tagName(e.op), std.json.fmt(e.path, .{}), std.json.fmt(e.bytes, arrays),
        }) catch return -3;
        if (e.expectedRevision) |rev| w.print(",\"expectedRevision\":{d}", .{rev}) catch return -3;
        w.writeAll(if (e.lookup) "},\"lookup\":true}" else "}}") catch return -3;
    } else if (result.result) |r| {
        w.print("{{\"result\":{f}}}", .{std.json.fmt(r, arrays)}) catch return -3;
    } else w.writeAll("{}") catch return -3;
    std.mem.writeInt(u32, out[0..4], @intCast(w.end), .little);
    w.writeAll(result.head) catch return -3;
    return @intCast(w.end + 4);
}
