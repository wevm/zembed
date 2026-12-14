//! Check fork grants, review visibility and owner-only publication.
const std = @import("std");
const sdk = @import("sdk");
const equal = std.testing.expectEqualStrings;
const expect = std.testing.expect;
const reject = std.testing.expectError;

fn checkGrants(branch: sdk.Os.Branch) !void {
    const view = try branch.scope(.{
        .limits = .{ .fuel = 50_000, .memory_bytes = 4 << 20 },
        .permissions = .{ .read = &.{"/work/a"} },
    });
    try reject(error.Limit, branch.scope(.{ .limits = .{ .fuel = 50_001 } }));
    try reject(error.Limit, branch.scope(.{ .limits = .{ .memory_bytes = (4 << 20) + 1 } }));
    try reject(error.Limit, branch.scope(.{ .limits = .{ .io_bytes = 3 } }));
    try reject(error.Limit, branch.scope(.{ .limits = .{ .output_bytes = 4 } }));
    try reject(error.Limit, branch.scope(.{ .limits = .{ .pipe_bytes = 5 } }));
    const low = try view.scope(.{ .limits = .{ .fuel = 30_000, .memory_bytes = 3 << 20 } });
    try reject(error.Limit, low.scope(.{ .limits = .{ .fuel = 30_001 } }));
    try reject(error.Limit, low.scope(.{ .limits = .{ .memory_bytes = (3 << 20) + 1 } }));

    var buf: [8]u8 = undefined;
    try equal("A", try low.fs.readFile(.{ .path = "a", .buffer = &buf }));
    try reject(error.Denied, low.fs.readFile(.{ .path = "b", .buffer = &buf }));
    try reject(error.Denied, low.scope(.{ .permissions = .{ .write = &.{"/work/a"} } }));
    try reject(error.Denied, low.fs.appendFile(.{ .path = "a", .data = "X" }));
    try reject(error.Denied, branch.fs.appendFile(.{ .path = "b", .data = "X" }));
    try expect(try branch.fs.appendFile(.{ .path = "a", .data = "X" }) == .committed);
    try equal("AX", try low.fs.readFile(.{ .path = "a", .buffer = &buf }));
}

pub fn main(init: std.process.Init) !void {
    const files = [_]sdk.Os.Seed{
        .{ .path = "/work/a", .data = "A" },
        .{ .path = "/work/b", .data = "B" },
    };
    var owner = try sdk.Os.createLite(init.gpa, init.io, .{
        .files = &files,
        .limits = .{
            .fuel = 50_000,
            .memory_bytes = 4 << 20,
            .io_bytes = 2,
            .output_bytes = 3,
            .pipe_bytes = 4,
        },
        .permissions = .{ .read = &.{ "/work/a", "/work/b" }, .write = &.{"/work/a"} },
        .programs = &.{sdk.fs()},
    });
    defer owner.deinit();
    var branch = try owner.fork();
    defer branch.deinit();
    try checkGrants(branch);
    var changes = try branch.diff();
    defer changes.deinit();
    var entries = changes.entries();
    const entry = try entries.next() orelse return error.MissingEntry;
    try equal("/work/a", entry.path);
    try equal("A", entry.before orelse return error.MissingBefore);
    try equal("AX", entry.after orelse return error.MissingAfter);
    try expect(try entries.next() == null);

    var other = try sdk.Os.createLite(init.gpa, init.io, .{
        .files = &files,
        .permissions = .{ .read = &.{"/work/a"}, .write = &.{"/work/b"} },
        .programs = &.{sdk.fs()},
    });
    defer other.deinit();
    var blind = try other.fork();
    defer blind.deinit();
    var buf: [8]u8 = undefined;
    // Even an empty review would reveal whether a blind replacement matched the original.
    try reject(error.Denied, blind.diff());
    const result = try blind.fs.writeFile(.{ .path = "b", .mode = .replace, .data = "B" });
    try expect(result == .committed);
    try reject(error.Denied, blind.fs.readFile(.{ .path = "b", .buffer = &buf }));
    try reject(error.Denied, blind.diff());

    try expect(try other.apply(.{ .changes = changes }) == .conflict);
    try equal("A", try other.fs.readFile(.{ .path = "a", .buffer = &buf }));
    try expect(try owner.apply(.{ .changes = changes }) == .committed);
    try equal("AX", try owner.fs.readFile(.{ .path = "a", .buffer = &buf }));
    try equal("B", try owner.fs.readFile(.{ .path = "b", .buffer = &buf }));
    try std.Io.File.stdout().writeStreamingAll(init.io,
        \\fork ceilings: equal allow, lower allow, raise fuel/memory limit
        \\fork grants: write a allow, write b deny, restore write deny
        \\fork review: a A->AX, blind empty deny, blind same bytes deny
        \\fork apply: foreign conflict A, owner committed AX B
        \\
    );
}
