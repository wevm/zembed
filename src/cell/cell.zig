//! A Code Mode cell runs `prelude.js` and the cell source. It returns the prelude's
//! `__zc.report()` JSON, with `error` set to the exception's text and stack on failure.
//!
//! Each cell restores the realm from the image `zig build` records (`js.restore`), so no cell
//! runs `builtins.js`.
//!
//! Limits: the heap is `Limits.memory_bytes`, reserved up front from the page allocator, which
//! commits pages as the heap touches them, on Linux in 256 KiB batches past its first MiB.
//! Each call or jump costs one fuel unit. A cell fails
//! with `the cell ran past its step budget` after `(Limits.max_checks + 1) * 10,000`.

const std = @import("std");
const assert = std.debug.assert;
const js = @import("js");
const cellrun = @import("cellrun");

const Value = js.heap.Value;
const Vm = js.vm.Vm;

// The image ships the prelude source for stacks and Function.toString. Keep protocol notes here.
// The host restores a pristine realm, then supplies the session values, remaining storage and
// deferred tool names. The initializer replaces slot 11 with the next call id before guest code.
// Each call suspends on a promise. The host checks grants at dispatch and settles it by id.
// A timer id maps to a call id. Clearing it settles the call without invoking the callback.
// A timer alone does not keep the cell alive. An exception in a callback fails the cell.
// SDK reports preserve event order without repeating payloads. After thaw, the host needs every
// pending call and all writes, even those in earlier reports. It commits writes at cell exit.
// Slots 0 to 13 hold id, tool, input, promise, reported, mixed batch, store key and value,
// tools proxy, last method name and closure, next call id, waiters and turn grants. An empty input slot
// distinguishes omission from serialized null. The fast call in run.zig costs five fuel units.
// Reserve ALL_TOOLS in enumeration order even with no tools. Each load returns a fresh copy.
// `jsimage` stores the prelude without indentation and whole-line comments.
const source_size = blk: {
    @setEvalBranchQuota(4_000_000);
    const file = @embedFile("prelude.js");
    var out: [file.len]u8 = undefined;
    break :blk js.compactSource(&out, file);
};
const Prelude = struct {
    // The single-threaded wasm host expands this once alongside the realm.
    var decoded: [source_size]u8 = undefined;
};
const prelude: []const u8 = if (@hasDecl(realm_image, "source"))
    &Prelude.decoded
else
    realm_image.bytes[js.image_header..][0..source_size];

/// The cell's memory. Natively the page allocator commits the heap's pages as it touches them,
/// and in `zembed-cell.wasm` the wasm allocator grows linear memory, whose new pages the
/// runtime commits the same way. A host that supplies blocks serves the heap's blocks, so its
/// allocator reuses what a cell and a grown heap free. The heap zeroes each cell it allocates,
/// so reused memory is safe.
const pages = if (host_blocks) host_allocator else if (is_wasm) std.heap.wasm_allocator else std.heap.page_allocator;
/// The compiler's scratch for one evaluation. It stays in the core, since a call into the host
/// per allocation costs more than the memory it would share.
const scratch = if (is_wasm) std.heap.wasm_allocator else std.heap.smp_allocator;
const is_wasm = @import("builtin").cpu.arch.isWasm();
// Tests and simulations compare the whole realm after each recycle. A product root trusts the
// write marks instead.
const verify_recycle = std.debug.runtime_safety and
    !(@hasDecl(@import("root"), "trust_recycle") and @import("root").trust_recycle);
const reuse_modules = !is_wasm or (@hasDecl(@import("root"), "reuse_modules") and @import("root").reuse_modules);
const tuple_reports = @hasDecl(@import("root"), "tuple_reports") and @import("root").tuple_reports;
const realm_image = @import("realm_image");
const has_scripts = @hasDecl(realm_image, "scripts") and realm_image.scripts.len != 0;
// An Intl image formats through `src/intl`, which embeds locale tables in read-only data:
// every locale natively, English alone in Wasm. Other images link none of it.
const has_formatter = @hasDecl(realm_image, "formatter") and realm_image.formatter;
const intl = @import("intl");
/// The locales a runtime's cell serves: the build's English files and the files its host
/// supplied (`intl.data.Set`).
pub const Locales = intl.data.Set;
/// One locale file a host supplied, which `checkLocale` accepted.
pub const LocaleFile = intl.data.Supplied;
/// Accepts a locale file under its tag: header, kind, SHA-256 and tag (`intl.data.check`).
pub const checkLocale = intl.data.check;
/// The most locale files one cell serves.
pub const max_locales = intl.data.max_supplied;
/// Every locale a native build embeds, as files a host supplies, read in place and trusted
/// without `checkLocale` (`intl.data.Builtin`). A build without the formatter holds only each
/// file's header, which binds snapshots alike. Wasm modules embed English alone, so a Wasm
/// build that names the list fails to compile.
pub const builtin_locales: []const LocaleFile = if (is_wasm)
    @compileError("Wasm builds embed English alone: supply locale files instead")
else
    intl.data.Builtin(has_formatter).list;
// An image records its setup on English alone, so a native and a Wasm build record alike.
const setup_locales: Locales = .{};
const image_call: ?*const fn (*Vm, js.vm.ImageCall, []const Value) js.vm.Error!Value =
    if (has_scripts or has_formatter) &imageCall else null;

/// The natives the image's scripts call: its deferred scripts and the Intl formatter.
fn imageCall(vm: *Vm, which: js.vm.ImageCall, args: []const Value) js.vm.Error!Value {
    assert(has_scripts or has_formatter);
    assert(args.len <= std.math.maxInt(u32));
    switch (which) {
        .script => if (comptime has_scripts) {
            return loadScript(vm, if (args.len > 0) args[0] else .undefined);
        } else return vm.throwType("no deferred scripts", .{}),
        .intl => if (comptime has_formatter) {
            return js.builtins.intlBridge(format)(vm, args);
        } else return vm.throwType("Intl data is not available", .{}),
        // `src/lib/intl/native.js` runs again in a child realm and keeps this formatter, as it
        // keeps the image builder's in the first realm, and deletes the global.
        .realm => if (comptime has_formatter) {
            const formatter = try js.builtins.newNative(vm, js.builtins.nativeId("%Intl%"));
            const global: Value = .object(vm.realm.global);
            const key = try vm.key("__zembedIntl");
            try js.vm.setOwn(vm, global, key, formatter, js.vm.prop_hidden);
            return .undefined;
        } else return .undefined,
    }
}

/// Formats over the cell's `Locales`, or over the build's embedded files for a bare cell.
fn format(locales: ?*const anyopaque, args: []const []const u8, out: []u8) ?u32 {
    assert(has_formatter);
    assert(out.len > 1);
    const set: *const Locales = @ptrCast(@alignCast(locales orelse
        return intl.callWith(intl.data.Embedded(!is_wasm).source, args, out)));
    return intl.callWith(set.source(), args, out);
}

// A custom linked binder can call the host. Only the image builder can attest that
// the initializer is pure. Supplying a memory allocator makes no such promise.
const cache_init = @hasDecl(@import("root"), "cache_init") and @import("root").cache_init;

// The Wasm allocator rounds a 64 MiB heap plus the VM to 128 MiB. A linked host can
// allocate the exact block instead. The original length and 16-byte alignment survive reuse.
const host_blocks = @hasDecl(@import("root"), "host_blocks") and @import("root").host_blocks;
extern fn zembed_block_alloc(len: usize) ?[*]align(16) u8;
extern fn zembed_block_free(ptr: [*]align(16) u8, len: usize) void;
/// Moves or extends a block to `new_len` bytes, keeping its first `len`, or returns null and
/// leaves the block as it was.
extern fn zembed_block_realloc(ptr: [*]align(16) u8, len: usize, new_len: usize) ?[*]align(16) u8;

fn freeBlock(block: []u8) void {
    assert(block.len != 0);
    assert(@intFromPtr(block.ptr) % 16 == 0);
    if (host_blocks) return zembed_block_free(@alignCast(block.ptr), block.len);
    pages.rawFree(block, .@"16", @returnAddress());
}

/// Allocations of at most 16-byte alignment from the host's blocks, which move to resize.
const host_allocator: std.mem.Allocator = .{ .ptr = undefined, .vtable = &.{
    .alloc = hostAlloc,
    .resize = std.mem.Allocator.noResize,
    .remap = hostRemap,
    .free = hostFree,
} };

fn hostRemap(_: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, _: usize) ?[*]u8 {
    assert(memory.len != 0);
    assert(new_len != 0);
    if (alignment.compare(.gt, .@"16")) return null;
    return zembed_block_realloc(@alignCast(memory.ptr), memory.len, new_len);
}

fn hostAlloc(_: *anyopaque, len: usize, alignment: std.mem.Alignment, _: usize) ?[*]u8 {
    assert(len != 0);
    if (alignment.compare(.gt, .@"16")) return null;
    return zembed_block_alloc(len);
}

fn hostFree(_: *anyopaque, memory: []u8, alignment: std.mem.Alignment, _: usize) void {
    assert(memory.len != 0);
    assert(alignment.compare(.lte, .@"16"));
    zembed_block_free(@alignCast(memory.ptr), memory.len);
}

// Only the image tool writes this stream. Guest code can select a script, never its bytes.
fn loadScript(vm: *Vm, index: Value) js.vm.Error!Value {
    var rest: []const u8 = realm_image.scripts;
    var i: u32 = 0;
    while (rest.len > 0) : (i += 1) {
        const len = std.mem.readInt(u32, rest[0..4], .little);
        const size = std.mem.readInt(u32, rest[4..8], .little);
        const bytes = rest[8..][0..size];
        rest = rest[8 + size ..];
        if (!index.isNumber() or index.asNumber() != @as(f64, @floatFromInt(i))) continue;
        assert(len <= 16 << 20);
        const src = scratch.alloc(u8, len) catch return error.NeedGc;
        defer scratch.free(src);
        js.lzma.decompress(bytes, src) catch unreachable;
        return js.compileDeferred(vm, src);
    }
    return vm.throwType("invalid image script", .{});
}

pub const Limits = struct {
    memory_bytes: u64 = 64 << 20,
    max_checks: u64 = 1_000_000,
    /// Fuel per slice, or 0 for none. With slices, a run that spends a slice's fuel stops as
    /// `paused` between two instructions, and `proceed` continues it. The budget stays the
    /// one `max_checks` sets, so a sliced run spends exactly what an unsliced one does.
    slice: u64 = 0,
    /// The seed of `Math.random`, or 0 to draw one from the system's entropy, so separate
    /// cells draw separate sequences. A thaw keeps the snapshot's.
    seed: u64 = 0,
    /// A setup image that `checkImage` accepted, or empty for the linked one. The cell
    /// borrows it until close.
    image: []const u8 = &.{},
    /// The locales a runtime's Intl formatter serves, or null for every embedded file. The
    /// cell borrows them until close.
    locales: ?*const Locales = null,
};

extern "c" fn getentropy(buf: [*]u8, len: usize) c_int;

// On Linux the kernel supplies both clocks and entropy without a dynamic loader.
const linux_host = @import("builtin").os.tag == .linux;
// Windows has no POSIX clocks or entropy. Kernel32 and advapi32 supply them, and every
// Windows program links both.
const windows_host = @import("builtin").os.tag == .windows;
const system = if (linux_host) std.os.linux else std.c;
const bare_wasm = is_wasm and @import("builtin").os.tag == .freestanding;
extern fn zembed_seed() u64;
extern fn zembed_wall_ms() f64;
extern fn zembed_monotonic_ms() f64;
extern "advapi32" fn SystemFunction036(buf: [*]u8, len: u32) callconv(.winapi) u8;
extern "kernel32" fn QueryPerformanceCounter(count: *i64) callconv(.winapi) i32;
extern "kernel32" fn QueryPerformanceFrequency(frequency: *i64) callconv(.winapi) i32;
extern "kernel32" fn GetSystemTimePreciseAsFileTime(time: *u64) callconv(.winapi) void;

/// Fills `part`, at most 256 bytes, from the system's entropy, or returns false.
fn systemEntropy(part: []u8) bool {
    assert(part.len <= 256);
    if (linux_host) return system.getrandom(part.ptr, part.len, 0) == part.len;
    if (windows_host) return SystemFunction036(part.ptr, @intCast(part.len)) != 0;
    return getentropy(part.ptr, part.len) == 0;
}

/// Fill `bytes` from the system's entropy, or return false. Bare Wasm has no such source.
pub fn entropy(bytes: []u8) bool {
    if (bare_wasm) return false;
    var done: usize = 0;
    while (done < bytes.len) {
        const part = bytes[done..][0..@min(bytes.len - done, 256)];
        if (!systemEntropy(part)) return false;
        done += part.len;
    }
    assert(done == bytes.len);
    return true;
}

/// A nonzero seed from the system, or from the clocks when the entropy call fails.
fn drawSeed() u64 {
    if (bare_wasm) return zembed_seed();
    var seed: u64 = 0;
    const bytes = std.mem.asBytes(&seed);
    const ok = systemEntropy(bytes);
    if (!ok) {
        const wall: u64 = @intFromFloat(@max(0, wallClock()));
        const mono: u64 = @intFromFloat(@max(0, monotonicClock() * 1000));
        seed = (wall *% 0x9E3779B97F4A7C15) ^ mono;
    }
    return if (seed == 0) 0x9E3779B97F4A7C15 else seed;
}

pub const State = enum(c_int) { waiting = 0, done = 1, failed = 2, paused = 3 };

pub const Error = error{ OutOfMemory, UnknownCall, NotPaused };

pub const empty_context = "{\"stored\":[],\"room\":1048576}";

/// The libraries the linked image holds, which `zig build -Dlib -Dintl` selects. A native host
/// links one image, so it checks a requested library against these before it opens a cell.
pub const image_library: struct { lib: u32, intl: bool } = .{
    .lib = if (@hasDecl(realm_image, "lib")) realm_image.lib else 0,
    .intl = @hasDecl(realm_image, "intl") and realm_image.intl,
};

/// The fingerprint of this build's engine: the engine's representation (`js.layout`) and the
/// realm every library's image grows from, which `jsimage` records. A checkpoint that holds a
/// realm records it, and a setup image's stamp does too (specs/core/010-versioning).
pub const fingerprint: u64 = std.hash.Wyhash.hash(
    js.layout,
    std.mem.asBytes(&std.mem.nativeToLittle(u64, realm_image.engine)),
);

/// What a setup image records at the end of its padding, 32 bytes before the heap: the
/// build's fingerprint, the library (`lib | intl << 2`) 20 bytes before the heap, the hash of
/// the linked realm it grew from, and a checksum of its own heap.
const Stamp = extern struct { engine: u64, magic: u32, library: u32, base: u64, sum: u64 };
pub const stamp_magic: u32 = 0x7a6a7369;
/// How many bytes before the heap the stamp's magic starts. The library word follows it.
pub const stamp_offset = @sizeOf(Stamp) - @offsetOf(Stamp, "magic");
const stamp_seed: u64 = 0x7a656d6265642d69;
comptime {
    assert(@offsetOf(Stamp, "library") == @offsetOf(Stamp, "magic") + 4);
    assert(stamp_offset == 24);
}
const library_word: u32 = image_library.lib | @as(u32, @intFromBool(image_library.intl)) << 2;

pub const ImageError = error{ OutOfMemory, InvalidImage };
pub const BuildError = Error || js.setup.Error;

