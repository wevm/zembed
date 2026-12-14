//! Run the private volume transcript from tests/sdk/os.ts without an interpreter.
const std = @import("std");
const sdk = @import("sdk");
const expect = std.testing.expect;
const expectError = std.testing.expectError;
const equal = std.testing.expectEqualStrings;

pub fn main(init: std.process.Init) !void {
    try checkEdits(init);
    try checkReserved(init);
    try checkReplacement(init);
    try checkChanges(init);
    try transcript(init);
    for (0..64) |seed| {
        errdefer std.debug.print("files seed {d}\n", .{seed});
        try simulate(init, seed, null);
        var store = try sdk.stores.memory(init.gpa, init.io);
        defer store.deinit();
        try simulate(init, seed, &store);
    }
    try std.Io.File.stdout().writeStreamingAll(init.io, "A -> AB -> XB -> A, lines: A / X\n");
}

fn transcript(init: std.process.Init) !void {
    var os = try sdk.Os.createLite(init.gpa, init.io, .{
        .files = &.{.{ .path = "/work/a", .data = "猫\n19\n" }},
        .programs = &.{sdk.fs()},
    });
    defer os.deinit();
    const reader = try os.scope(.{ .permissions = .{ .read = &.{"/work"} } });
    const arena = init.arena.allocator();
    const hits = try reader.fs.grep(.{ .arena = arena, .path = "/work", .text = "19" });
    try expect(hits.matches.len == 1);
    const hit = hits.matches[0];
    var buf: [32]u8 = undefined;
    const original = try reader.fs.readText(.{ .path = hit.path, .buffer = &buf });
    const result = try os.fs.applyPatch(.{
        .arena = arena,
        .if_version = original.file.version,
        .patch = "--- a/a\n+++ b/a\n@@ -1 +1 @@\n-猫\n+X\n@@ -2 +2 @@\n-20\n+21\n",
        .path = "/work",
    });
    const denied = if (reader.fs.rm(.{ .path = hit.path })) false else |err| switch (err) {
        error.Denied => true,
        else => return err,
    };
    const file = try reader.fs.open(.{ .path = hit.path });
    try os.fs.rm(.{ .path = hit.path });
    const bytes = buf[0..try file.readInto(.{ .buffer = &buf })];
    try file.close();
    try expect(bytes.len > 0);
    var line: [160]u8 = undefined;
    try std.Io.File.stdout().writeStreamingAll(init.io, try std.fmt.bufPrint(
        &line,
        "M2 {s}:{d}:{d}-{d} no-match={} denied={} unlinked={f}\n",
        .{
            hit.path,
            hit.line,
            hit.start_byte,
            hit.end_byte,
            result == .no_match,
            denied,
            std.json.fmt(bytes, .{}),
        },
    ));
}

