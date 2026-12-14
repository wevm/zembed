//! PY-011 checkpoints for the straight-line scalar and private file subset. The caller
//! authenticates the record and fences competing advances. A digest only detects damage.
const std = @import("std");
const vm = @import("root.zig");
const shape = @import("layout.zig");
const Value = @import("value.zig").Value;
const Sha = std.crypto.hash.sha2.Sha256;
const Reader = std.Io.Reader;
const Writer = std.Io.Writer;
const Bytes = []const u8;
const eq = vm.eq;
const magic = "ZPY00001";
const allocator = if (@import("builtin").cpu.arch.isWasm()) std.heap.wasm_allocator else std.heap.smp_allocator;

pub const capacity = 12288;
const max_reply = 4096;
pub const Request = vm.Request;
pub const Policy = struct {
    /// The host binds tenant, workspace, job, invocation, source and program revision.
    binding: [32]u8,
    fuel: u32,
    read: bool,
    write: bool,
};
pub const Receipt = struct { binding: [32]u8, request: Request, reply: vm.Reply };
pub const Step = struct { len: u32, exited: bool };
/// All slices borrow the immutable checkpoint, including both fields of the request.
pub const FileState = struct {
    policy: Policy,
    used: u32,
    exited: bool,
    request: ?Request,
    source: Bytes,
};
const isolated: Policy = .{ .binding = @splat(0), .fuel = 512, .read = false, .write = false };
const Phase = enum(u8) { ready, waiting, done, failed, refused };

fn bytes(r: *Reader) !Bytes {
    const text = try r.take(try r.takeInt(u16, .little));
    if (!std.unicode.utf8ValidateSlice(text)) return error.Invalid;
    return text;
}

fn put(w: *Writer, text: Bytes) !void {
    if (text.len > capacity) return error.Invalid;
    try w.writeInt(u16, @intCast(text.len), .little);
    try w.writeAll(text);
}

fn same(a: Request, b: Request) bool {
    return a.id == b.id and a.kind == b.kind and eq(a.path, b.path) and eq(a.data, b.data);
}

fn allowed(policy: Policy, request: Request) bool {
    return if (request.kind == .read) policy.read else policy.write;
}

fn fresh() ?*vm.Machine {
    const storage = allocator.rawAlloc(@sizeOf(vm.Machine), .of(vm.Machine), @returnAddress()) orelse return null;
    return @ptrCast(@alignCast(storage));
}

