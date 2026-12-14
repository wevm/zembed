//! Run Python with a private file, then remove write access and the file program.
const std = @import("std");
const sdk = @import("sdk");
const expect = std.testing.expect;
const expectError = std.testing.expectError;
const equal = std.testing.expectEqualStrings;

pub fn main(init: std.process.Init) !void {
    var os = try sdk.Os.createLite(init.gpa, init.io, .{
        .programs = &.{ sdk.python(), sdk.fs() },
    });
    defer os.deinit();
    var result = try os.py().exec(.{
        .source =
        \\import sys
        \\with open('log', 'w') as f:
        \\    f.write(sys.argv[1])
        \\with open('log', 'a') as f:
        \\    for value in [line.strip() for line in sys.stdin if line.strip()]:
        \\        f.write(value)
        \\print(open('log').read())
        ,
        .args = &.{"4"},
        .stdin = "\n2",
    });
    defer result.deinit();
    try expect(result.code == 0);
    try equal("", result.stderr);
    try equal("42\n", result.stdout);

    const reader = try os.scope(.{
        .permissions = .{ .read = &.{"/work"} },
        .limits = .{ .fuel = 100_000, .memory_bytes = 5 << 20 },
    });
    const read = "print(open('log').read())";
    var denied = try reader.py().command(.{
        .argv = &.{ "python", "-c", "with open('log', 'w') as f:\n    f.write('changed')" },
    });
    defer denied.deinit();
    try expect(denied.code != 0);
    try expect(std.mem.find(u8, denied.stderr, "PermissionError") != null);
    var allowed = try reader.py().command(.{ .argv = &.{ "python3", "-c", read } });
    defer allowed.deinit();
    try expect(allowed.code == 0);
    try equal("42\n", allowed.stdout);
    try expectError(error.Limit, reader.py().exec(.{ .source = read, .fuel = 100_001 }));
    const small = try reader.scope(.{ .limits = .{ .memory_bytes = (5 << 20) - 1 } });
    try expectError(error.Limit, small.py().exec(.{ .source = read }));

    const isolated = try reader.scope(.{ .programs = &.{"py"} });
    var blocked = try isolated.py().exec(.{ .source = read });
    defer blocked.deinit();
    try expect(blocked.code != 0);
    try expect(std.mem.find(u8, blocked.stderr, "PermissionError") != null);
    try expectError(error.Denied, isolated.js.exec(.{ .source = "text(1)" }));
    try expectError(error.Denied, isolated.scope(.{ .programs = &.{"fs"} }));
    const disabled = try isolated.scope(.{ .programs = &.{} });
    try expectError(error.Denied, disabled.py().exec(.{ .source = read }));

    // The reader observes publication, while the branch never inherits Python.
    var branch = try os.fork();
    defer branch.deinit();
    try expectError(error.Denied, branch.scope(.{ .programs = &.{"py"} }));
    _ = try branch.fs.appendFile(.{ .path = "log", .data = "B" });
    var changes = try branch.diff();
    defer changes.deinit();
    var before = try reader.py().exec(.{ .source = read });
    defer before.deinit();
    try equal("42\n", before.stdout);
    try expect(try os.apply(.{ .changes = changes }) == .committed);
    var after = try reader.py().exec(.{ .source = read });
    defer after.deinit();
    try equal("42B\n", after.stdout);
    os.close();
    try expectError(error.Closed, reader.py().exec(.{ .source = read }));
    try std.Io.File.stdout().writeStreamingAll(init.io, allowed.stdout);
}