/// Accepts a setup image `buildImage` wrote for this build's linked realm and library, or
/// returns `error.InvalidImage`. The check covers the format version, the build's
/// fingerprint, the library, the linked realm and the heap's checksum. A cell trusts the image
/// it accepted as setup code.
pub fn checkImage(bytes: []const u8) ImageError!void {
    const heap = js.storedHeap(bytes) orelse return error.InvalidImage;
    if (std.mem.readInt(u32, bytes[4..8], .little) != js.image_version) return error.InvalidImage;
    const stamp = std.mem.bytesToValue(Stamp, bytes[js.stored_heap_offset - @sizeOf(Stamp) ..][0..@sizeOf(Stamp)]);
    if (stamp.magic != stamp_magic) return error.InvalidImage;
    if (stamp.engine != fingerprint) return error.InvalidImage;
    if (stamp.library != library_word) return error.InvalidImage;
    if (std.hash.Wyhash.hash(stamp_seed, heap) != stamp.sum) return error.InvalidImage;
    // A cell holds the linked realm as a Wasm instance decodes it once for all its cells.
    const top = std.mem.readInt(u32, realm_image.bytes[8..12], .little);
    var cell = Cell.create(.{ .memory_bytes = @max(top + (1 << 20), 2 << 20) }, null, false) catch
        return error.OutOfMemory;
    defer cell.close();
    if (std.hash.Wyhash.hash(stamp_seed, cell.all.template) != stamp.base) return error.InvalidImage;
}

/// Runs trusted `scripts` in order on the linked realm, as `zig build -Dimage-script` does,
/// and returns the result as a stored image in memory from `gpa` that the caller owns. A heap
/// of `memory_bytes` holds the setup. `message` receives a script's syntax error or exception.
pub fn buildImage(gpa: std.mem.Allocator, memory_bytes: u64, scripts: []const []const u8, message: *std.Io.Writer) BuildError![]u8 {
    var cell = try Cell.create(.{ .memory_bytes = memory_bytes }, null, true);
    defer cell.close();
    const engine = cell.vm;
    const base = cell.all.template;
    const frozen = engine.heap.frozen;
    // Setup moves code and strings, so the image shares no frozen region with the linked one.
    const memory = cell.heapMemory();
    if (frozen > 16) @memcpy(memory[16..frozen], base[16..frozen]);
    std.mem.writeInt(u32, memory[0..4], 0, .little);
    engine.heap.frozen = 0;
    engine.heap.template = &.{};
    engine.pinned = 0;
    var probe: js.setup.Probe = .{};
    engine.journal = probe.sources();
    engine.compile_gpa = scratch;
    engine.image_call = image_call;
    engine.intl_source = &setup_locales;
    engine.fuel = js.setup.runtime_fuel;
    for (scripts) |script| try js.setup.run(engine, scratch, script, &probe, message, .runtime);
    try js.setup.strip(engine);
    js.gc.collect(engine);
    // Code and strings move below a frozen boundary, as in the linked image, so a tree
    // charges each nested cell only for heap above it. Code that reaches an object, such as a
    // tagged template's site, stays above it.
    const moved = try gpa.alloc(u8, engine.heap.top);
    defer gpa.free(moved);
    _ = js.gc.partitionImage(engine, moved);
    assert(std.mem.readInt(u32, engine.heap.bytes[0..4], .little) != 0);
    const stamp: Stamp = .{
        .engine = fingerprint,
        .magic = stamp_magic,
        .library = library_word,
        .base = std.hash.Wyhash.hash(stamp_seed, base),
        .sum = std.hash.Wyhash.hash(stamp_seed, engine.heap.bytes[0..engine.heap.top]),
    };
    return js.storedImage(engine, gpa, std.mem.asBytes(&stamp));
}

const stack_values = 1 << 16;
const frame_count = 4096;
const handler_count = 4096;
/// The mark stack words a cell holds past the collector's bitmap and offset table, two words per
/// 512 heap bytes (`gc.markWords`). The words a collection does not reach stay untouched pages.
const mark_count = 1 << 16;
const regexp_bytes = 1 << 18;

/// The system's wall clock in whole milliseconds, which `Date` reads.
fn wallClock() f64 {
    if (bare_wasm) return zembed_wall_ms();
    if (windows_host) {
        // A file time counts 100 ns intervals since 1601, 11,644,473,600 s before 1970.
        var time: u64 = 0;
        GetSystemTimePreciseAsFileTime(&time);
        const since_1970 = time -| 116_444_736_000_000_000;
        return @floatFromInt(since_1970 / 10_000);
    }
    var ts: system.timespec = undefined;
    if (system.clock_gettime(.REALTIME, &ts) != 0) return 0;
    const ms = @as(f64, @floatFromInt(ts.sec)) * 1000 + @as(f64, @floatFromInt(@divTrunc(ts.nsec, 1_000_000)));
    assert(ms >= 0);
    return ms;
}

/// The system's monotonic clock in milliseconds, which `performance.now()` reads.
fn monotonicClock() f64 {
    if (bare_wasm) return zembed_monotonic_ms();
    if (windows_host) {
        var count: i64 = 0;
        var frequency: i64 = 0;
        if (QueryPerformanceCounter(&count) == 0) return 0;
        if (QueryPerformanceFrequency(&frequency) == 0 or frequency <= 0) return 0;
        assert(count >= 0);
        return @as(f64, @floatFromInt(count)) * 1000 / @as(f64, @floatFromInt(frequency));
    }
    var ts: system.timespec = undefined;
    if (system.clock_gettime(.MONOTONIC, &ts) != 0) return 0;
    const ms = @as(f64, @floatFromInt(ts.sec)) * 1000 + @as(f64, @floatFromInt(ts.nsec)) / 1e6;
    assert(ms >= 0);
    return ms;
}

/// Returns the pages of `bytes` to the system, which maps them anew on the next touch. A failure
/// only keeps the pages resident, so it is ignored. Windows keeps them resident too, as a
/// failure would.
fn release(bytes: []u8) void {
    if (windows_host) return;
    const page = std.heap.pageSize();
    const start = std.mem.alignForward(usize, @intFromPtr(bytes.ptr), page);
    const end = std.mem.alignBackward(usize, @intFromPtr(bytes.ptr) + bytes.len, page);
    if (end <= start) return;
    const ptr: [*]align(std.heap.page_size_min) u8 = @ptrFromInt(start);
    std.posix.madvise(ptr, end - start, std.posix.MADV.DONTNEED) catch {};
}

/// Commits `bytes` with `MADV_POPULATE_WRITE`, one call for pages the heap would fault in one
/// at a time. Linux before 5.14 refuses the advice, and the pages then fault in as touched.
fn populate(bytes: []u8) void {
    assert(bytes.len > 0);
    const linux = std.os.linux;
    const page = std.heap.pageSize();
    const start = std.mem.alignBackward(usize, @intFromPtr(bytes.ptr), page);
    const end = std.mem.alignForward(usize, @intFromPtr(bytes.ptr) + bytes.len, page);
    assert(end > start);
    // Ask for a huge page only when the allocation covers the whole page. Otherwise
    // the first write can make nearly two extra MiB resident at the heap tail.
    if (comptime @import("builtin").cpu.arch == .x86_64) {
        const lo = std.mem.alignForward(usize, start, 2 << 20);
        const hi = std.mem.alignBackward(usize, end, 2 << 20);
        if (hi > lo) _ = linux.madvise(@ptrFromInt(lo), hi - lo, linux.MADV.HUGEPAGE);
    }
    _ = linux.madvise(@ptrFromInt(start), end - start, 23);
}

/// Has the heap commit its pages ahead of its top once it grows `populate_after` past the
/// realm. A small cell faults in its few pages as it touches them, where a commit would cost
/// its start 0.5 ms and 217 KB of resident memory, measured with `zig build cell-metrics`.
fn startPopulating(engine: *Vm) void {
    if (comptime @import("builtin").os.tag != .linux) return;
    const page = std.heap.pageSize();
    const after = std.mem.alignForward(usize, engine.heap.top + populate_after, page);
    engine.heap.populate = populate;
    engine.heap.populated = @intCast(@min(after, engine.heap.bytes.len));
    assert(engine.heap.populated >= engine.heap.top);
}

/// The growth past the realm before the heap commits ahead: 256 pages that fault one at a time.
const populate_after = 1 << 20;

/// Returns the stored realm heap mapped copy-on-write over the start of `memory`, or null when
/// the system cannot map it, and the caller copies it instead. A cell then faults in only the
/// realm pages it reads, and a page it writes becomes its own. Only Linux maps it. Fails when
/// a failed mapping cannot give the range back as zeroed memory.
fn mapRealm(memory: []align(16) u8) Error!?[]u8 {
    if (comptime @import("builtin").os.tag != .linux) return null;
    const realm_heap = js.storedHeap(realm_image.bytes) orelse return null;
    return mapLinux(memory, realm_heap);
}

/// Maps `realm_heap`, which sits on whole pages of the file that holds this code
/// (`js.stored_heap_offset`), from that file. A mapping whose ends differ from the embedded bytes
/// is dropped, so a wrong offset costs a copy, never a corrupt realm.
fn mapLinux(memory: []align(16) u8, realm_heap: []const u8) Error!?[]u8 {
    const linux = std.os.linux;
    const page = std.heap.pageSize();
    const len = std.mem.alignForward(usize, realm_heap.len, page);
    if (@intFromPtr(realm_heap.ptr) % page != 0) return null;
    if (@intFromPtr(memory.ptr) % page != 0 or len > memory.len) return null;
    const fd = ImageFile.open(realm_heap) orelse return null;
    defer _ = linux.close(fd);
    const rw: linux.PROT = .{ .READ = true, .WRITE = true };
    const private: linux.MAP = .{ .TYPE = .PRIVATE, .FIXED = true };
    const rc = linux.mmap(memory.ptr, len, rw, private, fd, @intCast(ImageFile.offset));
    const mapped = memory[0..realm_heap.len];
    const edge = @min(realm_heap.len, 64);
    if (linux.errno(rc) == .SUCCESS and
        std.mem.eql(u8, mapped[0..edge], realm_heap[0..edge]) and
        std.mem.eql(u8, mapped[mapped.len - edge ..], realm_heap[realm_heap.len - edge ..]))
    {
        assert(rc == @intFromPtr(memory.ptr));
        return mapped;
    }
    // A failed or wrong fixed mapping leaves the range unknown, so it becomes zeroed memory
    // again, as the page allocator returned it.
    const anon: linux.MAP = .{ .TYPE = .PRIVATE, .FIXED = true, .ANONYMOUS = true };
    if (linux.errno(linux.mmap(memory.ptr, len, rw, anon, -1, 0)) != .SUCCESS) {
        return error.OutOfMemory;
    }
    assert(memory[0] == 0);
    return null;
}

/// The file on Linux that holds this code: the program, or a shared object it loaded. A process
/// looks for it once, since a loaded image never moves.
const ImageFile = struct {
    const linux = std.os.linux;
    const Phase = enum(u8) { unknown, busy, program, object, absent };
    const Mapping = struct { offset: u64, path: []const u8 };
    /// What `statx` reports for a file as long as nobody writes it or replaces it.
    const Mark = struct { dev: [2]u32, ino: u64, size: u64, mtime: [2]i64, ctime: [2]i64 };

    /// Moves once from `unknown` to `busy`, which lets one thread write the fields below, and
    /// then to a final state. A cell that starts while another thread looks copies its realm.
    var state = std.atomic.Value(Phase).init(.unknown);
    var offset: u64 = 0;
    var path: [1024:0]u8 = @splat(0);
    var mark: Mark = undefined;

    /// Opens the file, or returns null when the realm has no file to map from. `offset` is then
    /// where `want` starts in it.
    fn open(want: []const u8) ?linux.fd_t {
        switch (state.load(.acquire)) {
            // The link opens the inode the program runs from, also after an install renames a
            // new file over its path.
            .program => return openFile("/proc/self/exe"),
            .object => {
                const fd = openFile(&path) orelse return null;
                if (markOf(fd)) |now| if (std.meta.eql(now, mark)) return fd;
                _ = linux.close(fd);
                return null;
            },
            .busy, .absent => return null,
            .unknown => {},
        }
        if (state.cmpxchgStrong(.unknown, .busy, .acquire, .monotonic) != null) return null;
        var buf: [8 << 10]u8 = undefined;
        const found = mappingOf(@intFromPtr(want.ptr), &buf) orelse {
            state.store(.absent, .release);
            return null;
        };
        offset = found.offset;
        var exe: [path.len]u8 = undefined;
        const n = linux.readlink("/proc/self/exe", &exe, exe.len);
        const program = linux.errno(n) == .SUCCESS and std.mem.eql(u8, exe[0..n], found.path);
        const fd = if (program) openFile("/proc/self/exe") else openObject(found.path, want);
        const next: Phase = if (fd == null) .absent else if (program) .program else .object;
        state.store(next, .release);
        return fd;
    }

    /// Opens a shared object by the path it was loaded from. An install can put another file at
    /// that path, and a page past the end of a shorter file faults, so the file must hold all of
    /// `want`. Each later open proves with `mark` that it is still that file.
    fn openObject(name: []const u8, want: []const u8) ?linux.fd_t {
        assert(state.load(.monotonic) == .busy);
        if (name.len == 0 or name.len > path.len) return null;
        @memcpy(path[0..name.len], name);
        path[name.len] = 0;
        const fd = openFile(&path) orelse return null;
        if (markOf(fd)) |now| {
            mark = now;
            if (now.size >= offset + want.len and holds(fd, want)) return fd;
        }
        _ = linux.close(fd);
        return null;
    }

    fn openFile(name: [*:0]const u8) ?linux.fd_t {
        const rc = linux.open(name, .{ .CLOEXEC = true }, 0);
        return if (linux.errno(rc) == .SUCCESS) @intCast(rc) else null;
    }

    /// Whether the file holds `want` at `offset`. The caller proved that it is long enough.
    fn holds(fd: linux.fd_t, want: []const u8) bool {
        const shared: linux.MAP = .{ .TYPE = .PRIVATE };
        const rc = linux.mmap(null, want.len, .{ .READ = true }, shared, fd, @intCast(offset));
        if (linux.errno(rc) != .SUCCESS) return false;
        const got: [*]const u8 = @ptrFromInt(rc);
        defer _ = linux.munmap(got, want.len);
        return std.mem.eql(u8, got[0..want.len], want);
    }

    fn markOf(fd: linux.fd_t) ?Mark {
        var s: linux.Statx = undefined;
        const fields: linux.STATX = .{ .INO = true, .SIZE = true, .MTIME = true, .CTIME = true };
        const empty_path = 0x1000;
        if (linux.errno(linux.statx(fd, "", empty_path, fields, &s)) != .SUCCESS) return null;
        return .{
            .dev = .{ s.dev_major, s.dev_minor },
            .ino = s.ino,
            .size = s.size,
            .mtime = .{ s.mtime.sec, s.mtime.nsec },
            .ctime = .{ s.ctime.sec, s.ctime.nsec },
        };
    }

    /// Returns the file mapped at the address `at` and the offset of `at` in it, from
    /// `/proc/self/maps`, or null when no line of the table holds it. The path is in `buf`.
    fn mappingOf(at: usize, buf: []u8) ?Mapping {
        const fd = openFile("/proc/self/maps") orelse return null;
        defer _ = linux.close(fd);
        var len: usize = 0;
        // Each read adds at least one byte of a finite table or ends the loop.
        while (true) {
            const n = linux.read(fd, buf[len..].ptr, buf.len - len);
            if (linux.errno(n) != .SUCCESS or n == 0) return null;
            len += n;
            var start: usize = 0;
            while (std.mem.findScalarPos(u8, buf[0..len], start, '\n')) |end| : (start = end + 1) {
                if (parseMapping(buf[start..end], at)) |found| return found;
            }
            std.mem.copyForwards(u8, buf, buf[start..len]);
            len -= start;
            if (len == buf.len) return null;
        }
    }

    /// Reads one line, `start-end perms offset dev inode path`, or returns null when it does not
    /// hold `at`.
    fn parseMapping(line: []const u8, at: usize) ?Mapping {
        var fields = std.mem.tokenizeScalar(u8, line, ' ');
        const range = fields.next() orelse return null;
        const dash = std.mem.findScalar(u8, range, '-') orelse return null;
        const start = std.fmt.parseInt(usize, range[0..dash], 16) catch return null;
        const end = std.fmt.parseInt(usize, range[dash + 1 ..], 16) catch return null;
        if (at < start or at >= end) return null;
        _ = fields.next() orelse return null;
        const base = std.fmt.parseInt(u64, fields.next() orelse return null, 16) catch return null;
        _ = fields.next() orelse return null;
        _ = fields.next() orelse return null;
        const name = std.mem.trimStart(u8, fields.rest(), " ");
        return .{ .offset = base + (at - start), .path = name };
    }
};

