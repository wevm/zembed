//! The Python startup image: the heap, its counters and the machine's roots after `builtins.init`
//! and the prelude ran and a collection left out their garbage. `tools/pyimage.zig` records it at
//! build time from the same sources, and `Machine.init` restores it instead of compiling and
//! running the prelude, so a fresh machine copies its live bytes and starts.
//!
//! The image is little-endian and independent of the target, so a host records it for a wasm
//! build too. A header carries a magic number, `version`, a key that hashes the shape of the
//! machine (classes, names, opcodes, natives, roots and the prelude's length) and a hash of the
//! payload. A restore rejects an image whose header disagrees with the running code, so a
//! stale image never seeds a machine. A change to bytecode or the heap format bumps `version`.
const std = @import("std");
const assert = std.debug.assert;
const vm_mod = @import("vm.zig");
const heap_mod = @import("heap.zig");
const code = @import("code.zig");
const natives = @import("natives.zig");
const builtins = @import("builtins.zig");
const gc = @import("gc.zig");
const coll = @import("coll.zig");
const text = @import("text.zig");
/// The image the build recorded for this code, or an empty one in the build that records it.
const embedded = @import("python_image");

const Vm = vm_mod.Vm;
const Roots = vm_mod.Roots;
const Value = heap_mod.Value;
const Heap = heap_mod.Heap;

/// The image format's version, bumped with each change to its layout or the heap's encoding.
const version: u32 = 4;
const magic: u32 = 0x4950_595A;

pub const Error = error{ Invalid, OutOfMemory };
pub const StartError = error{ OutOfMemory, PreludeFailed };

/// Fuel the prelude may spend when a machine boots without an image.
pub const prelude_fuel: u64 = 50_000_000;

/// The fixed fields before the roots and the heap bytes.
const Header = extern struct {
    magic: u32,
    version: u32,
    key: u64,
    sum: u64,
    top: u32,
    ids: u32,
    attr_epoch: u64,
    move_epoch: u64,
};

comptime {
    // The roots encode as native words, which every supported target stores little-endian.
    assert(@import("builtin").cpu.arch.endian() == .little);
    assert(@sizeOf(Header) == 48);
    assert(@alignOf(Header) == 8);
}

/// The count of 64-bit words the roots encode to, one per `u32` or `Value` slot.
const root_words: u32 = blk: {
    var n: u32 = 0;
    for (@typeInfo(Roots).@"struct".field_types) |T| n += switch (@typeInfo(T)) {
        .array => |a| a.len,
        else => 1,
    };
    break :blk n;
};

/// The bytes before the heap: the header and the roots.
const prefix_len: u32 = @sizeOf(Header) + root_words * 8;

/// The shape of the machine the image assumes. The prelude's length stands in for its text,
/// whose hash would cost the compiler minutes at comptime.
pub const key: u64 = blk: {
    @setEvalBranchQuota(4_000_000);
    var hasher = std.hash.Fnv1a_64.init();
    for (.{ vm_mod.Cls, vm_mod.Name, code.Op, heap_mod.Kind }) |E| {
        for (@typeInfo(E).@"enum".field_names) |n| hasher.update(n ++ "\x00");
    }
    for (natives.all) |e| hasher.update(e.name ++ "\x00");
    const info = @typeInfo(Roots).@"struct";
    for (info.field_names, info.field_types) |n, T| hasher.update(n ++ @typeName(T));
    hasher.update(std.mem.asBytes(&@as(u64, builtins.prelude_source.len)));
    hasher.update(std.mem.asBytes(&@as(u32, @sizeOf(heap_mod.Header))));
    hasher.update(std.mem.asBytes(&version));
    break :blk hasher.final();
};

/// Brings a machine whose fields hold their defaults to its state after the prelude: from the
/// embedded image, or by running the prelude when the build has none. A machine that boots and
/// one that restores hold the same bytes, roots and counters, which `tools/pyimage.zig` checks.
/// The caller sets the run's fuel afterwards, so startup spends none of it.
pub fn start(vm: *Vm) StartError!void {
    assert(vm.heap.top == Heap.first);
    if (embedded.bytes.len == 0) {
        try boot(vm);
    } else {
        restore(vm, embedded.bytes) catch |err| return switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            error.Invalid => error.PreludeFailed,
        };
    }
    assert(vm.heap.top > Heap.first);
    var tries: u32 = 0;
    while (tries < 2) : (tries += 1) {
        bind(vm) catch |err| switch (err) {
            error.NeedGc => {
                gc.collect(vm);
                vm.collections = 0;
                continue;
            },
            else => return error.PreludeFailed,
        };
        return;
    }
    return error.OutOfMemory;
}

/// Binds a booted or restored machine to its host: the prelude's `_cwd` takes the working
/// directory, and a machine with a tool host gains the `tools` builtin. The prelude reads
/// neither at init, so the image holds no host's state.
pub fn bind(vm: *Vm) vm_mod.Err!void {
    const cwd = try text.newStr(vm, vm.cwd);
    // An allocation that asks for a collection repeats the whole binding (`start`), so no
    // offset read here outlives a move.
    const holder = (try coll.dictGet(vm, vm.roots.prelude, try text.intern(vm, "_cwd"))).?;
    const items = coll.listItems(vm, holder.asRef());
    assert(items.len == 1);
    items[0] = cwd;
    if (vm.tools == null) return;
    const tools = (try coll.dictGet(vm, vm.roots.prelude, try text.intern(vm, "_tools"))).?;
    try coll.dictSet(vm, vm.roots.builtins, try text.intern(vm, "tools"), tools);
    assert(vm.roots.frame == 0);
}

