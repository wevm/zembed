//! The digest of the engine's representation, derived at compile time from the types that
//! decide how a realm image or a snapshot reads and runs. It covers each opcode's number,
//! operand format, stack effect and fuel poll, the heap's cell kinds, classes, extern layouts
//! and flag bits, the fields a snapshot writes for frames, handlers and the realm, and the
//! hand-bumped image and snapshot versions.
//!
//! It leaves out what changes no saved byte's meaning: function bodies, tuning constants
//! typed `comptime_int`, and Zig-only structs such as `Heap`. A refactor or a faster path
//! keeps the digest, so a release that changes neither layout nor schedule still resumes
//! old checkpoints. The cell combines it with the realm digest `jsimage` records
//! (specs/core/010-versioning).

const std = @import("std");
const assert = std.debug.assert;
const bytecode = @import("bytecode.zig");
const heap = @import("heap.zig");
const vm = @import("vm.zig");
const snapshot = @import("snapshot.zig");

const Wyhash = std.hash.Wyhash;
const seed: u64 = 0x7a656d6265642d66;

/// Returns the digest for a build whose realm image format is `image_version`.
pub fn digest(comptime image_version: u32) u64 {
    comptime {
        @setEvalBranchQuota(400_000);
        var h = Wyhash.init(seed);
        h.update(std.mem.asBytes(&image_version));
        h.update(std.mem.asBytes(&snapshot.version));
        opcodes(&h);
        module(&h, heap);
        module(&h, vm);
        for (.{ vm.Realm, vm.Frame, vm.Handler, vm.Paused }) |T| describe(&h, T);
        const result = h.final();
        assert(result != 0);
        assert(result != seed);
        return result;
    }
}

/// Each opcode's name and number, operand format, stack effect and fuel poll.
fn opcodes(comptime h: *Wyhash) void {
    comptime {
        describe(h, bytecode.Op);
        const names = @typeInfo(bytecode.Op).@"enum".field_names;
        assert(names.len > 0);
        for (names) |name| {
            const op = @field(bytecode.Op, name);
            const effect = bytecode.effect(op);
            h.update(&[_]u8{
                @backingInt(bytecode.format(op)),
                @intFromBool(bytecode.polls(op)),
                effect.pop,
                effect.push,
                @intFromBool(effect.dynamic),
            });
        }
    }
}

/// The enums, extern and packed structs, and fixed-width integer constants `container`
/// declares public, in declaration order.
fn module(comptime h: *Wyhash, comptime container: type) void {
    comptime {
        const names = std.meta.declarations(container);
        assert(names.len > 0);
        for (names) |name| {
            const value = @field(container, name);
            const T = @TypeOf(value);
            if (T == type) {
                const keep = switch (@typeInfo(value)) {
                    .@"enum" => true,
                    .@"struct" => |s| s.layout != .auto,
                    else => false,
                };
                if (!keep) continue;
                h.update(name);
                describe(h, value);
            } else if (@typeInfo(T) == .int) {
                h.update(name);
                h.update(@typeName(T));
                h.update(std.mem.asBytes(&@as(u64, value)));
            }
        }
    }
}

/// An enum's tag type and fields, or a struct's layout and each field's name and type, with
/// the field's offset when the layout fixes it.
fn describe(comptime h: *Wyhash, comptime T: type) void {
    comptime {
        switch (@typeInfo(T)) {
            .@"enum" => |e| {
                h.update(@typeName(e.tag_type));
                assert(e.field_names.len > 0);
                for (e.field_names) |name| {
                    h.update(name);
                    h.update(std.mem.asBytes(&@as(u64, @backingInt(@field(T, name)))));
                }
            },
            .@"struct" => |s| {
                h.update(@tagName(s.layout));
                assert(s.field_names.len == s.field_types.len);
                for (s.field_names, s.field_types) |name, F| {
                    h.update(name);
                    fieldType(h, F);
                    if (s.layout != .auto) h.update(std.mem.asBytes(&@as(u64, @offsetOf(T, name))));
                }
            },
            else => @compileError("no description of " ++ @typeName(T)),
        }
    }
}

/// A field's type: an enum by its tag type and names, since an anonymous enum's name holds no
/// stable spelling, and any other type by its name, which a module's file path fixes.
fn fieldType(comptime h: *Wyhash, comptime F: type) void {
    comptime {
        switch (@typeInfo(F)) {
            .@"enum" => |e| {
                h.update(@typeName(e.tag_type));
                assert(e.field_names.len > 0);
                for (e.field_names) |name| h.update(name);
            },
            else => h.update(@typeName(F)),
        }
    }
}
