//! Drive `stores.zig` through the public `sdk` module: claim, transfer and replay private
//! files with the in-process memory store.
const std = @import("std");
const sdk = @import("sdk");
const host = @import("test_host.zig");
const repeat = host.repeat;
const testing = std.testing;
const gpa = testing.allocator;
const io = testing.io;
const Runtime = sdk.Runtime;
const expect = testing.expect;
const expectEqual = testing.expectEqual;
const expectEqualStrings = testing.expectEqualStrings;
const expectError = testing.expectError;

test "memory: claims only the selected machine and keeps its writes" {
    var store = try sdk.stores.memory(gpa, io);
    defer store.deinit();
    try expectError(error.Unsupported, Runtime.create(gpa, io, .{ .id = "work" }));
    try expectError(error.NotFound, Runtime.restore(gpa, io, .{ .store = &store }));
    {
        var box = try Runtime.createLite(gpa, io, .{
            .id = "work",
            .store = &store,
            .tools = &.{sdk.fs(.{})},
        });
        defer box.deinit();
        try expectEqualStrings("work", box.id.?);
        try expectError(error.AlreadyExists, Runtime.create(gpa, io, .{
            .id = "work",
            .store = &store,
        }));
        try expect(try box.fs.writeFile(.{ .path = "log", .data = "\xff", .mode = .create }) ==
            .committed);
        const view = try box.scope(.{});
        try expect(try view.fs.appendFile(.{ .path = "log", .data = "A" }) == .committed);
    }
    var next = try Runtime.restoreLite(gpa, io, .{
        .id = "work",
        .store = &store,
        .tools = &.{sdk.fs(.{})},
    });
    defer next.deinit();
    var buf: [4]u8 = undefined;
    try expectEqualStrings("\xffA", try next.fs.readFile(.{ .path = "log", .buffer = &buf }));
    var other = try Runtime.create(gpa, io, .{ .store = &store });
    defer other.deinit();
    try expectEqualStrings("default", other.id.?);
    try expectError(error.NotFound, other.fs.readFile(.{ .path = "log", .buffer = &buf }));
    // A second claim of the same machine fences the first owner.
    var claim = try Runtime.restore(gpa, io, .{ .store = &store });
    defer claim.deinit();
    try expectError(error.OwnershipLost, other.fs.appendFile(.{ .path = "log", .data = "x" }));
}

test "memory: replays only the exact last edit with current permission" {
    var store = try sdk.stores.memory(gpa, io);
    defer store.deinit();
    var box = try Runtime.create(gpa, io, .{
        .files = &.{.{ .path = "/work/log", .data = "A" }},
        .store = &store,
    });
    defer box.deinit();
    var buf: [8]u8 = undefined;
    const log: Runtime.Files.Lines = .{ .path = "log", .buffer = &buf };
    const file = (try box.fs.readText(log)).file;
    const edit: Runtime.Files.Edit = .{
        .file = file,
        .old_text = "A",
        .new_text = "B",
        .request = .{ .stream = "a", .sequence = 1 },
    };
    const result = try box.fs.edit(edit);
    try expect(result == .committed);
    try expectError(error.Denied, Runtime.restore(gpa, io, .{
        .store = &store,
        .permissions = .{ .read = &.{}, .write = &.{} },
    }));
    try expect(try box.fs.appendFile(.{ .path = "log", .data = "C" }) == .committed);
    {
        var next = try Runtime.restore(gpa, io, .{ .store = &store });
        defer next.deinit();
        try expectError(error.OwnershipLost, box.fs.readText(log));
        try expectError(error.OwnershipLost, box.fs.edit(edit));
        const denied = try next.scope(.{ .permissions = .{ .read = &.{"/work"} } });
        try expectError(error.Denied, denied.fs.edit(edit));
        const replay = try next.fs.edit(edit);
        try expect(std.meta.eql(result.committed.version, replay.committed.version));
        var changed = edit;
        changed.new_text = "D";
        try expectError(error.Mismatch, next.fs.edit(changed));
        var gap = edit;
        gap.request = .{ .stream = "a", .sequence = 3 };
        try expectError(error.Gap, next.fs.edit(gap));
        var second = edit;
        second.request = .{ .stream = "a", .sequence = 2 };
        try expect(try next.fs.edit(second) == .conflict);
    }
    var last = try Runtime.restore(gpa, io, .{ .store = &store });
    defer last.deinit();
    try expectError(error.Retired, last.fs.edit(edit));
    try expectEqualStrings("BC", (try last.fs.readText(log)).text);
    // A plain volume has no journal for an edit request.
    var plain = try Runtime.create(gpa, io, .{ .files = &.{.{ .path = "/work/log", .data = "A" }} });
    defer plain.deinit();
    var request = edit;
    request.file = (try plain.fs.readText(log)).file;
    try expectError(error.Unsupported, plain.fs.edit(request));
}

