//! Suspend a pipeline or script and hand its checkpoint to another host through a store.
const std = @import("std");
const sdk = @import("sdk");
const expect = std.testing.expect;
const expectError = std.testing.expectError;
const equal = std.testing.expectEqualStrings;

const Script = struct {
    spawn: sdk.Os.StoredOwner.SpawnScript,
    grants: u4,
    expected: []const u8,
};

const scripts = [_]Script{
    .{
        .spawn = .{ .id = "copy", .name = "python", .source = "x = 40\nprint(x + 2)" },
        .grants = 4,
        .expected = "42\n",
    },
    .{
        .spawn = .{ .id = "copy", .name = "sh", .source = "printf hi | cat" },
        .grants = 8,
        .expected = "hi",
    },
};

pub fn main(init: std.process.Init) !void {
    var memory: sdk.Os.MemoryStore = .{ .gpa = init.gpa, .io = init.io };
    defer memory.deinit();
    const store = memory.store();
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    if (args.len == 1) {
        try denials(init, store);
        try narrowing(init, store);
        try branches(init, store);
        try takeover(init, store);
        for (scripts) |script| {
            const id = script.spawn.name;
            try checkpointScript(init, store, id, script);
            try expectError(error.PermissionDenied, sdk.Os.restoreStored(init.gpa, init.io, .{
                .store = store,
                .id = id,
                .grants = ~script.grants,
            }));
            try resumeScript(init, store, id, script, false);
        }
        try checkpoint(init, store);
        try expectError(error.PermissionDenied, sdk.Os.restoreStored(init.gpa, init.io, .{
            .store = store,
            .grants = 1,
        }));
    } else if (args.len == 2) {
        const command = args[1];
        inline for (scripts) |script| {
            if (std.mem.eql(u8, command, "create-" ++ script.spawn.name)) {
                try checkpointScript(init, store, "default", script);
                return writeHead(init, store);
            }
            if (std.mem.eql(u8, command, "resume-" ++ script.spawn.name)) {
                try readHead(init, store);
                return resumeScript(init, store, "default", script, true);
            }
        }
        if (std.mem.eql(u8, command, "create")) {
            try checkpoint(init, store);
            return writeHead(init, store);
        }
        if (!std.mem.eql(u8, command, "resume")) return error.InvalidCommand;
        try readHead(init, store);
    } else return error.InvalidCommand;

    var os = try sdk.Os.restoreStored(init.gpa, init.io, .{
        .store = store,
        .grants = 3,
    });
    defer os.deinit();
    var output: [4096]u8 = undefined;
    const job = try os.wait(.{ .id = "copy", .buffer = &output });
    try expect(job.status == .exited);
    // Two parent polls, four upstream polls and six downstream polls.
    try expect(job.fuel == 12);
    try equal("AB", job.stdout);
    try expectError(error.Busy, os.spawn(.{ .id = "again", .name = "cat" }));
    try std.Io.File.stdout().writeStreamingAll(init.io, job.stdout);
}

fn writeHead(init: std.process.Init, store: sdk.Os.JobStore) !void {
    const bytes = try init.arena.allocator().alloc(u8, 16 << 10);
    const head = (try store.load(store.context, "default", bytes)) orelse return error.NotFound;
    return std.Io.File.stdout().writeStreamingAll(init.io, bytes[0..head.len]);
}

fn readHead(init: std.process.Init, store: sdk.Os.JobStore) !void {
    var stdin = std.Io.File.stdin().readerStreaming(init.io, &.{});
    const bytes = try stdin.interface.allocRemaining(init.arena.allocator(), .limited(16 << 10));
    const result = try store.compare_exchange(store.context, .{
        .id = "default",
        .expected = null,
        .head = bytes,
    });
    try expect(result == .stored);
}

fn checkpointScript(
    init: std.process.Init,
    store: sdk.Os.JobStore,
    id: []const u8,
    script: Script,
) !void {
    var os = try sdk.Os.createStored(init.gpa, init.io, .{
        .store = store,
        .id = id,
        .grants = script.grants,
    });
    defer os.deinit();
    try os.spawnScript(script.spawn);
    try os.step();
    var output: [4096]u8 = undefined;
    const job = try os.getJob(.{ .id = script.spawn.id, .buffer = &output });
    try expect(job.status == .running);
    try expect(job.fuel == 1);
    try expectError(error.PermissionDenied, os.scope(.{ .grants = ~script.grants, .fuel = 10 }));
    try os.@"suspend"();
}