fn checkEdits(init: std.process.Init) !void {
    var os = try sdk.Os.createLite(init.gpa, init.io, .{
        .files = &.{.{ .path = "/work/log", .data = "A" }},
        .programs = &.{sdk.fs()},
    });
    defer os.deinit();
    const reader = try os.scope(.{ .permissions = .{ .read = &.{"/work"} } });
    var buf: [64]u8 = undefined;
    const log: sdk.Os.Files.Lines = .{ .path = "log", .buffer = &buf };
    try expect(os.capabilities.languages.len == 0);
    try expectError(error.CapabilityDenied, os.js.session.create(.{}));
    const first = try (try reader.scope(.{})).fs.readText(log);
    try equal("A", first.text);
    var edit: sdk.Os.Files.Edit = .{ .file = first.file, .old_text = "A", .new_text = "X" };
    try expectError(error.Denied, reader.fs.edit(edit));
    try expectError(error.Denied, reader.fs.appendFile(.{ .path = "log", .data = "B" }));
    const denied = try reader.scope(.{ .permissions = .{} });
    try expectError(error.Denied, denied.fs.readText(log));
    try expectError(error.Denied, reader.scope(.{ .permissions = .{ .write = &.{"/work"} } }));
    try expect(std.meta.eql((try reader.fs.readText(log)).file, first.file));
    const peer = try os.scope(.{});
    try expect(try peer.fs.appendFile(.{ .path = "/work/log", .data = "B" }) == .committed);
    try expect(try os.fs.edit(edit) == .conflict);
    const second = try reader.fs.readText(log);
    try equal("AB", second.text);
    edit.file = second.file;
    const fresh = try os.fs.edit(edit);
    try expect(fresh == .committed);
    try equal("XB", try reader.fs.readFile(.{ .path = "log", .buffer = &buf }));
    const current = try reader.fs.readText(log);
    try expect(current.file.whole);
    try expect(std.meta.eql(current.file.version, fresh.committed.version));
    const reset = try os.fs.writeText(.{ .target = .{ .file = current.file }, .text = "A" });
    try expect(reset == .committed);
    edit.file = first.file;
    try expect(try os.fs.edit(edit) == .conflict);
    const reverted = try reader.fs.readText(log);
    try equal("A", reverted.text);
    try expect(std.meta.eql(reverted.file.version, reset.committed.version));
    const create: sdk.Os.Files.WriteText = .{ .target = .{ .path = "lines" }, .text = "A\nA" };
    try expect(try os.fs.writeText(create) == .committed);
    try expect(try os.fs.writeText(create) == .conflict);
    const line = try reader.fs.readText(.{
        .path = "lines",
        .start_line = 2,
        .line_count = 1,
        .buffer = &buf,
    });
    try expect(!line.file.whole);
    try expect(!line.truncated);
    edit.file = line.file;
    try expect(try os.fs.edit(edit) == .committed);
    try equal("A\nX", try reader.fs.readFile(.{ .path = "lines", .buffer = &buf }));
    os.close();
    try expectError(error.Closed, reader.fs.readText(log));
}

fn checkChanges(init: std.process.Init) !void {
    var os = try sdk.Os.createLite(init.gpa, init.io, .{
        .programs = &.{sdk.fs()},
        .files = &.{
            .{ .path = "/work/docs/b.md", .data = "two\n" },
            .{ .path = "/work/docs/a.md", .data = "one\ntwo two\n" },
            .{ .path = "/work/private", .data = "two" },
        },
    });
    defer os.deinit();
    const editor = try os.scope(.{ .permissions = .{
        .read = &.{"/work/docs"},
        .write = &.{"/work/docs"},
    } });
    const reader = try editor.scope(.{ .permissions = .{ .read = &.{"/work/docs"} } });
    try expectError(error.Denied, reader.fs.open(.{ .path = "private" }));
    try expectError(error.Denied, reader.fs.rm(.{ .path = "docs/a.md" }));
    try expectError(error.Denied, editor.fs.rename(.{ .path = "docs/a.md", .to = "private" }));
    const arena = init.arena.allocator();
    const names = try reader.fs.glob(.{ .arena = arena, .path = "docs", .pattern = "**/?.md" });
    try expect(!names.truncated);
    try expect(names.paths.len == 2);
    try expectError(error.Denied, reader.fs.glob(.{
        .arena = arena,
        .path = "/work",
        .pattern = "*",
    }));
    try expectError(error.Denied, reader.fs.grep(.{
        .arena = arena,
        .path = "/work",
        .text = "two",
    }));
    const hits = try reader.fs.grep(.{
        .arena = arena,
        .path = "docs",
        .text = "two",
        .max_results = 2,
    });
    try expect(hits.truncated);
    try expect(hits.matches.len == 2);
    try equal("/work/docs/a.md", names.paths[0]);
    try equal("/work/docs/b.md", names.paths[1]);
    for (hits.matches, 0..) |hit, i| {
        try equal(names.paths[0], hit.path);
        try expect(hit.line == 2);
        try expect(hit.start_byte == 4 + 4 * i);
        try expect(hit.end_byte == 7 + 4 * i);
    }
    try checkPatch(arena, reader.fs, editor.fs);
    const file = try reader.fs.open(.{ .path = names.paths[1] });
    try editor.fs.rename(.{ .path = "docs/b.md", .to = "docs/a.md" });
    try editor.fs.rm(.{ .path = "docs/a.md" });
    var buf: [16]u8 = undefined;
    try equal("B\n", try file.read(.{ .buffer = &buf }));
    try file.close();
    try expectError(error.NotFound, reader.fs.open(.{ .path = names.paths[0] }));
    try expectError(error.NotFound, reader.fs.open(.{ .path = names.paths[1] }));
}

