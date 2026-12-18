//! The fuzz target of `Cell.thaw` over forged checkpoint bytes. A cell's snapshot ends in an
//! unkeyed Wyhash, so anyone can edit it and write a fresh sum. The target edits a real
//! snapshot of a cell waiting on a nested call with a pending promise, repairs the sum, thaws
//! it, and continues the cell: it settles each call it can and runs every slice.
//!
//! The property: a forged snapshot is refused, or the cell it thaws runs to a stop without a
//! panic, a failed assertion, or a safety-check trap. `zig build test-corpora` runs the corpus
//! once, and `zig build fuzz-thaw --fuzz=N` searches.
const std = @import("std");
const testing = std.testing;
const backend = @import("cell");
const js = @import("js");

const limits: backend.Limits = .{
    .memory_bytes = 4 << 20,
    .max_checks = 200_000,
    .seed = 1,
    .slice = 20_000,
};
/// The seed of the checksum at the end of an engine snapshot (`src/snapshot.zig`).
const checksum_seed: u64 = 0x7a6a73;
/// The bytes of a cell snapshot before its engine snapshot: the slice, phase and stage.
const head = 10;

const Context = struct {
    snapshot: []const u8,
    edited: []u8,
};

fn record(gpa: std.mem.Allocator) ![]u8 {
    var cell = try backend.Cell.open(limits);
    defer cell.close();
    const source =
        \\const order = { items: [1, 'two', { three: 3 }], tags: new Set(['a']) };
        \\const ready = new Promise((r) => { globalThis.settle = r });
        \\ready.then((x) => order.items.push(x));
        \\Promise.resolve(4).then((x) => x * 2);
        \\const n = await tools.first(order.items.length);
        \\settle(n);
        \\text(String(await ready) + order.items.length + await tools.second(n));
    ;
    try testing.expectEqual(backend.State.waiting, cell.start(backend.empty_context, source));
    var out: std.Io.Writer.Allocating = .init(gpa);
    errdefer out.deinit();
    try cell.snapshot(&out.writer);
    return out.toOwnedSlice();
}

/// Settles any call the cell waits on and continues each slice, for a bounded number of stops.
fn drive(cell: *backend.Cell, first: backend.State) !void {
    var state = first;
    var stops: u32 = 0;
    while (stops < 64) : (stops += 1) {
        state = switch (state) {
            .done, .failed => return,
            .paused => try cell.proceed(),
            .waiting => settled: {
                var id: u32 = 1;
                while (id <= 4) : (id += 1) {
                    const next = cell.resolve(id, "20", false) catch |err| switch (err) {
                        error.UnknownCall => continue,
                        else => return err,
                    };
                    break :settled next;
                }
                return;
            },
        };
    }
}

fn fuzzOne(context: Context, smith: *testing.Smith) anyerror!void { // tidy: vtable
    const base = context.snapshot;
    const edited = context.edited[0..base.len];
    @memcpy(edited, base);
    const body_end = base.len - 8;
    // One to four edits inside the engine snapshot: a byte, a little-endian word, or a step.
    const edits = smith.valueRangeAtMost(u8, 1, 4);
    var k: u8 = 0;
    while (k < edits) : (k += 1) {
        const at = smith.valueRangeLessThan(u32, head, @intCast(body_end));
        switch (smith.valueRangeAtMost(u8, 0, 3)) {
            0 => edited[at] = smith.value(u8),
            1 => if (at + 4 <= body_end) {
                const words = [_]u32{ 0, 1, 0xffffffff, 0x80000000, 16, smith.value(u32) };
                const word = words[smith.valueRangeLessThan(u8, 0, words.len)];
                std.mem.writeInt(u32, edited[at..][0..4], word, .little);
            },
            2 => edited[at] +%= 1,
            else => edited[at] -%= 1,
        }
    }
    const sum = std.hash.Wyhash.hash(checksum_seed, edited[head..body_end]);
    std.mem.writeInt(u64, edited[body_end..][0..8], sum, .little);
    var cell = backend.Cell.thaw(limits, edited) catch |err| switch (err) {
        error.InvalidSnapshot, error.StaleSnapshot, error.OutOfMemory => return,
        else => return err,
    };
    defer cell.close();
    try drive(&cell, .waiting);
}

/// A corpus entry as `fuzzOne` reads it: one edit of `kind` at `at`, with `byte`.
fn entry(comptime at: u32, comptime kind: u8, comptime byte: u8) *const [7]u8 {
    const where = comptime std.mem.toBytes(std.mem.nativeToLittle(u32, at));
    const bytes = comptime [_]u8{1} ++ where ++ [_]u8{ kind, byte };
    return &bytes;
}

const Root = enum { job_len, job_tag, zc, slot, realm_js, realm_kind, native };

/// Breaks one root of a thawed engine that the cell or the engine reads without a check.
fn plant(vm: *js.vm.Vm, root: Root) void {
    const Value = js.heap.Value;
    switch (root) {
        // A count past the queue's cell, which `reserveJobs` multiplies.
        .job_len => vm.job_len = 0xffff_fff0,
        // A queued job whose tag `runJob` cannot read, in a queue cell of its own.
        .job_tag => {
            vm.jobs = vm.realm.performance;
            vm.job_len = 1;
        },
        // `__zc`, whose methods the cell calls.
        .zc => vm.extra_roots[1] = Value.number(1),
        // The prelude's slot array, which the cell indexes.
        .slot => vm.extra_roots[3] = Value.number(2),
        // The slow paths' object, read as an object by every native that falls back.
        .realm_js => vm.realm.js = vm.realm.str_empty,
        // A prototype that names a string cell.
        .realm_kind => vm.realm.array = vm.realm.str_return,
        // A realm record that names an object, which `selectRealm` reads as raw slots.
        .native => vm.realm.primary = vm.realm.global,
    }
}

test "fuzz: a forged cell snapshot is refused or thaws into a cell that runs safely" {
    const gpa = testing.allocator;
    const snapshot = try record(gpa);
    defer gpa.free(snapshot);
    // The unedited snapshot thaws and finishes.
    var cell = try backend.Cell.thaw(limits, snapshot);
    try drive(&cell, .waiting);
    cell.close();
    // Each broken root goes into a fresh snapshot with its checksum, which thaw refuses.
    for (std.enums.values(Root)) |root| {
        var source = try backend.Cell.thaw(limits, snapshot);
        defer source.close();
        plant(source.vm, root);
        var out: std.Io.Writer.Allocating = .init(gpa);
        defer out.deinit();
        try source.snapshot(&out.writer);
        try testing.expectError(error.InvalidSnapshot, backend.Cell.thaw(limits, out.written()));
    }
    const edited = try gpa.alloc(u8, snapshot.len);
    defer gpa.free(edited);
    try testing.fuzz(Context{ .snapshot = snapshot, .edited = edited }, fuzzOne, .{ .corpus = &.{
        entry(30, 1, 0),
        entry(60, 0, 0xff),
        entry(200, 1, 0),
        entry(400, 2, 0),
    } });
}
