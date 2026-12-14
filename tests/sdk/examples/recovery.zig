//! Transfer a pipeline, script, Python file request or manual JavaScript cell through a host store.
const std = @import("std");
const sdk = @import("sdk");
const expect = std.testing.expect;
const expectError = std.testing.expectError;
const equal = std.testing.expectEqualStrings;
const Owner = sdk.Os.StoredOwner;

const order_source =
    \\
    \\  const tasks = [tools.next(0), tools.next(0), tools.next(0)]
    \\  let order = ''
    \\  for (const task of tasks) task.then(v => { order += v })
    \\  const winner = await Promise.race(tasks)
    \\  const values = await Promise.all(tasks)
    \\  await tools.edit(winner + '/' + order + '/' + values.join(''))
    \\
;

const Script = struct {
    spawn: sdk.Os.StoredOwner.SpawnScript,
    grants: u5,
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
    if (args.len == 4) {
        const crash = std.mem.eql(u8, args[1], "crash-order");
        if (!crash and !std.mem.eql(u8, args[1], "create-order")) return error.InvalidCommand;
        const order = args[2];
        if (order.len != 3 or args[3].len != 1 or args[3][0] < '0' or args[3][0] > '2')
            return error.InvalidCommand;
        for ("ABC") |letter| {
            if (std.mem.indexOfScalar(u8, order, letter) == null) return error.InvalidCommand;
        }
        try checkpointOrder(init, store, "default", order, args[3][0] - '0');
        return writeHead(init, store, crash);
    }
    if (args.len == 1) {
        try denials(init, store);
        try narrowing(init, store);
        try branches(init, store);
        try takeover(init, store);
        try fileTransfers(init, store);
        try checkpointOrder(init, store, "ordered", "CAB", 1);
        try resumeOrder(init, store, "ordered");
        for ([_][]const u8{ "js", "lost" }) |id| {
            const record = std.mem.eql(u8, id, "js");
            try checkpointJs(init, store, id, record);
            try expectError(error.PermissionDenied, sdk.Os.restoreStored(init.gpa, init.io, .{
                .store = store,
                .id = id,
                .grants = 15,
                .takeover = true,
            }));
            try resumeJs(init, store, id, record);
        }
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
        return transfer(init, store, null);
    }
    if (args.len != 2) return error.InvalidCommand;
    return transfer(init, store, args[1]);
}