const State = struct {
    machine: *vm.Machine,
    plan: shape.Layout,
    policy: Policy,
    source: Bytes,
    stdout: Bytes = "",
    stderr: Bytes = "",
    phase: Phase = .ready,

    fn compile(self: *State, pc: u32) !void {
        if (self.source.len > 4096 or self.policy.fuel == 0) return error.Invalid;
        const m = self.machine;
        try m.init(.{ .argv = &.{ "python3", "-c", self.source } });
        if (m.status != null or m.code.len > 512 or pc > m.code.len) return error.Invalid;
        m.pc = pc;
        for (m.code.instructions[0..pc]) |ins| try self.plan.next(ins);
        // A later unsupported operation must fail before admission, even after a write.
        var suffix = self.plan;
        for (m.code.instructions[pc..m.code.len]) |ins| try suffix.next(ins);
    }

    fn readValue(self: *State, r: *Reader, slot: shape.Slot) !Value {
        return switch (slot) {
            .integer => .{ .int = try r.takeInt(i64, .little) },
            .literal => |s| .{ .str = s },
            .text => .{ .str = try bytes(r) },
            .none => .none,
            .print => .{ .builtin = "print" },
            .open => .{ .builtin = "open" },
            .file => |id| .{ .file = &self.plan.files[id] },
            .read, .write => |id| blk: {
                const method = try self.machine.alloc.create(@import("value.zig").Method);
                method.* = .{
                    .receiver = .{ .file = &self.plan.files[id] },
                    .name = if (slot == .read) "read" else "write",
                };
                break :blk .{ .method = method };
            },
        };
    }

    fn writeValue(w: *Writer, slot: shape.Slot, value: Value) !void {
        switch (slot) {
            .integer => try w.writeInt(i64, value.int, .little),
            .text => try put(w, value.str),
            else => {},
        }
    }

    fn restoreWait(self: *State, r: *Reader) !void {
        const m = self.machine;
        const req = self.plan.effect orelse return error.Invalid;
        if (!allowed(self.policy, req)) return error.Invalid;
        const path = try bytes(r);
        const data = try bytes(r);
        if (!eq(path, req.path) or !eq(data, req.data)) return error.Invalid;
        m.request = .{ .kind = req.kind, .id = req.id, .path = path, .data = data };
        const top = self.plan.stack[self.plan.sp - 1];
        if (top == .file) {
            const file = &self.plan.files[top.file];
            if (file.data.len != 0) return error.Invalid;
            m.wait = if (req.kind == .read) .{ .read = file } else .{ .result = .{ .file = file } };
        } else {
            m.wait = .{ .result = .{ .int = @intCast(try std.unicode.utf8CountCodepoints(data)) } };
        }
    }

    fn load(self: *State, body: Bytes) !void {
        if (body.len < 40 or body.len > capacity) return error.Invalid;
        var digest: [32]u8 = undefined;
        if (!eq(body[0..8], magic)) return error.Invalid;
        Sha.hash(body[40..], &digest, .{});
        if (!eq(&digest, body[8..40])) return error.Invalid;
        var r = Reader.fixed(body[40..]);
        const flags = try r.takeByte();
        if (flags > 7) return error.Invalid;
        self.plan = .{ .host = flags & 4 != 0 };
        self.policy = .{
            .read = flags & 1 != 0,
            .write = flags & 2 != 0,
            .binding = (try r.take(32))[0..32].*,
            .fuel = try r.takeInt(u32, .little),
        };
        if (!self.plan.host and !std.meta.eql(self.policy, isolated)) return error.Invalid;
        self.phase = std.enums.fromInt(Phase, try r.takeByte()) orelse return error.Invalid;
        const pc = try r.takeInt(u16, .little);
        self.source = try bytes(&r);
        try self.compile(pc);
        const m = self.machine;
        if ((self.phase == .done) != (pc == m.code.len)) return error.Invalid;
        self.stdout = try bytes(&r);
        self.stderr = try bytes(&r);
        if ((self.phase == .failed or self.phase == .refused) != (self.stderr.len != 0))
            return error.Invalid;
        if (self.phase == .refused) {
            const request = self.plan.effect orelse return error.Invalid;
            if (allowed(self.policy, request) or !eq(self.stderr, "PermissionError\n"))
                return error.Invalid;
        }
        if (pc == 0 and (self.stdout.len != 0 or self.phase != .ready)) return error.Invalid;
        try m.stdout.write(self.stdout);
        try m.stderr.write(self.stderr);
        m.ticket = .{ .id = self.plan.effects, .pending = self.phase == .waiting };
        if (self.phase == .waiting and self.plan.effect == null) return error.Invalid;
        if (self.used() > self.policy.fuel or
            (m.ticket.pending and self.used() == self.policy.fuel)) return error.Invalid;
        if (!self.exited()) try self.restoreSlots(&r);
        if (r.bufferedLen() != 0) return error.Invalid;
    }

    fn restoreSlots(self: *State, r: *Reader) !void {
        const m = self.machine;
        const p = &self.plan;
        for (p.files[0..p.opened]) |*file| {
            if (eq(file.mode, "r")) file.data = try bytes(r);
        }
        for (p.contexts[0..p.depth], 0..) |id, i| m.files[i] = &p.files[id];
        m.fp = p.depth;
        if (m.ticket.pending) try self.restoreWait(r);
        for (p.stack[0 .. p.sp - @intFromBool(m.ticket.pending)]) |slot|
            try m.push(try self.readValue(r, slot));
        const names = &m.modules[0].names;
        for (p.names[0..p.count]) |local| {
            names.items[names.len] = .{ .key = local.key, .value = try self.readValue(r, local.slot) };
            names.len += 1;
        }
    }

    fn exited(self: *const State) bool {
        return self.phase == .done or self.phase == .failed or self.phase == .refused;
    }

    fn used(self: *const State) u32 {
        // A local refusal, like a pending call, consumed no host settlement.
        const unsettled = self.phase == .waiting or self.phase == .refused;
        return self.machine.pc + self.plan.effects - @as(u32, @intFromBool(unsettled));
    }

    fn save(self: *State, body: []u8) !Step {
        // Assemble separately so a short destination never destroys a pending intent.
        var scratch: [capacity]u8 = undefined;
        var w = Writer.fixed(&scratch);
        try w.writeAll(magic);
        w.end = 40;
        const p = &self.plan;
        const m = self.machine;
        const flags: u8 = @as(u8, @intFromBool(p.host)) * 4 + @as(u8, @intFromBool(self.policy.write)) * 2 + @intFromBool(self.policy.read);
        try w.writeByte(flags);
        try w.writeAll(&self.policy.binding);
        try w.writeInt(u32, self.policy.fuel, .little);
        try w.writeByte(@backingInt(self.phase));
        try w.writeInt(u16, @intCast(m.pc), .little);
        try put(&w, self.source);
        try put(&w, m.stdout.buf[0..m.stdout.len]);
        try put(&w, m.stderr.buf[0..m.stderr.len]);
        if (!self.exited()) {
            const live = p.liveReads();
            for (p.files[0..p.opened], 0..) |file, i| {
                if (eq(file.mode, "r")) {
                    try put(&w, if (live[i] and !file.closed) file.data else "");
                }
            }
            if (m.ticket.pending) {
                try put(&w, m.request.path);
                try put(&w, m.request.data);
            }
            for (p.stack[0..m.sp], m.stack[0..m.sp]) |slot, value| try writeValue(&w, slot, value);
            for (p.names[0..p.count], 1..) |name, i|
                try writeValue(&w, name.slot, m.modules[0].names.items[i].value);
            if (m.ticket.pending) {
                // Settlement replaces the two counted intent fields. Reserve the largest reply
                // or terminal diagnostic before the host can dispatch an irreversible effect.
                const base = w.end - 4 - m.request.path.len - m.request.data.len;
                const extra: u32 = if (m.request.kind == .read) max_reply else "FileNotFoundError\n".len;
                if (base + extra > capacity) return error.Invalid;
            }
        }
        if (w.end > body.len) return error.Invalid;
        Sha.hash(scratch[40..w.end], scratch[8..40], .{});
        @memcpy(body[0..w.end], scratch[0..w.end]);
        return .{ .len = @intCast(w.end), .exited = self.exited() };
    }

    fn drive(self: *State, receipt: ?Receipt) !void {
        const m = self.machine;
        if (self.exited() or self.used() >= self.policy.fuel) return error.Invalid;
        if (self.phase == .waiting) {
            const proof = receipt orelse return error.Invalid;
            if (!eq(&proof.binding, &self.policy.binding) or !same(proof.request, m.request)) return error.Invalid;
            if (proof.reply == .ok) {
                if (!allowed(self.policy, m.request)) return error.Invalid;
                const data = proof.reply.ok;
                if (data.len > max_reply or !std.unicode.utf8ValidateSlice(data)) return error.Invalid;
                if (m.request.kind != .read and data.len != 0) return error.Invalid;
            }
            try m.@"resume"(proof.request.id, proof.reply);
        } else {
            if (receipt != null) return error.Invalid;
            const ins = m.code.instructions[m.pc];
            _ = m.run(1);
            try self.plan.next(ins);
            if (m.ticket.pending) {
                if (!same(m.request, self.plan.effect orelse return error.Invalid)) return error.Invalid;
                if (!allowed(self.policy, m.request)) {
                    try m.@"resume"(m.request.id, .denied);
                    self.phase = .refused;
                    return;
                }
            }
        }
        self.phase = if (m.status) |code| (if (code == 0) .done else .failed) else if (m.ticket.pending) .waiting else .ready;
        // Do not expose an intent without a remaining settlement step.
        if (self.used() > self.policy.fuel or
            (m.ticket.pending and self.used() == self.policy.fuel)) return error.Invalid;
    }
};