test "memory: preserves the suffix across leaf splits and tail extension" {
    var store = try sdk.stores.memoryWithKey(gpa, @splat(7));
    defer store.deinit();
    const tail = try repeat(gpa, "\xe9\x9b\xaa\n", 1 << 17);
    defer gpa.free(tail);
    const seed = try std.mem.concat(gpa, u8, &.{ "A\n", tail });
    defer gpa.free(seed);
    {
        var box = try Runtime.create(gpa, io, .{
            .files = &.{.{ .path = "/work/log", .data = seed }},
            .store = &store,
        });
        defer box.deinit();
        var buf: [64]u8 = undefined;
        for (0..10) |_| {
            const line = try box.fs.readText(.{ .path = "log", .line_count = 1, .buffer = &buf });
            try expect(try box.fs.edit(.{
                .file = line.file,
                .old_text = "A",
                .new_text = "AX",
            }) == .committed);
            try expect(try box.fs.appendFile(.{ .path = "log", .data = "!" }) == .committed);
        }
    }
    var next = try Runtime.restore(gpa, io, .{ .store = &store });
    defer next.deinit();
    const buffer = try gpa.alloc(u8, 1 << 20);
    defer gpa.free(buffer);
    const bytes = try next.fs.readFile(.{ .path = "log", .buffer = buffer });
    const want = try std.mem.concat(gpa, u8, &.{ "AXXXXXXXXXX\n", tail, "!!!!!!!!!!" });
    defer gpa.free(want);
    try expectEqualStrings(want, bytes);
    const end = try next.fs.readText(.{ .path = "log", .start_line = (1 << 17) + 2, .buffer = buffer });
    try expectEqualStrings("!!!!!!!!!!", end.text);
    try expectEqual(1, end.line_count);
}

const tools: []const Runtime.Tool = &.{ sdk.javascript(.{}), sdk.fs(.{}), sdk.sh(), sdk.python() };

test "memory: shell and Python edits survive the loss of their owner without a checkpoint" {
    var store = try sdk.stores.memory(gpa, io);
    defer store.deinit();
    var box = try Runtime.create(gpa, io, .{ .store = &store, .tools = tools });
    defer box.deinit();
    var appended = try box.sh.exec("printf 120 >> n");
    appended.deinit();
    var added = try box.py.exec("v = int(open('n').read())\nopen('n', 'w').write(str(v + 8))", .{});
    try expectEqual(0, added.exit_code);
    added.deinit();
    // The owner dies at a pending action, with no checkpoint taken.
    var cell = try box.js.spawn("await tools.hand.run('build')", .{ .id = "turn-1" });
    try expect(try cell.next() != null);
    cell.deinit();
    var next = try Runtime.restore(gpa, io, .{ .store = &store, .tools = tools });
    defer next.deinit();
    try host.expectRun(next.js, "text(await tools.fs.readFile('n', 'utf8'))", "128");
    // The fenced owner's scripts commit nothing (009-durability D1).
    try expectError(error.OwnershipLost, box.sh.exec("printf 9 >> n"));
    try expectError(error.OwnershipLost, box.py.exec("open('n', 'a').write('9')", .{}));
    var cat = try next.sh.exec("cat n");
    defer cat.deinit();
    try expectEqualStrings("128", cat.stdout);
}