fn transfer(init: std.process.Init, store: sdk.Os.JobStore, action: ?[]const u8) !void {
    if (action) |command| {
        inline for (file_cuts) |cut| {
            if (std.mem.eql(u8, command, "crash-" ++ @tagName(cut))) {
                var os = try sdk.Os.createStored(init.gpa, init.io, .{
                    .store = store,
                    .grants = 20,
                });
                defer os.deinit();
                try checkpointFile(&os, cut);
                return writeHead(init, store, true);
            }
            if (std.mem.eql(u8, command, "resume-" ++ @tagName(cut))) {
                try readHead(init, store);
                return resumeFile(init, store, "default", cut);
            }
        }
        if (std.mem.eql(u8, command, "resume-order")) {
            try readHead(init, store);
            return resumeOrder(init, store, "default");
        }
        inline for (.{ "js", "lost" }) |name| {
            const record = std.mem.eql(u8, name, "js");
            if (std.mem.eql(u8, command, "create-" ++ name)) {
                try checkpointJs(init, store, "default", record);
                return writeHead(init, store, false);
            }
            if (std.mem.eql(u8, command, "resume-" ++ name)) {
                try readHead(init, store);
                return resumeJs(init, store, "default", record);
            }
        }
        inline for (scripts) |script| {
            if (std.mem.eql(u8, command, "create-" ++ script.spawn.name)) {
                try checkpointScript(init, store, "default", script);
                return writeHead(init, store, false);
            }
            if (std.mem.eql(u8, command, "resume-" ++ script.spawn.name)) {
                try readHead(init, store);
                return resumeScript(init, store, "default", script, true);
            }
        }
        if (std.mem.eql(u8, command, "create")) {
            try checkpoint(init, store);
            return writeHead(init, store, false);
        }
        if (!std.mem.eql(u8, command, "resume")) return error.InvalidCommand;
        try readHead(init, store);
    }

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

fn writeHead(init: std.process.Init, store: sdk.Os.JobStore, crash: bool) !void {
    const bytes = try init.arena.allocator().alloc(u8, 28 << 10);
    const head = (try store.load(store.context, "default", bytes)) orelse return error.NotFound;
    const stdout = std.Io.File.stdout();
    if (crash) {
        var size: [4]u8 = undefined;
        std.mem.writeInt(u32, &size, head.len, .little);
        try stdout.writeStreamingAll(init.io, &size);
    }
    try stdout.writeStreamingAll(init.io, bytes[0..head.len]);
    if (crash) {
        var byte: [1]u8 = undefined;
        var stdin = std.Io.File.stdin().readerStreaming(init.io, &byte);
        _ = try stdin.interface.takeByte();
    }
}

fn readHead(init: std.process.Init, store: sdk.Os.JobStore) !void {
    var stdin = std.Io.File.stdin().readerStreaming(init.io, &.{});
    const bytes = try stdin.interface.allocRemaining(init.arena.allocator(), .limited(28 << 10));
    const result = try store.compare_exchange(store.context, .{
        .id = "default",
        .expected = null,
        .head = bytes,
    });
    try expect(result == .stored);
}

const FileCut = enum { file, accepted, recorded };
const file_cuts = [_]FileCut{ .file, .accepted, .recorded };

// This fixture stands for a token the host authenticates independently of the stored head.
const file_job: Owner.SpawnPythonFiles = .{
    .id = "copy",
    .binding = .{
        1,  2,  3,  4,  5,  6,  7,  8,  9,  10, 11, 12, 13, 14, 15, 16,
        17, 18, 19, 20, 21, 22, 23, 24, 25, 26, 27, 28, 29, 30, 31, 32,
    },
    .read = true,
    .write = false,
    .source = "print(open('log').read())",
};
const file_request: Owner.PythonFileRequest = .{
    .id = file_job.id,
    .binding = file_job.binding,
    .call = 1,
    .kind = .read,
    .path = "log",
    .data = "",
};
const file_reply: Owner.RecordPythonFile = .{
    .id = file_job.id,
    .binding = file_job.binding,
    .call = file_request.call,
    .status = .ok,
    .data = "AB",
};

fn fileTransfers(init: std.process.Init, store: sdk.Os.JobStore) !void {
    inline for (.{ 4, 16 }) |grant| {
        var denied = try sdk.Os.createStored(init.gpa, init.io, .{
            .store = store,
            .id = "deny-files-" ++ std.fmt.comptimePrint("{d}", .{grant}),
            .grants = grant,
        });
        defer denied.deinit();
        try expectError(error.PermissionDenied, denied.spawnPythonFiles(file_job));
    }
    for (file_cuts) |cut| {
        var os = try sdk.Os.createStored(init.gpa, init.io, .{
            .store = store,
            .id = @tagName(cut),
            .grants = 20,
        });
        defer os.deinit();
        try checkpointFile(&os, cut);
        try resumeFile(init, store, @tagName(cut), cut);
        if (cut == .file) try expectError(error.OwnershipLost, os.acceptPythonFile(file_request));
        if (cut == .accepted) try expectError(error.OwnershipLost, os.recordPythonFile(file_reply));
    }
}

fn checkpointFile(os: *Owner, cut: FileCut) !void {
    try os.spawnPythonFiles(file_job);
    var buffer: [4096]u8 = undefined;
    const inspect: Owner.Inspect = .{ .id = file_job.id, .buffer = &buffer };
    try expect(try os.getPythonFile(inspect) == null);
    try expectError(error.Busy, os.wait(inspect));
    try expectError(error.Busy, os.step());
    try expectError(error.NotCheckpointable, os.fork(.{ .id = "fork", .grants = 20, .fuel = 100 }));
    try checkFile(os, .file);
    if (cut == .file) return;
    var other = file_request;
    other.id = "other";
    try expectError(error.NotFound, os.acceptPythonFile(other));
    other = file_request;
    other.path = "tmp";
    try expectError(error.PermissionDenied, os.acceptPythonFile(other));
    other = file_request;
    other.binding[0] ^= 1;
    try expectError(error.PermissionDenied, os.acceptPythonFile(other));
    try expectError(error.Busy, os.recordPythonFile(file_reply));
    try os.acceptPythonFile(file_request);
    try checkFile(os, .accepted);
    try expectError(error.Busy, os.acceptPythonFile(file_request));
    if (cut == .accepted) return;
    var wrong = file_reply;
    wrong.call += 1;
    try expectError(error.PermissionDenied, os.recordPythonFile(wrong));
    wrong = file_reply;
    wrong.data = "\xff";
    try expectError(error.Invalid, os.recordPythonFile(wrong));
    try os.recordPythonFile(file_reply);
    try expectError(error.Busy, os.recordPythonFile(file_reply));
    try expect(try os.getPythonFile(inspect) == null);
}

fn checkFile(os: *Owner, cut: FileCut) !void {
    var buffer: [3]u8 = undefined;
    const file = try os.getPythonFile(.{ .id = file_job.id, .buffer = &buffer }) orelse
        return error.MissingRequest;
    try expect(if (cut == .file) file.phase == .intent else file.phase == .accepted);
    try equal(&file_request.binding, &file.binding);
    try expect(file.call == file_request.call);
    try expect(file.kind == file_request.kind);
    try equal(file_request.path, file.path);
    try equal(file_request.data, file.data);
}

fn resumeFile(init: std.process.Init, store: sdk.Os.JobStore, id: []const u8, cut: FileCut) !void {
    var os = try sdk.Os.restoreStored(init.gpa, init.io, .{
        .store = store,
        .id = id,
        .grants = 20,
        .takeover = true,
    });
    defer os.deinit();
    var buffer: [4096]u8 = undefined;
    const inspect: Owner.Inspect = .{ .id = file_job.id, .buffer = &buffer };
    const emit = std.mem.eql(u8, id, "default");
    if (cut == .file) {
        try checkFile(&os, .file);
        try os.acceptPythonFile(file_request);
        try os.recordPythonFile(file_reply);
    }
    try expect(try os.getPythonFile(inspect) == null);
    if (cut == .accepted) {
        const job = try os.getJob(inspect);
        try expect(job.status == .failed);
        try equal("", job.stdout);
        if (emit) try std.Io.File.stdout().writeStreamingAll(init.io, "failed");
        return;
    }
    const job = try os.wait(inspect);
    try expect(job.status == .exited);
    try equal("AB\n", job.stdout);
    if (emit) try std.Io.File.stdout().writeStreamingAll(init.io, job.stdout);
}

fn checkpointOrder(
    init: std.process.Init,
    store: sdk.Os.JobStore,
    id: []const u8,
    order: []const u8,
    cursor: u32,
) !void {
    var vm = try sdk.Os.create(init.gpa, init.io, .{ .programs = &.{sdk.javascript(.{})} });
    defer vm.deinit();
    var cell = try vm.js.spawn(.{ .source = order_source });
    defer cell.deinit();
    const state = cell.state();
    try expect(state.status == .waiting);
    var calls: [3]Owner.BatchCall = undefined;
    try expect(state.pending.len == calls.len);
    for (state.pending, &calls, 1..) |call, *approved, number| {
        try expect(call.id == number);
        try expect(call.timer_ms == null);
        try equal("next", call.tool);
        try equal("0", call.input);
        approved.* = .{ .call = call.id, .tool = call.tool, .arguments = call.input };
    }
    var bytes: [20 << 10]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&bytes);
    try cell.snapshot(&writer);
    const request: Owner.BatchRequest = .{
        .id = "copy",
        .calls = &calls,
        .snapshot = writer.buffered(),
    };
    if (std.mem.eql(u8, id, "ordered")) try batchDenials(init, store, request);
    var os = try sdk.Os.createStored(init.gpa, init.io, .{
        .store = store,
        .id = id,
        .grants = 16,
    });
    defer os.deinit();
    try os.checkpointBatch(request);
    try os.acceptBatch(request);
    for (order, 0..) |letter, i| {
        try os.recordReply(.{
            .id = request.id,
            .call = letter - 'A' + 1,
            .reply = order[i..][0..1],
        });
    }
    var buffer: [28 << 10]u8 = undefined;
    const saved = try os.getBatch(.{ .id = request.id, .buffer = &buffer });
    try expect(saved.phase == .recorded);
    try expect(saved.cursor == 0);
    try expect(saved.replies.len == 3);
    for (saved.replies, order) |reply, letter| try equal(&.{letter}, reply.reply);
    if (std.mem.eql(u8, id, "ordered")) {
        try expectError(error.PermissionDenied, os.advanceBatch(.{
            .id = request.id,
            .call = saved.replies[1].call,
            .snapshot = request.snapshot,
        }));
    }
    try deliver(&os, &cell, saved.replies[0..cursor]);
}