const Layout = struct {
    heap: usize,
    vm: usize,
    buffers: usize,
    marks: usize,
    end: usize,

    fn plan(limits: Limits) Error!Layout {
        const size = @max(limits.memory_bytes, 1 << 20);
        if (size > std.math.maxInt(u32)) return error.OutOfMemory;
        const page = if (is_wasm) 16 else std.heap.pageSize();
        const vm = std.mem.alignForward(u64, size, page);
        const buffers = std.mem.alignForward(u64, vm + @sizeOf(Vm), page);
        const marks = js.gc.markWords(size, mark_count);
        const end = buffers + stack_values * 8 + frame_count * @sizeOf(js.vm.Frame) +
            handler_count * @sizeOf(js.vm.Handler) + marks * 4 + regexp_bytes;
        if (end > std.math.maxInt(usize)) return error.OutOfMemory;
        return .{
            .heap = @intCast(size),
            .vm = @intCast(vm),
            .buffers = @intCast(buffers),
            .marks = @intCast(marks),
            .end = @intCast(end),
        };
    }
};

/// The memory one cell holds: the VM with its buffers, and the heap. Natively and in a block the
/// caller supplies, one block holds both at the offsets `Layout` plans. In wasm, where linear
/// memory never shrinks, the VM, the mark words and the heap take separate blocks. The heap
/// starts with room for the realm and two collection windows, then grows on demand up to
/// `Limits.memory_bytes`.
const Blocks = struct {
    vm: *Vm,
    buffers: []u8,
    memory: []align(16) u8,
    owned: ?[]u8,
    growth: js.heap.Growth,
    /// A growable heap's mark words, a block of their own that grows with the heap, or null
    /// when the buffers hold them.
    marks: ?[]u32 = null,

    fn reserve(limits: Limits, layout: Layout, supplied: ?[]align(16) u8, whole: bool) Error!Blocks {
        const fixed: js.heap.Growth = .{ .size = @intCast(layout.heap), .ceiling = @intCast(layout.heap) };
        if (supplied) |block| {
            if (block.len < layout.end) return error.OutOfMemory;
            return carve(block.ptr, layout, null, fixed);
        }
        if (!is_wasm) {
            const raw = allocBlock(layout.end) orelse return error.OutOfMemory;
            return carve(raw, layout, raw[0..layout.end], fixed);
        }
        const control_len = layout.end - layout.vm - layout.marks * 4;
        const control = allocBlock(control_len) orelse return error.OutOfMemory;
        errdefer freeBlock(control[0..control_len]);
        const shape = imageShape(limits);
        // The first cell decodes the realm with its VM block as scratch, before the heap
        // block, so the heap is the last block, which a host can extend in place.
        if (limits.image.len == 0 and @intFromPtr(control) >= shape.frozen and
            control_len >= shape.top - shape.frozen)
            _ = try Cell.realmHeap(shift(control, shape.frozen)[0..shape.top]);
        // Room for the realm, the reserve, and two collection windows past the realm: the
        // budget a loop that fills an array may reach before its first collection.
        const wanted = shape.top + 2 * js.vm.Vm.collection_window + js.heap.reserve;
        const start: u32 = @intCast(@min(layout.heap, std.mem.alignForward(u64, wanted, js.heap.grow_page)));
        assert(start >= shape.top);
        assert(shape.frozen % 16 == 0);
        const skip = if (whole) 0 else shape.frozen;
        const marks = allocMarks(start) orelse return error.OutOfMemory;
        errdefer freeBlock(std.mem.sliceAsBytes(marks));
        const private = allocBlock(start - skip) orelse return error.OutOfMemory;
        errdefer freeBlock(private[0 .. start - skip]);
        // Offsets below `skip` never reach the heap's bytes, since the frozen image resolves
        // against the template, so the heap's slice may start before its block.
        if (@intFromPtr(private) < skip) return error.OutOfMemory;
        const memory = shift(private, skip)[0..start];
        return .{
            .vm = @ptrCast(@alignCast(control)),
            .buffers = control[layout.buffers - layout.vm .. control_len],
            .memory = memory,
            .owned = control[0..control_len],
            .growth = .{ .grow = growHeap, .size = start, .ceiling = @intCast(layout.heap), .skip = skip },
            .marks = marks,
        };
    }

    fn carve(raw: [*]align(16) u8, layout: Layout, owned: ?[]u8, growth: js.heap.Growth) Blocks {
        assert(layout.vm >= layout.heap);
        assert(layout.end > layout.buffers);
        return .{
            .vm = @ptrCast(@alignCast(raw + layout.vm)),
            .buffers = raw[layout.buffers..layout.end],
            .memory = raw[0..layout.heap],
            .owned = owned,
            .growth = growth,
        };
    }

    fn release(blocks: Blocks) void {
        if (blocks.growth.grow != null) freeHeap(blocks.memory.ptr, blocks.growth);
        if (blocks.marks) |marks| freeBlock(std.mem.sliceAsBytes(marks));
        if (blocks.owned) |block| freeBlock(block);
    }
};

/// The mark words of a growable heap: the collector's bitmap, offset table and mark stack
/// (`gc.markWords`), which also hold a bitmap of its cell starts for a snapshot check
/// (`gc.verify`). They grow with the heap. A smaller mark stack only makes the collector
/// rescan the marked cells when it overflows.
fn growableMarkWords(size: u64) u32 {
    return @intCast(js.gc.markWords(size, mark_count / 4));
}

fn allocMarks(size: u64) ?[]u32 {
    const words = growableMarkWords(size);
    const block = allocBlock(@as(usize, words) * 4) orelse return null;
    return @as([*]u32, @ptrCast(block))[0..words];
}

/// The pointer `skip` bytes before `block`, where a heap that leaves its frozen region
/// unallocated starts.
fn shift(block: [*]align(16) u8, skip: u32) [*]align(16) u8 {
    assert(skip % 16 == 0);
    assert(@intFromPtr(block) >= skip);
    return @ptrFromInt(@intFromPtr(block) - skip);
}

/// Frees the private block of a growable heap whose bytes start at `base`.
fn freeHeap(base: [*]align(16) u8, growth: js.heap.Growth) void {
    assert(growth.grow != null);
    assert(growth.size > growth.skip);
    freeBlock((base + growth.skip)[0 .. growth.size - growth.skip]);
}

/// Moves a growable heap to `len` bytes. A block that cannot grow in place moves, and its cells
/// below `top` move with it. A collection calls this between instructions, where no native
/// holds a slice of the heap.
fn growHeap(heap: *js.heap.Heap, len: u32) bool {
    const growth = heap.growth;
    assert(len > growth.size);
    assert(len <= growth.ceiling);
    assert(heap.top >= growth.skip);
    const skip = growth.skip;
    // The mark words cover the grown heap before it grows, as a collection needs all of them.
    // They hold nothing between two collections.
    const vm: *Vm = @alignCast(@fieldParentPtr("heap", heap));
    if (vm.marks.len < growableMarkWords(len)) {
        const marks = allocMarks(len) orelse return false;
        freeBlock(std.mem.sliceAsBytes(vm.marks));
        vm.marks = marks;
    }
    const old: []align(16) u8 = @alignCast((heap.bytes.ptr + skip)[0 .. growth.size - skip]);
    const moved = if (host_blocks) blk: {
        // The host's allocator extends a block in place when free memory follows it.
        const fresh = zembed_block_realloc(old.ptr, old.len, len - skip) orelse return false;
        if (@intFromPtr(fresh) >= skip) break :blk fresh;
        const above = allocBlock(len - skip) orelse @panic("a heap block below its frozen region");
        if (@intFromPtr(above) < skip) @panic("a heap block below its frozen region");
        @memcpy(above[0 .. heap.top - skip], fresh[0 .. heap.top - skip]);
        freeBlock(fresh[0 .. len - skip]);
        break :blk above;
    } else if (pages.rawResize(old, .@"16", len - skip, @returnAddress()))
        old.ptr
    else blk: {
        const fresh = allocBlock(len - skip) orelse return false;
        if (@intFromPtr(fresh) < skip) {
            freeBlock(fresh[0 .. len - skip]);
            return false;
        }
        @memcpy(fresh[0 .. heap.top - skip], old[0 .. heap.top - skip]);
        freeBlock(old);
        break :blk fresh;
    };
    heap.bytes = shift(moved, skip)[0..len];
    heap.growth.size = len;
    heap.limit = len - js.heap.reserve;
    return true;
}

/// Collects for a retry loop. A collection that made room on a growable heap spends no
/// attempt, and `js.gc.Retry` bounds those rounds.
fn collectFor(engine: *Vm, attempt: *u32, retry: *js.gc.Retry) void {
    assert(attempt.* < 2);
    if (retry.round(engine) and attempt.* > 0) attempt.* -= 1;
    assert(engine.heap.need == 0);
}

/// A 16-byte aligned block of `len` bytes from the host or the page allocator.
fn allocBlock(len: usize) ?[*]align(16) u8 {
    assert(len != 0);
    if (host_blocks) return zembed_block_alloc(len);
    const raw = pages.rawAlloc(len, .@"16", @returnAddress()) orelse return null;
    return @alignCast(raw);
}

/// The top and frozen boundary of the realm a cell under `limits` restores, read from the image
/// before any heap holds it.
fn imageShape(limits: Limits) struct { top: u32, frozen: u32 } {
    const bytes = Cell.imageOf(limits);
    if (js.storedHeap(bytes)) |stored| {
        assert(stored.len >= 16);
        return .{ .top = @intCast(stored.len), .frozen = std.mem.readInt(u32, stored[0..4], .little) };
    }
    // A compressed realm starts its payload with its top and frozen boundary (`js.realm.decode`).
    const payload = bytes[js.image_header..];
    assert(payload.len >= 8);
    return .{
        .top = std.mem.readInt(u32, payload[0..4], .little),
        .frozen = std.mem.readInt(u32, payload[4..8], .little),
    };
}

// One private image for a repeated module. Only the trusted prelude and compiler have
// run at this point. Never retain a user instruction's effects or a pending promise.
const Prepared = struct {
    bytes: []u8,
    closure: Value,
    host: Value,
    modules: u32,
    slot: Value,
    fuel: u64,
    origin: u32,
    top: u32,
    pages: [16]u32,
    count: u32,
    context: ?[]const u8 = null,

    fn releaseImage(image: Prepared, gpa: std.mem.Allocator) void {
        if (image.context) |key| gpa.free(key);
        gpa.free(image.bytes);
    }

    fn capture(cell: *Cell, closure: Value) ?Prepared {
        const vm = cell.vm;
        const top = vm.heap.top;
        if (vm.collections != 0 or top - vm.pinned > 64 << 10) return null;
        assert(closure.isObject() or closure == .undefined);
        assert(vm.fp == 0);
        const perf = js.vm.props(vm, vm.realm.performance);
        const origin = for (perf) |*p| {
            if (p.value == Value.number(vm.time_origin) and vm.heap.strIs(p.key, "timeOrigin"))
                break @intFromPtr(&p.value) - @intFromPtr(cell.vm.heap.bytes.ptr);
        } else return null;
        var offsets: [16]u32 = undefined;
        var count: u32 = 0;
        var at = vm.heap.frozen;
        while (at < vm.pinned) : (at += 1024) {
            const end = @min(at + 1024, vm.pinned);
            if (std.mem.eql(u8, vm.heap.bytes[at..end], cell.all.template[at..end])) continue;
            if (count == offsets.len) return null;
            offsets[count] = at;
            count += 1;
        }
        const len = count * 1024 + (top - vm.pinned);
        const bytes = cell.gpa.alloc(u8, len) catch return null;
        for (offsets[0..count], 0..) |off, i| {
            const src = vm.heap.bytes[off..@min(off + 1024, vm.pinned)];
            @memcpy(bytes[i * 1024 ..][0..src.len], src);
        }
        @memcpy(bytes[count * 1024 .. len], vm.heap.bytes[vm.pinned..top]);
        return .{ .bytes = bytes, .closure = closure, .host = vm.extra_roots[1], .modules = vm.realm.modules, .slot = vm.extra_roots[3], .fuel = cell.fuel - vm.fuel, .origin = @intCast(origin), .top = top, .pages = offsets, .count = count };
    }

    fn load(image: *const Prepared, cell: *Cell) void {
        const vm = cell.vm;
        assert(vm.collections == 0);
        assert(vm.fp == 0);
        @memcpy(vm.heap.bytes[vm.pinned..image.top], image.bytes[image.count * 1024 ..]);
        vm.heap.top = image.top;
        for (image.pages[0..image.count], 0..) |off, i| {
            const dst = vm.heap.bytes[off..@min(off + 1024, vm.pinned)];
            vm.heap.mark(off, @intCast(dst.len));
            @memcpy(dst, image.bytes[i * 1024 ..][0..dst.len]);
        }
        // The fresh clock and random seed belong to this run, never to the image.
        vm.heap.mark(image.origin, @sizeOf(Value));
        const origin: *Value = @ptrCast(@alignCast(vm.heap.bytes.ptr + image.origin));
        origin.* = Value.number(vm.time_origin);
        vm.extra_roots[1] = image.host;
        vm.realm.modules = image.modules;
        vm.extra_roots[3] = image.slot;
        vm.fuel -= image.fuel;
    }
};

pub const Language = enum { js, ts };

/// The bit a host's synchronous reply length sets when the call waits on the host
/// (`Cell.setHost`). The output then holds the call to report, `{"tool":...,"input":...}`.
pub const sync_blocked = js.vm.sync_blocked;
pub const Sources = js.vm.Sources;