fn resumeScript(
    init: std.process.Init,
    store: sdk.Os.JobStore,
    id: []const u8,
    script: Script,
    emit: bool,
) !void {
    var os = try sdk.Os.restoreStored(init.gpa, init.io, .{
        .store = store,
        .id = id,
        .grants = script.grants,
    });
    defer os.deinit();
    var output: [4096]u8 = undefined;
    const job = try os.wait(.{ .id = script.spawn.id, .buffer = &output });
    try expect(job.status == .exited);
    try equal(script.expected, job.stdout);
    if (emit) try std.Io.File.stdout().writeStreamingAll(init.io, job.stdout);
}

fn checkpoint(init: std.process.Init, store: sdk.Os.JobStore) !void {
    var os = try sdk.Os.createStored(init.gpa, init.io, .{
        .store = store,
        .grants = 3,
    });
    defer os.deinit();
    try os.spawn(.{ .id = "copy", .name = "pipe", .stdin = "AB" });
    for (0..5) |_| try os.step();
    var output: [2]u8 = undefined;
    const job = try os.getJob(.{ .id = "copy", .buffer = &output });
    try expect(job.status == .running);
    try expect(job.fuel == 5);
    try equal("A", job.stdout);
    try os.@"suspend"();
    try expectError(error.OwnershipLost, os.wait(.{ .id = "copy", .buffer = &output }));
}

fn denials(init: std.process.Init, store: sdk.Os.JobStore) !void {
    try expectError(error.NotFound, sdk.Os.restoreStored(init.gpa, init.io, .{ .store = store }));
    var os = try sdk.Os.createStored(init.gpa, init.io, .{ .store = store, .id = "empty" });
    defer os.deinit();
    try expectError(error.PermissionDenied, os.spawn(.{ .id = "copy", .name = "cat" }));
    try expectError(error.PermissionDenied, os.spawn(.{ .id = "copy", .name = "pipe" }));
    for (scripts) |script| try expectError(error.PermissionDenied, os.spawnScript(script.spawn));
    try expectError(error.NotCheckpointable, os.spawn(.{ .id = "copy", .name = "js" }));
    try expectError(error.NotCheckpointable, os.spawn(.{ .id = "copy", .name = "shell" }));
    try expectError(error.Invalid, os.fork(.{ .id = "bad/id", .grants = 0, .fuel = 1 }));
    try expectError(error.Invalid, os.scope(.{ .grants = 0, .fuel = 0 }));
    try expectError(error.Invalid, os.fork(.{ .id = "bad", .grants = 0, .fuel = 1_000_001 }));
    try expectError(error.OwnershipLost, sdk.Os.createStored(init.gpa, init.io, .{
        .store = store,
        .id = "empty",
    }));
}

fn narrowing(init: std.process.Init, store: sdk.Os.JobStore) !void {
    var os = try sdk.Os.createStored(init.gpa, init.io, .{
        .store = store,
        .id = "scoped",
        .grants = 15,
    });
    defer os.deinit();
    var source: [4097]u8 = @splat(' ');
    @memcpy(source[0.."import os".len], "import os");
    try expectError(error.Invalid, os.spawnScript(.{
        .id = "copy",
        .name = "python",
        .source = &source,
    }));
    try expectError(error.NotCheckpointable, os.spawnScript(.{
        .id = "copy",
        .name = "python",
        .source = source[0..4096],
    }));
    try expectError(error.NotCheckpointable, os.spawnScript(.{
        .id = "copy",
        .name = "sh",
        .source = "cat /work/input",
    }));
    try os.scope(.{ .grants = 1, .fuel = 1 });
    try os.scope(.{ .grants = 15, .fuel = 1_000_000 });
    for (scripts) |script| try expectError(error.PermissionDenied, os.spawnScript(script.spawn));
    try expectError(error.PermissionDenied, os.spawn(.{ .id = "copy", .name = "pipe" }));
    try os.spawn(.{ .id = "copy", .name = "cat", .stdin = "AB" });
    try expectError(error.PermissionDenied, os.scope(.{ .grants = 2, .fuel = 1 }));
    try os.@"suspend"();
    try expectError(error.PermissionDenied, sdk.Os.restoreStored(init.gpa, init.io, .{
        .store = store,
        .id = "scoped",
        .grants = 2,
    }));
    var restored = try sdk.Os.restoreStored(init.gpa, init.io, .{
        .store = store,
        .id = "scoped",
        .grants = 3,
    });
    defer restored.deinit();
    var output: [2]u8 = undefined;
    const job = try restored.wait(.{ .id = "copy", .buffer = &output });
    try expect(job.status == .limited);
    try expect(job.fuel == 1);
    try equal("", job.stdout);
    try expectError(error.Busy, restored.scope(.{ .grants = 3, .fuel = 10 }));
}

