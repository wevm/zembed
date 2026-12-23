//! Records the Python startup image (`src/python/image.zig`). It boots a machine, which builds
//! the builtins, runs the prelude and collects, and writes the machine's image to OUT, which
//! the build embeds so every machine restores it instead of running the prelude.
//!
//! The tool checks the image before it writes it. A second machine boots with another working
//! directory, argv, stdin and host, and must write the same bytes, so the image holds nothing of
//! the host. A third machine restores the image and must match the first in every field the
//! image does not leave to a cache, then run a probe to the same output and fuel.
//!
//! pyimage OUT
const std = @import("std");
const assert = std.debug.assert;
const python = @import("python");

const Vm = @TypeOf(@as(python.Machine, undefined).vm);

/// The heap each machine gets, large enough that the prelude never collects.
const heap_len: usize = 64 << 20;
const mark_slots: usize = 1 << 16;
/// Fuel for the probe that compares a booted machine with a restored one.
const probe_fuel: u64 = 50_000_000;

/// Reads identities, hashes, modules, builtins and a class cache, which a restored machine
/// must report as a booted one does.
const probe =
    \\import sys
    \\class Point:
    \\    __slots__ = ('x',)
    \\print(id(object()) - id(object()), hash('startup'), hash((1, 'a')), len(sys.modules))
    \\print(sorted(sys.modules), type(__builtins__).__name__, len(dir(__builtins__)))
    \\print(sys.intern('a' + 'b') is 'ab', Point.__mro__, [str(n) for n in range(3)])
;

/// The fields that hold host bindings, scratch or caches. `same` compares the rest.
const skipped = [_][]const u8{
    "heap",        "marks",      "gpa",          "files",       "tools",        "host",
    "stdin",       "cwd",        "argv",         "env",         "stdout",       "stderr",
    "ucd_table",   "attr_cache", "global_cache", "attr_sites",  "method_sites", "extra_roots",
    "path_buf",    "repr_stack", "final_queue",  "trace_event", "static_keys",  "new_sites",
    "class_sites",
};

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    const gpa = init.gpa;
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    if (args.len != 2) {
        std.debug.print("usage: pyimage OUT\n", .{});
        std.process.exit(2);
    }
    const first = try Booted.create(gpa, .{});
    defer first.destroy(gpa);
    var image: std.Io.Writer.Allocating = .init(gpa);
    defer image.deinit();
    try first.machine.writeImage(&image.writer);
    assert(image.written().len > 0);
    try checkHostFree(gpa, image.written());
    try checkRejects(gpa, image.written());
    try checkRestore(gpa, first, image.written());
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = args[1], .data = image.written() });
}

/// A machine with its heap and mark stack.
const Booted = struct {
    machine: python.Machine,
    memory: []align(8) u8,
    marks: []u32,

    const Variant = struct { other_host: bool = false, image: ?[]const u8 = null };

    fn create(gpa: std.mem.Allocator, variant: Variant) !*Booted {
        const self = try gpa.create(Booted);
        errdefer gpa.destroy(self);
        self.memory = try gpa.alignedAlloc(u8, .@"8", heap_len);
        errdefer gpa.free(self.memory);
        @memset(self.memory, 0);
        self.marks = try gpa.alloc(u32, mark_slots);
        errdefer gpa.free(self.marks);
        const options: python.Options = .{
            .memory = self.memory,
            .marks = self.marks,
            .gpa = gpa,
            .fuel = probe_fuel,
            // A host whose clocks and entropy differ from the defaults, and a tool host, whose
            // `tools` builtin the image must leave to the binding.
            .host = if (variant.other_host) .{
                .context = self,
                .clock = clock,
                .entropy = entropy,
            } else null,
            .tools = if (variant.other_host) .{ .context = self, .call = call } else null,
            .argv = if (variant.other_host) &.{ "/work/main.py", "--flag" } else &.{""},
            .stdin = if (variant.other_host) "input\n" else "",
            .cwd = if (variant.other_host) "/work" else "/",
        };
        if (variant.image) |image| {
            try self.machine.restore(options, image);
        } else {
            try self.machine.boot(options);
        }
        assert(self.machine.stdout().len == 0);
        assert(self.machine.stderr().len == 0);
        return self;
    }

    fn destroy(self: *Booted, gpa: std.mem.Allocator) void {
        self.machine.deinit();
        gpa.free(self.marks);
        gpa.free(self.memory);
        gpa.destroy(self);
    }
};