fn begin(body: []u8, source: Bytes, policy: ?Policy) ?u32 {
    const m = fresh() orelse return null;
    defer allocator.destroy(m);
    var state: State = .{ .machine = m, .source = source, .policy = policy orelse isolated, .plan = .{ .host = policy != null } };
    state.compile(0) catch return null;
    return (state.save(body) catch return null).len;
}

/// Compile a complete no-host program before publishing its first checkpoint.
pub fn start(body: []u8, source: Bytes) ?u32 {
    return begin(body, source, null);
}

/// Validate the exact prefix against the host's committed reservations and exit state.
pub fn valid(body: Bytes, charge: u32, exited: bool) bool {
    const m = fresh() orelse return false;
    defer allocator.destroy(m);
    var state: State = .{ .machine = m, .source = "", .plan = undefined, .policy = undefined };
    state.load(body) catch return false;
    return !state.plan.host and state.used() <= charge and state.exited() == exited;
}

/// The returned text borrows the checkpoint until its next mutation.
pub fn output(body: Bytes) ?Bytes {
    const m = fresh() orelse return null;
    defer allocator.destroy(m);
    var state: State = .{ .machine = m, .source = "", .plan = undefined, .policy = undefined };
    state.load(body) catch return null;
    return state.stdout;
}

/// Both streams borrow the terminal checkpoint. An uncertain write exits with code one.
pub fn result(body: Bytes) ?vm.Result {
    const m = fresh() orelse return null;
    defer allocator.destroy(m);
    var state: State = .{ .machine = m, .source = "", .plan = undefined, .policy = undefined };
    state.load(body) catch return null;
    if (!state.exited()) return null;
    return .{ .stdout = state.stdout, .stderr = state.stderr, .code = @intFromBool(state.phase != .done) };
}

