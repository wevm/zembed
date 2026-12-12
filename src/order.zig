//! The order of each builtin object's own properties, as quickjs-ng lists them. `zig build
//! jsorder` records `order.txt` from the oracle (`tools/jsdiff.zig`), and `apply` moves the
//! realm's properties into that order once the builtins exist. Each line names an object by
//! its path and lists its property names. A name the engine lacks is skipped, and properties
//! the line does not name keep their order after the named ones.

const std = @import("std");
const assert = std.debug.assert;
const heap_mod = @import("heap.zig");
const vm_mod = @import("vm.zig");

const Vm = vm_mod.Vm;
const Value = heap_mod.Value;

const table = @embedFile("order.txt");

/// Moves the own properties of each object `order.txt` names into its order.
pub fn apply(vm: *Vm, root: *const fn (*Vm, []const u8) ?u32) void {
    var lines = std.mem.splitScalar(u8, table, '\n');
    var count: u32 = 0;
    while (lines.next()) |line| {
        if (line.len == 0) continue;
        const space = std.mem.indexOfScalar(u8, line, ' ') orelse line.len;
        const target = resolve(vm, line[0..space], root) orelse continue;
        const names = if (space < line.len) line[space + 1 ..] else "";
        reorder(vm, target, names);
        count += 1;
    }
    assert(count > 0);
    assert(vm.realm.global != 0);
}

/// The object a path names: `globalThis`, a global, a global's `prototype`, or a prototype
/// with no global constructor, such as `Iterator.prototype`.
fn resolve(vm: *Vm, path: []const u8, root: *const fn (*Vm, []const u8) ?u32) ?u32 {
    const g = vm.realm.global;
    assert(g != 0);
    if (std.mem.eql(u8, path, "globalThis")) return g;
    const dot = std.mem.indexOfScalar(u8, path, '.');
    const first = path[0 .. dot orelse path.len];
    const holder = own(vm, g, first);
    if (dot == null) return if (holder) |h| (if (h.isObject()) h.payload() else null) else null;
    assert(std.mem.eql(u8, path[dot.? + 1 ..], "prototype"));
    if (holder) |h| {
        if (!h.isObject()) return null;
        const p = own(vm, h.payload(), "prototype") orelse return null;
        return if (p.isObject()) p.payload() else null;
    }
    return root(vm, first);
}

fn own(vm: *Vm, at: u32, name: []const u8) ?Value {
    for (vm_mod.props(vm, at)) |p| {
        if (p.flags & vm_mod.prop_private != 0 or vm.heap.isSym(p.key)) continue;
        if (vm.heap.strIs(p.key, name)) return p.value;
    }
    return null;
}

/// Moves the properties `names` lists, comma separated, to the front of `at` in that order.
fn reorder(vm: *Vm, at: u32, names: []const u8) void {
    const props = vm_mod.props(vm, at);
    const before = props.len;
    var cursor: usize = 0;
    var it = std.mem.splitScalar(u8, names, ',');
    while (it.next()) |name| {
        const j = for (props[cursor..], cursor..) |p, i| {
            if (p.flags & vm_mod.prop_private != 0 or vm.heap.isSym(p.key)) continue;
            if (vm.heap.strIs(p.key, name)) break i;
        } else continue;
        std.mem.rotate(heap_mod.Prop, props[cursor .. j + 1], j - cursor);
        cursor += 1;
    }
    assert(cursor <= props.len);
    assert(vm_mod.props(vm, at).len == before);
}
