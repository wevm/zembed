//! Resume a JavaScript wait after a peer changes the private file. The host keeps the
//! receipt separately from the cell. This example retains the volume in one process.
const std = @import("std");
const sdk = @import("sdk");
const expect = std.testing.expect;
const equal = std.testing.expectEqualStrings;

pub fn main(init: std.process.Init) !void {
    var os = try create(init);
    defer os.deinit();
    const result = try run(init, os);
    try std.Io.File.stdout().writeStreamingAll(init.io, &result.answer);
}

pub fn create(init: std.process.Init) !sdk.Os {
    return sdk.Os.createLite(init.gpa, init.io, .{
        .programs = &.{ sdk.javascript(.{}), sdk.fs(), sdk.sh(), sdk.python() },
        .files = &.{.{ .path = "/work/input.json", .data = "[31,11]" }},
    });
}

pub fn run(init: std.process.Init, os: sdk.Os) !struct {
    answer: [6]u8,
    snapshot_bytes: u64,
    resume_ns: u64,
} {
    var bytes: std.Io.Writer.Allocating = .init(init.gpa);
    defer bytes.deinit();
    {
        var cell = try os.js.spawn(.{
            .source = "text(await tools.calculate() + '/' + await tools.read())",
        });
        defer cell.deinit();
        try expect(cell.state().pending.len == 1);
        try equal("calculate", cell.state().pending[0].tool);
        try cell.snapshot(&bytes.writer);
    }

    const worker = try os.scope(.{ .programs = &.{ "fs", "sh", "jq", "sort", "cat", "py" } });
    var sorted = try worker.sh.exec(.{ .source = "jq -r '.[]' < input.json | sort -n > numbers" });
    defer sorted.deinit();
    try expect(sorted.exit_code == 0);
    try equal("", sorted.stdout);
    try equal("", sorted.stderr);
    var buf: [32]u8 = undefined;
    try equal("11\n31\n", try worker.fs.readFile(.{ .path = "numbers", .buffer = &buf }));
    var result = try worker.py().exec(.{
        .source =
        \\total = sum(map(int, open('numbers').read().splitlines()))
        \\with open('log', 'a') as f:
        \\    f.write(str(total))
        ,
    });
    defer result.deinit();
    try equal("", result.stdout);
    try equal("", result.stderr);
    try expect(result.code == 0);
    const reader = try worker.scope(.{ .permissions = .{ .read = &.{"/work"} } });
    var receipt = try reader.sh.exec(.{ .source = "cat log" });
    defer receipt.deinit();
    try expect(receipt.exit_code == 0);
    try equal("", receipt.stderr);
    try equal("42", receipt.stdout);
    try expect(try os.fs.appendFile(.{ .path = "log", .data = "B" }) == .committed);

    const start = std.Io.Timestamp.now(init.io, .awake);
    var restored = try os.js.restore(bytes.written());
    defer restored.deinit();
    try expect(restored.state().events.len == 0);
    try expect(restored.state().pending.len == 1);
    const pending = restored.state().pending[0];
    try equal("calculate", pending.tool);
    try restored.resolve(.{ .id = pending.id, .value = receipt.stdout });
    try expect(restored.state().pending.len == 1);
    const read = restored.state().pending[0];
    try equal("read", read.tool);
    const current = try reader.fs.readFile(.{ .path = "log", .buffer = &buf });
    var json: [64]u8 = undefined;
    const value = try std.fmt.bufPrint(&json, "{f}", .{std.json.fmt(current, .{})});
    try restored.resolve(.{ .id = read.id, .value = value });
    try expect(restored.state().status == .done);
    try expect(restored.state().events.len == 1);
    const answer = restored.state().events[0].output.text;
    try equal("42/42B", answer);
    const end = std.Io.Timestamp.now(init.io, .awake);
    return .{
        .answer = answer[0..6].*,
        .snapshot_bytes = bytes.written().len,
        .resume_ns = @intCast(end.nanoseconds - start.nanoseconds),
    };
}