pub const Cell = struct {
    vm: *Vm,
    gpa: std.mem.Allocator,
    buffers: []u8,
    report_bytes: std.ArrayList(u8) = .empty,
    // Borrowed from the stopped VM until the next entry. The wire report still sets the byte limit.
    simple: ?Simple = null,
    /// Stored values as a JSON array, borrowed from the caller until the module starts. A
    /// caller that sets it leaves them out of the context, so a prepared setup stays valid
    /// while the store changes between cells.
    stored: []const u8 = &.{},
    source: []u8 = &.{},
    language: Language = .js,
    prepared: ?Prepared = null,
    session: bool = false,
    fuel: u64,
    tree: ?*Tree = null,
    /// Heap bytes above the frozen image that the tree charges this cell.
    held: u64 = 0,
    /// A fresh run from `openIsolated`, which may share the trusted setup within a Wasm instance.
    isolated: bool = false,
    /// The run protocol: which stop the cell is at and what a paused cell continues.
    run: cellrun.State,
    /// The last resolve named no call the cell waits on.
    unknown: bool = false,
    /// Answers to other calls that arrived while a synchronous call blocked, oldest first,
    /// each in the cell's allocator. They settle in this order once the cell waits again, and
    /// a snapshot never holds them.
    deferred: std.ArrayList(Deferred) = .empty,
    /// A stop skipped its report while answers waited, so the effects since the last report
    /// go into the next one.
    quiet: bool = false,
    /// A hard stop has a machine-readable cause independent of guest exception text.
    limit: Limit = .none,
    all: js.Buffers = undefined,
    limits: Limits,
    owned: ?[]u8,
    mapped: bool,

    pub const Limit = enum(u8) { none, fuel, memory };

    /// One answer a blocked cell holds: the call, its JSON value, and whether it rejects.
    const Deferred = struct { id: u32, json: []u8, failed: bool };

    fn dropDeferred(cell: *Cell) void {
        for (cell.deferred.items) |item| cell.gpa.free(item.json);
        cell.deferred.clearAndFree(cell.gpa);
        assert(cell.deferred.items.len == 0);
    }

    /// Each suspended caller lends fuel to its children. All live heaps count against
    /// every enclosing ceiling, except their frozen image, which every cell shares: Linux
    /// maps it unwritten and other targets read it from the template. A worker owns a
    /// reference until its last cell closes.
    pub const Tree = struct {
        references: std.atomic.Value(u32) = .init(1),
        parent: ?*Tree = null,
        root: *Tree,
        mutex: std.atomic.Mutex = .unlocked,
        running: std.atomic.Mutex = .unlocked,
        memory: u64,
        fuel: u64,
        depth: u32 = 0,
        /// The setup image each child restores, as `Limits.image`.
        image: []const u8,
        /// The locales each child serves, as `Limits.locales`.
        locales: ?*const Locales,

        pub fn create(memory: u64, fuel: u64, image: []const u8, locales: ?*const Locales) Error!*Tree {
            const tree = try scratch.create(Tree);
            tree.* = .{ .root = tree, .memory = memory, .fuel = fuel, .image = image, .locales = locales };
            return tree;
        }

        pub fn retain(tree: *Tree) void {
            const old = tree.references.fetchAdd(1, .monotonic);
            assert(old > 0);
        }

        pub fn release(tree: *Tree) void {
            var next: ?*Tree = tree;
            while (next) |node| {
                if (node.references.fetchSub(1, .acq_rel) != 1) return;
                next = node.parent;
                if (next) |parent| {
                    parent.lock();
                    parent.fuel += node.fuel;
                    parent.unlock();
                }
                scratch.destroy(node);
            }
        }

        /// Lend to a run outside the engine as `openChild` lends to a child cell: at most half
        /// the fuel and heap within every enclosing ceiling. The caller counts the run's level,
        /// since a handler between two cells is a level the tree does not see.
        pub fn lend(tree: *Tree, memory: u64, fuel: u64) error{NoFuel}!Loan {
            assert(tree.depth <= 16);
            tree.acquireSlice();
            defer tree.releaseSlice();
            tree.lock();
            defer tree.unlock();
            const lent = @min(fuel, tree.fuel / 2);
            if (lent == 0) return error.NoFuel;
            tree.fuel -= lent;
            const heap = tree.resize(0, memory);
            assert(heap <= memory);
            return .{ .fuel = lent, .memory = heap };
        }

        /// Return what a loan's run left: its unspent fuel and all its heap.
        pub fn repay(tree: *Tree, loan: Loan, spent: u64) void {
            assert(spent <= loan.fuel);
            tree.lock();
            defer tree.unlock();
            tree.fuel += loan.fuel - spent;
            const kept = tree.resize(loan.memory, 0);
            assert(kept == 0);
        }

        // Only arithmetic on at most 17 nodes runs under this lock. Never hold it
        // across allocation, a VM step, a host call or a suspension.
        fn lock(tree: *Tree) void {
            if (!is_wasm) while (!tree.root.mutex.tryLock()) std.atomic.spinLoopHint();
        }

        fn unlock(tree: *Tree) void {
            if (!is_wasm) tree.root.mutex.unlock();
        }

        // Lend the spare heap to one slice at a time, as on the Wasm reactor.
        // A sibling that races the slice must not mistake its loan for live data.
        fn acquireSlice(tree: *Tree) void {
            if (!is_wasm) while (!tree.root.running.tryLock()) std.Thread.yield() catch {};
        }

        fn releaseSlice(tree: *Tree) void {
            if (!is_wasm) tree.root.running.unlock();
        }

        fn resize(tree: *Tree, old: u64, wanted: u64) u64 {
            var size = wanted;
            var next: ?*Tree = tree;
            while (next) |node| : (next = node.parent) size = @min(size, old + node.memory);
            next = tree;
            while (next) |node| : (next = node.parent) node.memory = node.memory + old - size;
            return size;
        }
    };

    /// Borrow until close or the next session turn. The first wait already spent
    /// part of the root's budget, including compilation and prelude initialization.
    pub fn share(cell: *Cell) Error!*Tree {
        if (cell.tree) |tree| return tree;
        // A blocked cell has stopped as a waiting one has.
        if (cell.run.phase != .waiting and cell.run.phase != .blocked) return error.UnknownCall;
        const tree = try Tree.create(cell.ceiling(), cell.left(), cell.limits.image, cell.limits.locales);
        cell.tree = tree;
        cell.held = tree.resize(0, cell.used());
        return tree;
    }

    // The bytes the tree charges a stopped cell: its private heap and the collector's
    // emergency reserve, without the frozen image below `frozen`.
    fn used(cell: *const Cell) u64 {
        const heap = &cell.vm.heap;
        assert(heap.frozen <= heap.top);
        assert(heap.top <= heap.growth.size);
        return heap.top - heap.frozen +| js.heap.reserve;
    }

    /// Rejoin a waiting child to its private, unpublished tree. Its loan already came out
    /// of the parent's saved fuel. Reserve live heap bytes against every enclosing ceiling.
    pub fn rejoin(cell: *Cell, parent: *Tree, memory: u64, fuel: u64) (Error || ThawError)!void {
        assert(cell.tree == null);
        assert(cell.run.phase == .waiting or cell.run.phase == .blocked);
        if (parent.depth >= 16 or memory < cell.ceiling()) return error.InvalidSnapshot;
        const tree = try Tree.create(memory, fuel, parent.image, parent.locales);
        parent.retain();
        tree.parent = parent;
        tree.root = parent.root;
        tree.depth = parent.depth + 1;
        cell.tree = tree;
        const required = cell.used();
        cell.held = tree.resize(0, required);
        if (cell.held != required) return error.InvalidSnapshot;
    }

    pub fn openChild(parent: *Tree, memory: u64, fuel: u64) (Error || error{NoFuel})!Cell {
        if (parent.depth >= 16) return error.NoFuel;
        const tree = try Tree.create(memory, 0, parent.image, parent.locales);
        errdefer tree.release();
        parent.retain();
        tree.parent = parent;
        tree.root = parent.root;
        tree.depth = parent.depth + 1;
        parent.acquireSlice();
        defer parent.releaseSlice();
        // Leave fuel for settlement and other calls. Return unspent fuel on close.
        parent.lock();
        tree.fuel = @min(fuel, parent.fuel / 2);
        parent.fuel -= tree.fuel;
        const lent = tree.resize(0, memory);
        parent.unlock();
        errdefer {
            parent.lock();
            _ = tree.resize(lent, 0);
            parent.unlock();
        }
        if (tree.fuel == 0) return error.NoFuel;
        if (lent < 2 << 20) return error.OutOfMemory;
        var cell = try openIsolated(memory, tree.fuel, tree.image, tree.locales);
        errdefer cell.close();
        // The restored realm must fit what the enclosing ceilings lent, frozen image aside.
        if (lent < cell.used()) return error.OutOfMemory;
        cell.held = lent;
        // Wasm starts the cell synchronously. Native workers can interleave here.
        if (!is_wasm) {
            parent.lock();
            cell.held = tree.resize(lent, cell.used());
            parent.unlock();
        }
        cell.tree = tree;
        return cell;
    }

    /// Fuel and heap a stopped cell lends to a run the engine does not step, such as a nested
    /// shell or Python script, until `repay`.
    pub const Loan = struct { fuel: u64, memory: u64 };

    /// Lend as `openChild` lends to a child cell: at most half the fuel left and heap within
    /// every enclosing ceiling. A cell without a tree lends from its own fuel and free heap.
    pub fn lend(cell: *Cell, memory: u64, fuel: u64) error{NoFuel}!Loan {
        assert(cell.run.phase == .waiting);
        if (cell.tree) |tree| return tree.lend(memory, fuel);
        const before = cell.left();
        const lent = @min(fuel, before / 2);
        if (lent == 0) return error.NoFuel;
        // The overdraft goes first, so a slice keeps the fuel it already holds.
        const over = @min(lent, cell.vm.fuel_overdraft);
        cell.vm.fuel_overdraft -= over;
        cell.vm.fuel -= lent - over;
        assert(cell.left() == before - lent);
        return .{ .fuel = lent, .memory = @min(memory, cell.ceiling() -| cell.used()) };
    }

    /// End a loan, of which the run spent `spent` fuel. The rest of the fuel and all the heap
    /// return to the cell.
    pub fn repay(cell: *Cell, loan: Loan, spent: u64) void {
        assert(spent <= loan.fuel);
        assert(cell.run.phase == .waiting);
        if (cell.tree) |tree| return tree.repay(loan, spent);
        cell.vm.fuel_overdraft += loan.fuel - spent;
    }

    fn detach(cell: *Cell) void {
        const tree = cell.tree orelse return;
        tree.lock();
        _ = tree.resize(cell.held, 0);
        tree.unlock();
        tree.release();
        cell.tree = null;
        cell.held = 0;
    }

    // A stopped cell keeps its occupied heap and the collector's emergency reserve.
    // Restore the original slice outside the VM so disposal uses the original layout.
    fn enter(cell: *Cell) u64 {
        const tree = cell.tree orelse return 0;
        tree.acquireSlice();
        const heap = &cell.vm.heap;
        tree.lock();
        cell.held = tree.resize(cell.held, cell.ceiling() - heap.frozen);
        const fuel = tree.fuel;
        tree.fuel = 0;
        tree.unlock();
        // A growable heap shorter than the loan grows up to it, and no further.
        const end: u32 = @intCast(heap.frozen + cell.held);
        heap.bytes = cell.heapMemory()[0..@min(end, heap.growth.size)];
        heap.limit = @intCast(heap.bytes.len - js.heap.reserve);
        heap.growth.ceiling = end;
        // An out-of-memory error and its stack can stay live in the reserve past `limit`.
        assert(heap.top <= heap.bytes.len);
        cell.vm.fuel = fuel;
        cell.vm.fuel_overdraft = 0;
        return fuel;
    }

    fn leave(cell: *Cell, lent: u64) void {
        const tree = cell.tree orelse return;
        const heap = &cell.vm.heap;
        assert(heap.top <= heap.bytes.len);
        heap.bytes = cell.heapMemory();
        heap.limit = @intCast(heap.bytes.len - js.heap.reserve);
        heap.growth.ceiling = @intCast(cell.ceiling());
        tree.lock();
        cell.held = tree.resize(cell.held, cell.used());
        tree.fuel += @min(lent, cell.left());
        tree.unlock();
        tree.releaseSlice();
    }

    /// Bytes for the aligned core block, excluding source, reports and compiler scratch.
    pub fn memoryRequired(limits: Limits) Error!usize {
        return (try Layout.plan(limits)).end;
    }

    /// Borrow the first `memoryRequired` bytes until close. Never remap caller pages.
    pub fn initInPlace(limits: Limits, block: []align(16) u8) Error!Cell {
        var cell = try create(limits, block, false);
        errdefer cell.close();
        try cell.begin();
        return cell;
    }

    pub fn open(limits: Limits) Error!Cell {
        var cell = try create(limits, null, false);
        errdefer cell.close();
        try cell.begin();
        return cell;
    }

    /// Start a fresh machine run with fresh globals. It reads the system clocks and draws a
    /// seed, as a session does, until `setSources` replaces them. The fuel cap includes the prelude.
    pub fn openIsolated(memory: u64, fuel: u64, image: []const u8, locales: ?*const Locales) Error!Cell {
        assert(memory >= 1 << 20);
        assert(fuel > 0);
        var cell = try create(.{ .memory_bytes = memory, .slice = 10_000, .seed = 1, .image = image, .locales = locales }, null, false);
        cell.vm.compile_gpa = scratch;
        cell.vm.image_call = image_call;
        cell.vm.intl_source = locales;
        cell.vm.random_state = drawSeed();
        cell.vm.clock = wallClock;
        cell.vm.monotonic = monotonicClock;
        cell.vm.time_origin = monotonicClock();
        cell.isolated = true;
        cell.fuel = fuel;
        cell.vm.fuel = fuel;
        return cell;
    }

    /// A cell whose heap holds the realm image as `js.restore` leaves it, before `begin`
    /// changes it, as `thaw` needs it. A cell that builds an image writes the frozen region,
    /// so it asks for a `whole` heap.
    fn create(limits: Limits, supplied: ?[]align(16) u8, whole: bool) Error!Cell {
        const layout = try Layout.plan(limits);
        const blocks = try Blocks.reserve(limits, layout, supplied, whole);
        errdefer blocks.release();
        const memory = blocks.memory;
        const engine = blocks.vm;
        const buffers = blocks.buffers;
        const custom = limits.image.len != 0;
        const mapped = if (supplied == null and !custom) try mapRealm(memory) else null;
        var cell: Cell = .{
            .owned = blocks.owned,
            .mapped = mapped != null,
            .vm = engine,
            .gpa = pages,
            .buffers = buffers,
            .fuel = budget(limits.max_checks),
            .run = .{ .slice = limits.slice },
            .limits = limits,
        };
        var at: usize = 0;
        const stack: []Value = @alignCast(std.mem.bytesAsSlice(Value, buffers[at..][0 .. stack_values * 8]));
        at += stack_values * 8;
        const frames: []js.vm.Frame = @alignCast(std.mem.bytesAsSlice(js.vm.Frame, buffers[at..][0 .. frame_count * @sizeOf(js.vm.Frame)]));
        at += frame_count * @sizeOf(js.vm.Frame);
        const handlers: []js.vm.Handler = @alignCast(std.mem.bytesAsSlice(js.vm.Handler, buffers[at..][0 .. handler_count * @sizeOf(js.vm.Handler)]));
        at += handler_count * @sizeOf(js.vm.Handler);
        const marks: []u32 = blocks.marks orelse carved: {
            const words: []u32 = @alignCast(std.mem.bytesAsSlice(u32, buffers[at..][0 .. layout.marks * 4]));
            at += layout.marks * 4;
            break :carved words;
        };
        assert(marks.len >= growableMarkWords(memory.len));
        const regexp = buffers[at..][0..regexp_bytes];
        cell.all = .{
            .memory = memory,
            .growth = blocks.growth,
            .stack = stack,
            .frames = frames,
            .handlers = handlers,
            .marks = marks,
            .regexp = regexp,
            .template = if (custom)
                js.storedHeap(limits.image) orelse return error.OutOfMemory
            else
                try realmHeap(memory),
        };
        js.restore(engine, cell.all, imageOf(limits), mapped orelse cell.all.template) catch return error.OutOfMemory;
        assert(engine.pinned == engine.heap.top);
        assert(engine.heap.growth.size == memory.len);
        if (supplied != null) return cell;
        startPopulating(engine);
        return cell;
    }

    /// Sets the restored realm's fuel, seed, and clocks from the cell's limits, and starts the
    /// web builtins, which allocate on the heap.
    fn begin(cell: *Cell) Error!void {
        const engine = cell.vm;
        const limits = cell.limits;
        engine.compile_gpa = scratch;
        engine.image_call = image_call;
        engine.intl_source = limits.locales;
        engine.random_state = if (limits.seed != 0) limits.seed else drawSeed();
        assert(engine.random_state != 0);
        // A recycled cell starts on the system clocks again until the host asks otherwise. A
        // deterministic cell's clock reader belongs to the host's record of the last run.
        if (engine.deterministic) engine.journal = null;
        engine.deterministic = false;
        engine.fuel = cell.fuel;
        engine.clock = wallClock;
        engine.monotonic = monotonicClock;
        js.web.start(engine) catch return error.OutOfMemory;
        assert(engine.fp == 0);
    }

    /// Keep 64 KiB past the realm warm, or 256 KiB when the module repeats.
    pub fn recycle(cell: *Cell) Error!void {
        assert(!cell.session);
        assert(cell.vm.heap.growth.size >= cell.all.template.len);
        cell.detach();
        cell.report_bytes.clearRetainingCapacity();
        cell.stored = &.{};
        if (!reuse_modules or cell.source.len > 16384) {
            cell.gpa.free(cell.source);
            cell.source = &.{};
        }
        cell.unknown = false;
        cell.dropDeferred();
        cell.limit = .none;
        cell.session = false;
        cell.run = .{ .slice = cell.limits.slice };
        const engine = cell.vm;
        const copied = cell.all.template;
        if (!is_wasm and cell.owned != null) {
            const page = std.heap.pageSize();
            const warm: u32 = if (cell.prepared != null) 256 << 10 else 64 << 10;
            const memory = cell.heapMemory();
            const keep = @min(memory.len, std.mem.alignForward(usize, copied.len + warm, page));
            // Small calls reuse the first page of each frame and register buffer.
            // A deep call or collection can touch the rest. Return those pages in bulk.
            if (engine.heap.top > keep or engine.collections != 0) {
                release(memory[keep..]);
                release(cell.buffers);
            }
        }
        // A cell that ran without a collection changed only the realm pages it wrote. A file
        // mapping preserves untouched pages. Otherwise restore copies the whole mutable region.
        const memory = cell.heapMemory();
        const decoded = if (cell.restoreWritten()) memory[0..copied.len] else if (!is_wasm and cell.mapped) mapped: {
            var at: usize = engine.heap.frozen;
            while (at < copied.len) {
                const end = @min(std.mem.alignForward(usize, at + 1, 4096), copied.len);
                if (changed(memory[at..end], copied[at..end]))
                    @memcpy(memory[at..end], copied[at..end]);
                at = end;
            }
            break :mapped memory[0..copied.len];
        } else copied;
        js.restore(engine, cell.buffersNow(), imageOf(cell.limits), decoded) catch return error.OutOfMemory;
        assert(engine.heap.top == copied.len);
        if (verify_recycle) assert(std.mem.eql(u8, memory[engine.heap.frozen..copied.len], copied[engine.heap.frozen..]));
        engine.heap.track(@intCast(copied.len));
        if (cell.owned != null) startPopulating(engine);
        try cell.begin();
    }

    /// The heap's bytes, which grow in wasm. A collection can move them, so a caller holds
    /// the slice only until the engine next runs.
    fn heapMemory(cell: *const Cell) []align(16) u8 {
        const heap = &cell.vm.heap;
        assert(heap.growth.size >= heap.bytes.len);
        return heap.bytes.ptr[0..heap.growth.size];
    }

    /// The heap's ceiling, which a tree charges for the cell's heap and a checkpoint records.
    pub fn ceiling(cell: *const Cell) u64 {
        const size = @max(cell.limits.memory_bytes, 1 << 20);
        assert(size >= cell.vm.heap.growth.size);
        return size;
    }

    /// The buffers a restore rebuilds the engine in, over the heap as it stands.
    fn buffersNow(cell: *const Cell) js.Buffers {
        var all = cell.all;
        all.memory = cell.heapMemory();
        all.growth = cell.vm.heap.growth;
        all.marks = cell.vm.marks;
        assert(all.growth.size == all.memory.len);
        return all;
    }

    /// Copies back the realm pages the finished cell wrote, and returns whether that restored
    /// the realm. A collection moves cells, so a cell that collected takes the whole copy.
    fn restoreWritten(cell: *Cell) bool {
        const heap = &cell.vm.heap;
        const copied = cell.all.template;
        if (heap.pinned != copied.len or heap.written_all or cell.vm.collections != 0) return false;
        assert(heap.frozen <= copied.len);
        for (heap.written, 0..) |word, w| {
            var bits = word;
            while (bits != 0) : (bits &= bits - 1) {
                const page: u32 = @intCast(w * 64 + @ctz(bits));
                const at = heap.frozen + (page << js.heap.write_shift);
                const end = @min(at + (1 << js.heap.write_shift), copied.len);
                assert(at < end);
                @memcpy(heap.bytes[at..end], copied[at..end]);
            }
        }
        return true;
    }

    /// Whether `recycle` can give the cell's memory to a new cell under `limits`. Recycling keeps
    /// the heap size, budget, slice, seed and image, so each must match. A session's realm and a
    /// cell without its own block stay with their owner.
    pub fn reusable(cell: *const Cell, limits: Limits) bool {
        if (cell.owned == null) return false;
        if (cell.session) return false;
        if (cell.isolated) return false;
        const own = cell.limits;
        if (own.memory_bytes != limits.memory_bytes) return false;
        if (own.max_checks != limits.max_checks) return false;
        if (own.slice != limits.slice) return false;
        if (own.seed != limits.seed) return false;
        if (own.locales != limits.locales) return false;
        return own.image.ptr == limits.image.ptr and own.image.len == limits.image.len;
    }

    // Check a whole page with one branch per four cache lines. Most pages still
    // share their backing with the executable and must stay clean.
    fn changed(a: []const u8, b: []const u8) bool {
        assert(a.len == b.len);
        if (a.len != 4096) return !std.mem.eql(u8, a, b);
        const Line = @Vector(32, u64);
        const current: *align(1) const [16]Line = @ptrCast(a.ptr);
        const template: *align(1) const [16]Line = @ptrCast(b.ptr);
        for (0..16) |i| if (@reduce(.Or, current[i] != template[i])) return true;
        return false;
    }

    fn imageOf(limits: Limits) []const u8 {
        return if (limits.image.len != 0) limits.image else realm_image.bytes;
    }

    /// The single-threaded Wasm instance owns its decoded template for its lifetime.
    fn realmHeap(memory: []u8) Error![]const u8 {
        if (js.storedHeap(realm_image.bytes)) |stored| return stored;
        if (!is_wasm) return error.OutOfMemory;
        const Image = struct {
            var decoded: ?[]const u8 = null;
        };
        if (Image.decoded) |bytes| return bytes;
        if (@hasDecl(realm_image, "source")) {
            js.lz.decompress(realm_image.source, &Prelude.decoded) catch return error.OutOfMemory;
        }
        const bytes = js.realm.decode(pages, realm_image.bytes[js.image_header..], memory) catch
            return error.OutOfMemory;
        Image.decoded = bytes;
        return bytes;
    }

    pub fn close(cell: *Cell) void {
        cell.detach();
        cell.dropDeferred();
        cell.report_bytes.deinit(cell.gpa);
        if (cell.prepared) |image| image.releaseImage(cell.gpa);
        cell.gpa.free(cell.source);
        const heap = &cell.vm.heap;
        if (heap.growth.grow != null) {
            freeHeap(heap.bytes.ptr, heap.growth);
            freeBlock(std.mem.sliceAsBytes(cell.vm.marks));
        }
        if (cell.owned) |block| freeBlock(block);
        cell.* = undefined;
    }

    /// Runs the prelude, then `source` as an async module, until it finishes or waits.
    pub fn start(cell: *Cell, context: []const u8, source: []const u8) State {
        return cell.startWithLanguage(context, source, .js);
    }

    fn budget(checks: u64) u64 {
        return if (checks == 0) std.math.maxInt(u64) else (checks +| 1) *| 10_000;
    }

    /// Install the prelude once. Setup consumes its own bounded run, never a turn's slice.
    pub fn initSession(cell: *Cell, context: []const u8) State {
        assert(cell.run.phase == .idle);
        cell.run.slice = 0;
        const state = cell.start(context, "");
        cell.session = state == .done;
        return state;
    }

    /// Each turn owns a fresh cellrun. Only the realm and the host bridge persist.
    /// A suspended or exhausted run never accepts another source or a fuel refill.
    pub fn turn(cell: *Cell, source: []const u8, language: Language, max_checks: u64, slice: u64, grants: []const u8) ?State {
        if (!cell.session or cell.run.phase != .done) return null;
        cell.detach();
        const engine = cell.vm;
        assert(engine.paused.kind == .none);
        assert(engine.fp == 0);
        cell.run = .{ .slice = slice };
        cell.unknown = false;
        // Each turn reports only its own stop. A caught heap failure must not taint the next.
        cell.limit = .none;
        engine.extra_roots[0] = .undefined;
        const left_now = @min(cell.fuel, budget(max_checks));
        cell.setFuel(cellrun.step(&cell.run, .{ .start = left_now }));
        // Rebind imports even after thaw. Prior references still require host dispatch.
        const names = if (grants.len == 0) Value.undefined else cell.heapString(grants) orelse return cell.fail(.memory);
        engine.elementsMut(engine.extra_roots[3])[13] = names;
        const kind: js.compiler.Kind = if (language == .ts) .typescript_async_script else .async_script;
        const result = js.evaluate(engine, scratch, source, kind, 2);
        if (result == .syntax) {
            _ = cellrun.step(&cell.run, .{ .ran = .{ .outcome = .threw, .left = cell.left() } });
            cell.run.phase = .done;
            return cell.syntaxError(source, result.syntax);
        }
        return cell.after(result);
    }

    /// A thaw continues the compiled closure without compiling the source again.
    pub fn startWithLanguage(
        cell: *Cell,
        context: []const u8,
        source: []const u8,
        language: Language,
    ) State {
        const lent = cell.enter();
        defer cell.leave(lent);
        const engine = cell.vm;
        const same = reuse_modules and cell.language == language and cell.owned != null and
            cell.source.len != 0 and std.mem.eql(u8, cell.source, source) and
            engine.heap.inject == 0 and engine.fuel == cell.fuel;
        if (!same) {
            const copy = cell.gpa.dupe(u8, source) catch return cell.fail(.memory);
            if (cell.prepared) |image| image.releaseImage(cell.gpa);
            cell.prepared = null;
            cell.gpa.free(cell.source);
            cell.source = copy;
            cell.language = language;
        }
        engine.sources[1] = .{ .name = "<prelude>", .text = prelude };
        engine.sources[2] = .{ .name = "<cell>", .text = cell.source };
        // Isolated Wasm cells have no clocks, entropy or session state. Share only the
        // trusted setup, before compiling any guest source, within this Wasm instance.
        const isolated = is_wasm and cell.isolated and engine.sync_call == null;
        var configured = same and cache_init and cell.limits.image.len == 0 and
            engine.sync_call != null and !engine.deterministic and cell.tree == null and context.len <= 4096;
        if (isolated) {
            if (cell.prepareIsolated(context)) |stop| return stop;
        } else {
            if (reuse_modules) if (cell.prepared) |*image| {
                if (engine.fuel >= image.fuel and (image.context == null or
                    (configured and std.mem.eql(u8, image.context.?, context))))
                {
                    image.load(cell);
                    if (image.context != null) return cell.execute(image.closure);
                    return cell.launch(image.closure, context);
                }
                // A changing store still benefits from a compiled but unbound module.
                configured = false;
                image.releaseImage(cell.gpa);
                cell.prepared = null;
            };
            if (cell.prepareBoot()) |stop| return stop;
        }
        const kind: js.compiler.Kind = if (language == .ts) .typescript_module else .module;
        const probe = struct {
            extern "probe" fn tick(mark: u32) void;
        };
        const root = @import("root");
        const timed = @hasDecl(root, "time_compile") and root.time_compile;
        if (timed) probe.tick(0);
        const compiled = js.compile(engine, scratch, cell.source, kind, 2);
        if (timed) probe.tick(1);
        if (compiled == .value) {
            if (isolated) return cell.execute(compiled.value);
            if (configured) return cell.prepareLaunch(compiled.value, context);
            if (same) cell.prepared = Prepared.capture(cell, compiled.value);
            return cell.launch(compiled.value, context);
        }
        const plan = cellrun.step(&cell.run, .{ .start = cell.left() });
        cell.setFuel(plan);
        return cell.after(compiled);
    }

    // The private image ends before the first guest instruction. The native function
    // in the heap dispatches through this run's VM, never a saved host pointer.
    fn prepareLaunch(cell: *Cell, closure: Value, context: []const u8) State {
        const vm = cell.vm;
        vm.extra_roots[2] = closure;
        if (cell.configure(context)) |stop| return stop;
        const module = vm.extra_roots[2];
        vm.extra_roots[2] = .undefined;
        if (Prepared.capture(cell, module)) |image| {
            const key = cell.gpa.dupe(u8, context) catch {
                image.releaseImage(cell.gpa);
                return cell.execute(module);
            };
            cell.prepared = image;
            cell.prepared.?.context = key;
        }
        return cell.execute(module);
    }

    // The linked single-threaded Wasm instance has one immutable built-in image. Capture
    // only its prelude, before binding the adapter or reading any guest source or context.
    fn prepareBoot(cell: *Cell) ?State {
        const vm = cell.vm;
        if (!cache_init or cell.limits.image.len != 0 or vm.heap.inject != 0 or
            vm.fuel != cell.fuel or vm.deterministic or cell.tree != null) return cell.boot();
        const Boot = struct {
            var image: ?Prepared = null;
        };
        assert(is_wasm);
        assert(vm.fp == 0);
        if (Boot.image) |*image| {
            if (vm.fuel < image.fuel or vm.heap.limit < image.top) return cell.boot();
            image.load(cell);
            return null;
        }
        if (cell.boot()) |stop| return stop;
        Boot.image = Prepared.capture(cell, .undefined);
        return null;
    }

    fn boot(cell: *Cell) ?State {
        const engine = cell.vm;
        const args = cell.preludeArgs() catch return cell.fail(.memory);
        assert(engine.realm.host != 0);
        switch (js.call(engine, Value.object(engine.realm.host), .undefined, &args)) {
            .value => |loader| engine.realm.modules = loader.payload(),
            .threw => |e| return cell.failWith(e),
            .out_of_fuel => return cell.fail(.fuel),
            else => return cell.fail(.memory),
        }
        engine.extra_roots[1] = cell.global("__zc") catch return cell.fail(.memory);
        return null;
    }

    fn prepareIsolated(cell: *Cell, context: []const u8) ?State {
        const Cache = struct {
            var image: ?Prepared = null;
            var key: [4096]u8 = undefined;
            var len: u32 = 0;
        };
        const vm = cell.vm;
        assert(is_wasm);
        assert(vm.sync_call == null);
        if (Cache.image) |*image| {
            if (vm.fuel >= image.fuel and vm.heap.limit >= image.top and
                std.mem.eql(u8, context, Cache.key[0..Cache.len]))
            {
                image.load(cell);
                return null;
            }
        }
        if (cell.boot()) |stop| return stop;
        if (cell.configure(context)) |stop| return stop;
        if (context.len > Cache.key.len) return null;
        const image = Prepared.capture(cell, .undefined) orelse return null;
        if (Cache.image) |old| cell.gpa.free(old.bytes);
        Cache.image = image;
        Cache.len = @intCast(context.len);
        @memcpy(Cache.key[0..Cache.len], context);
        return null;
    }

    /// Replace the system clocks and `Math.random` with host sources, such as a replay journal,
    /// before the first run. The host owns them and rebinds them after a thaw, as with `setHost`.
    /// Before the first run, `performance.timeOrigin` restarts from the source's monotonic clock.
    pub fn setSources(cell: *Cell, sources: ?Sources) void {
        const vm = cell.vm;
        // A deterministic cell keeps its seeded sources, also after a thaw.
        if (vm.deterministic) return;
        vm.journal = sources;
        // A started or thawed run keeps its origin, so `performance.now()` stays continuous.
        if (cell.run.phase != .idle) return;
        const reader = if (sources) |source| source.monotonic else null;
        const origin = if (reader) |f| sources.?.read(f) else monotonicClock();
        vm.time_origin = origin;
        if (!cell.isolated) js.web.start(vm) catch {};
        assert((vm.journal == null) == (sources == null));
    }

    /// Make the run repeatable before it starts: `Date` reads `started_at` until `advance` or
    /// a `setClock` reader moves it, `performance.now()` counts from it, and `Math.random` and
    /// crypto bytes draw from `seed`. Host sources no longer apply, and a snapshot keeps the mode.
    pub fn setDeterministic(cell: *Cell, seed: u64, started_at: f64) void {
        assert(seed != 0);
        assert(std.math.isFinite(started_at));
        assert(started_at >= 0);
        assert(cell.run.phase == .idle);
        const vm = cell.vm;
        vm.journal = null;
        vm.clock = null;
        vm.monotonic = null;
        vm.now_ms = started_at;
        vm.random_state = seed;
        vm.deterministic = true;
        // The origin restarts from the seeded clock, so `performance.now()` reads 0 first.
        if (!cell.isolated) js.web.start(vm) catch {};
        assert(vm.now() == started_at);
    }

    /// Read a deterministic cell's clock from `clock`, which the host owns and rebinds after a
    /// thaw. `Date` and `performance.now()` call it at each read. A host records each reading
    /// and replays them in order, so a replay repeats the run. The clock never runs backwards.
    /// Null keeps the clock where `advance` moved it. Other cells ignore it.
    pub fn setClock(cell: *Cell, clock: ?Sources.Reader, context: ?*anyopaque) void {
        const vm = cell.vm;
        if (!vm.deterministic) return;
        vm.journal = if (clock) |wall| .{ .context = context, .wall = wall } else null;
        // Only the wall reader applies: `performance.now()` counts from it, and the seed draws.
        assert(vm.journal == null or vm.journal.?.monotonic == null);
        assert(vm.journal == null or vm.journal.?.number == null);
    }

    /// Move a deterministic cell's clock to `now` before the host settles a call. The clock
    /// never runs backwards, so an earlier or invalid reading keeps the current time.
    pub fn advance(cell: *Cell, now: f64) void {
        const vm = cell.vm;
        if (!vm.deterministic) return;
        if (std.math.isFinite(now) and now > vm.now_ms) vm.now_ms = now;
        assert(vm.now_ms >= 0);
    }

    /// Whether the image defines `__zembedBind`, so `setHost` applies. Only web and Node images do.
    pub fn bindable(cell: *Cell) bool {
        const bind = cell.global("__zembedBind") catch return false;
        return bind != .undefined;
    }

    /// Bind a synchronous adapter for this run only. The host owns its context.
    pub fn setHost(cell: *Cell, ctx: ?*anyopaque, callback: ?*const fn (?*anyopaque, [*]const u8, u32, [*]u8, u32) callconv(.c) u32) void {
        cell.vm.sync_ctx = ctx;
        cell.vm.sync_call = callback;
    }

    fn launch(cell: *Cell, closure: Value, context: []const u8) State {
        const engine = cell.vm;
        // Context initialization can collect and move the module before its first instruction.
        engine.extra_roots[2] = closure;
        if (cell.configure(context)) |stop| return stop;
        const module = engine.extra_roots[2];
        engine.extra_roots[2] = .undefined;
        return cell.execute(module);
    }

    fn applyStored(cell: *Cell, text: []const u8) ?State {
        const engine = cell.vm;
        assert(text.len != 0);
        assert(engine.fp == 0);
        const input = cell.heapString(text) orelse return cell.fail(.memory);
        const set = engine.elements(engine.extra_roots[3])[14];
        switch (js.call(engine, set, .undefined, &.{input})) {
            .value => {},
            .threw => |e| return cell.failWith(e),
            .out_of_fuel => return cell.fail(.fuel),
            else => return cell.fail(.memory),
        }
        return null;
    }

    fn configure(cell: *Cell, context: []const u8) ?State {
        const engine = cell.vm;
        if (engine.sync_call != null) {
            const bind = cell.global("__zembedBind") catch return cell.fail(.image);
            const sync = js.builtins.newNative(engine, js.builtins.nativeId("%Sandbox%")) catch return cell.fail(.memory);
            switch (js.call(engine, bind, .undefined, &.{sync})) {
                .value => {},
                .threw => |e| return cell.failWith(e),
                // The binding runs on the cell's budget, so a small budget stops it as it
                // stops the context setup below.
                .out_of_fuel => return cell.fail(.fuel),
                .out_of_memory => return cell.fail(.memory),
                else => return cell.fail(.runtime),
            }
        }
        const input = cell.heapString(context) orelse return cell.fail(.memory);
        const setup = engine.elements(engine.extra_roots[3])[11];
        switch (js.call(engine, setup, .undefined, &.{input})) {
            .value => {},
            .threw => |e| return cell.failWith(e),
            .out_of_fuel => return cell.fail(.fuel),
            else => return cell.fail(.memory),
        }
        return null;
    }

    fn execute(cell: *Cell, closure: Value) State {
        const engine = cell.vm;
        var module = closure;
        if (cell.stored.len != 0) {
            const text = cell.stored;
            cell.stored = &.{};
            // Setting the values can collect and move the module before its first instruction.
            engine.extra_roots[2] = module;
            if (cell.applyStored(text)) |stop| return stop;
            module = engine.extra_roots[2];
            engine.extra_roots[2] = .undefined;
        }
        assert(cell.stored.len == 0);
        cell.setFuel(cellrun.step(&cell.run, .{ .start = cell.left() }));
        return cell.after(js.call(engine, module, .undefined, &.{}));
    }

    /// The budget the cell has left: the engine's fuel and its overdraft.
    fn left(cell: *const Cell) u64 {
        const engine = cell.vm;
        const out = engine.fuel +| engine.fuel_overdraft;
        assert(out >= engine.fuel);
        return out;
    }

    /// Gives the engine the fuel a plan's run names.
    fn setFuel(cell: *Cell, plan: cellrun.Plan) void {
        assert(plan == .run);
        const fuel = plan.run.fuel.?;
        cell.vm.fuel = fuel.fuel;
        cell.vm.fuel_overdraft = fuel.overdraft;
        assert(cell.left() == fuel.fuel +| fuel.overdraft);
    }

    /// Reports each run's outcome to the run protocol and carries out its plan: the jobs after
    /// a module or resolve run, then the stop it ends at.
    fn after(cell: *Cell, first: js.Outcome) State {
        const engine = cell.vm;
        var outcome = first;
        var runs: u32 = 0;
        while (runs < 2) : (runs += 1) {
            if (outcome == .syntax) return cell.stopAt(cellrun.step(&cell.run, .{ .ran = .{ .outcome = .threw, .left = cell.left() } }).stop, outcome);
            if (outcome == .out_of_fuel and cell.blocking()) return cell.stopBlocked();
            const stage = cell.run.stage;
            if (stage == .module and outcome == .value) engine.extra_roots[0] = outcome.value;
            const kind: cellrun.Outcome = switch (outcome) {
                .value => |v| if (stage == .resolve and v == .false) .unknown_call else .value,
                .threw => .threw,
                .exited => .exited,
                .out_of_fuel => .out_of_fuel,
                .out_of_memory, .syntax => .out_of_memory,
            };
            const settled: cellrun.Settled = if (stage == .jobs and kind == .value and !cell.hasCalls()) switch (engine.obj(engine.extra_roots[0]).b) {
                1 => .fulfilled,
                2 => .rejected,
                else => .pending,
            } else .pending;
            const plan = cellrun.step(&cell.run, .{ .ran = .{ .outcome = kind, .left = cell.left(), .settled = settled } });
            switch (plan) {
                .stop => |st| return cell.stopAt(st, outcome),
                .run => |r| {
                    assert(r.stage == .jobs);
                    assert(r.fuel == null);
                    outcome = cell.jobs(js.runJobs(engine));
                },
                .write, .refused => unreachable,
            }
        }
        unreachable;
    }

    /// Whether the run stopped on a synchronous call that blocked, which `stopBlocked` reports.
    fn blocking(cell: *Cell) bool {
        const root = cell.vm.extra_roots[3];
        if (!root.isObject()) return false;
        return cell.vm.elements(root)[js.builtins.host_slot].isString();
    }

    /// Stops at the synchronous call the run blocked on. The prelude's `block` gives the call
    /// its ID and adds it to the report beside the run's earlier effects. Both run above the
    /// stopped frames as the host's own work, which counts against no budget.
    fn stopBlocked(cell: *Cell) State {
        const engine = cell.vm;
        const plan = cellrun.step(&cell.run, .{ .ran = .{ .outcome = .blocked, .left = cell.left() } });
        assert(plan == .stop);
        assert(plan.stop.phase == .blocked);
        const fuel = engine.fuel;
        engine.fuel = std.math.maxInt(u64);
        defer engine.fuel = fuel;
        const slot = engine.elements(engine.extra_roots[3]);
        const named = js.call(engine, slot[js.builtins.block_slot], .undefined, &.{slot[js.builtins.host_slot]});
        const id = switch (named) {
            .value => |v| v,
            else => return cell.endBlocked(cell.fail(.runtime)),
        };
        if (!id.isNumber()) return cell.endBlocked(cell.fail(.runtime));
        engine.elementsMut(engine.extra_roots[3])[js.builtins.host_slot] = id;
        if (!cell.writeReport(null)) return cell.endBlocked(cell.fail(.memory));
        return .waiting;
    }

    /// A blocked cell that cannot report its call ends there.
    fn endBlocked(cell: *Cell, stop: State) State {
        assert(stop == .failed);
        cell.run.phase = .failed;
        cell.run.stage = .none;
        return stop;
    }

    // The fast slot holds a lone call. Overlap moves it into the prelude's waiter map.
    fn hasCalls(cell: *Cell) bool {
        if (!cell.session) return false;
        const slot = cell.vm.elements(cell.vm.extra_roots[3]);
        assert(slot.len == js.builtins.cell_slots);
        assert(cell.vm.obj(slot[12]).class == .map);
        return slot[0] != .undefined or cell.vm.obj(slot[12]).c != 0;
    }

    /// The outcome of a job run, as `js.call` returns one.
    fn jobs(cell: *Cell, status: js.vm.Status) js.Outcome {
        return switch (status) {
            .done => .{ .value = .undefined },
            .exited => .exited,
            .out_of_fuel => .out_of_fuel,
            .threw => .{ .threw = cell.vm.exception },
        };
    }

    /// Ends a run at the stop the run protocol chose, and writes the report it shows.
    fn stopAt(cell: *Cell, st: cellrun.Stop, outcome: js.Outcome) State {
        const engine = cell.vm;
        switch (st.reason) {
            .budget => return cell.failFuel(),
            .unknown_call => {
                cell.unknown = true;
                return .waiting;
            },
            .none => {},
        }
        switch (st.phase) {
            .paused => return .paused,
            .waiting, .done => {
                if (cell.session and outcome == .exited) return cell.fail(.exited);
                if (st.phase == .done and outcome != .exited) if (cell.keepValue()) |stop| return stop;
                // A held answer settles next, and the last stop reports every effect.
                if (st.phase == .waiting and cell.deferred.items.len != 0) {
                    cell.quiet = true;
                    return .waiting;
                }
                if (!cell.writeReport(null)) return cell.fail(.memory);
                return if (st.phase == .done) .done else .waiting;
            },
            .failed => return switch (outcome) {
                .syntax => |d| cell.syntaxError(cell.source, d),
                .threw => |e| cell.failWith(e),
                .out_of_memory => cell.fail(.memory),
                // A rejected script has drained its jobs. Keep mutations made before the throw.
                else => blk: {
                    if (cell.session) cell.run.phase = .done;
                    break :blk cell.failWith(engine.obj(engine.extra_roots[0]).value);
                },
            },
            // A blocked run stops in `stopBlocked`, never through a plan's stop.
            .idle, .running, .blocked => unreachable,
        }
    }

    /// Hands a finished run's value, which its top function's promise holds, to
    /// `__zc.result` for the final report. Serializing runs guest `toJSON` methods on the run's
    /// own fuel, so a throw or an exhausted budget stops the run there. Null to go on.
    fn keepValue(cell: *Cell) ?State {
        const engine = cell.vm;
        const root = engine.extra_roots[0];
        if (!root.isObject() or engine.obj(root).class != .promise) return null;
        // Only a fulfilled promise holds a value. A run ends at a rejection through `failed`.
        if (engine.obj(root).b != 1) return null;
        const value = engine.obj(root).value;
        assert(engine.extra_roots[1] != .undefined);
        if (value == .undefined) return null;
        const f = cell.zcMethod("result") orelse return cell.fail(.memory);
        // The finished run cannot pause, so its value spends the overdraft past the slice, as a
        // match does. A sliced run then spends what an unsliced one does.
        const allowed = cell.left();
        engine.fuel = allowed;
        engine.fuel_overdraft = 0;
        assert(cell.left() == allowed);
        return switch (js.call(engine, f, engine.extra_roots[1], &.{value})) {
            .value => null,
            .threw => |e| cell.failWith(e),
            .out_of_fuel => cell.failFuel(),
            else => cell.fail(.memory),
        };
    }

    /// Continues a paused cell with its next slice, until it finishes, waits, or pauses again.
    pub fn proceed(cell: *Cell) Error!State {
        return cell.drain(try cell.nextSlice());
    }

    fn nextSlice(cell: *Cell) Error!State {
        const lent = cell.enter();
        defer cell.leave(lent);
        const plan = cellrun.step(&cell.run, .{ .proceed = cell.left() });
        if (plan == .refused) return error.NotPaused;
        cell.setFuel(plan);
        return cell.after(js.proceed(cell.vm));
    }

    /// The most bytes of a snapshot a host passes on. Its base64 and a report fit the native
    /// host's 16 MiB line, and a larger one is dropped on every host, so the cell runs on
    /// without one.
    pub const max_snapshot_bytes: u32 = 8 << 20;

    /// The most heap above the realm a snapshot writes without a collection first.
    const snapshot_collect_bytes: u32 = 64 << 10;

    /// Writes a snapshot of the cell between two instructions: waiting on nested calls, or
    /// paused. `thaw` reads it in another process.
    pub fn snapshot(cell: *Cell, w: *std.Io.Writer) std.Io.Writer.Error!void {
        // A single image cannot represent another cell's outstanding calls or loans.
        if (cell.tree != null and cell.run.phase != .done) return error.WriteFailed;
        try cell.snapshotBranch(w);
    }

    /// The enclosing checkpoint must preserve every sibling, waiter and fuel loan together.
    pub fn snapshotBranch(cell: *Cell, w: *std.Io.Writer) std.Io.Writer.Error!void {
        if (cell.session and cell.run.phase == .failed) return error.WriteFailed;
        // Held answers live outside the heap, so no snapshot can carry them.
        if (cell.deferred.items.len != 0) return error.WriteFailed;
        if (cellrun.step(&cell.run, .snapshot) != .write) return error.WriteFailed;
        // The heap goes out up to its top, so garbage would travel too: a cell holding 20,000
        // small objects wrote 5.1 MB without a collection. A collection marks the whole realm,
        // 491,344 bytes, where a small cell leaves about 3 KB of garbage, so it runs only once
        // the heap above the realm passes `snapshot_collect_bytes`, which bounds the garbage.
        // A collection at a stop is one the run could have made itself, and on a collected heap
        // it moves nothing. The choice reads only the heap, so a thawed cell decides as the
        // writer did and writes its snapshot byte for byte. No native runs at a stop, and the
        // last native called is no root a snapshot carries, so it goes first: it kept 192 bytes
        // alive that the thawed cell's collection then freed.
        cell.vm.current_native = .undefined;
        assert(cell.vm.heap.top >= cell.vm.pinned);
        if (cell.vm.heap.top - cell.vm.pinned > snapshot_collect_bytes) js.gc.collect(cell.vm);
        try w.writeInt(u64, cell.run.slice, .little);
        const mode: u8 = (if (cell.session) session_bit else 0) | if (cell.vm.deterministic) deterministic_bit else 0;
        try w.writeByte(@backingInt(cell.run.phase) | mode);
        try w.writeByte(@backingInt(cell.run.stage));
        js.snapshot.write(cell.vm, cell.gpa, w, cell.all.template) catch return error.WriteFailed;
    }

    const session_bit: u8 = 0x80;
    /// A deterministic cell's snapshot sets this bit beside the phase, so a thaw keeps its clock.
    const deterministic_bit: u8 = 0x40;
    /// The bits of byte 8 that record the cell's mode, not its phase.
    const mode_bits: u8 = session_bit | deterministic_bit;

    /// Reject corrupt checkpoints with `InvalidSnapshot` and checkpoints that another build or
    /// base image wrote with `StaleSnapshot`.
    pub fn thaw(limits: Limits, bytes: []const u8) (Error || ThawError)!Cell {
        return restore(limits, bytes, false);
    }

    /// A session can also resume between two turns, with no pending report.
    pub fn thawSession(limits: Limits, bytes: []const u8) (Error || ThawError)!Cell {
        return restore(limits, bytes, true);
    }

    pub const ThawError = error{ InvalidSnapshot, StaleSnapshot };

    fn restore(limits: Limits, bytes: []const u8, session: bool) (Error || ThawError)!Cell {
        if (bytes.len < 10 or (bytes[8] & session_bit != 0) != session) return error.InvalidSnapshot;
        var cell = try create(limits, null, false);
        errdefer cell.close();
        cell.session = session;
        cell.run = .{
            .slice = std.mem.readInt(u64, bytes[0..8], .little),
            .phase = std.enums.fromInt(cellrun.Phase, bytes[8] & ~mode_bits) orelse return error.InvalidSnapshot,
            .stage = std.enums.fromInt(cellrun.Stage, bytes[9]) orelse return error.InvalidSnapshot,
        };
        const own = cell.vm.sources;
        const backing = if (comptime linux_host) populate else null;
        // A growable heap first grows to the snapshot's top, which the reader checks again.
        if (bytes.len >= 22) {
            const top = std.mem.readInt(u32, bytes[18..22], .little);
            if (!cell.vm.heap.expand(top)) return error.OutOfMemory;
        }
        js.snapshot.readPopulated(cell.vm, cell.buffersNow(), bytes[10..], backing) catch |err| switch (err) {
            error.BadSnapshot => return error.InvalidSnapshot,
            else => |other| return other,
        };
        // The bytes come from outside: the cell's stop must be the one the engine stopped at.
        const kind = cell.vm.paused.kind;
        const stage = cell.run.stage;
        const consistent = switch (cell.run.phase) {
            .paused, .blocked => switch (stage) {
                .none => false,
                .module, .resolve => kind == .call,
                .jobs => kind == .jobs,
            },
            .waiting, .done, .failed => kind == .none and stage == .none,
            .idle, .running => false,
        };
        if (!consistent) return error.InvalidSnapshot;
        if (!cell.rootsValid()) return error.InvalidSnapshot;
        if (session) {
            const vm = cell.vm;
            if (cell.run.phase == .failed) return error.InvalidSnapshot;
            if (cell.run.phase == .done and (vm.fp != 0 or vm.job_head != vm.job_len or cell.hasCalls()))
                return error.InvalidSnapshot;
        }
        // The sources point into `bytes`: the cell keeps its own copy of the cell's source, and
        // the realm's sources as `open` set them.
        const text = cell.vm.sources[2].text;
        cell.source = cell.gpa.dupe(u8, text) catch return error.OutOfMemory;
        cell.vm.sources = own;
        cell.vm.sources[1] = .{ .name = "<prelude>", .text = prelude };
        cell.vm.sources[2] = .{ .name = "<cell>", .text = cell.source };
        // The snapshot carries the seeded clock and generator. Only the mode needs restoring.
        const deterministic = bytes[8] & deterministic_bit != 0;
        cell.vm.deterministic = deterministic;
        cell.vm.clock = if (deterministic) null else wallClock;
        cell.vm.monotonic = if (deterministic) null else monotonicClock;
        cell.vm.compile_gpa = scratch;
        cell.vm.image_call = image_call;
        cell.vm.intl_source = limits.locales;
        return cell;
    }

    /// Whether the cell's roots in a thawed engine hold what the cell reads from them: the
    /// run's value once its module returned, the `__zc` object, no value in flight, and the
    /// prelude's slot array of 14 entries with its waiter map, whose fast call settles a
    /// promise.
    fn rootsValid(cell: *const Cell) bool {
        const vm = cell.vm;
        const roots = vm.extra_roots;
        const stopped = cell.run.phase == .paused or cell.run.phase == .blocked;
        const in_module = stopped and cell.run.stage == .module;
        if (!roots[0].isObject() and !(in_module and roots[0] == .undefined)) return false;
        if (!roots[1].isObject() or roots[2] != .undefined) return false;
        if (!roots[3].isObject() or vm.obj(roots[3]).class != .array) return false;
        const slot = vm.elements(roots[3]);
        if (slot.len != js.builtins.cell_slots or !slot[12].isObject() or vm.obj(slot[12]).class != .map) return false;
        // Only a blocked cell holds a blocked call's ID, a whole number the prelude issued.
        const host = slot[js.builtins.host_slot];
        if ((cell.run.phase == .blocked) != host.isNumber()) return false;
        if (host != .undefined and !host.isNumber()) return false;
        if (host.isNumber() and !(host.asNumber() >= 1 and host.asNumber() <= std.math.maxInt(u32) and
            @trunc(host.asNumber()) == host.asNumber())) return false;
        if (slot[0] == .undefined) return true;
        if (!slot[1].isString() or !slot[3].isObject()) return false;
        if (!slot[0].isNumber() or !(slot[0].asNumber() >= 1) or
            !(slot[0].asNumber() <= std.math.maxInt(u32)) or @trunc(slot[0].asNumber()) != slot[0].asNumber()) return false;
        if (vm.obj(slot[3]).class == .promise) return slot[2] == .undefined or slot[2].isString();
        if (!js.builtins.packed_calls or vm.obj(slot[3]).class != .array) return false;
        const pairs = vm.elements(slot[3]);
        if (pairs.len < 4 or pairs.len % 2 != 0 or pairs.len != vm.obj(slot[3]).b) return false;
        if (slot[0].asNumber() + @as(f64, @floatFromInt(pairs.len / 2 - 1)) > std.math.maxInt(u32)) return false;
        var count: u32 = 0;
        for (0..pairs.len / 2) |i| {
            const input = pairs[2 * i];
            const p = pairs[2 * i + 1];
            if (p == .undefined and input == .undefined and slot[4] == .true) continue;
            if (!input.isString() or !p.isObject() or vm.obj(p).class != .promise) return false;
            count += 1;
        }
        return count > 0 and slot[2] == Value.number(@floatFromInt(count));
    }

    /// Settles nested call `id` with the JSON value `json` and runs the cell until it finishes
    /// or waits again. A blocked cell continues only on its blocked call's answer. It holds
    /// an answer to any other call until it waits again, and reports no new effect for it.
    pub fn resolve(cell: *Cell, id: u32, json: []const u8, failed: bool) Error!State {
        if (cell.run.phase == .blocked) {
            if (!cell.blockedOn(id)) return cell.hold(id, json, failed);
            return cell.drain(try cell.answer(json, failed));
        }
        return cell.drain(try cell.settle(id, json, failed));
    }

    /// The most answers a blocked cell holds, one per call it can wait on.
    const max_deferred: u32 = 1 << 16;

    fn blockedOn(cell: *const Cell, id: u32) bool {
        assert(cell.run.phase == .blocked);
        const held = cell.vm.elements(cell.vm.extra_roots[3])[js.builtins.host_slot];
        assert(held.isNumber());
        return held.asNumber() == @as(f64, @floatFromInt(id));
    }

    fn hold(cell: *Cell, id: u32, json: []const u8, failed: bool) Error!State {
        assert(cell.run.phase == .blocked);
        if (cell.deferred.items.len >= max_deferred) return error.OutOfMemory;
        try cell.deferred.ensureUnusedCapacity(cell.gpa, 1);
        const copy = try cell.gpa.dupe(u8, json);
        cell.deferred.appendAssumeCapacity(.{ .id = id, .json = copy, .failed = failed });
        cell.simple = null;
        cell.report_bytes.clearRetainingCapacity();
        try cell.report_bytes.appendSlice(cell.gpa, "{\"calls\":[],\"output\":[]}");
        return .waiting;
    }

    /// Answers the blocked call: its envelope, `{"value":...}` or `{"message":...}`, waits in
    /// the host slot for the call that runs again, and the stage it blocked in continues.
    fn answer(cell: *Cell, json: []const u8, failed: bool) Error!State {
        const lent = cell.enter();
        defer cell.leave(lent);
        const engine = cell.vm;
        const plan = cellrun.step(&cell.run, .{ .resolve = cell.left() });
        assert(plan == .run);
        const key: []const u8 = if (failed) "{\"message\":" else "{\"value\":";
        const envelope = try std.mem.concat(cell.gpa, u8, &.{ key, json, "}" });
        defer cell.gpa.free(envelope);
        const text = cell.heapString(envelope) orelse return cell.after(.out_of_memory);
        engine.extra_roots[2] = text;
        defer engine.extra_roots[2] = .undefined;
        var attempt: u32 = 0;
        var retry: js.gc.Retry = .{};
        const held = while (attempt < 2) : (attempt += 1) {
            break engine.newArray(1) catch {
                collectFor(engine, &attempt, &retry);
                continue;
            };
        } else return cell.after(.out_of_memory);
        engine.elementsMut(held)[0] = engine.extra_roots[2];
        engine.elementsMut(engine.extra_roots[3])[js.builtins.host_slot] = held;
        cell.setFuel(plan);
        cell.unknown = false;
        return cell.after(js.proceed(engine));
    }

    /// Settles the answers a blocked cell held, in arrival order, while the cell waits. A call
    /// that no longer waits, such as a cleared timer, takes no answer. The last stop reports
    /// every effect since the block.
    fn drain(cell: *Cell, first: State) Error!State {
        var state = first;
        var count = cell.deferred.items.len;
        while (count > 0 and state == .waiting and cell.run.phase == .waiting) : (count -= 1) {
            const item = cell.deferred.orderedRemove(0);
            defer cell.gpa.free(item.json);
            state = cell.settle(item.id, item.json, item.failed) catch |err| switch (err) {
                error.UnknownCall => .waiting,
                else => return err,
            };
        }
        if (cell.quiet and state == .waiting and cell.run.phase == .waiting) {
            if (!cell.writeReport(null)) return cell.fail(.memory);
        }
        assert(cell.deferred.items.len == 0 or cell.run.phase != .waiting);
        return state;
    }

    fn settle(cell: *Cell, id: u32, json: []const u8, failed: bool) Error!State {
        const lent = cell.enter();
        defer cell.leave(lent);
        const engine = cell.vm;
        const plan = cellrun.step(&cell.run, .{ .resolve = cell.left() });
        if (plan == .refused) return error.UnknownCall;
        const value = cell.parseValue(json) orelse return cell.after(.out_of_memory);
        engine.extra_roots[2] = value;
        defer engine.extra_roots[2] = .undefined;
        var attempt: u32 = 0;
        while (!failed and engine.extra_roots[3].isObject() and attempt < 2) : (attempt += 1) {
            const slot = engine.elementsMut(engine.extra_roots[3]);
            const pair = if (js.builtins.packed_calls and slot[2].isNumber() and slot[0] != .undefined) blk: {
                const pairs = engine.elementsMut(slot[3]);
                const offset = @as(f64, @floatFromInt(id)) - slot[0].asNumber();
                if (offset < 0 or offset >= @as(f64, @floatFromInt(pairs.len / 2))) break;
                const at: u32 = @intFromFloat(offset);
                if (pairs[at * 2 + 1] == .undefined) break;
                break :blk pairs[at * 2 ..][0..2];
            } else null;
            if (pair == null and slot[0] != Value.number(@floatFromInt(id))) break;
            const promise = if (pair) |entry| entry[1] else slot[3];
            js.promise.resolve(engine, promise, engine.extra_roots[2]) catch |err| switch (err) {
                error.NeedGc => {
                    js.gc.collect(engine);
                    continue;
                },
                error.NeedJs, error.NeedHost => break,
                error.Throw => return cell.after(.{ .threw = engine.exception }),
            };
            if (pair != null and slot[2].asNumber() > 1) {
                @memset(pair.?, .undefined);
                slot[2] = Value.number(slot[2].asNumber() - 1);
            } else @memset(slot[0..5], .undefined);
            cell.setFuel(plan);
            cell.unknown = false;
            return cell.after(.{ .value = .true });
        }
        const resolve_fn = cell.zcMethod("resolve") orelse return cell.after(.out_of_memory);
        const args = [_]Value{ Value.number(@floatFromInt(id)), engine.extra_roots[2], Value.boolean(failed) };
        cell.setFuel(plan);
        cell.unknown = false;
        const state = cell.after(js.call(engine, resolve_fn, engine.extra_roots[1], &args));
        if (cell.unknown) return error.UnknownCall;
        return state;
    }

    /// The value of the JSON text `json` on the heap, collecting once when the heap is full.
    fn parseValue(cell: *Cell, json: []const u8) ?Value {
        const engine = cell.vm;
        var attempt: u32 = 0;
        var retry: js.gc.Retry = .{};
        while (attempt < 2) : (attempt += 1) {
            if (!is_wasm or @import("builtin").mode == .fast) {
                if (js.json.integerRecord(engine, json) catch null) |record| return record;
            }
            const text = engine.heap.utf8(json) catch {
                collectFor(engine, &attempt, &retry);
                continue;
            };
            return js.json.parse(engine, text) catch |err| switch (err) {
                error.NeedGc => {
                    collectFor(engine, &attempt, &retry);
                    continue;
                },
                error.Throw, error.NeedJs, error.NeedHost => null,
            };
        }
        return null;
    }

    /// `__zc[name]`, collecting once when the heap is full.
    fn zcMethod(cell: *Cell, name: []const u8) ?Value {
        const engine = cell.vm;
        var attempt: u32 = 0;
        var retry: js.gc.Retry = .{};
        while (attempt < 2) : (attempt += 1) {
            const k = engine.key(name) catch {
                collectFor(engine, &attempt, &retry);
                continue;
            };
            const f = js.vm.getProp(engine, engine.extra_roots[1], k) catch |err| switch (err) {
                error.NeedGc => {
                    collectFor(engine, &attempt, &retry);
                    continue;
                },
                error.Throw, error.NeedJs, error.NeedHost => return null,
            };
            // A thawed `__zc` comes from outside, so its method may be any value.
            return if (js.vm.isCallable(engine, f)) f else null;
        }
        return null;
    }

    /// Sets the report to every call the cell waits on (`__zc.waiting()`), for a host that thawed
    /// the cell and lost the reports before its snapshot. False when the cell does not wait or
    /// the report cannot be written. It runs JavaScript, so a snapshot after it differs from the
    /// one the cell thawed from.
    pub fn writeWaiting(cell: *Cell) bool {
        if (cell.run.phase != .waiting and cell.run.phase != .blocked) return false;
        const engine = cell.vm;
        // The report is the host's own work, which counts against no budget.
        const fuel = engine.fuel;
        engine.fuel = std.math.maxInt(u64);
        defer engine.fuel = fuel;
        const f = cell.zcMethod("waiting") orelse return false;
        const r = js.call(engine, f, engine.extra_roots[1], &.{});
        if (r != .value or !r.value.isString()) return false;
        // A blocked cell's stopped frames stay below the report's.
        assert(engine.fp == 0 or cell.run.phase == .blocked);
        return cell.copyOut(r.value.payload());
    }

    /// JSON of the last `start` or `resolve`, as `cell.zig` documents. Owned by the cell.
    pub fn report(cell: *const Cell) []const u8 {
        return cell.report_bytes.items;
    }

    fn global(cell: *Cell, name: []const u8) js.vm.Error!Value {
        const engine = cell.vm;
        // The key's allocation retries after one collection, so a seeded failure during boot
        // meets a retry. A full heap still fails the second attempt.
        const key = engine.key(name) catch |err| key: {
            if (err != error.NeedGc) return err;
            js.gc.collect(engine);
            break :key try engine.key(name);
        };
        return js.vm.getProp(engine, Value.object(engine.realm.global), key);
    }

    fn preludeArgs(cell: *Cell) js.vm.Error![7]Value {
        const engine = cell.vm;
        assert(engine.fp == 0);
        assert(engine.extra_roots[3] == .undefined);
        engine.extra_roots[3] = try engine.newArray(js.builtins.cell_slots);
        return .{
            Value.object(engine.realm.global),
            try js.builtins.newNative(engine, js.builtins.nativeId("__intrinsics.exit")),
            engine.extra_roots[3],
            try js.builtins.newNative(engine, js.builtins.nativeId("__intrinsics.cellCall")),
            try js.builtins.newNative(engine, js.builtins.nativeId("__intrinsics.cellSettle")),
            if (engine.realm.modules == 0) .undefined else Value.object(engine.realm.modules),
            try js.builtins.newNative(engine, js.builtins.nativeId("__intrinsics.cellHolds")),
        };
    }

    /// Sets the report from `__zc.report()`, with `error` added last when `error_text` is given,
    /// as `cell.c` adds it. The error text is escaped before the report runs, since running it
    /// may move the string.
    fn writeReport(cell: *Cell, error_text: ?Value) bool {
        var error_json: std.ArrayList(u8) = .empty;
        defer error_json.deinit(cell.gpa);
        const e = error_text orelse return cell.writeReportJson(null);
        escapeJson(cell.gpa, &cell.vm.heap, e.payload(), &error_json) catch return false;
        assert(error_json.items.len >= 2);
        return cell.writeReportJson(error_json.items);
    }

    /// Writes the report with `error_json`, an encoded JSON string, as its error.
    fn writeReportJson(cell: *Cell, error_json: ?[]const u8) bool {
        cell.simple = null;
        cell.quiet = false;
        const engine = cell.vm;
        // The report is the host's own work, which counts against no budget.
        const fuel = engine.fuel;
        engine.fuel = std.math.maxInt(u64);
        defer engine.fuel = fuel;
        const reported = cell.runReport(error_json == null);
        const json = error_json orelse return reported;
        assert(json[0] == '"');
        if (!reported) {
            cell.report_bytes.clearRetainingCapacity();
            cell.report_bytes.appendSlice(cell.gpa, "{}") catch return false;
        }
        const items = cell.report_bytes.items;
        assert(items[items.len - 1] == '}');
        cell.report_bytes.items.len -= 1;
        const key: []const u8 = if (items.len > 2) ",\"error\":" else "\"error\":";
        const out = &cell.report_bytes;
        out.ensureUnusedCapacity(cell.gpa, key.len + json.len + 1) catch return false;
        out.appendSliceAssumeCapacity(key);
        out.appendSliceAssumeCapacity(json);
        out.appendAssumeCapacity('}');
        return true;
    }

    const Simple = struct {
        id: ?u32 = null,
        key: []const u8 = "",
        text: []const u8 = "",
        pairs: []const Value = &.{},

        /// The indexed input borrows the heap until the next step, just like `text`.
        pub fn input(effect: Simple, cell: *Cell, i: u32) []const u8 {
            if (effect.pairs.len == 0) return effect.text;
            assert(i < effect.pairs.len / 2);
            return cell.vm.heap.narrow(effect.pairs[2 * i].payload());
        }
    };

    // ASCII strings have the same bytes in the heap and the decoded report. Other strings
    // still go through the wire reader for conversion and surrogate handling.
    fn ascii(cell: *Cell, value: Value) ?[]const u8 {
        const heap = &cell.vm.heap;
        if (!value.isString() or heap.strWide(value.payload())) return null;
        const bytes = heap.narrow(value.payload());
        for (bytes) |b| if (!std.ascii.isAscii(b)) return null;
        return bytes;
    }

    fn singleEffect(cell: *Cell, slot: []const Value) ?Simple {
        const call = slot[0] != .undefined and slot[4] != .true;
        const store = slot[6] != .undefined;
        if (!call and !store) return .{};
        if (call and store) return null;
        if (call and slot[0].asNumber() > std.math.maxInt(u32)) return null;
        return .{
            .id = if (call) @intFromFloat(slot[0].asNumber()) else null,
            .key = cell.ascii(slot[if (call) 1 else 6]) orelse return null,
            .text = cell.ascii(slot[if (call) 2 else 7]) orelse return null,
        };
    }

    // Match JSON.stringify's field order without building temporary JS objects.
    fn simpleReport(cell: *Cell, slot: []Value) !void {
        const out = &cell.report_bytes;
        const gpa = cell.gpa;
        const heap = &cell.vm.heap;
        out.clearRetainingCapacity();
        try out.appendSlice(gpa, "{\"calls\":[");
        if (slot[0] != .undefined and slot[4] != .true) {
            try out.appendSlice(gpa, "{\"id\":");
            var digits: [20]u8 = undefined;
            const id: u64 = @intFromFloat(slot[0].asNumber());
            try out.appendSlice(gpa, digits[0..std.fmt.printInt(&digits, id, 10, .lower, .{})]);
            try out.appendSlice(gpa, ",\"input\":");
            if (slot[2] == .undefined) {
                try out.appendSlice(gpa, "\"null\",\"omitted\":true");
            } else try escapeJson(gpa, heap, slot[2].payload(), out);
            try out.appendSlice(gpa, ",\"tool\":");
            try escapeJson(gpa, heap, slot[1].payload(), out);
            try out.append(gpa, '}');
            slot[4] = .true;
        }
        try out.appendSlice(gpa, "],\"output\":[]");
        if (slot[6] != .undefined) {
            try out.appendSlice(gpa, ",\"stores\":[{\"key\":");
            try escapeJson(gpa, heap, slot[6].payload(), out);
            try out.appendSlice(gpa, ",\"value\":");
            try escapeJson(gpa, heap, slot[7].payload(), out);
            try out.appendSlice(gpa, "}]");
            @memset(slot[6..8], .undefined);
        }
        try out.append(gpa, '}');
    }

    // Only one new effect can omit the order vector. Error reports need the object envelope.
    fn tupleReport(cell: *Cell, slot: []Value, call: bool) !void {
        const out = &cell.report_bytes;
        const heap = &cell.vm.heap;
        assert(tuple_reports);
        assert(slot[5] != .true);
        out.clearRetainingCapacity();
        try out.append(cell.gpa, '[');
        if (call) try out.print(cell.gpa, "{d},", .{@as(u64, @intFromFloat(slot[0].asNumber()))});
        try escapeJson(cell.gpa, heap, slot[if (call) 1 else 6].payload(), out);
        try out.append(cell.gpa, ',');
        var aw: std.Io.Writer.Allocating = .fromArrayList(cell.gpa, out);
        defer out.* = aw.toArrayList();
        try heap.writeUtf8(slot[if (call) 2 else 7].payload(), &aw.writer);
        try aw.writer.writeByte(']');
        if (call) slot[4] = .true else @memset(slot[6..8], .undefined);
    }

    // Preserve the full ordered envelope, including its byte limit. No mixed effects
    // can enter this path. Each pair stays rooted until its answer arrives.
    fn batchReport(cell: *Cell, slot: []Value) !void {
        const pairs = cell.vm.elements(slot[3]);
        const out = &cell.report_bytes;
        const heap = &cell.vm.heap;
        const gpa = cell.gpa;
        const first: u64 = @intFromFloat(slot[0].asNumber());
        assert(pairs.len >= 4);
        assert(slot[4] == .false);
        const key = cell.ascii(slot[1]);
        var direct = key != null and first + pairs.len / 2 - 1 <= std.math.maxInt(u32);
        out.clearRetainingCapacity();
        try out.appendSlice(gpa, "{\"calls\":[");
        for (0..pairs.len / 2) |i| {
            if (i != 0) try out.append(gpa, ',');
            try out.print(gpa, "{{\"id\":{d},\"input\":", .{first + i});
            if (direct and cell.ascii(pairs[i * 2]) == null) direct = false;
            try escapeJson(gpa, heap, pairs[i * 2].payload(), out);
            try out.appendSlice(gpa, ",\"tool\":");
            try escapeJson(gpa, heap, slot[1].payload(), out);
            try out.append(gpa, '}');
        }
        try out.appendSlice(gpa, "],\"output\":[],\"order\":\"");
        try out.appendNTimes(gpa, 'c', pairs.len / 2);
        try out.appendSlice(gpa, "\"}");
        if (direct) cell.simple = .{ .id = @intCast(first), .key = key.?, .pairs = pairs };
        slot[4] = .true;
    }

    /// Runs `__zc.report()` and copies its text out. False when there is no report to read.
    fn runReport(cell: *Cell, success: bool) bool {
        const engine = cell.vm;
        if (engine.extra_roots[1] == .undefined) return false;
        if (engine.extra_roots[3].isObject()) {
            const slot = engine.elementsMut(engine.extra_roots[3]);
            if (slot[5] != .true and (slot[6] == .undefined or (slot[6].isString() and slot[7].isString()))) {
                const call = slot[0] != .undefined and slot[4] != .true;
                const store = slot[6] != .undefined;
                if (js.builtins.packed_calls and call and slot[2].isNumber()) {
                    if (!store) {
                        cell.batchReport(slot) catch return false;
                        if (!success) cell.simple = null;
                        return true;
                    }
                    // A store after the last call requires the full event order.
                    return cell.preludeReport();
                }
                // The compact tuple cannot express an omitted argument.
                if (tuple_reports and success and call != store and (!call or slot[2] != .undefined)) {
                    cell.tupleReport(slot, call) catch return false;
                } else {
                    if (success and reuse_modules) cell.simple = cell.singleEffect(slot);
                    cell.simpleReport(slot) catch return false;
                }
                return true;
            }
        }
        return cell.preludeReport();
    }

    fn preludeReport(cell: *Cell) bool {
        const engine = cell.vm;
        const f = cell.zcMethod("report") orelse return false;
        const r = js.call(engine, f, engine.extra_roots[1], &.{});
        if (r != .value or !r.value.isString()) return false;
        return cell.copyOut(r.value.payload());
    }

    fn copyOut(cell: *Cell, s: u32) bool {
        cell.simple = null;
        cell.report_bytes.clearRetainingCapacity();
        var aw: std.Io.Writer.Allocating = .fromArrayList(cell.gpa, &cell.report_bytes);
        cell.vm.heap.writeUtf8(s, &aw.writer) catch return false;
        cell.report_bytes = aw.toArrayList();
        return true;
    }

    /// Fails the cell with exception `e`: its string form and, for an Error, its stack.
    fn failWith(cell: *Cell, e: Value) State {
        const engine = cell.vm;
        if (e == Value.object(engine.realm.oom) or
            (e.isObject() and engine.obj(e).class == .err and engine.obj(e).a == 1))
            cell.limit = .memory;
        const saved = engine.fuel;
        engine.fuel = std.math.maxInt(u64);
        defer engine.fuel = saved;
        engine.extra_roots[2] = e;
        defer engine.extra_roots[2] = .undefined;
        var attempt: u32 = 0;
        var retry: js.gc.Retry = .{};
        const text = while (attempt < 2) : (attempt += 1) {
            break errorText(engine, engine.extra_roots[2]) catch {
                collectFor(engine, &attempt, &retry);
                continue;
            };
        } else return cell.fail(.memory);
        if (!cell.writeReport(Value.string(text))) return cell.fail(.memory);
        return .failed;
    }

    fn syntaxError(cell: *Cell, source: []const u8, d: js.compiler.Diagnostic) State {
        const engine = cell.vm;
        const pos = Vm.position(source, d.at);
        var buf: [512]u8 = undefined;
        const text = if (d.bare)
            std.fmt.bufPrint(&buf, "{s}: {s}", .{ d.name, d.message }) catch "SyntaxError"
        else
            std.fmt.bufPrint(&buf, "SyntaxError: {s}\n    at <cell>:{d}:{d}\n", .{ d.message, pos.line, pos.col }) catch "SyntaxError";
        const s = engine.heap.utf8(text) catch return cell.fail(.memory);
        if (!cell.writeReport(Value.string(s))) return cell.fail(.memory);
        return .failed;
    }

    /// A heap string of `text`. A growable heap starts small, so it collects and grows once
    /// to make room. Returns null when the heap has no room.
    fn heapString(cell: *Cell, text: []const u8) ?Value {
        const engine = cell.vm;
        if (engine.heap.utf8(text)) |s| return Value.string(s) else |_| {}
        if (engine.heap.growth.grow == null) return null;
        js.gc.collect(engine);
        assert(engine.heap.need == 0);
        const s = engine.heap.utf8(text) catch return null;
        return Value.string(s);
    }

    fn fail(cell: *Cell, comptime cause: enum { fuel, memory, exited, image, runtime }) State {
        const message = switch (cause) {
            .fuel => "the cell ran past its step budget",
            .memory => "out of memory",
            .exited => "the session exited",
            .image => "missing setup image",
            .runtime => "runtime initialization failed",
        };
        return cell.failure(switch (cause) {
            .fuel => .fuel,
            .memory => .memory,
            else => .none,
        }, "{\"error\":\"" ++ message ++ "\"}");
    }

    /// Ends a run at its step budget. The report keeps the effects the run made before the stop.
    /// The message never enters the guest heap, so a full heap cannot drop those effects.
    fn failFuel(cell: *Cell) State {
        if (!cell.writeReportJson("\"the cell ran past its step budget\"")) return cell.fail(.fuel);
        if (cell.session) cell.run.phase = .failed;
        cell.limit = .fuel;
        assert(cell.report_bytes.items.len != 0);
        return .failed;
    }

    fn failure(cell: *Cell, limit: Limit, report_json: []const u8) State {
        if (cell.session) cell.run.phase = .failed;
        cell.limit = limit;
        cell.simple = null;
        cell.report_bytes.clearRetainingCapacity();
        cell.report_bytes.appendSlice(cell.gpa, report_json) catch {};
        return .failed;
    }
};