fn checkPatch(
    arena: std.mem.Allocator,
    reader: *const sdk.Os.Files,
    editor: *const sdk.Os.Files,
) !void {
    var buf: [32]u8 = undefined;
    const a: sdk.Os.Files.Lines = .{ .path = "docs/a.md", .buffer = &buf };
    const original = try reader.readText(a);
    const first = "--- a/a.md\n+++ b/a.md\n@@ -1,1 +1,1 @@\n-one\n+A\n";
    const second = "--- a/b.md\n+++ b/b.md\n@@ -1,1 +1,1 @@\n";
    var update: sdk.Os.Files.Patch = .{
        .arena = arena,
        .path = "docs",
        .if_version = original.file.version,
        .patch = first ++ second,
    };
    try expect(try editor.applyPatch(update) == .invalid_patch);
    update.patch = first ++ second ++ "-bad\n+B\n";
    try expect(try editor.applyPatch(update) == .no_match);
    update.patch = first ++ second ++ "-two\n+B\n";
    try expectError(error.Denied, reader.applyPatch(update));
    var failing = std.testing.FailingAllocator.init(arena, .{ .fail_index = 0 });
    update.arena = failing.allocator();
    try expectError(error.OutOfMemory, editor.applyPatch(update));
    update.arena = arena;
    try equal("one\ntwo two\n", (try reader.readText(a)).text);
    const result = try editor.applyPatch(update);
    try expect(result == .committed);
    try expect(try editor.applyPatch(update) == .conflict);
    const changed = try reader.readText(a);
    try equal("A\ntwo two\n", changed.text);
    try expect(std.meta.eql(changed.file.version, result.committed.version));
    try expect(result.committed.paths.len == 2);
    try equal("/work/docs/a.md", result.committed.paths[0]);
    try equal("/work/docs/b.md", result.committed.paths[1]);
}

