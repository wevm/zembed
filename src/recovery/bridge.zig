//! A private, host-buffered ABI for one stored job. Recovery.tla covers R1 to R4.
//! Only a successful store exchange commits a proposal. No call here performs I/O.
const std = @import("std");
const protocol = @import("protocol.zig");
const program = @import("program.zig");
const python = @import("python_vm").continuation;
const shell = @import("shell").local;
const copies_only = @hasDecl(@import("root"), "copies_only");
const Sha = std.crypto.hash.sha2.Sha256;
pub const capacity = 16 << 10;
const prefix = 128;
const max_input = 4096;
const magic = "ZJOB0002";
const Id = [64]u8;
const Op = enum(u32) { create, cat, reserve, advance, suspend_job, restore, inspect, takeover, cancel, pipe, scope, fork, python, sh };
const Error = error{ Invalid, NotFound, Busy, Lost, Nonportable, Denied, Storage, Limited, Programs };

// The grant requirement pins the decoder. No failed decode falls back to source execution.
const Kind = enum(u8) {
    cat = 1,
    pipe = 3,
    python = 4,
    sh = 8,

    fn codec(comptime kind: Kind) type {
        return if (kind == .python) python else shell;
    }

    fn check(kind: Kind, body: []const u8, charge: u32, status: u8) bool {
        const exited = status == 1 or status == 4;
        if (status == 4 and kind != .python) return false;
        if (!copies_only and kind == .python and exited) {
            const result = python.result(body) orelse return false;
            if ((result.code != 0) != (status == 4)) return false;
        }
        return switch (kind) {
            .cat, .pipe => program.valid(body, kind == .pipe, charge, exited),
            inline .python, .sh => |k| if (copies_only) false else k.codec().valid(body, charge, exited),
        };
    }

    fn start(kind: Kind, body: []u8, input: []const u8) Error!u32 {
        return switch (kind) {
            .cat, .pipe => program.start(body, input, kind == .pipe) orelse error.Limited,
            inline .python, .sh => |k| if (copies_only) error.Programs else k.codec().start(body, input) orelse error.Nonportable,
        };
    }

    fn advance(kind: Kind, body: []u8, len: u32) Error!program.Progress {
        switch (kind) {
            .cat, .pipe => return program.advance(body, len, kind == .pipe) orelse error.Storage,
            inline .python, .sh => |k| {
                if (copies_only) return error.Nonportable;
                const step = k.codec().advance(body, len) orelse return error.Nonportable;
                if (k == .python and step.exited) {
                    const result = python.result(body[0..step.len]) orelse return error.Nonportable;
                    if (result.code != 0) return .{ .length = step.len, .status = 4 };
                }
                return .{ .length = step.len, .status = @intFromBool(step.exited) };
            },
        }
    }

    fn output(kind: Kind, body: []const u8) ?[]const u8 {
        return switch (kind) {
            .cat, .pipe => program.output(body),
            .python => if (copies_only) null else python.output(body),
            // The validated shell frame exposes stdout only after its final poll.
            .sh => if (copies_only) null else shell.output(body) orelse "",
        };
    }
};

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

    fn validate(self: *const Header, bytes: []const u8, machine: Id, grants: u8) Error!void {
        var digest: [32]u8 = undefined;
        Sha.hash(bytes[32..], &digest, .{});
        if (!std.mem.eql(u8, &digest, &self.digest) or !std.mem.eql(u8, &self.version, magic) or
            !std.mem.eql(u8, &machine, &self.machine)) return error.Storage;
        const state = std.enums.fromInt(protocol.State, self.phase) orelse return error.Storage;
        const ceiling = read(&self.ceiling);
        if (ceiling == 0 or ceiling > 1_000_000 or read(&self.charge) > ceiling or
            self.grants > 15 or self.status > 4 or (self.status != 0) != (state == .terminal))
            return error.Storage;
        if (state == .idle) {
            if (bytes.len != @sizeOf(Header) or self.required != 0 or read(&self.charge) != 0 or
                !std.mem.allEqual(u8, &self.job, 0)) return error.Storage;
            return;
        }
        const kind = std.enums.fromInt(Kind, self.required) orelse return error.Storage;
        if (!valid(self.job) or self.required & self.grants != self.required) return error.Storage;
        const paid = read(&self.charge);
        if (state == .reserved and paid == 0) return error.Storage;
        // A program image must repeat validation before proposing a claim. Never publish here.
        if (kind == .python or kind == .sh) {
            if (self.required & grants != self.required) return error.Denied;
            if (copies_only) return error.Programs;
        }
        const completed = paid - @as(u32, @intFromBool(state == .reserved));
        if (!kind.check(bytes[@sizeOf(Header)..], completed, self.status))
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
        inline .cat, .pipe, .python, .sh => |action| {
            if (!valid(id)) return error.Invalid;
            try h.transition(.spawn);
            const kind = @field(Kind, @tagName(action));
            h.required = @backingInt(kind);
            if (h.grants & h.required != h.required) return error.Denied;
            h.job = id;
            return kind.start(body, stdin);
        },
        .reserve => try h.reserve(),
        .advance => {
            if (h.phase != @backingInt(protocol.State.reserved)) return error.Lost;
            const kind: Kind = @fromBackingInt(h.required);
            const progress = try kind.advance(body, len);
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
    if (!valid(machine) or fuel == 0 or fuel > 1_000_000) return error.Invalid;
    if (input != 0 and op != .cat and op != .pipe and op != .python and op != .sh) return error.Invalid;
    const head = buf[prefix..];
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
        try h.validate(head[0..size], machine, if (op == .restore or op == .takeover) grants else h.grants);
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
                const kind: Kind = @fromBackingInt(h.required);
                const stdout = kind.output(body[0 .. size - fixed]) orelse return error.Storage;
                buf[4] = h.status;
                buf[5..9].* = h.charge;
                @memmove(buf[9..][0..stdout.len], stdout);
                write(buf[0..4], @intCast(stdout.len + 5));
                return;
            },
            .create => unreachable,
            else => {
                var scratch: [max_input]u8 = undefined;
                @memcpy(scratch[0..input], head[size..][0..input]);
                length = fixed + try mutate(h, op, body, size - fixed, id, scratch[0..input]);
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
    if (input_len > max_input or head_len > capacity - prefix - input_len or grants > 15) return 1;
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
            error.Programs => 9,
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
