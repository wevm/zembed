//! A private, host-buffered ABI for one stored job. Recovery.tla covers R1 to R4.
//! Only a successful store exchange commits a proposal. No call here performs I/O.
const std = @import("std");
const protocol = @import("protocol.zig");
const program = @import("program.zig");
const Sha = std.crypto.hash.sha2.Sha256;
pub const capacity = 16 << 10;
const prefix = 128;
const max_input = 4096;
const magic = "ZJOB0002";
const Id = [64]u8;
const Op = enum(u32) { create, cat, reserve, advance, suspend_job, restore, inspect, takeover, cancel, pipe, scope, fork };
const Error = error{ Invalid, NotFound, Busy, Lost, Nonportable, Denied, Storage, Limited };

// Keep all offsets independent of the host ABI. Never dump native padding or addresses.
const Header = extern struct {
    digest: [32]u8,
    version: [8]u8,
    machine: Id,
    job: Id,
    ceiling: [4]u8,
    charge: [4]u8,
    grants: u8,
    required: u8,
    phase: u8,
    status: u8,

    fn transition(self: *Header, event: protocol.Event) Error!void {
        const state = std.enums.fromInt(protocol.State, self.phase) orelse return error.Storage;
        const next = protocol.step(state, event) orelse return error.Busy;
        self.phase = @backingInt(next);
    }

    fn validate(self: *const Header, bytes: []const u8, machine: Id) Error!void {
        var digest: [32]u8 = undefined;
        Sha.hash(bytes[32..], &digest, .{});
        if (!std.mem.eql(u8, &digest, &self.digest) or !std.mem.eql(u8, &self.version, magic) or
            !std.mem.eql(u8, &machine, &self.machine)) return error.Storage;
        const state = std.enums.fromInt(protocol.State, self.phase) orelse return error.Storage;
        const ceiling = read(&self.ceiling);
        if (ceiling == 0 or ceiling > 1_000_000 or read(&self.charge) > ceiling or
            self.grants > 3 or self.status > 3 or (self.status != 0) != (state == .terminal))
            return error.Storage;
        if (state == .idle) {
            if (bytes.len != @sizeOf(Header) or self.required != 0 or read(&self.charge) != 0 or
                !std.mem.allEqual(u8, &self.job, 0)) return error.Storage;
            return;
        }
        if (!valid(self.job) or (self.required != 1 and self.required != 3) or
            self.required & self.grants != self.required) return error.Storage;
        const paid = read(&self.charge);
        if (state == .reserved and paid == 0) return error.Storage;
        const completed = paid - @as(u32, @intFromBool(state == .reserved));
        if (!program.valid(bytes[@sizeOf(Header)..], self.required == 3, completed, self.status == 1))
            return error.Storage;
    }

    fn claim(self: *Header, op: Op, grants: u8, fuel: u32) Error!void {
        // R2, R3. Check bindings and ceilings before proposing the claim.
        if (self.required & grants != self.required) return error.Denied;
        if (fuel < read(&self.charge)) return error.Limited;
        if (self.status != 0) return;
        self.grants &= grants;
        write(&self.ceiling, @min(fuel, read(&self.ceiling)));
        if (op == .scope or op == .fork) {
            if (self.phase != @backingInt(protocol.State.idle) and
                self.phase != @backingInt(protocol.State.ready)) return error.Busy;
        } else if (self.phase == @backingInt(protocol.State.released)) {
            try self.transition(.claim);
        } else {
            if (op != .takeover) return error.Busy;
            if (self.phase != @backingInt(protocol.State.idle)) try self.transition(.takeover);
        }
        // A narrower ceiling or a lost final quantum leaves no work for the claimant.
        if (read(&self.ceiling) == read(&self.charge)) {
            try self.transition(.reserve);
            try self.transition(.finish);
            self.status = 2;
        }
    }

    fn reserve(self: *Header) Error!void {
        try self.transition(.reserve);
        // R1. Pay in advance. A lost worker never recovers its last quantum.
        const used = read(&self.charge);
        if (used >= read(&self.ceiling)) return error.Storage;
        write(&self.charge, used + 1);
    }
};

fn read(bytes: *const [4]u8) u32 {
    return std.mem.readInt(u32, bytes, .little);
}

fn write(bytes: *[4]u8, n: u32) void {
    std.mem.writeInt(u32, bytes, n, .little);
}

fn valid(id: Id) bool {
    const name = std.mem.sliceTo(&id, 0);
    if (name.len == 0 or !std.mem.allEqual(u8, id[name.len..], 0)) return false;
    for (name) |c| if (!std.ascii.isAlphanumeric(c) and c != '_' and c != '-') return false;
    return true;
}