// Each open starts an independent cursor. Dup aliases it, even after name replacement.
fn simulate(init: std.process.Init, seed: u64, store: ?*sdk.stores.Store) !void {
    var prng: std.Random.DefaultPrng = .init(seed);
    const rng = prng.random();
    const original = "abcdefghijklmnopqrstuvwxyz";
    const rewritten = "ABCDEFGHIJKLMNOPQRSTUVWXYZ";
    const replacement = "0123456789";
    var os = try sdk.Os.createLite(init.gpa, init.io, .{
        .store = store,
        .programs = &.{sdk.fs()},
        .files = &.{.{ .path = "/work/a", .data = original }},
    });
    defer os.deinit();
    const reader = try os.scope(.{ .permissions = .{ .read = &.{"/work/a"} } });
    const first = try reader.fs.open(.{ .path = "a" });
    const alias = try first.dup();
    const second = try reader.fs.open(.{ .path = "a" });
    var offsets: [3]u32 = @splat(0);
    var buf: [8]u8 = undefined;
    var bytes: []const u8 = original;
    var handles = [_]sdk.Os.Files.Handle{ first, alias, second, undefined };
    const cursor = [_]u32{ 0, 0, 1, 2 };
    const cut = rng.intRangeAtMost(u32, 5, 12);
    for (0..32) |step| {
        errdefer std.debug.print("step {d}\n", .{step});
        if (step == 3) {
            try expect(try os.fs.writeFile(.{
                .mode = .replace,
                .path = "a",
                .data = rewritten,
            }) == .committed);
            bytes = rewritten;
        }
        if (step == cut) {
            const unlink = rng.boolean();
            if (unlink) try os.fs.rm(.{ .path = "a" });
            try expect(try os.fs.writeFile(.{
                .mode = .create,
                .path = if (unlink) "a" else "b",
                .data = replacement,
            }) == .committed);
            if (!unlink) try os.fs.rename(.{ .path = "b", .to = "a" });
            handles[3] = try reader.fs.open(.{ .path = "a" });
        }
        const i = rng.uintLessThan(u32, if (step < cut) 3 else 4);
        const offset = &offsets[cursor[i]];
        const at: ?u64 = if (rng.boolean()) null else rng.uintLessThan(u32, 32);
        const len = rng.uintLessThan(u32, buf.len + 1);
        const source = if (i == 3) replacement else bytes;
        const start: u32 = @intCast(@min(source.len, at orelse offset.*));
        const expected = source[start..@min(start + len, source.len)];
        @memset(&buf, 0xaa);
        const count = try handles[i].readInto(.{ .buffer = buf[0..len], .offset = at });
        try equal(expected, buf[0..count]);
        for (buf[count..]) |byte| try expect(byte == 0xaa);
        if (at == null) offset.* += @intCast(expected.len);
    }
    try first.close();
    const fresh = try alias.dup();
    try expectError(error.NotFound, first.read(.{ .buffer = &buf }));
    try fresh.close();
    try equal("ABCDEFGH", try alias.read(.{ .buffer = &buf, .offset = 0 }));
    for (handles[1..]) |handle| try handle.close();
    if (store) |s| {
        // Reuse the reclaimed slot before takeover. Only the two live names survive.
        _ = try os.fs.appendFile(.{ .path = "c", .data = "new" });
        const live = try reader.fs.open(.{ .path = "a" });
        try expectError(error.Denied, reader.fs.open(.{ .path = "c" }));
        var next = try sdk.Os.restoreLite(init.gpa, init.io, .{ .store = s, .programs = &.{sdk.fs()} });
        defer next.deinit();
        try expectError(error.OwnershipLost, live.dup());
        try equal("23456789", try next.fs.readFile(.{ .path = "a", .offset = 2, .buffer = &buf }));
        try equal("new", try next.fs.readFile(.{ .path = "c", .buffer = &buf }));
        try expectError(error.NotFound, next.fs.open(.{ .path = "b" }));
    }
}