fn batchDenials(init: std.process.Init, store: sdk.Os.JobStore, request: Owner.BatchRequest) !void {
    var denied = try sdk.Os.createStored(init.gpa, init.io, .{
        .store = store,
        .id = "no-order",
        .grants = 15,
    });
    defer denied.deinit();
    try expectError(error.PermissionDenied, denied.checkpointBatch(request));
    var os = try sdk.Os.createStored(init.gpa, init.io, .{
        .store = store,
        .id = "partial",
        .grants = 16,
    });
    defer os.deinit();
    try os.checkpointBatch(request);
    var other = request;
    other.calls = &.{ request.calls[1], request.calls[0], request.calls[2] };
    try expectError(error.PermissionDenied, os.acceptBatch(other));
    other = request;
    other.snapshot = request.snapshot[1..];
    try expectError(error.PermissionDenied, os.acceptBatch(other));
    const first: Owner.Record = .{ .id = request.id, .call = 3, .reply = "C" };
    try expectError(error.Busy, os.recordReply(first));
    try os.acceptBatch(request);
    try expectError(error.Busy, os.acceptBatch(request));
    try expectError(error.PermissionDenied, os.recordReply(.{
        .id = request.id,
        .call = 4,
        .reply = "D",
    }));
    try os.recordReply(first);
    try expectError(error.Busy, os.recordReply(first));
    var next = try sdk.Os.restoreStored(init.gpa, init.io, .{
        .store = store,
        .id = "partial",
        .grants = 16,
        .takeover = true,
    });
    defer next.deinit();
    const late: Owner.Record = .{ .id = request.id, .call = 1, .reply = "A" };
    try expectError(error.OwnershipLost, os.recordReply(late));
    try expectError(error.Busy, next.acceptBatch(request));
    try expectError(error.Busy, next.recordReply(late));
    try expectError(error.Busy, next.advanceBatch(.{
        .id = request.id,
        .call = first.call,
        .snapshot = request.snapshot,
    }));
    var buffer: [28 << 10]u8 = undefined;
    const saved = try next.getBatch(.{ .id = request.id, .buffer = &buffer });
    try expect(saved.phase == .uncertain);
    try expect(saved.cursor == 0);
    try expect(saved.replies.len == 1);
    try equal("C", saved.replies[0].reply);
}

