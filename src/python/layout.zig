//! PY-011 derives every pointer-bearing slot from trusted compiler output. This pass
//! tracks shapes only. It never evaluates guest arithmetic, prints or calls the host.
const std = @import("std");
const bc = @import("code.zig");
const vm = @import("root.zig");
const v = @import("value.zig");
const eq = vm.eq;
const Bytes = []const u8;
const Invalid = error{Invalid};

pub const Slot = union(enum) {
    integer,
    literal: Bytes,
    text,
    none,
    print,
    open,
    file: u8,
    read: u8,
    write: u8,

    fn scalar(self: Slot) bool {
        return self == .integer or self == .literal or self == .text or self == .none;
    }
};

const Local = struct { key: Bytes, slot: Slot };
pub const Layout = struct {
    stack: [64]Slot = undefined,
    sp: u8 = 0,
    names: [64]Local = undefined,
    count: u8 = 0,
    files: [16]v.File = undefined,
    opened: u8 = 0,
    contexts: [16]u8 = undefined,
    depth: u8 = 0,
    effects: u32 = 0,
    effect: ?vm.Request = null,
    host: bool,

    /// Only a handle or bound read method can observe a snapshot. Context exit just closes it.
    pub fn liveReads(self: *const Layout) [16]bool {
        var live: [16]bool = @splat(false);
        for (self.stack[0..self.sp]) |slot| switch (slot) {
            .file, .read => |id| live[id] = true,
            else => {},
        };
        for (self.names[0..self.count]) |local| {
            if (local.slot == .file) live[local.slot.file] = true;
        }
        return live;
    }

    fn push(self: *Layout, slot: Slot) Invalid!void {
        if (self.sp == self.stack.len) return error.Invalid;
        self.stack[self.sp] = slot;
        self.sp += 1;
    }

    fn pop(self: *Layout) Invalid!Slot {
        if (self.sp == 0) return error.Invalid;
        self.sp -= 1;
        return self.stack[self.sp];
    }

    fn name(self: *Layout, key: Bytes) ?*Slot {
        for (self.names[0..self.count]) |*local| if (eq(local.key, key)) return &local.slot;
        return null;
    }

    fn store(self: *Layout, key: Bytes) Invalid!void {
        const slot = try self.pop();
        if (!slot.scalar() and slot != .file) return error.Invalid;
        if (eq(key, "__name__") or eq(key, "open") or eq(key, "print")) return error.Invalid;
        if (self.name(key)) |old| {
            old.* = slot;
            return;
        }
        if (self.count == self.names.len) return error.Invalid;
        self.names[self.count] = .{ .key = key, .slot = slot };
        self.count += 1;
    }

    fn call(self: *Layout, n: u32) Invalid!void {
        if (n >= self.sp) return error.Invalid;
        const base = self.sp - @as(u8, @intCast(n)) - 1;
        const target = self.stack[base];
        const args = self.stack[base + 1 .. self.sp];
        self.sp = base;
        switch (target) {
            .print => {
                for (args) |arg| if (!arg.scalar()) return error.Invalid;
                try self.push(.none);
            },
            .open => {
                if (n < 1 or n > 2 or args[0] != .literal) return error.Invalid;
                if (n == 2 and args[1] != .literal) return error.Invalid;
                const mode = if (n == 2) args[1].literal else "r";
                const path = args[0].literal;
                if (path.len == 0 or path.len > 4096 or self.opened == self.files.len) return error.Invalid;
                const kind: @FieldType(vm.Request, "kind") = if (eq(mode, "r")) .read else if (eq(mode, "a")) .append else if (eq(mode, "w")) .write else return error.Invalid;
                self.effects += 1;
                self.effect = .{ .id = self.effects, .kind = kind, .path = path };
                self.files[self.opened] = .{ .path = path, .mode = mode };
                try self.push(.{ .file = self.opened });
                self.opened += 1;
            },
            .read => |id| {
                if (n != 0 or self.files[id].closed) return error.Invalid;
                try self.push(.text);
            },
            .write => |id| {
                if (n != 1 or args[0] != .literal or self.files[id].closed) return error.Invalid;
                self.effects += 1;
                self.effect = .{ .id = self.effects, .kind = .append, .path = self.files[id].path, .data = args[0].literal };
                try self.push(.integer);
            },
            else => return error.Invalid,
        }
    }

    pub fn next(self: *Layout, ins: bc.Instruction) Invalid!void {
        self.effect = null;
        const t = ins.text;
        switch (ins.op) {
            .integer => {
                _ = std.fmt.parseInt(i64, t, 10) catch return error.Invalid;
                try self.push(.integer);
            },
            .string => try self.push(.{ .literal = t }),
            .load => {
                if (eq(t, "print")) return self.push(.print);
                if (self.host and eq(t, "open")) return self.push(.open);
                try self.push((self.name(t) orelse return error.Invalid).*);
            },
            .store => try self.store(t),
            .pop => _ = try self.pop(),
            .unary, .binary => {
                if (!eq(t, "+") and !eq(t, "-") and !(ins.op == .binary and eq(t, "*"))) return error.Invalid;
                if (try self.pop() != .integer) return error.Invalid;
                if (ins.op == .binary and try self.pop() != .integer) return error.Invalid;
                try self.push(.integer);
            },
            .attribute => {
                const file = try self.pop();
                if (file != .file or self.files[file.file].closed) return error.Invalid;
                if (eq(self.files[file.file].mode, "r")) {
                    if (!eq(t, "read")) return error.Invalid;
                    try self.push(.{ .read = file.file });
                } else {
                    if (!eq(t, "write")) return error.Invalid;
                    try self.push(.{ .write = file.file });
                }
            },
            .call => {
                if (t.len != 0) return error.Invalid;
                try self.call(ins.arg);
            },
            .enter_with => {
                const file = try self.pop();
                if (file != .file or self.depth == self.contexts.len) return error.Invalid;
                self.contexts[self.depth] = file.file;
                self.depth += 1;
                try self.push(file);
            },
            .exit_with => {
                if (self.depth == 0) return error.Invalid;
                self.depth -= 1;
                self.files[self.contexts[self.depth]].closed = true;
            },
            .halt => if (self.sp != 0 or self.depth != 0) return error.Invalid,
            else => return error.Invalid,
        }
    }
};