// Refuse every new allocation after seeding. A crossing range must go straight into
// the caller's buffer. A failed large splice must leave the observation usable.
fn checkReserved(init: std.process.Init) !void {
    var allocator = std.testing.FailingAllocator.init(init.gpa, .{});
    var os = try sdk.Os.createLite(allocator.allocator(), init.io, .{
        .programs = &.{sdk.fs()},
    });
    defer os.deinit();
    var data: [8195]u8 = @splat('x');
    @memcpy(data[4094..4098], "1234");
    @memcpy(data[8192..], "\nA\n");
    try expect(try os.fs.writeFile(.{ .mode = .create, .path = "a", .data = &data }) == .committed);
    @memcpy(data[8190..], "\n\xf0\x9f\x90\x88");
    try expect(try os.fs.writeFile(.{
        .mode = .create,
        .path = "b",
        .data = data[0..8193],
    }) == .committed);
    allocator.fail_index = allocator.alloc_index;
    allocator.resize_fail_index = allocator.resize_index;
    var buf: [4]u8 = undefined;
    const tail: sdk.Os.Files.Lines = .{ .path = "b", .start_line = 2, .buffer = &buf };
    try expectError(error.InvalidText, os.fs.readText(tail));
    for (data[8193..]) |byte| {
        try expect(try os.fs.appendFile(.{ .path = "b", .data = &.{byte} }) == .committed);
    }
    try equal(data[8191..], (try os.fs.readText(tail)).text);
    const range: sdk.Os.Files.Read = .{ .path = "a", .offset = 4094, .buffer = &buf };
    try equal("1234", try os.fs.readFile(range));
    try expectError(error.Limit, os.fs.readText(.{ .path = "a", .buffer = &buf }));
    const line = try os.fs.readText(.{ .path = "a", .start_line = 2, .buffer = &buf });
    try equal("A\n", line.text);
    try expect(!allocator.has_induced_failure);
    var edit: sdk.Os.Files.Edit = .{ .file = line.file, .old_text = "A", .new_text = &data };
    try expectError(error.OutOfMemory, os.fs.edit(edit));
    try expect(allocator.has_induced_failure);
    edit.new_text = "B";
    try expect(try os.fs.edit(edit) == .committed);
    try expect(try os.fs.appendFile(.{ .path = "a", .data = "C" }) == .committed);
    try equal("B\nC", try os.fs.readFile(.{ .path = "a", .offset = 8193, .buffer = &buf }));
    try equal("1234", try os.fs.readFile(range));

    // Three private pages already fit this replacement. Its last scalar spans two pages.
    try expect(try os.fs.writeFile(.{ .mode = .replace, .path = "a", .data = &data }) == .committed);
    const last = try os.fs.readText(.{ .path = "a", .start_line = 2, .buffer = &buf });
    try equal("🐈", last.text);
    try expect(last.file.start_byte == 8191);
    try expect(try os.fs.writeFile(.{ .mode = .replace, .path = "a", .data = "X\n" }) == .committed);
    try equal("X\n", (try os.fs.readText(.{ .path = "a", .buffer = &buf })).text);
    try equal(data[8191..], (try os.fs.readText(tail)).text);
}

// Exhaust a slab mid-growth, then reuse the original version without another allocation.
fn checkReplacement(init: std.process.Init) !void {
    const boundary = 2 << 20;
    const size = boundary + 3;
    const input = try init.gpa.alloc(u8, size + (192 << 10));
    defer init.gpa.free(input);
    const buf = try init.gpa.alloc(u8, size);
    defer init.gpa.free(buf);
    @memset(input, 'x');
    @memcpy(input[boundary - 2 .. size], "\n🐈");
    var allocator = std.testing.FailingAllocator.init(init.gpa, .{});
    var os = try sdk.Os.createLite(allocator.allocator(), init.io, .{
        .programs = &.{sdk.fs()},
        .files = &.{.{ .path = "/work/a", .data = input[0..size] }},
    });
    defer os.deinit();
    const original = try os.fs.readText(.{ .path = "a", .buffer = buf });
    try expect(std.mem.eql(u8, original.text, input[0..size]));
    allocator.fail_index = allocator.alloc_index;
    allocator.resize_fail_index = allocator.resize_index;
    input[0] = 'y';
    try expectError(error.OutOfMemory, os.fs.writeFile(.{
        .mode = .replace,
        .path = "a",
        .data = input,
    }));
    try equal("x", try os.fs.readFile(.{ .path = "a", .buffer = buf[0..1] }));
    input[63] = 0xff;
    const change: sdk.Os.Files.WriteText = .{
        .target = .{ .file = original.file },
        .text = input[0..size],
    };
    try expectError(error.InvalidText, os.fs.writeText(change));
    @memcpy(input[63..66], "文");
    try expect(try os.fs.writeText(change) == .committed);
    try expect(std.mem.eql(u8, input[0..size], try os.fs.readFile(.{ .path = "a", .buffer = buf })));
    const last = try os.fs.readText(.{ .path = "a", .start_line = 2, .buffer = buf[0..4] });
    try equal("🐈", last.text);
    try expect(last.file.start_byte == boundary - 1);
}