/// Builds the builtins, runs the prelude and collects what it left behind.
pub fn boot(vm: *Vm) StartError!void {
    assert(vm.heap.top == Heap.first);
    vm.fuel = prelude_fuel;
    builtins.init(vm) catch return error.OutOfMemory;
    builtins.loadPrelude(vm) catch return error.PreludeFailed;
    switch (vm.run(prelude_fuel)) {
        .paused => return error.PreludeFailed,
        .done => |r| if (r.status != 0) return error.PreludeFailed,
    }
    vm.done = null;
    vm.depth = 0;
    // The prelude's run ended through the exit hooks, which a user's run starts again.
    vm.exit_hooks_ran = false;
    vm.report_status = 1;
    gc.collect(vm);
    vm.collections = 0;
    fresh(&vm.heap);
    assert(vm.roots.frame == 0);
    assert(vm.final_len == 0);
}

/// Writes the machine's image to `out`. The machine must sit between runs with no frame.
pub fn write(vm: *const Vm, out: *std.Io.Writer) std.Io.Writer.Error!void {
    assert(vm.roots.frame == 0);
    assert(vm.final_len == 0);
    var words: [root_words]u64 = undefined;
    var count: u32 = 0;
    const info = @typeInfo(Roots).@"struct";
    inline for (info.field_names, info.field_types) |name, T| {
        const field = &@field(vm.roots, name);
        const items = if (@typeInfo(T) == .array) field else @as(*const [1]T, field);
        for (items) |item| {
            words[count] = wordOf(@TypeOf(item), item);
            count += 1;
        }
    }
    assert(count == root_words);
    const roots = std.mem.sliceAsBytes(&words);
    const bytes = vm.heap.bytes[0..vm.heap.top];
    var sum = std.hash.Wyhash.init(key);
    sum.update(roots);
    sum.update(bytes);
    const header: Header = .{
        .magic = magic,
        .version = version,
        .key = key,
        .sum = sum.final(),
        .top = vm.heap.top,
        .ids = vm.heap.ids,
        .attr_epoch = vm.attr_epoch,
        .move_epoch = vm.move_epoch,
    };
    try out.writeStruct(header, .little);
    try out.writeAll(roots);
    try out.writeAll(bytes);
}

fn wordOf(comptime T: type, item: T) u64 {
    return switch (T) {
        u32 => item,
        Value => @backingInt(item),
        else => @compileError("a root holds a u32 or a Value: " ++ @typeName(T)),
    };
}

/// Restores `image` into a machine whose fields hold their defaults, or reports that the image
/// does not belong to this code or does not fit the heap.
pub fn restore(vm: *Vm, image: []const u8) Error!void {
    assert(vm.heap.top == Heap.first);
    assert(vm.roots.frame == 0);
    if (image.len < prefix_len) return error.Invalid;
    var reader: std.Io.Reader = .fixed(image);
    const header = reader.takeStruct(Header, .little) catch return error.Invalid;
    if (header.magic != magic or header.version != version) return error.Invalid;
    if (header.key != key) return error.Invalid;
    if (header.top < Heap.first) return error.Invalid;
    if (image.len - prefix_len != header.top) return error.Invalid;
    if (header.top > vm.heap.bytes.len) return error.OutOfMemory;
    const heap = vm.heap.bytes[0..header.top];
    @memcpy(heap, image[prefix_len..]);
    // The embedded image is the build's own recording, read from the binary's read-only
    // data, so only an image from elsewhere pays for the hash of its 1.5 MB.
    if (image.ptr != embedded.bytes.ptr) {
        var sum = std.hash.Wyhash.init(key);
        sum.update(image[@sizeOf(Header)..prefix_len]);
        sum.update(heap);
        if (sum.final() != header.sum) return error.Invalid;
    }
    const info = @typeInfo(Roots).@"struct";
    inline for (info.field_names, info.field_types) |name, T| {
        try readRoot(T, &@field(vm.roots, name), &reader);
    }
    assert(reader.seek == prefix_len);
    vm.heap.top = header.top;
    vm.heap.ids = header.ids;
    fresh(&vm.heap);
    vm.attr_epoch = header.attr_epoch;
    vm.move_epoch = header.move_epoch;
}

/// Gives the heap the first limit of a fresh arena, so a script grows as far before its first
/// collection as it did when every machine ran the prelude.
fn fresh(heap: *Heap) void {
    heap.limit = @max(heap.top, Heap.init(heap.bytes).limit);
    heap.wanted = 0;
    assert(heap.limit <= heap.bytes.len);
    assert(heap.limit >= heap.top);
}

fn readRoot(comptime T: type, field: *T, reader: *std.Io.Reader) Error!void {
    const items = switch (@typeInfo(T)) {
        .array => field,
        else => @as(*[1]T, field),
    };
    for (items) |*item| {
        const word = reader.takeInt(u64, .little) catch return error.Invalid;
        item.* = switch (@TypeOf(item.*)) {
            u32 => std.math.cast(u32, word) orelse return error.Invalid,
            Value => @fromBackingInt(word),
            else => comptime unreachable,
        };
    }
}