fn deliver(os: *Owner, cell: *sdk.Cell, replies: []const Owner.Reply) !void {
    var bytes: [20 << 10]u8 = undefined;
    for (replies) |reply| {
        try expect(reply.call >= 1 and reply.call <= 3);
        const letter = "ABC"[reply.call - 1];
        try equal(&.{letter}, reply.reply);
        try cell.resolve(.{ .id = reply.call, .value = &.{ '"', reply.reply[0], '"' } });
        var writer: std.Io.Writer = .fixed(&bytes);
        try cell.snapshot(&writer);
        try os.advanceBatch(.{
            .id = "copy",
            .call = reply.call,
            .snapshot = writer.buffered(),
        });
    }
}

fn resumeOrder(init: std.process.Init, store: sdk.Os.JobStore, id: []const u8) !void {
    var os = try sdk.Os.restoreStored(init.gpa, init.io, .{
        .store = store,
        .id = id,
        .grants = 16,
        .takeover = true,
    });
    defer os.deinit();
    var buffer: [28 << 10]u8 = undefined;
    const saved = try os.getBatch(.{ .id = "copy", .buffer = &buffer });
    try expect(saved.phase == .recorded);
    try expect(saved.fuel == 3);
    try expect(saved.calls.len == 3);
    for (saved.calls, 1..) |call, number| {
        try expect(call.call == number);
        try equal("next", call.tool);
        try equal("0", call.arguments);
    }
    var vm = try sdk.Os.create(init.gpa, init.io, .{ .programs = &.{sdk.javascript(.{})} });
    defer vm.deinit();
    var cell = try vm.js.restore(saved.snapshot);
    defer cell.deinit();
    const suffix = saved.replies[saved.cursor..];
    const waits = cell.state().pending;
    try expect(waits.len == suffix.len);
    for (waits) |wait| {
        try expect(wait.timer_ms == null);
        try equal("next", wait.tool);
        try equal("0", wait.input);
        for (suffix) |reply| {
            if (reply.call == wait.id) break;
        } else return error.UnexpectedCall;
    }
    try deliver(&os, &cell, suffix);
    const state = cell.state();
    try expect(state.status == .waiting);
    try expect(state.pending.len == 1);
    const edit = state.pending[0];
    try expect(edit.id == 4);
    try equal("edit", edit.tool);
    const arena = init.arena.allocator();
    const value = try std.json.parseFromSliceLeaky([]const u8, arena, edit.input, .{});
    const final = try os.getBatch(.{ .id = "copy", .buffer = &buffer });
    try expect(final.cursor == 3);
    try expect(final.phase == .recorded);
    if (std.mem.eql(u8, id, "default"))
        return std.Io.File.stdout().writeStreamingAll(init.io, value);
    try equal("C/CAB/ABC", value);
}