test "memory: a shell checkpoint resumes in the stored runtime without repeating its append" {
    var store = try sdk.stores.memory(gpa, io);
    defer store.deinit();
    const source = "printf A >> log; hand build; cat log";
    var operation: [64]u8 = undefined;
    var named: []const u8 = "";
    const saved = first: {
        var box = try Runtime.create(gpa, io, .{ .store = &store, .tools = tools });
        defer box.deinit();
        var cell = try box.sh.spawn(source, .{ .id = "turn-1" });
        defer cell.deinit();
        const wait = (try cell.next()) orelse return error.NoWait;
        const id = wait.pending[0].operation_id;
        try expect(std.mem.startsWith(u8, id, "turn-1/"));
        named = operation[0..id.len];
        @memcpy(operation[0..id.len], id);
        break :first try cell.checkpoint();
    };
    defer gpa.free(saved);
    var next = try Runtime.restore(gpa, io, .{ .store = &store, .tools = tools });
    defer next.deinit();
    var cell = try next.sh.restoreCheckpoint(saved, &.{});
    defer cell.deinit();
    const wait = (try cell.next()) orelse return error.NoWait;
    // The restored wait names the journaled operation, so the Hand answers from its receipt.
    try expectEqualStrings(named, wait.pending[0].operation_id);
    try cell.resolve(.{ .id = wait.pending[0].id, .value = "{\"status\":0,\"stdout\":\"built\\n\"}" });
    try expect(try cell.next() == null);
    try expectEqualStrings(
        "{\"exitCode\":0,\"stderr\":\"\",\"stdout\":\"built\\nA\"}",
        cell.state().value orelse "",
    );
}

test "memory: a named pipe restores empty and carries bytes between processes again" {
    var store = try sdk.stores.memory(gpa, io);
    defer store.deinit();
    {
        var box = try Runtime.create(gpa, io, .{ .store = &store, .tools = tools });
        defer box.deinit();
        // The bytes left in the pipe end with the run.
        var made = try box.sh.exec("echo keep > log; mkfifo pipe; echo lost > pipe");
        defer made.deinit();
        try expectEqualStrings("", made.stderr);
        try expectEqual(0, made.exit_code);
    }
    var next = try Runtime.restore(gpa, io, .{ .store = &store, .tools = tools });
    defer next.deinit();
    // The reader starts first, so an ordinary empty file would end it before the write.
    var run = try next.sh.exec(
        \\cat log; [ -p pipe ] && echo named; [ -f log ] && [ ! -p log ] && echo plain
        \\cat < pipe & echo again > pipe; wait
        \\mkfifo pipe 2> /dev/null; echo $?
    );
    defer run.deinit();
    try expectEqualStrings("keep\nnamed\nplain\nagain\n1\n", run.stdout);
    try expectEqualStrings("", run.stderr);
    // The pipe's bytes never reach the stored file.
    var buf: [8]u8 = undefined;
    try expectEqualStrings("", try next.fs.readFile(.{ .path = "pipe", .buffer = &buf }));
}

test "memory: a checkpoint holds a named pipe" {
    const saved = first: {
        var box = try Runtime.create(gpa, io, .{ .tools = tools });
        defer box.deinit();
        var made = try box.sh.exec("mkfifo pipe");
        defer made.deinit();
        var cell = try box.sh.spawn("hand build; cat < pipe & echo A > pipe; wait", .{});
        defer cell.deinit();
        _ = (try cell.next()) orelse return error.NoWait;
        break :first try cell.checkpoint();
    };
    defer gpa.free(saved);
    var next = try Runtime.create(gpa, io, .{ .tools = tools });
    defer next.deinit();
    var cell = try next.sh.restoreCheckpoint(saved, &.{});
    defer cell.deinit();
    const wait = (try cell.next()) orelse return error.NoWait;
    try cell.resolve(.{ .id = wait.pending[0].id, .value = "{\"status\":0,\"stdout\":\"\"}" });
    try expect(try cell.next() == null);
    try expectEqualStrings(
        "{\"exitCode\":0,\"stderr\":\"\",\"stdout\":\"A\\n\"}",
        cell.state().value orelse "",
    );
}