fn call(context: *anyopaque, name: []const u8, input: ?[]const u8, done: *bool) ?[]const u8 {
    _ = context;
    _ = name;
    _ = input;
    done.* = true;
    return "";
}

fn clock(context: *anyopaque, which: python.Clock) i64 {
    _ = context;
    return 1_700_000_000_000_000_000 + @as(i64, @backingInt(which));
}

fn entropy(context: *anyopaque, out: []u8) bool {
    _ = context;
    @memset(out, 0x5a);
    return true;
}

/// Requires a machine booted with another host to write the same image.
fn checkHostFree(gpa: std.mem.Allocator, image: []const u8) !void {
    const other = try Booted.create(gpa, .{ .other_host = true });
    defer other.destroy(gpa);
    var bytes: std.Io.Writer.Allocating = .init(gpa);
    defer bytes.deinit();
    try other.machine.writeImage(&bytes.writer);
    if (!std.mem.eql(u8, bytes.written(), image)) {
        std.debug.print("pyimage: the image depends on the host's options\n", .{});
        return error.HostDependent;
    }
}

/// Requires a restore to reject the image with one byte changed in its version, in its key, in
/// its roots and in its heap, so a stale or damaged image never seeds a machine.
fn checkRejects(gpa: std.mem.Allocator, image: []const u8) !void {
    const copy = try gpa.dupe(u8, image);
    defer gpa.free(copy);
    const memory = try gpa.alignedAlloc(u8, .@"8", heap_len);
    defer gpa.free(memory);
    const marks = try gpa.alloc(u32, mark_slots);
    defer gpa.free(marks);
    const machine = try gpa.create(python.Machine);
    defer gpa.destroy(machine);
    const options: python.Options = .{ .memory = memory, .marks = marks, .gpa = gpa };
    // The version, the key, the last root word in front of the heap and two heap bytes.
    const top = std.mem.readInt(u32, image[24..28], .little);
    const places = [_]usize{ 4, 8, image.len - top - 1, image.len / 2, image.len - 1 };
    for (places) |at| {
        copy[at] ^= 1;
        defer copy[at] ^= 1;
        if (machine.restore(options, copy)) {
            machine.deinit();
            std.debug.print("pyimage: a restore took an image changed at byte {d}\n", .{at});
            return error.StaleAccepted;
        } else |err| if (err != error.Invalid) return err;
    }
    assert(std.mem.eql(u8, copy, image));
}

/// Requires a restored machine to match the booted one, then both to run the probe to the same
/// output and fuel.
fn checkRestore(gpa: std.mem.Allocator, booted: *Booted, image: []const u8) !void {
    const restored = try Booted.create(gpa, .{ .image = image });
    defer restored.destroy(gpa);
    if (same(&booted.machine.vm, &restored.machine.vm)) |field| {
        std.debug.print("pyimage: {s} differs after a restore. Add it to the image.\n", .{field});
        return error.StateMismatch;
    }
    const machines = [2]*python.Machine{ &booted.machine, &restored.machine };
    var fuel: [2]u64 = undefined;
    for (machines, &fuel) |m, *left| {
        try m.bind();
        try m.start(probe, "<probe>");
        const stop = m.run(probe_fuel);
        if (stop != .done or stop.done.status != 0) {
            std.debug.print("pyimage: the probe failed\n{s}{s}", .{ m.stdout(), m.stderr() });
            return error.ProbeFailed;
        }
        left.* = m.vm.fuel;
    }
    if (!std.mem.eql(u8, machines[0].stdout(), machines[1].stdout())) return error.ProbeMismatch;
    if (fuel[0] != fuel[1]) return error.FuelMismatch;
}

/// The first field outside `skipped` whose values differ, or null when the machines agree.
fn same(a: *const Vm, b: *const Vm) ?[]const u8 {
    const heap_a = a.heap;
    const heap_b = b.heap;
    if (heap_a.top != heap_b.top or heap_a.ids != heap_b.ids) return "heap counters";
    if (heap_a.limit != heap_b.limit or heap_a.wanted != heap_b.wanted) return "heap limit";
    if (!std.mem.eql(u8, heap_a.bytes[0..heap_a.top], heap_b.bytes[0..heap_b.top])) return "heap";
    @setEvalBranchQuota(100_000);
    inline for (@typeInfo(Vm).@"struct".field_names) |field| {
        const skip = comptime for (skipped) |name| {
            if (std.mem.eql(u8, name, field)) break true;
        } else false;
        if (!skip and !std.meta.eql(@field(a, field), @field(b, field))) return field;
    }
    assert(a.final_len == 0);
    return null;
}
