//! Forges cell snapshots from seeds, as `fuzzOne` of tests/thaw_fuzz.zig does from the fuzzer's
//! bytes: one to four edits of a waiting cell's snapshot and a fresh checksum. Each forgery is
//! thawed and, when it opens, run until it stops. Built on record.zig, so `conform --replay`
//! compares what each engine does with it. A forged program that stops the Zig engine on an
//! assertion leaves no record.
//!
//! forge [FIRST] [COUNT]
const std = @import("std");
const backend = @import("cell");

const limits: backend.Limits = .{ .memory_bytes = 4 << 20, .max_checks = 200_000, .seed = 1, .slice = 20_000 };
const checksum_seed: u64 = 0x7a6a73;
const head = 10;

const source =
    \\const order = { items: [1, 'two', { three: 3 }], tags: new Set(['a']), at: new Map([[1, /b+/g]]) };
    \\const ready = new Promise((r) => { globalThis.settle = r });
    \\ready.then((x) => order.items.push(x));
    \\function* count() { try { yield 1; yield 2 } finally { order.tags.add('b') } }
    \\const gen = count(), bytes = new Uint8Array([1, 2, 3]);
    \\gen.next();
    \\class Box { #v = 1; get v() { return this.#v } }
    \\const box = new Box(), big = 2n ** 70n;
    \\const n = await tools.first(order.items.length);
    \\settle(n);
    \\text(String(await ready) + order.items.length + await tools.second(n));
    \\text([...gen].length + box.v + String(big) + bytes.join() + 'abb'.replace(order.at.get(1), ''));
;

fn drive(cell: *backend.Cell) !void {
    var state: backend.State = .waiting;
    for (0..64) |_| {
        state = switch (state) {
            .done, .failed => return,
            .paused => try cell.proceed(),
            .waiting => for (1..5) |id| {
                break cell.resolve(@intCast(id), "20", false) catch |err| switch (err) {
                    error.UnknownCall => continue,
                    else => return err,
                };
            } else return,
        };
    }
}

pub fn main(init: std.process.Init) !void {
    const gpa = init.arena.allocator();
    const args = try init.minimal.args.toSlice(gpa);
    const first = if (args.len > 1) try std.fmt.parseInt(u64, args[1], 10) else 0;
    const count = if (args.len > 2) try std.fmt.parseInt(u64, args[2], 10) else 1000;
    var cell = try backend.Cell.open(limits);
    if (cell.start(backend.empty_context, source) != .waiting) return error.Diverged;
    var out: std.Io.Writer.Allocating = .init(gpa);
    try cell.snapshot(&out.writer);
    cell.close();
    const base = out.written();
    const edited = try gpa.alloc(u8, base.len);
    const end = base.len - 8;
    var opened: u64 = 0;
    var crashed: u64 = 0;
    for (first..first + count) |seed| {
        var prng: std.Random.DefaultPrng = .init(seed);
        const rng = prng.random();
        @memcpy(edited, base);
        for (0..rng.intRangeAtMost(u32, 1, 4)) |_| {
            const at = rng.intRangeLessThan(u32, head, @intCast(end));
            switch (rng.uintLessThan(u32, 4)) {
                0 => edited[at] = rng.int(u8),
                1 => if (at + 4 <= end) {
                    const words = [_]u32{ 0, 1, 0xffffffff, 0x80000000, 16, rng.int(u32) };
                    std.mem.writeInt(u32, edited[at..][0..4], words[rng.uintLessThan(u32, words.len)], .little);
                },
                2 => edited[at] +%= 1,
                else => edited[at] -%= 1,
            }
        }
        std.mem.writeInt(u64, edited[end..][0..8], std.hash.Wyhash.hash(checksum_seed, edited[head..end]), .little);
        // A child runs the forgery, so one that crashes the Zig engine ends only its own run.
        backend.flush();
        backend.skipId();
        const pid = std.os.linux.fork();
        if (pid != 0) {
            var status: i32 = 0;
            _ = std.os.linux.waitpid(@intCast(pid), &status, 0);
            if (status & 0x7f != 0) {
                crashed += 1;
                std.debug.print("seed {d} crashes Zig\n", .{seed});
            } else opened += @intFromBool(status != 0);
            continue;
        }
        var forged = backend.Cell.thaw(limits, edited) catch |err| switch (err) {
            error.InvalidSnapshot, error.StaleSnapshot, error.OutOfMemory => std.process.exit(0),
            else => return err,
        };
        try drive(&forged);
        forged.close();
        std.process.exit(1);
    }
    std.debug.print("forge: {d} snapshots from seed {d}, {d} opened, {d} crashed Zig\n", .{ count, first, opened, crashed });
}