fn pending(state: sdk.State) !sdk.Call {
    try expect(state.status == .waiting);
    try expect(state.pending.len == 1);
    const call = state.pending[0];
    try expect(call.id == 1);
    try equal("append", call.tool);
    try equal("\"B\"", call.input);
    return call;
}

fn checkpointJs(
    init: std.process.Init,
    store: sdk.Os.JobStore,
    id: []const u8,
    record: bool,
) !void {
    var vm = try sdk.Os.create(init.gpa, init.io, .{ .programs = &.{sdk.javascript(.{})} });
    defer vm.deinit();
    var cell = try vm.js.spawn(.{ .source = "text(await tools.append('B'))" });
    defer cell.deinit();
    const call = try pending(cell.state());
    var bytes: [16 << 10]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&bytes);
    try cell.snapshot(&writer);
    const request: sdk.Os.StoredOwner.Request = .{
        .id = "copy",
        .call = call.id,
        .tool = call.tool,
        .snapshot = writer.buffered(),
        .arguments = call.input,
    };
    if (std.mem.eql(u8, id, "js")) {
        var denied = try sdk.Os.createStored(init.gpa, init.io, .{
            .store = store,
            .id = "no-js",
            .grants = 15,
        });
        defer denied.deinit();
        try expectError(error.PermissionDenied, denied.checkpointCell(request));
    }
    var os = try sdk.Os.createStored(init.gpa, init.io, .{
        .store = store,
        .id = id,
        .grants = 16,
    });
    defer os.deinit();
    try os.checkpointCell(request);
    var output: [18 << 10]u8 = undefined;
    const inspect: sdk.Os.StoredOwner.Inspect = .{ .id = request.id, .buffer = &output };
    const intent = try os.getCell(inspect);
    try expect(intent.phase == .intent);
    try expect(intent.fuel == 0);
    try equal(request.snapshot, intent.snapshot);
    try expectError(error.NotCheckpointable, os.step());
    try expectError(error.NotCheckpointable, os.wait(inspect));
    try expectError(error.NotCheckpointable, os.fork(.{ .id = "clone", .grants = 16, .fuel = 1 }));
    try substitutions(&os, request);
    try os.acceptEffect(request);
    try expectError(error.Busy, os.acceptEffect(request));
    if (record) {
        // Only the fresh acceptance authorizes this append.
        var reply: [2]u8 = undefined;
        var out: std.Io.Writer = .fixed(&reply);
        try out.writeAll("A");
        try out.writeByte(call.input[1]);
        try os.recordEffect(.{ .id = request.id, .call = call.id, .reply = out.buffered() });
    }
}