/// Exception text for a failed cell: `String(e)`, then its stack.
fn errorText(engine: *Vm, e: Value) js.vm.Error!u32 {
    const head = try js.vm.toStr(engine, e);
    if (!e.isObject() or engine.obj(e).class != .err) return head;
    const stack = switch (try js.vm.lookup(engine, e, try engine.key("stack"))) {
        .value => |v| v,
        // The getter on `Error.prototype` reads the stack the error keeps, and no native
        // runs a getter written in JavaScript.
        .accessor => engine.obj(e).value,
        .proxy => .undefined,
    };
    if (!stack.isString() or engine.heap.strLen(stack.payload()) == 0) return head;
    return engine.heap.concat(try engine.heap.concat(head, try engine.key("\n")), stack.payload());
}

/// Writes string `s` as a JSON string, as `JSON.stringify` writes it: lone surrogates and
/// control characters as lowercase `\u` escapes.
fn escapeJson(gpa: std.mem.Allocator, heap: *js.heap.Heap, s: u32, out: *std.ArrayList(u8)) !void {
    const n = heap.strLen(s);
    try out.append(gpa, '"');
    var i: u32 = 0;
    while (i < n) : (i += 1) {
        const u = heap.unit(s, i);
        switch (u) {
            '"' => try out.appendSlice(gpa, "\\\""),
            '\\' => try out.appendSlice(gpa, "\\\\"),
            '\n' => try out.appendSlice(gpa, "\\n"),
            '\r' => try out.appendSlice(gpa, "\\r"),
            '\t' => try out.appendSlice(gpa, "\\t"),
            0x08 => try out.appendSlice(gpa, "\\b"),
            0x0C => try out.appendSlice(gpa, "\\f"),
            else => {
                var cp: u21 = u;
                if (u < 32 or (u >= 0xD800 and u < 0xE000)) {
                    const next = if (i + 1 < n) heap.unit(s, i + 1) else 0;
                    if (u < 0xD800 or u >= 0xDC00 or next < 0xDC00 or next >= 0xE000) {
                        var escape: [6]u8 = undefined;
                        _ = std.fmt.bufPrint(&escape, "\\u{x:0>4}", .{u}) catch unreachable;
                        try out.appendSlice(gpa, &escape);
                        continue;
                    }
                    cp = 0x10000 + ((cp - 0xD800) << 10) + (next - 0xDC00);
                    i += 1;
                }
                var buf: [4]u8 = undefined;
                const len = std.unicode.utf8Encode(cp, &buf) catch unreachable;
                try out.appendSlice(gpa, buf[0..len]);
            },
        }
    }
    try out.append(gpa, '"');
    assert(out.items.len >= 2);
}
