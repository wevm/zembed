//! Run the private volume transcript from tests/sdk/os.ts without an interpreter.
const std = @import("std");
const sdk = @import("sdk");
const expect = std.testing.expect;
const expectError = std.testing.expectError;
const equal = std.testing.expectEqualStrings;

pub fn main(init: std.process.Init) !void {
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
    try checkReserved(init);
    try checkReplacement(init);
    try std.Io.File.stdout().writeStreamingAll(init.io, "A -> AB -> XB -> A, lines: A / X\n");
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