/// Advance one reserved bytecode instruction without any host authority.
pub fn advance(body: []u8, len: u32) ?Step {
    return progress(body, len, null, null);
}

/// The host must supply a distinct immutable binding for every invocation.
pub fn startFiles(body: []u8, source: Bytes, policy: Policy) ?u32 {
    return begin(body, source, policy);
}

/// Validate the file image once. The view borrows body until its next mutation.
pub fn inspectFiles(body: Bytes) ?FileState {
    const m = fresh() orelse return null;
    defer allocator.destroy(m);
    var state: State = .{ .machine = m, .source = "", .plan = undefined, .policy = undefined };
    state.load(body) catch return null;
    if (!state.plan.host) return null;
    return .{
        .policy = state.policy,
        .used = state.used(),
        .exited = state.exited(),
        .request = if (m.ticket.pending) m.request else null,
        .source = state.source,
    };
}

/// Lost reservations may exceed the committed work. The host checks its own ceiling.
pub fn validFiles(body: Bytes, policy: Policy, charge: u32, exited: bool) bool {
    const view = inspectFiles(body) orelse return false;
    return std.meta.eql(view.policy, policy) and view.used <= charge and view.exited == exited;
}

/// Inspect a persisted intent, never permission to dispatch it again. Slices borrow body.
pub fn pending(body: Bytes) ?Request {
    return (inspectFiles(body) orelse return null).request;
}

/// One step runs an instruction or settles the exact journal receipt, never both.
pub fn advanceFiles(body: []u8, len: u32, policy: Policy, receipt: ?Receipt) ?Step {
    return progress(body, len, policy, receipt);
}

fn progress(body: []u8, len: u32, policy: ?Policy, receipt: ?Receipt) ?Step {
    if (len > body.len) return null;
    const m = fresh() orelse return null;
    defer allocator.destroy(m);
    var state: State = .{ .machine = m, .source = "", .plan = undefined, .policy = undefined };
    state.load(body[0..len]) catch return null;
    if (state.plan.host != (policy != null)) return null;
    if (policy) |p| {
        if (!eq(&p.binding, &state.policy.binding) or p.fuel > state.policy.fuel) return null;
        if ((p.read and !state.policy.read) or (p.write and !state.policy.write)) return null;
        state.policy = p;
    }
    state.drive(receipt) catch return null;
    return state.save(body) catch null;
}