fn branches(init: std.process.Init, store: sdk.Os.JobStore) !void {
    var parent = try sdk.Os.createStored(init.gpa, init.io, .{
        .store = store,
        .id = "parent",
        .grants = 3,
    });
    defer parent.deinit();
    try parent.spawn(.{ .id = "copy", .name = "pipe", .stdin = "AB" });
    for (0..5) |_| try parent.step();
    var output: [2]u8 = undefined;
    const inspect: sdk.Os.StoredOwner.Inspect = .{ .id = "copy", .buffer = &output };
    try equal("A", (try parent.getJob(inspect)).stdout);
    try expectError(error.Limited, parent.scope(.{ .grants = 3, .fuel = 4 }));
    try expectError(error.PermissionDenied, parent.fork(.{ .id = "kid", .grants = 1, .fuel = 6 }));
    const options: sdk.Os.StoredOwner.Fork = .{ .id = "kid", .grants = 3, .fuel = 6 };
    var child = try parent.fork(options);
    defer child.deinit();
    try expectError(error.OwnershipLost, parent.fork(options));
    const limited = try child.wait(inspect);
    try expect(limited.status == .limited);
    try expect(limited.fuel == 6);
    try equal("A", limited.stdout);
    try expectError(error.Busy, child.fork(.{ .id = "grandchild", .grants = 3, .fuel = 7 }));
    const unchanged = try parent.getJob(inspect);
    try expect(unchanged.status == .running);
    try expect(unchanged.fuel == 5);
    try equal("A", unchanged.stdout);
    var current = try sdk.Os.restoreStored(init.gpa, init.io, .{
        .store = store,
        .id = "parent",
        .grants = 3,
        .takeover = true,
    });
    defer current.deinit();
    try expectError(error.OwnershipLost, parent.fork(.{ .id = "stale", .grants = 3, .fuel = 10 }));
    try expectError(error.NotFound, sdk.Os.restoreStored(init.gpa, init.io, .{
        .store = store,
        .id = "stale",
        .grants = 3,
        .takeover = true,
    }));
    const finished = try current.wait(inspect);
    try expect(finished.status == .exited);
    try expect(finished.fuel == 12);
    try equal("AB", finished.stdout);
}

fn takeover(init: std.process.Init, store: sdk.Os.JobStore) !void {
    var original = try sdk.Os.createStored(init.gpa, init.io, .{
        .store = store,
        .id = "live",
        .grants = 1,
    });
    defer original.deinit();
    try original.spawn(.{ .id = "copy", .name = "cat", .stdin = "AB" });
    try expectError(error.Busy, sdk.Os.restoreStored(init.gpa, init.io, .{
        .store = store,
        .id = "live",
        .grants = 1,
    }));
    var replacement = try sdk.Os.restoreStored(init.gpa, init.io, .{
        .store = store,
        .id = "live",
        .grants = 1,
        .takeover = true,
    });
    defer replacement.deinit();
    try expectError(error.OwnershipLost, original.step());
    var output: [2]u8 = undefined;
    try expectError(error.OwnershipLost, original.getJob(.{ .id = "copy", .buffer = &output }));
    var current = try sdk.Os.restoreStored(init.gpa, init.io, .{
        .store = store,
        .id = "live",
        .grants = 1,
        .takeover = true,
    });
    defer current.deinit();
    // A takeover can publish identical bytes. The fresh token alone fences the reader.
    try expectError(error.OwnershipLost, replacement.getJob(.{ .id = "copy", .buffer = &output }));
    try current.cancel();
    var receipt = try sdk.Os.restoreStored(init.gpa, init.io, .{
        .store = store,
        .id = "live",
        .grants = 1,
    });
    defer receipt.deinit();
    try expectError(error.OwnershipLost, current.wait(.{ .id = "copy", .buffer = &output }));
    const job = try receipt.wait(.{ .id = "copy", .buffer = &output });
    try expect(job.status == .cancelled);
    try expect(job.fuel == 0);
    try equal("", job.stdout);
}
