//! Run the private volume transcript without an interpreter.
const std = @import("std");
const sdk = @import("sdk");
const expect = std.testing.expect;
const expectError = std.testing.expectError;
const equal = std.testing.expectEqualStrings;

pub fn main(init: std.process.Init) !void {
    var box = try sdk.Sandbox.createLite(init.gpa, init.io, .{
        .files = &.{.{ .path = "/work/log", .data = "A" }},
        .tools = &.{sdk.fs()},
    });
    defer box.deinit();
    const reader = try box.scope(.{ .permissions = .{ .read = &.{"/work"} } });
    var buf: [64]u8 = undefined;
    const log: sdk.Sandbox.Files.Lines = .{ .path = "log", .buffer = &buf };
    try expect(box.capabilities.languages.len == 0);
    try expectError(error.CapabilityDenied, box.js.session.create(.{}));
    const first = try (try reader.scope(.{})).fs.readText(log);
    try equal("A", first.text);
    var edit: sdk.Sandbox.Files.Edit = .{ .file = first.file, .old_text = "A", .new_text = "X" };
    try expectError(error.Denied, reader.fs.edit(edit));
    try expectError(error.Denied, reader.fs.appendFile(.{ .path = "log", .data = "B" }));
    const denied = try reader.scope(.{ .permissions = .{ .read = &.{}, .write = &.{} } });
    try expectError(error.Denied, denied.fs.readText(log));
    try expectError(error.Denied, reader.scope(.{ .permissions = .{ .write = &.{"/work"} } }));
    try expect(std.meta.eql((try reader.fs.readText(log)).file, first.file));
    const peer = try box.scope(.{});
    try expect(try peer.fs.appendFile(.{ .path = "/work/log", .data = "B" }) == .committed);
    try expect(try box.fs.edit(edit) == .conflict);
    const second = try reader.fs.readText(log);
    try equal("AB", second.text);
    edit.file = second.file;
    const fresh = try box.fs.edit(edit);
    try expect(fresh == .committed);
    try equal("XB", try reader.fs.readFile(.{ .path = "log", .buffer = &buf }));
    const current = try reader.fs.readText(log);
    try expect(current.file.whole);
    try expect(std.meta.eql(current.file.version, fresh.committed.version));
    const reset = try box.fs.writeText(.{ .target = .{ .file = current.file }, .text = "A" });
    try expect(reset == .committed);
    edit.file = first.file;
    try expect(try box.fs.edit(edit) == .conflict);
    const reverted = try reader.fs.readText(log);
    try equal("A", reverted.text);
    try expect(std.meta.eql(reverted.file.version, reset.committed.version));
    const create: sdk.Sandbox.Files.WriteText = .{ .target = .{ .path = "lines" }, .text = "A\nA" };
    try expect(try box.fs.writeText(create) == .committed);
    try expect(try box.fs.writeText(create) == .conflict);
    const line = try reader.fs.readText(.{
        .path = "lines",
        .start_line = 2,
        .line_count = 1,
        .buffer = &buf,
    });
    try expect(!line.file.whole);
    try expect(!line.truncated);
    edit.file = line.file;
    try expect(try box.fs.edit(edit) == .committed);
    try equal("A\nX", try reader.fs.readFile(.{ .path = "lines", .buffer = &buf }));
    try namespace(box, reader);
    box.close();
    try expectError(error.Closed, reader.fs.readText(log));
    try checkReserved(init);
    try checkReplacement(init);
    try std.Io.File.stdout().writeStreamingAll(init.io, "A -> AB -> XB -> A, lines: A / X\n");
}

fn namespace(box: sdk.Sandbox, reader: sdk.Sandbox.View) !void {
    // Move and copy files without leaving the private volume.
    try box.fs.mkdir(.{ .path = "docs/pages", .recursive = true });
    _ = try box.fs.writeFile(.{ .path = "docs/pages/a", .data = "old" });
    _ = try box.fs.writeFile(.{ .path = "docs/pages/a", .data = "new" });
    try box.fs.copyFile(.{ .path = "docs/pages/a", .dest = "docs/b" });
    try expectError(error.Exists, box.fs.copyFile(.{
        .path = "docs/pages/a",
        .dest = "docs/b",
        .exclusive = true,
    }));
    try box.fs.truncate(.{ .path = "docs/b", .length = 4 });
    try box.fs.rename(.{ .path = "docs/b", .dest = "docs/c" });
    try expectError(error.Denied, reader.fs.unlink(.{ .path = "docs/c" }));
    try expectError(error.NotFound, reader.fs.access(.{ .path = "docs/b" }));
    try equal("/work/docs/c", try reader.fs.realpath(.{ .path = "docs/c" }));
    try expect((try reader.fs.stat(.{ .path = "docs/c" })).size == 4);
    var buf: [64]u8 = undefined;
    try equal("new\x00", try reader.fs.readFile(.{ .path = "docs/c", .buffer = &buf }));
    var names = try reader.fs.readdir(.{ .path = "docs", .buffer = &buf });
    try equal("c", names.next().?);
    try equal("pages", names.next().?);
    try expect(names.next() == null);
    try box.fs.cp(.{ .path = "docs", .dest = "copy", .recursive = true });
    try box.fs.rm(.{ .path = "docs", .recursive = true });
    var matches = try reader.fs.glob(.{ .path = "copy/*/a", .buffer = &buf });
    try equal("copy/pages/a", matches.next().?);
    try expect(matches.next() == null);
    try expectError(error.IsDirectory, box.fs.unlink(.{ .path = "copy" }));
    try expectError(error.NotEmpty, box.fs.rmdir(.{ .path = "copy" }));
    try box.fs.unlink(.{ .path = "copy/c" });
    try box.fs.rm(.{ .path = "copy/c", .force = true });
    const temp = try box.fs.mkdtemp(.{ .path = "cache-" });
    try expect(std.mem.startsWith(u8, temp, "/work/cache-"));
    try expect((try reader.fs.stat(.{ .path = temp })).type == .directory);
    try box.fs.rmdir(.{ .path = temp });
}

