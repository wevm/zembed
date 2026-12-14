//! Review a change, keep editing and publish only the reviewed bytes.
const std = @import("std");
const sdk = @import("sdk");
const expect = std.testing.expect;
const denied = std.testing.expectError;
const equal = std.testing.expectEqualStrings;

pub fn main(init: std.process.Init) !void {
    var os = try sdk.Os.createLite(init.gpa, init.io, .{
        .files = &.{.{ .path = "/work/log", .data = "A" }},
        .programs = &.{sdk.fs()},
    });
    defer os.deinit();
    var buf: [8]u8 = undefined;
    const log: sdk.Os.Files.Lines = .{ .path = "log", .buffer = &buf };
    const first = try os.fs.readText(log);
    var branch = try os.fork();
    defer branch.deinit();
    try replace(branch.fs, "X");
    var changes = try branch.diff();
    defer changes.deinit();
    try replace(branch.fs, "Y");
    var entries = changes.entries();
    const entry = (try entries.next()).?;
    try equal("A", entry.before.?);
    try equal("X", entry.after.?);
    try expect(try entries.next() == null);
    try equal("A", (try os.fs.readText(log)).text);
    try equal("Y", (try branch.fs.readText(log)).text);
    branch.close();
    try denied(error.Closed, branch.diff());
    try expect(try os.apply(.{ .changes = changes }) == .committed);
    try equal("X", (try os.fs.readText(log)).text);
    try equal("/work/log", first.file.path);
    try replace(os.fs, "A");
    try expect(try os.apply(.{ .changes = changes }) == .conflict);
    try equal("A", (try os.fs.readText(log)).text);
    try checkGrants(init, changes);
    try checkRemoval(init);
    try simulate(init);
    try std.Io.File.stdout().writeStreamingAll(init.io, "review X, branch Y, parent X, ABA conflict\n");
}

fn checkRemoval(init: std.process.Init) !void {
    var os = try sdk.Os.createLite(init.gpa, init.io, .{
        .programs = &.{sdk.fs()},
        .files = &.{ .{ .path = "/work/d/z", .data = "Z" }, .{ .path = "/work/b", .data = "B" } },
    });
    defer os.deinit();
    var buf: [8]u8 = undefined;
    const retired = try os.fs.readText(.{ .path = "b", .buffer = &buf });
    try os.fs.rm(.{ .path = "b" });
    const source = try os.fs.readText(.{ .path = "d/z", .buffer = &buf });
    var branch = try os.fork();
    defer branch.deinit();
    try branch.fs.rename(.{ .path = "d/z", .to = "a" });
    var review = try branch.diff();
    defer review.deinit();
    const handle = try os.fs.open(.{ .path = "d/z" });
    try denied(error.Unsupported, os.apply(.{ .changes = review }));
    try equal("Z", try handle.read(.{ .buffer = &buf }));
    try handle.close();
    try expect(try os.apply(.{ .changes = review }) == .committed);
    try denied(error.NotFound, os.fs.open(.{ .path = "d/z" }));
    const fresh = try os.fs.open(.{ .path = "a" });
    defer fresh.close() catch unreachable;
    try denied(error.NotFound, handle.read(.{ .buffer = &buf }));
    try equal("Z", buf[0..try fresh.readInto(.{ .buffer = &buf })]);
    var next = try os.fork();
    defer next.deinit();
    _ = try next.fs.appendFile(.{ .path = "d/new", .data = "N" });
    try equal("/work/b", retired.file.path);
    try equal("/work/d/z", source.file.path);
}

fn replace(fs: *const sdk.Os.Files, data: []const u8) !void {
    const result = try fs.writeFile(.{ .path = "log", .data = data, .mode = .replace });
    try expect(result == .committed);
}

fn checkGrants(init: std.process.Init, changes: sdk.Os.Changes) !void {
    var other = try sdk.Os.createLite(init.gpa, init.io, .{
        .programs = &.{sdk.fs()},
        .permissions = .{ .write = &.{"/work/log"} },
        .files = &.{.{ .path = "/work/log", .data = "A" }},
        .limits = .{ .fuel = 25000, .pipe_bytes = 32, .output_bytes = 64, .io_bytes = 128 },
    });
    defer other.deinit();
    try expect(try other.apply(.{ .changes = changes }) == .conflict);
    var branch = try other.fork();
    defer branch.deinit();
    try denied(error.Limit, branch.scope(.{ .limits = .{ .fuel = 25001 } }));
    try denied(error.Limit, branch.scope(.{ .limits = .{ .pipe_bytes = 33 } }));
    try denied(error.Limit, branch.scope(.{ .limits = .{ .output_bytes = 65 } }));
    try denied(error.Limit, branch.scope(.{ .limits = .{ .io_bytes = 129 } }));
    try denied(error.Denied, branch.scope(.{ .permissions = .{ .read = &.{"/work"} } }));
    const view = try branch.scope(.{});
    try expect(view.capabilities.commands.len == 0);
    try expect(view.capabilities.host_tools.len == 0);
    try expect(view.capabilities.languages.len == 0);
    try denied(error.Denied, view.fs.appendFile(.{ .path = "/etc/log", .data = "X" }));
    try replace(view.fs, "X");
    try denied(error.Denied, branch.diff());
}

// Each bit schedules a peer edit, a revert, a branch edit or an allocation failure.
fn simulate(init: std.process.Init) !void {
    for (0..16) |schedule| {
        var failing = std.testing.FailingAllocator.init(init.gpa, .{});
        var os = try sdk.Os.createLite(failing.allocator(), init.io, .{
            .programs = &.{sdk.fs()},
            .files = &.{.{ .path = "/work/log", .data = "A" }},
        });
        defer os.deinit();
        var branch = try os.fork();
        defer branch.deinit();
        try replace(branch.fs, "X");
        _ = try branch.fs.writeFile(.{ .path = "added", .mode = .create, .data = "\x00" });
        var review = try branch.diff();
        defer review.deinit();
        if (schedule & 1 != 0) try replace(os.fs, "B");
        if (schedule & 2 != 0) try replace(os.fs, "A");
        if (schedule & 4 != 0) try replace(branch.fs, "Y");
        if (schedule & 8 != 0) failing.fail_index = failing.alloc_index;
        const result = os.apply(.{ .changes = review });
        var buf: [8]u8 = undefined;
        if (schedule & 3 != 0) {
            try expect(try result == .conflict);
        } else if (schedule & 8 != 0) {
            try denied(error.OutOfMemory, result);
        } else {
            try expect(try result == .committed);
            try equal("\x00", try os.fs.readFile(.{ .path = "added", .buffer = &buf }));
            try equal("X", try os.fs.readFile(.{ .path = "log", .buffer = &buf }));
            continue;
        }
        try denied(error.NotFound, os.fs.readFile(.{ .path = "added", .buffer = &buf }));
        const expected: []const u8 = if (schedule & 3 == 1) "B" else "A";
        try equal(expected, try os.fs.readFile(.{ .path = "log", .buffer = &buf }));
    }
}