fn mutate(h: *Header, op: Op, body: []u8, len: u32, id: Id, stdin: []const u8) Error!u32 {
    switch (op) {
        .cat, .pipe => {
            if (!valid(id)) return error.Invalid;
            try h.transition(.spawn);
            h.required = if (op == .pipe) 3 else 1;
            if (h.grants & h.required != h.required) return error.Denied;
            h.job = id;
            return program.start(body, stdin, op == .pipe) orelse error.Limited;
        },
        .reserve => try h.reserve(),
        .advance => {
            if (h.phase != @backingInt(protocol.State.reserved)) return error.Lost;
            const progress = program.advance(body, len, h.required == 3) orelse return error.Storage;
            h.status = progress.status;
            if (h.status == 0 and read(&h.charge) == read(&h.ceiling)) h.status = 2;
            try h.transition(if (h.status == 0) .checkpoint else .finish);
            return progress.length;
        },
        .cancel => {
            try h.transition(.reserve);
            try h.transition(.finish);
            h.status = 3;
        },
        .suspend_job => try h.transition(.suspend_job),
        else => unreachable,
    }
    return len;
}

fn propose(buf: []u8, op: Op, size: u32, input: u32, fuel: u32, grants: u8) Error!void {
    const machine = buf[0..64].*;
    const id = buf[64..128].*;
    if (!valid(machine) or fuel == 0 or fuel > 1_000_000 or grants > 3) return error.Invalid;
    if (input != 0 and op != .cat and op != .pipe) return error.Invalid;
    const head = buf[prefix .. capacity - max_input];
    const h: *Header = @ptrCast(head.ptr);
    const fixed = @sizeOf(Header);
    var length = size;
    if (op == .create) {
        if (size != 0) return error.Busy;
        @memset(head[0..fixed], 0);
        h.version = magic.*;
        h.machine = machine;
        h.grants = grants;
        write(&h.ceiling, fuel);
        length = fixed;
    } else {
        if (size < fixed) return error.Storage;
        try h.validate(head[0..size], machine);
        const body = head[fixed..];
        switch (op) {
            .restore, .takeover => try h.claim(op, grants, fuel),
            .scope, .fork => {
                if (h.status != 0) return error.Busy;
                try h.claim(op, grants, fuel);
                if (op == .fork) {
                    if (!valid(id) or std.mem.eql(u8, &machine, &id)) return error.Invalid;
                    h.machine = id;
                }
            },
            .inspect => {
                if (!valid(id) or !std.mem.eql(u8, &id, &h.job)) return error.NotFound;
                const stdout = program.output(body[0 .. size - fixed]) orelse return error.Storage;
                buf[4] = h.status;
                buf[5..9].* = h.charge;
                @memmove(buf[9..][0..stdout.len], stdout);
                write(buf[0..4], @intCast(stdout.len + 5));
                return;
            },
            .create => unreachable,
            else => {
                const stdin = buf[capacity - max_input ..][0..input];
                if (input != 0) @memmove(stdin, buf[prefix + size ..][0..input]);
                length = fixed + try mutate(h, op, body, size - fixed, id, stdin);
            },
        }
    }
    Sha.hash(head[32..length], &h.digest, .{});
    @memmove(buf[4..][0..length], head[0..length]);
    write(buf[0..4], length);
}

/// The caller lends one exclusive 16 KiB buffer. Only success returns a length-prefixed value.
pub export fn recovery_run(
    buffer: [*]u8,
    op: u32,
    head_len: u32,
    input_len: u32,
    fuel: u32,
    grants: u32,
) callconv(.c) u32 {
    if (head_len > capacity - prefix - max_input or input_len > max_input or grants > 3) return 1;
    const action = std.enums.fromInt(Op, op) orelse return 1;
    propose(buffer[0..capacity], action, head_len, input_len, fuel, @intCast(grants)) catch |err| {
        return switch (err) {
            error.Invalid => 1,
            error.NotFound => 2,
            error.Busy => 3,
            error.Lost => 4,
            error.Nonportable => 5,
            error.Denied => 6,
            error.Storage => 7,
            error.Limited => 8,
        };
    };
    return 0;
}

comptime {
    if (@import("builtin").cpu.arch.isWasm()) @export(&bufferAddress, .{ .name = "recovery_buffer" });
}

fn bufferAddress() callconv(.c) [*]u8 {
    const Wasm = struct {
        var buffer: [capacity]u8 = undefined;
    };
    return &Wasm.buffer;
}