// Refuse every new allocation after seeding. A crossing range must go straight into
// the caller's buffer. A failed large splice must leave the observation usable.
fn checkReserved(init: std.process.Init) !void {
    var allocator = std.testing.FailingAllocator.init(init.gpa, .{});
    var box = try sdk.Sandbox.createLite(allocator.allocator(), init.io, .{
        .tools = &.{sdk.fs()},
    });
    defer box.deinit();
    var data: [8195]u8 = @splat('x');
    @memcpy(data[4094..4098], "1234");
    @memcpy(data[8192..], "\nA\n");
    try expect(try box.fs.writeFile(.{
        .mode = .create,
        .path = "a",
        .data = &data,
    }) == .committed);
    @memcpy(data[8190..], "\n\xf0\x9f\x90\x88");
    try expect(try box.fs.writeFile(.{
        .mode = .create,
        .path = "b",
        .data = data[0..8193],
    }) == .committed);
    allocator.fail_index = allocator.alloc_index;
    allocator.resize_fail_index = allocator.resize_index;
    var buf: [4]u8 = undefined;
    const tail: sdk.Sandbox.Files.Lines = .{ .path = "b", .start_line = 2, .buffer = &buf };
    try expectError(error.InvalidText, box.fs.readText(tail));
    for (data[8193..]) |byte| {
        try expect(try box.fs.appendFile(.{ .path = "b", .data = &.{byte} }) == .committed);
    }
    try equal(data[8191..], (try box.fs.readText(tail)).text);
    const range: sdk.Sandbox.Files.Read = .{ .path = "a", .offset = 4094, .buffer = &buf };
    try equal("1234", try box.fs.readFile(range));
    try expectError(error.Limit, box.fs.readText(.{ .path = "a", .buffer = &buf }));
    const line = try box.fs.readText(.{ .path = "a", .start_line = 2, .buffer = &buf });
    try equal("A\n", line.text);
    try expect(!allocator.has_induced_failure);
    var edit: sdk.Sandbox.Files.Edit = .{ .file = line.file, .old_text = "A", .new_text = &data };
    try expectError(error.OutOfMemory, box.fs.edit(edit));
    try expect(allocator.has_induced_failure);
    edit.new_text = "B";
    try expect(try box.fs.edit(edit) == .committed);
    try expect(try box.fs.appendFile(.{ .path = "a", .data = "C" }) == .committed);
    try equal("B\nC", try box.fs.readFile(.{ .path = "a", .offset = 8193, .buffer = &buf }));
    try equal("1234", try box.fs.readFile(range));

    // Three private pages already fit this replacement. Its last scalar spans two pages.
    try expect(try box.fs.writeFile(.{
        .mode = .replace,
        .path = "a",
        .data = &data,
    }) == .committed);
    const last = try box.fs.readText(.{ .path = "a", .start_line = 2, .buffer = &buf });
    try equal("🐈", last.text);
    try expect(last.file.start_byte == 8191);
    try expect(try box.fs.writeFile(.{
        .mode = .replace,
        .path = "a",
        .data = "X\n",
    }) == .committed);
    try equal("X\n", (try box.fs.readText(.{ .path = "a", .buffer = &buf })).text);
    try equal(data[8191..], (try box.fs.readText(tail)).text);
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
    var box = try sdk.Sandbox.createLite(allocator.allocator(), init.io, .{
        .tools = &.{sdk.fs()},
        .files = &.{.{ .path = "/work/a", .data = input[0..size] }},
    });
    defer box.deinit();
    const original = try box.fs.readText(.{ .path = "a", .buffer = buf });
    try expect(std.mem.eql(u8, original.text, input[0..size]));
    allocator.fail_index = allocator.alloc_index;
    allocator.resize_fail_index = allocator.resize_index;
    input[0] = 'y';
    try expectError(error.OutOfMemory, box.fs.writeFile(.{
        .mode = .replace,
        .path = "a",
        .data = input,
    }));
    try equal("x", try box.fs.readFile(.{ .path = "a", .buffer = buf[0..1] }));
    input[63] = 0xff;
    const change: sdk.Sandbox.Files.WriteText = .{
        .target = .{ .file = original.file },
        .text = input[0..size],
    };
    try expectError(error.InvalidText, box.fs.writeText(change));
    @memcpy(input[63..66], "文");
    try expect(try box.fs.writeText(change) == .committed);
    try equal(input[0..size], try box.fs.readFile(.{ .path = "a", .buffer = buf }));
    const last = try box.fs.readText(.{ .path = "a", .start_line = 2, .buffer = buf[0..4] });
    try equal("🐈", last.text);
    try expect(last.file.start_byte == boundary - 1);
}