fn substitutions(os: *sdk.Os.StoredOwner, request: sdk.Os.StoredOwner.Request) !void {
    var other = request;
    other.id = "other";
    try expectError(error.PermissionDenied, os.acceptEffect(other));
    other = request;
    // Equivalent JSON values do not authorize a different wire encoding.
    other.arguments = "\"\\u0042\"";
    try expectError(error.PermissionDenied, os.acceptEffect(other));
    other = request;
    other.tool = "delete";
    try expectError(error.PermissionDenied, os.acceptEffect(other));
    other = request;
    other.call += 1;
    try expectError(error.PermissionDenied, os.acceptEffect(other));
    other = request;
    var bytes: [16 << 10]u8 = undefined;
    @memcpy(bytes[0..request.snapshot.len], request.snapshot);
    bytes[0] ^= 1;
    other.snapshot = bytes[0..request.snapshot.len];
    try expectError(error.PermissionDenied, os.acceptEffect(other));
}

fn resumeJs(init: std.process.Init, store: sdk.Os.JobStore, id: []const u8, recorded: bool) !void {
    var os = try sdk.Os.restoreStored(init.gpa, init.io, .{
        .store = store,
        .id = id,
        .grants = 16,
        .takeover = true,
    });
    defer os.deinit();
    var buffer: [18 << 10]u8 = undefined;
    const saved = try os.getCell(.{ .id = "copy", .buffer = &buffer });
    try expect(saved.fuel == 1);
    try expect(saved.call == 1);
    try equal("append", saved.tool);
    try equal("\"B\"", saved.arguments);
    try expectError(error.Busy, os.acceptEffect(.{
        .id = "copy",
        .call = saved.call,
        .tool = saved.tool,
        .arguments = saved.arguments,
        .snapshot = saved.snapshot,
    }));
    try expectError(error.Busy, os.recordEffect(.{ .id = "copy", .call = 1, .reply = "late" }));
    const emit = std.mem.eql(u8, id, "default");
    if (!recorded) {
        try expect(saved.phase == .uncertain);
        try equal("", saved.reply);
        if (emit) try std.Io.File.stdout().writeStreamingAll(init.io, "uncertain");
        return;
    }
    try expect(saved.phase == .recorded);
    try equal("AB", saved.reply);
    var vm = try sdk.Os.create(init.gpa, init.io, .{ .programs = &.{sdk.javascript(.{})} });
    defer vm.deinit();
    var cell = try vm.js.restore(saved.snapshot);
    defer cell.deinit();
    const call = try pending(cell.state());
    const value = try std.json.Stringify.valueAlloc(init.gpa, saved.reply, .{});
    defer init.gpa.free(value);
    try cell.resolve(.{ .id = call.id, .value = value });
    try expect(cell.state().status == .done);
    const text = cell.state().events[0].output.text;
    try equal("AB", text);
    if (emit) try std.Io.File.stdout().writeStreamingAll(init.io, text);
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
