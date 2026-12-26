//! One SDK transcript line followed by a raw checkpoint, for tests/sdk/parity.ts.
const std = @import("std");
const sdk = @import("sdk");

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    if (args.len == 3 and std.mem.eql(u8, args[1], "--sources")) return sources(init, args[2]);
    if (args.len == 3 and std.mem.eql(u8, args[1], "--fresh")) return fresh(init, args[2]);
    if (args.len == 3 and std.mem.eql(u8, args[1], "--python")) return python(init, args[2]);
    if (args.len == 4 and std.mem.eql(u8, args[1], "--shared")) return shared(init, args[2], args[3]);
    if (args.len == 3 and std.mem.eql(u8, args[1], "--host-commands")) return hostCommands(init, args[2]);
    if (args.len == 3 and std.mem.eql(u8, args[1], "--inspect")) return inspect(init, args[2]);
    if (args.len >= 2 and std.mem.eql(u8, args[1], "--lib")) return library(init, args[2..]);
    if (args.len >= 2 and std.mem.eql(u8, args[1], "--image-build")) return buildImage(init, args[2..]);
    if (args.len == 3 and std.mem.eql(u8, args[1], "--image-run")) return runImage(init, args[2]);
    if (args.len == 2 and std.mem.eql(u8, args[1], "--declarations")) return declarations(init);
    if (args.len == 2 and std.mem.eql(u8, args[1], "--live")) return live(init);
    if (args.len == 2 and std.mem.eql(u8, args[1], "--handoff")) return handoff(init);
    if (args.len == 2 and std.mem.eql(u8, args[1], "--mount-metadata")) return mountMetadata(init);
    if (args.len == 2 and std.mem.eql(u8, args[1], "--stored-scripts")) return storedScripts(init);
    if (args.len == 2 and std.mem.eql(u8, args[1], "--blocked-sync")) return blockedSync(init);
    if (args.len == 2 and std.mem.eql(u8, args[1], "--operation-ids")) return operationIds(init);
    if (args.len == 2 and std.mem.eql(u8, args[1], "--shell-bounds")) return shellBounds(init);
    if (args.len == 2 and std.mem.eql(u8, args[1], "--nested-budget")) return nestedBudget(init);
    if (args.len == 2 and std.mem.eql(u8, args[1], "--locales")) return locales(init);
    var box = try sdk.Runtime.create(init.gpa, init.io, .{ .tools = &.{sdk.javascript(.{})} });
    defer box.deinit();
    if (args.len == 4 and std.mem.eql(u8, args[1], "--drain"))
        return drain(init, box, args[2], args[3]);
    if (args.len == 3 and std.mem.eql(u8, args[1], "--nested")) {
        var run = try box.js.exec(args[2], .{});
        defer run.deinit();
        if (run.output.len == 0 or run.output[0] != .text) return error.Unexpected;
        return std.Io.File.stdout().writeStreamingAll(init.io, run.output[0].text);
    }
    if (args.len == 4 and std.mem.eql(u8, args[1], "--admission"))
        return admission(init.gpa, box, args[2], args[3]);
    var stdin = std.Io.File.stdin().readerStreaming(init.io, &.{});
    const input = try stdin.interface.allocRemaining(arena, .limited(8 << 20));
    if (args.len == 4 and std.mem.eql(u8, args[1], "--manual"))
        return manual(init, args[2], args[3], input);
    if (args.len == 3 and std.mem.eql(u8, args[1], "--incompatible"))
        return incompatible(init, args[2], input);
    if (args.len == 3 and std.mem.eql(u8, args[1], "--loop")) return loop(init, box, args[2], input);
    if (args.len == 3 and std.mem.eql(u8, args[1], "--replay")) return replay(init, box, args[2], input);
    if (args.len == 4) {
        var session = if (input.len == 0)
            try box.js.session.create(.{})
        else
            try box.js.session.restore(input);
        defer session.deinit();
        const turn = try session.spawn(if (input.len == 0) args[1] else args[3], .{
            .typescript = input.len == 0,
        });
        var buffer: [4096]u8 = undefined;
        var stdout = std.Io.File.stdout().writerStreaming(init.io, &buffer);
        try describe(turn.state(), &stdout.interface);
        try stdout.interface.writeByte('\n');
        if (input.len == 0) try session.snapshot(&stdout.interface);
        return stdout.interface.flush();
    }
    var cell = if (input.len == 0) try box.js.spawn(args[1], .{
        .bytes = try handles(arena, init.environ_map.get("ZEMBED_BYTES") orelse ""),
        .context = init.environ_map.get("ZEMBED_CONTEXT"),
        .deterministic = try seeded(init.environ_map.get("ZEMBED_DETERMINISTIC")),
        .limits = .{ .slice = try std.fmt.parseInt(u64, args[2], 10) },
    }) else try box.js.restore(input);
    defer cell.deinit();

    // A deterministic scenario settles each call at this time.
    const now: ?f64 = if (init.environ_map.get("ZEMBED_NOW")) |n| try std.fmt.parseFloat(f64, n) else null;
    var buffer: [4096]u8 = undefined;
    var stdout = std.Io.File.stdout().writerStreaming(init.io, &buffer);
    const out = &stdout.interface;
    try describe(cell.state(), out);
    if (input.len == 0) {
        try out.writeByte('\n');
        try cell.snapshot(out);
    } else {
        for (0..1024) |_| {
            const state = cell.state();
            switch (state.status) {
                .paused => try cell.proceed(),
                .waiting => {
                    const id = state.pending[state.pending.len - 1].id;
                    if (id == 2) {
                        try cell.reject(.{ .id = id, .message = "denied" });
                    } else try cell.resolve(.{ .id = id, .value = "42", .now = now });
                },
                .ok, .failed, .limited => break,
            }
            if (cell.state().status != .paused) try describe(cell.state(), out);
        } else return error.TooManySteps;
        try out.writeByte('\n');
    }
    try out.flush();
}

// Zig borrows a report until the next step, so record the first wait before advancing.
fn drain(init: std.process.Init, box: sdk.Runtime, source: []const u8, order: []const u8) !void {
    var cell = try box.js.spawn(source, .{});
    defer cell.deinit();
    var buffer: [4096]u8 = undefined;
    var stdout = std.Io.File.stdout().writerStreaming(init.io, &buffer);
    var ids = std.mem.tokenizeScalar(u8, order, ',');
    const first = try std.fmt.parseInt(u32, ids.next() orelse return error.NoCall, 10);
    try cell.resolve(.{ .id = first, .value = order[0..ids.index] });
    var cursor: ?sdk.Cell.Cursor = null;
    var removed: ?[]const u32 = null;
    var report = cell.delta(&cursor, &removed);
    try describe(report, &stdout.interface);
    if (cell.reject(.{ .id = first, .message = "duplicate" })) |_| {
        return error.Duplicate;
    } else |err| if (err != error.UnknownCall) return err;
    while (ids.next()) |id| {
        try cell.resolve(.{ .id = try std.fmt.parseInt(u32, id, 10), .value = id });
        report = cell.delta(&cursor, &removed);
    }
    try describe(report, &stdout.interface);
    try stdout.interface.flush();
}

fn manual(init: std.process.Init, lang: []const u8, source: []const u8, saved: []const u8) !void {
    var box = try sdk.Runtime.create(init.gpa, init.io, .{
        .tools = &.{ sdk.javascript(.{}), sdk.fs(.{}), sdk.sh(), sdk.python() },
    });
    defer box.deinit();
    const language = std.meta.stringToEnum(enum { js, sh, py }, lang) orelse return error.Unexpected;
    var cell = switch (language) {
        inline else => |tag| blk: {
            const runner = @field(box, @tagName(tag));
            if (saved.len == 0) break :blk try runner.spawn(source, .{});
            break :blk try runner.restoreCheckpoint(saved, &.{});
        },
    };
    defer cell.deinit();
    const wait = (try cell.next()) orelse return error.Unexpected;
    try std.testing.expectEqual(1, wait.pending.len);
    const call = wait.pending[0];
    const out = std.Io.File.stdout();
    if (saved.len == 0) {
        try out.writeStreamingAll(init.io, call.tool);
        try out.writeStreamingAll(init.io, "\n");
        const bytes = try cell.checkpoint();
        defer init.gpa.free(bytes);
        return out.writeStreamingAll(init.io, bytes);
    }
    try std.testing.expectEqual(0, wait.events.len);
    try std.testing.expectError(error.UnknownCall, cell.reject(.{ .id = call.id + 1, .message = "late" }));
    try cell.resolve(.{ .id = call.id, .value = if (std.mem.endsWith(u8, call.tool, ".command"))
        \\{"status":1,"stderr":"late\n"}
    else
        "\"7\"" });
    try std.testing.expect(try cell.next() == null);
    var result = try cell.result(null);
    defer result.deinit();
    try out.writeStreamingAll(init.io, result.value orelse return error.Unexpected);
}

// Restore another release's checkpoint and print the reason the SDK names for its refusal.
fn incompatible(init: std.process.Init, lang: []const u8, saved: []const u8) !void {
    var box = try sdk.Runtime.create(init.gpa, init.io, .{
        .tools = &.{ sdk.javascript(.{}), sdk.sh() },
    });
    defer box.deinit();
    const restored = if (std.mem.eql(u8, lang, "sh"))
        box.sh.restoreCheckpoint(saved, &.{})
    else
        box.js.restoreCheckpoint(saved, &.{});
    const reason = if (restored) |cell| blk: {
        var resumed = cell;
        resumed.deinit();
        break :blk "resumed";
    } else |err| switch (err) {
        error.IncompatibleFormat => "format",
        error.IncompatibleSpecVersion => "spec-version",
        error.IncompatibleFingerprint => "fingerprint",
        else => @errorName(err),
    };
    try std.Io.File.stdout().writeStreamingAll(init.io, reason);
}

// Start a cell with `next` and checkpoint it, or restore one and answer each pass with 42.
fn loop(init: std.process.Init, box: sdk.Runtime, source: []const u8, input: []const u8) !void {
    var cell = if (input.len == 0)
        try box.js.spawn(source, .{})
    else
        try box.js.restoreCheckpoint(input, &.{
            .{ .reject = .{ .id = 3, .message = "late" } },
            .{ .resolve = .{ .id = 2, .value = "42" } },
        });
    defer cell.deinit();
    var buffer: [4096]u8 = undefined;
    var stdout = std.Io.File.stdout().writerStreaming(init.io, &buffer);
    const out = &stdout.interface;
    while (try cell.next()) |state| {
        try describe(state, out);
        if (input.len == 0) {
            try out.writeByte('\n');
            const bytes = try cell.checkpoint();
            defer init.gpa.free(bytes);
            try out.writeAll(bytes);
            return out.flush();
        }
        try cell.resolve(.{ .id = state.pending[0].id, .value = "42" });
    }
    var run = try cell.result(null);
    defer run.deinit();
    try out.writeAll("result:");
    for (run.output) |item| try out.print("text:{s}|", .{item.text});
    try out.writeByte('\n');
    try out.flush();
}

// Replay the TypeScript answers in stdin, then settle each remaining call with 42.
fn replay(init: std.process.Init, box: sdk.Runtime, source: []const u8, input: []const u8) !void {
    const arena = init.arena.allocator();
    const answers = try parseAnswers(arena, input);
    var cell = try box.js.spawn(source, .{
        .answers = answers,
        .deterministic = try seeded(init.environ_map.get("ZEMBED_DETERMINISTIC")),
        .id = "replay-1",
    });
    defer cell.deinit();
    var buffer: [4096]u8 = undefined;
    var stdout = std.Io.File.stdout().writerStreaming(init.io, &buffer);
    const out = &stdout.interface;
    try describe(cell.state(), out);
    for (0..64) |_| {
        const state = cell.state();
        if (state.status != .waiting) break;
        try cell.resolve(.{ .id = state.pending[state.pending.len - 1].id, .value = "42" });
        try describe(cell.state(), out);
    }
    try out.writeByte('\n');
    try out.flush();
}

// The TypeScript JSON form of answers, which the Zig SDK takes as `Cell.Answered`.
fn parseAnswers(arena: std.mem.Allocator, text: []const u8) ![]const sdk.Cell.Answered {
    const json = try std.json.parseFromSliceLeaky(std.json.Value, arena, text, .{});
    const items = json.array.items;
    const answers = try arena.alloc(sdk.Cell.Answered, items.len);
    for (items, answers) |item, *answer| {
        const object = item.object;
        const call = object.get("call").?.object;
        if (std.mem.eql(u8, call.get("type").?.string, "clock")) {
            const pairs = object.get("value").?.array.items;
            const run = try arena.alloc(sdk.Cell.Reading, pairs.len);
            for (pairs, run) |pair, *reading| reading.* = .{
                .ms = @floatFromInt(pair.array.items[0].integer),
                .count = @intCast(pair.array.items[1].integer),
            };
            answer.* = .{ .clock = run };
            continue;
        }
        const id: u32 = @intCast(call.get("id").?.integer);
        answer.* = .{ .call = if (std.mem.eql(u8, call.get("type").?.string, "timer")) .{
            .id = id,
            .tool = "setTimeout",
            .input = "null",
            .timer_ms = @intCast(call.get("delayMs").?.integer),
        } else .{
            .id = id,
            .tool = call.get("name").?.string,
            .input = try std.json.Stringify.valueAlloc(arena, call.get("input").?, .{}),
            .omitted = call.get("omitted") != null,
        } };
        if (object.get("message")) |message| answer.message = message.string;
        if (object.get("value")) |value| answer.value = try std.json.Stringify.valueAlloc(arena, value, .{});
        if (object.get("now")) |now| answer.now = switch (now) {
            .integer => |n| @floatFromInt(n),
            else => now.float,
        };
    }
    return answers;
}

// Write the image of the setup scripts to stdout, or the build error and its message.
fn buildImage(init: std.process.Init, scripts: []const [:0]const u8) !void {
    const arena = init.arena.allocator();
    const parts = try arena.alloc([]const u8, scripts.len);
    for (scripts, parts) |script, *part| part.* = script;
    var message: [1024]u8 = undefined;
    var text = std.Io.Writer.fixed(&message);
    const out = std.Io.File.stdout();
    const image = sdk.images.build(init.gpa, .{ .scripts = parts, .diagnostic = &text }) catch |err| {
        const line = try arena.print("{t}: {s}", .{ err, text.buffered() });
        return out.writeStreamingAll(init.io, line);
    };
    defer init.gpa.free(image);
    return out.writeStreamingAll(init.io, image);
}

// Run one fresh source on the image from stdin, or report that create refused the image.
fn runImage(init: std.process.Init, source: []const u8) !void {
    var stdin = std.Io.File.stdin().readerStreaming(init.io, &.{});
    const image = try stdin.interface.allocRemaining(init.arena.allocator(), .limited(256 << 20));
    const out = std.Io.File.stdout();
    var box = sdk.Runtime.create(init.gpa, init.io, .{
        .tools = &.{sdk.javascript(.{ .image = image })},
    }) catch |err| switch (err) {
        error.InvalidImage => return out.writeStreamingAll(init.io, "invalid"),
        else => return err,
    };
    defer box.deinit();
    var diagnostics: sdk.Diagnostics = .{ .arena = .init(init.gpa) };
    defer diagnostics.arena.deinit();
    var run = box.js.exec(source, .{ .diagnostics = &diagnostics }) catch |err| {
        if (diagnostics.failure) |failure| std.debug.print("{s}\n{s}\n", .{ failure.message, failure.stack orelse "" });
        return err;
    };
    defer run.deinit();
    if (run.output.len == 0 or run.output[0] != .text) return error.Unexpected;
    return out.writeStreamingAll(init.io, run.output[0].text);
}

// Report whether the linked image holds every named library, then run one check of it.
fn library(init: std.process.Init, names: []const [:0]const u8) !void {
    const arena = init.arena.allocator();
    const lib = try arena.alloc(sdk.Runtime.Library, names.len);
    for (names, lib) |name, *item| item.* = std.meta.stringToEnum(sdk.Runtime.Library, name) orelse
        return error.UnknownLibrary;
    const out = std.Io.File.stdout();
    var box = sdk.Runtime.create(init.gpa, init.io, .{
        .tools = &.{sdk.javascript(.{ .lib = lib })},
    }) catch |err| switch (err) {
        error.Unsupported => return out.writeStreamingAll(init.io, "unsupported"),
        else => return err,
    };
    defer box.deinit();
    var run = try box.js.exec("text(typeof Intl)", .{});
    defer run.deinit();
    if (run.output.len == 0 or run.output[0] != .text) return error.Unexpected;
    return out.writeStreamingAll(init.io, run.output[0].text);
}

// A fresh run takes context and bytes and reports its messages through the event hook.
fn fresh(init: std.process.Init, source: []const u8) !void {
    var box = try sdk.Runtime.create(init.gpa, init.io, .{ .tools = &.{sdk.javascript(.{})} });
    defer box.deinit();
    var buffer: [4096]u8 = undefined;
    var stdout = std.Io.File.stdout().writerStreaming(init.io, &buffer);
    const out = &stdout.interface;
    const Hook = struct {
        fn observe(context: ?*anyopaque, event: sdk.Event) std.Io.Cancelable!void {
            const writer: *std.Io.Writer = @ptrCast(@alignCast(context.?));
            if (event == .message) writer.print("message:{s}:{s}|", .{
                event.message.name,
                event.message.data,
            }) catch {};
        }
    };
    var run = try box.js.exec(source, .{
        .context = "{\"n\":21}",
        .bytes = &.{.{ .name = "input", .data = &.{ 1, 2, 3 } }},
        .on_event = Hook.observe,
        .event_context = out,
    });
    defer run.deinit();
    for (run.output) |item| try out.print("text:{s}", .{item.text});
    try out.flush();
}

// Python reads and writes the seeded file with `x` on stdin and prints `code|stdout|stderr`.
fn python(init: std.process.Init, source: []const u8) !void {
    var box = try sdk.Runtime.create(init.gpa, init.io, .{
        .tools = &.{ sdk.fs(.{}), sdk.python() },
        .files = &.{.{ .path = "/work/data.txt", .data = "3\n4\n" }},
    });
    defer box.deinit();
    var result = try box.py.exec(source, .{ .stdin = "x" });
    defer result.deinit();
    var buffer: [4096]u8 = undefined;
    var stdout = std.Io.File.stdout().writerStreaming(init.io, &buffer);
    try stdout.interface.print("{d}|{s}|{s}", .{ result.exit_code, result.stdout, result.stderr });
    try stdout.interface.flush();
}

// One tool and one site that JavaScript, Python and the shell reach. Prints a cell's first text,
// or a script's `code|stdout|stderr`.
fn shared(init: std.process.Init, language: []const u8, source: []const u8) !void {
    const Host = struct {
        fn echo(_: ?*anyopaque, _: std.Io, call: sdk.Invocation) std.Io.Cancelable!sdk.Answer {
            if (std.mem.eql(u8, call.input, "\"no\"")) return .{ .message = "Refused" };
            return .{ .value = call.input };
        }

        fn send(
            _: ?*anyopaque,
            _: std.Io,
            hop: sdk.Runtime.Network.Hop,
        ) std.Io.Cancelable!sdk.Runtime.Network.Reply {
            const moved = std.mem.endsWith(u8, hop.url, "/hop");
            const bytes = hop.allocator.dupe(u8, if (moved) "/price" else "21") catch
                return .{ .message = "Tool failed" };
            if (moved) return .{ .response = .{ .status = 307, .location = bytes } };
            return .{ .response = .{ .status = 200, .body = bytes } };
        }
    };
    var box = try sdk.Runtime.create(init.gpa, init.io, .{
        .permissions = .{ .net = &.{"api.example.org"} },
        .tools = &.{
            sdk.javascript(.{}),
            sdk.fs(.{}),
            sdk.sh(),
            sdk.python(),
            sdk.network(.{ .send = Host.send }),
            sdk.tool(.{ .name = "market", .actions = &.{.{ .name = "echo", .run = Host.echo }} }),
        },
    });
    defer box.deinit();
    var buffer: [4096]u8 = undefined;
    var stdout = std.Io.File.stdout().writerStreaming(init.io, &buffer);
    const out = &stdout.interface;
    if (std.mem.eql(u8, language, "js")) {
        var run = try box.js.exec(source, .{});
        defer run.deinit();
        try out.writeAll(run.output[0].text);
        return out.flush();
    }
    var result = try if (std.mem.eql(u8, language, "sh")) box.sh.exec(source) else box.py.exec(source, .{});
    defer result.deinit();
    try out.print("{d}|{s}|{s}", .{ result.exit_code, result.stdout, result.stderr });
    try out.flush();
}

// Leaves `grep` to the host, answers it once and prints `argv stdin|stdout`.
fn hostCommands(init: std.process.Init, source: []const u8) !void {
    var box = try sdk.Runtime.create(init.gpa, init.io, .{ .tools = &.{sdk.sh()} });
    defer box.deinit();
    var cell = try box.sh.spawn(source, .{ .host_commands = &.{"grep"} });
    defer cell.deinit();
    const arena = init.arena.allocator();
    const parse = std.json.parseFromSliceLeaky;
    const call = (try cell.next()).?.pending[0];
    const Input = struct { argv: []const []const u8, stdin: []const u8 };
    const input = try parse(Input, arena, call.input, .{ .ignore_unknown_fields = true, .allocate = .alloc_always });
    try cell.resolve(.{ .id = call.id, .value = "{\"status\":0,\"stdout\":\"p\\nq\\n\"}" });
    std.debug.assert(try cell.next() == null);
    const Output = struct { stdout: []const u8 };
    const output = try parse(Output, arena, cell.state().value.?, .{ .ignore_unknown_fields = true });
    var buffer: [1024]u8 = undefined;
    var stdout = std.Io.File.stdout().writerStreaming(init.io, &buffer);
    try stdout.interface.print("{f} {s}|{s}", .{ std.json.fmt(input.argv, .{}), input.stdin, output.stdout });
    try stdout.interface.flush();
}

// The shared inspection case of tests/sdk/parity.ts: a file, a tool and a network grant.
fn inspect(init: std.process.Init, source: []const u8) !void {
    var box = try sdk.Runtime.create(init.gpa, init.io, .{
        .permissions = .{ .net = &.{"api.example.org"} },
        .tools = &.{
            sdk.fs(.{}),
            sdk.sh(),
            sdk.python(),
            sdk.network(.{ .send = refuse }),
            sdk.tool(.{ .name = "market", .actions = &.{.{ .name = "quote", .run = ignore }} }),
        },
        .files = &.{.{ .path = "/work/a.txt", .data = "beta\n" }},
    });
    defer box.deinit();
    var buffer: [4096]u8 = undefined;
    var stdout = std.Io.File.stdout().writerStreaming(init.io, &buffer);
    const out = &stdout.interface;
    // Spawn's verdicts, exec's, then spawn's with two commands left to the host.
    const runs = [_]sdk.Runtime.Shell.Inspect{
        .{},
        .{ .exec = true },
        .{ .host_commands = &.{ "grep", "python3" } },
    };
    for (runs, 0..) |options, i| {
        var inspection = try box.sh.inspect(source, options);
        defer inspection.deinit();
        if (i != 0) try out.writeByte('\n');
        try summarize(out, inspection.report);
    }
    try out.flush();
}

fn summarize(out: *std.Io.Writer, report: @FieldType(sdk.Runtime.Shell.Inspection, "report")) !void {
    try out.print("{} {}", .{ report.complete, report.runnable() });
    for (report.commands) |c| {
        try out.print(";{d} {s} {t} ", .{ c.line, c.name orelse "-", c.kind });
        if (c.reason) |r| try out.print("{t}", .{r}) else try out.writeByte('-');
        if (c.options) |o| try out.print(" {} [", .{o}) else try out.writeAll(" - [");
        for (c.paths, 0..) |p, i| {
            if (i != 0) try out.writeByte(',');
            const access = if (p.write) "write" else "read";
            try out.print("{s}:{s}=", .{ access, p.path });
            if (p.allowed) |a| try out.print("{}", .{a}) else try out.writeAll("null");
        }
        try out.writeAll("] [");
        for (c.urls, 0..) |u, i| {
            if (i != 0) try out.writeByte(',');
            try out.print("{s}={}", .{ u.url, u.allowed });
        }
        try out.writeByte(']');
    }
}

// Decode comma-separated `name:hex` pairs into the cell's byte handles.
fn handles(arena: std.mem.Allocator, text: []const u8) ![]const sdk.Bytes {
    var list: std.ArrayList(sdk.Bytes) = .empty;
    var pairs = std.mem.tokenizeScalar(u8, text, ',');
    while (pairs.next()) |pair| {
        const colon = std.mem.indexOfScalar(u8, pair, ':') orelse return error.Unexpected;
        const hex = pair[colon + 1 ..];
        const data = try arena.alloc(u8, hex.len / 2);
        _ = try std.fmt.hexToBytes(data, hex);
        try list.append(arena, .{ .name = pair[0..colon], .data = data });
    }
    return list.items;
}

// A fresh run, a manual cell and a session turn read the same fixed sources.
fn sources(init: std.process.Init, source: []const u8) !void {
    var box = try sdk.Runtime.create(init.gpa, init.io, .{
        .tools = &.{sdk.javascript(.{})},
        .clock = .{ .wall = wall, .monotonic = monotonic },
        .random = .{ .number = number, .bytes = fill },
    });
    defer box.deinit();
    var buffer: [4096]u8 = undefined;
    var stdout = std.Io.File.stdout().writerStreaming(init.io, &buffer);
    const out = &stdout.interface;
    var run = try box.js.exec(source, .{});
    defer run.deinit();
    try out.print("{s}|", .{run.output[0].text});
    var cell = try box.js.spawn(source, .{});
    defer cell.deinit();
    try out.print("{s}|", .{cell.state().events[0].output.text});
    var session = try box.js.session.create(.{});
    defer session.deinit();
    var turn = try session.exec(source, .{});
    defer turn.deinit();
    try out.print("{s}", .{turn.output[0].text});
    try out.flush();
}

fn wall(_: ?*anyopaque) f64 {
    return 1234;
}

fn monotonic(_: ?*anyopaque) f64 {
    return 17;
}

fn number(_: ?*anyopaque) f64 {
    return 0.25;
}

fn fill(_: ?*anyopaque, bytes: []u8) bool {
    @memset(bytes, 9);
    return true;
}

fn admission(
    gpa: std.mem.Allocator,
    box: sdk.Runtime,
    source: []const u8,
    script: []const u8,
) !void {
    var session = try box.js.session.create(.{});
    defer session.deinit();
    try std.testing.expectError(error.Denied, session.exec(source, .{ .tools = &.{} }));
    var allowed = try session.exec(source, .{ .tools = &.{"js"} });
    defer allowed.deinit();
    try std.testing.expectEqual(1, allowed.output.len);
    try std.testing.expectEqualStrings("42", allowed.output[0].text);

    var diag = sdk.Diagnostics.init(gpa);
    defer diag.deinit();
    // A failed turn still reports the writes the session keeps.
    const stop = "store('checkpoint', 42); throw new Error('oops')";
    try std.testing.expectError(error.Failed, session.exec(stop, .{ .diagnostics = &diag }));
    try std.testing.expectEqual(1, diag.stored.len);
    try std.testing.expectEqualStrings("checkpoint", diag.stored[0].key);
    try std.testing.expectEqualStrings("42", diag.stored[0].value);
    var after = try session.exec("text(load('checkpoint'))", .{});
    defer after.deinit();
    try std.testing.expectEqualStrings("42", after.output[0].text);
    try std.testing.expectError(error.Limited, box.js.exec(script, .{ .diagnostics = &diag }));
    try std.testing.expectEqual(sdk.Limit.operations, diag.limit.?);
    try std.testing.expectEqual(1, diag.output.len);
    try std.testing.expectEqualStrings("before", diag.output[0].text);
    const probe = try box.fs.writeFile(.{ .path = "partial", .data = "ok", .mode = .create });
    try std.testing.expect(probe == .committed);
}

fn describe(state: sdk.State, out: *std.Io.Writer) !void {
    try out.print("{s}[", .{@tagName(state.status)});
    for (state.pending) |call| try out.print("{d},", .{call.id});
    try out.writeByte(']');
    for (state.events) |event| switch (event) {
        .call => |c| try out.print("{s}:{d}:{s}|", .{ c.tool, c.id, c.input }),
        .output => |o| switch (o) {
            .text => |t| try out.print("text:{s}|", .{t}),
            .audio => |a| try out.print("audio:{s}|", .{a.data_url}),
            .image => return error.Unexpected,
        },
        .store => |s| try out.print("{s}={s}|", .{ s.key, s.value }),
        .cleared => |id| try out.print("clear:{d}|", .{id}),
        .message => |m| try out.print("message:{s}:{s}|", .{ m.name, m.data }),
        .log => |l| try out.print("log:{s}:{s}|", .{ @tagName(l.level), l.text }),
        .notice => |n| try out.print("notice:{s}|", .{n}),
        .yield => try out.writeAll("yield|"),
    };
    if (state.value) |value| try out.print("value:{s}|", .{value});
}

// Parse `seed:startedAt` into a deterministic cell's options.
fn seeded(text: ?[]const u8) !?sdk.Deterministic {
    const value = text orelse return null;
    const colon = std.mem.indexOfScalar(u8, value, ':') orelse return error.Invalid;
    return .{
        .seed = try std.fmt.parseInt(u64, value[0..colon], 10),
        .started_at = try std.fmt.parseFloat(f64, value[colon + 1 ..]),
    };
}

fn ignore(_: ?*anyopaque, _: std.Io, _: sdk.Invocation) std.Io.Cancelable!sdk.Answer {
    return .{ .value = "null" };
}

fn refuse(
    _: ?*anyopaque,
    _: std.Io,
    _: sdk.Runtime.Network.Hop,
) std.Io.Cancelable!sdk.Runtime.Network.Reply {
    return .{ .message = "Unreachable" };
}

// The shared declaration case of tests/sdk/parity.ts: two custom tools and a network grant.
fn declarations(init: std.process.Init) !void {
    var box = try sdk.Runtime.createLite(init.gpa, init.io, .{
        .permissions = .{ .net = &.{"api.example.org"} },
        .tools = &.{
            sdk.network(.{ .send = refuse }),
            sdk.tool(.{ .name = "market", .actions = &.{
                .{
                    .name = "quote",
                    .description = "Returns the price of `units` units.\nRounds to cents.",
                    .schema =
                    \\{"type":"object","properties":{
                    \\  "units":{"type":"integer","description":"How many"},
                    \\  "side":{"enum":["buy","sell"]}
                    \\},"required":["units"]}
                    ,
                    .run = ignore,
                },
                .{ .name = "ping", .run = ignore },
            } }),
            sdk.tool(.{ .name = "music", .sync = true, .actions = &.{.{
                .name = "track",
                .description = "Plays */ now",
                .schema =
                \\{"$ref":"#/$defs/Label","enum":["A"],"$defs":{"Label":{"type":"string"}}}
                ,
                .run = ignore,
            }} }),
            sdk.search(),
        },
    });
    defer box.deinit();
    const text = try box.declarations(init.gpa);
    defer init.gpa.free(text);
    return std.Io.File.stdout().writeStreamingAll(init.io, text);
}

// The live mount worker of the shared case: one file `/log`, a journal keyed by ID, and an epoch
// check before the journal. The journal copies each request into the run's arena.
const Journal = struct {
    const L = sdk.live;
    const Entry = struct { id: []const u8, op: L.Op, bytes: []const u8, reply: L.Reply };
    arena: std.mem.Allocator,
    epoch: u32 = 0,
    file: L.Reply = .{ .bytes = "A", .revision = 1 },
    entries: std.ArrayList(Entry) = .empty,
    calls: std.ArrayList(u8) = .empty,

    const binding: L.Binding = .{
        .tenant = "team",
        .provider = "local",
        .workspace = "project",
        .incarnation = "one",
    };

    fn of(context: ?*anyopaque) *Journal {
        return @ptrCast(@alignCast(context.?));
    }

    fn call(self: *Journal, comptime format: []const u8, values: anytype) L.Error!void {
        if (self.calls.items.len > 0) try self.calls.append(self.arena, ',');
        try self.calls.print(self.arena, format, values);
    }

    fn bound(_: ?*anyopaque, _: std.mem.Allocator) L.Error!L.Binding {
        return binding;
    }

    fn claim(context: ?*anyopaque, _: ?L.Binding, grants: L.Grants) L.Error!u32 {
        const self = of(context);
        try self.call("claim {} {} {d}", .{ grants.read, grants.write, grants.max_bytes });
        self.epoch += 1;
        return self.epoch;
    }

    fn execute(context: ?*anyopaque, arena: std.mem.Allocator, epoch: u32, r: L.Request) L.Error!L.Reply {
        const self = of(context);
        try self.call("{t} {s} {s}", .{ r.op, r.id, r.path });
        if (epoch != self.epoch) return error.Fenced;
        for (self.entries.items) |entry| if (std.mem.eql(u8, entry.id, r.id)) {
            if (entry.op != r.op or !std.mem.eql(u8, entry.bytes, r.bytes)) return error.Conflict;
            return .{ .bytes = try arena.dupe(u8, entry.reply.bytes), .revision = entry.reply.revision };
        };
        if (r.op == .replace and r.expected_revision != self.file.revision) return error.Conflict;
        const base = if (r.op == .replace) "" else self.file.bytes;
        self.file = .{
            .bytes = try std.mem.concat(self.arena, u8, &.{ base, r.bytes }),
            .revision = self.file.revision + @intFromBool(r.op != .read),
        };
        try self.entries.append(self.arena, .{
            .id = try self.arena.dupe(u8, r.id),
            .op = r.op,
            .bytes = try self.arena.dupe(u8, r.bytes),
            .reply = self.file,
        });
        return .{ .bytes = try arena.dupe(u8, self.file.bytes), .revision = self.file.revision };
    }
};

// A live mount's claims, fencing and saved replies, as the TypeScript case records them.
fn live(init: std.process.Init) !void {
    const L = sdk.live;
    const arena = init.arena.allocator();
    var journal: Journal = .{ .arena = arena };
    var box = try sdk.Runtime.create(init.gpa, init.io, .{
        .tools = &.{ sdk.javascript(.{}), sdk.fs(.{ .mounts = &.{.{ .path = "/w", .live = .{
            .binding = Journal.binding,
            .max_bytes = 16,
            .worker = .{
                .context = &journal,
                .binding = Journal.bound,
                .claim = Journal.claim,
                .execute = Journal.execute,
            },
        } }} }) },
    });
    defer box.deinit();
    var guest = try box.js.exec(
        \\try { await tools.fs.readFile('/w/log', 'utf8') } catch (e) { text(e.message) }
    , .{});
    defer guest.deinit();
    const append = struct {
        fn of(id: []const u8, text: []const u8) L.Request {
            return .{ .id = id, .path = "/w/log", .op = .append, .bytes = text };
        }
    }.of;
    const first = try box.fs.claim("/w");
    const one = try first.execute(arena, append("b", "B"));
    const stale = code(first.execute(arena, .{
        .id = "stale",
        .path = "/w/log",
        .op = .replace,
        .bytes = "X",
        .expected_revision = 1,
    }));
    const second = try box.fs.claim("/w");
    const fenced = code(first.execute(arena, append("b", "B")));
    const bulk = try second.bulk(arena, &.{ append("c", "C"), append("b", "B") });
    const reused = code(second.execute(arena, append("b", "D")));
    const reader = try box.scope(.{ .permissions = .{ .read = &.{"/w"}, .write = &.{} } });
    const denied = code((try reader.fs.claim("/w")).execute(arena, append("e", "E")));
    // A worker with only `execute` takes the core's epochs, and the core fences the old session.
    var epochs: Plain = .{};
    var plain = try sdk.Runtime.create(init.gpa, init.io, .{
        .tools = &.{sdk.fs(.{ .mounts = &.{.{ .path = "/x", .live = .{
            .binding = Journal.binding,
            .max_bytes = 16,
            .worker = .{ .context = &epochs, .execute = Plain.execute },
        } }} })},
    });
    defer plain.deinit();
    const old = try plain.fs.claim("/x");
    const current = try plain.fs.claim("/x");
    const at_x: L.Request = .{ .id = "x", .path = "/x/log", .op = .append };
    const core = code(old.execute(arena, at_x));
    _ = try current.execute(arena, at_x);
    const text = if (guest.output.len > 0 and guest.output[0] == .text) guest.output[0].text else "none";
    var buffer: [1024]u8 = undefined;
    const line = try std.fmt.bufPrint(
        &buffer,
        "guest:{s}|first:{s}@{d}|stale:{s}|fenced:{s}|bulk:{s}@{d},{s}@{d}|reused:{s}" ++
            "|reader:{s}|calls:{s}|core:{s},{d}",
        .{
            text,          one.bytes,           one.revision,  stale,            fenced,
            bulk[0].bytes, bulk[0].revision,    bulk[1].bytes, bulk[1].revision, reused,
            denied,        journal.calls.items, core,          epochs.epoch,
        },
    );
    try std.Io.File.stdout().writeStreamingAll(init.io, line);
}

// The shared handoff case's backend: one file `/main` at "A", revision "A", read-only.
const Pinned = struct {
    const Fs = sdk.Runtime.Filesystem;

    fn read(_: ?*anyopaque, path: []const u8, out: *std.Io.Writer) Fs.Failure!void {
        if (!std.mem.eql(u8, path, "/main")) return error.NotFound;
        out.writeAll("A") catch return error.Storage;
    }

    fn list(_: ?*anyopaque, _: []const u8, out: *Fs.Entries) Fs.Failure!void {
        try out.add("main", .file);
    }

    fn stat(_: ?*anyopaque, path: []const u8) Fs.Failure!Fs.Stat {
        if (std.mem.eql(u8, path, "/")) return .{ .kind = .directory };
        if (std.mem.eql(u8, path, "/main")) return .{ .kind = .file, .size = 1 };
        return error.NotFound;
    }

    fn version(_: ?*anyopaque, out: *std.Io.Writer) Fs.Failure!void {
        out.writeAll("A") catch return error.Storage;
    }

    const backend: Fs.Backend = .{
        .context = null,
        .read = read,
        .write = null,
        .list = list,
        .stat = stat,
        .mkdir = null,
        .remove = null,
        .rename = null,
        .version = version,
    };
};

// Each operation ID an `ops` action receives, in arrival order.
const Seen = struct {
    arena: std.mem.Allocator,
    ids: std.ArrayList(u8) = .empty,
    mutex: std.Io.Mutex = .init,

    fn leaf(ctx: ?*anyopaque, io: std.Io, call: sdk.Invocation) std.Io.Cancelable!sdk.Answer {
        const self: *Seen = @ptrCast(@alignCast(ctx.?));
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        if (self.ids.items.len != 0) self.ids.append(self.arena, ',') catch return .{ .message = "OutOfMemory" };
        self.ids.appendSlice(self.arena, call.operation_id) catch return .{ .message = "OutOfMemory" };
        return .{ .value = "1" };
    }

    fn nest(ctx: ?*anyopaque, io: std.Io, call: sdk.Invocation) std.Io.Cancelable!sdk.Answer {
        _ = try leaf(ctx, io, call);
        _ = call.runtime.invoke(.{ .name = "ops.leaf" }) catch |err| switch (err) {
            error.Canceled => return error.Canceled,
            else => return .{ .message = @errorName(err) },
        };
        return .{ .value = "1" };
    }
};

fn handoff(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    var seen: Seen = .{ .arena = arena };
    const mounts: []const sdk.Runtime.Filesystem.Mount = &.{.{ .path = "/repo", .backend = Pinned.backend }};
    var brain = try sdk.Runtime.create(init.gpa, init.io, .{ .cwd = "/repo", .tools = &.{
        sdk.javascript(.{}),
        sdk.fs(.{ .mounts = mounts }),
        sdk.tool(.{ .name = "ops", .actions = &.{
            .{ .name = "leaf", .run = Seen.leaf, .context = &seen },
            .{ .name = "nest", .run = Seen.nest, .context = &seen },
        } }),
    } });
    defer brain.deinit();
    var hand = try sdk.Runtime.create(init.gpa, init.io, .{ .cwd = "/repo", .tools = &.{sdk.fs(.{ .mounts = mounts })} });
    defer hand.deinit();
    var run = try brain.js.exec(
        \\await tools.ops.leaf(); await tools.js.exec("await tools.ops.leaf()"); await tools.ops.nest()
    , .{ .id = "turn-1" });
    run.deinit();
    _ = try brain.fs.writeFile(.{ .path = "main", .data = "brain-v1" });
    const base = try brain.fs.changes(arena, "/repo");
    const start = try hand.fs.apply(arena, "/repo", .{ .changes = base, .base = try hand.fs.changes(arena, "/repo") });
    _ = try brain.fs.writeFile(.{ .path = "main", .data = "brain-v2" });
    _ = try hand.fs.writeFile(.{ .path = "result", .data = "passed" });
    const applied = try brain.fs.apply(arena, "/repo", .{ .changes = try hand.fs.changes(arena, "/repo"), .base = base });
    var buffer: [16]u8 = undefined;
    const kept = try brain.fs.readFile(.{ .path = "main", .buffer = &buffer });
    _ = try hand.fs.writeFile(.{ .path = "main", .data = "hand" });
    const reply = try hand.fs.changes(arena, "/repo");
    const clash = try brain.fs.apply(arena, "/repo", .{ .changes = reply, .base = base });
    var moved = base;
    moved.version = "B";
    const stale = try brain.fs.apply(arena, "/repo", .{ .changes = reply, .base = moved });
    const line = try arena.print("ops:{s}|start:{f}|apply:{f}|main:{s}|clash:{f}|stale:{f}", .{
        seen.ids.items, shown(start), shown(applied), kept, shown(clash), shown(stale),
    });
    try std.Io.File.stdout().writeStreamingAll(init.io, line);
}

// The shared metadata case: a read-only backend's modes, times and links, a lazy rename, a link
// into the private tree and the edits that report them.
fn mountMetadata(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    var tree: Tree = .{};
    var box = try sdk.Runtime.create(init.gpa, init.io, .{ .cwd = "/repo", .tools = &.{
        sdk.sh(),
        sdk.fs(.{ .mounts = &.{.{ .path = "/repo", .backend = tree.backend() }} }),
    } });
    defer box.deinit();
    var buf: [64]u8 = undefined;
    const q = try box.fs.stat(.{ .path = "sql/q.sql" });
    const link_mode = (try box.fs.lstat(.{ .path = "latest" })).mode;
    const target = try arena.dupe(u8, try box.fs.readlink(.{ .path = "latest", .buffer = &buf }));
    const content = try arena.dupe(u8, try box.fs.readFile(.{ .path = "latest", .buffer = &buf }));
    try box.fs.chmod(.{ .path = "sql/q.sql", .mode = 0o600 });
    const chmod = (try box.fs.stat(.{ .path = "sql/q.sql" })).mode;
    tree.reads = 0;
    try box.fs.rename(.{ .path = "sql", .dest = "queries" });
    const before = tree.reads;
    _ = try box.fs.readFile(.{ .path = "queries/deep/c.sql", .buffer = &buf });
    _ = try box.fs.writeFile(.{ .path = "/work/todo", .data = "ship" });
    try box.fs.symlink(.{ .target = "/work/todo", .path = "todo" });
    const todo = try arena.dupe(u8, try box.fs.readFile(.{ .path = "todo", .buffer = &buf }));
    const exdev: []const u8 = if (box.fs.rename(.{ .path = "queries", .dest = "/work/q" })) |_|
        "none"
    else |err| if (err == error.CrossDevice) "cross-device" else @errorName(err);
    var shell = try box.sh.exec("mv queries/deep queries/inner && ls queries");
    defer shell.deinit();
    const listed = try std.mem.replaceOwned(u8, arena, shell.stdout, "\n", "/");
    const edits = try box.fs.changes(arena, "/repo");
    var out: std.Io.Writer.Allocating = .init(arena);
    const w = &out.writer;
    try w.print("q:{o}:{d}|latest:{o}:{s}:{s}|chmod:{o}|reads:{d},{d}|todo:{s}|exdev:{s}|sh:{d}:{s}", .{
        q.mode,          q.mtime_ms, link_mode, target, content, chmod, before, tree.reads, todo, exdev,
        shell.exit_code, listed,
    });
    try w.writeAll("|files:");
    for (edits.files, 0..) |file, i| try w.print("{s}{s}", .{ if (i == 0) "" else ",", file.path });
    try w.writeAll("|deleted:");
    for (edits.deleted, 0..) |path, i| try w.print("{s}{s}", .{ if (i == 0) "" else ",", path });
    try w.writeAll("|links:");
    for (edits.links, 0..) |link, i| try w.print("{s}{s}>{s}", .{ if (i == 0) "" else ",", link.path, link.target });
    // Every SDK lists a file's mode other than 0o644 among the modes, in path order.
    try w.writeAll("|modes:");
    var first = true;
    for (edits.files) |file| if (file.mode != 0o644) {
        try w.print("{s}{s}:{o}", .{ if (first) "" else ",", file.path, file.mode });
        first = false;
    };
    for (edits.modes) |entry| {
        try w.print("{s}{s}:{o}", .{ if (first) "" else ",", entry.path, entry.mode });
        first = false;
    }
    try w.writeAll("|moved:");
    for (edits.moved, 0..) |m, i| try w.print("{s}{s}<{s}", .{ if (i == 0) "" else ",", m.to, m.from });
    try std.Io.File.stdout().writeStreamingAll(init.io, out.written());
}

// The metadata case's backend: `/sql` at 0o750 with `q.sql` at 0o755 and `deep/c.sql`, and a
// link `/latest` to `sql/q.sql`, each stamped at 1,700,000,000,000 ms.
const Tree = struct {
    const Fs = sdk.Runtime.Filesystem;
    const files = [_][2][]const u8{
        .{ "/latest", "sql/q.sql" },
        .{ "/sql/deep/c.sql", "select 2;" },
        .{ "/sql/q.sql", "select 1;" },
    };
    const directories = [_][]const u8{ "/", "/sql", "/sql/deep" };
    reads: u32 = 0,

    fn file(path: []const u8) ?[]const u8 {
        for (files) |entry| if (std.mem.eql(u8, entry[0], path)) return entry[1];
        return null;
    }

    fn directory(path: []const u8) bool {
        for (directories) |entry| if (std.mem.eql(u8, entry, path)) return true;
        return false;
    }

    fn kind(path: []const u8) Fs.Kind {
        if (directory(path)) return .directory;
        return if (std.mem.eql(u8, path, "/latest")) .link else .file;
    }

    fn read(context: ?*anyopaque, path: []const u8, out: *std.Io.Writer) Fs.Failure!void {
        const self: *Tree = @ptrCast(@alignCast(context.?));
        self.reads += 1;
        out.writeAll(file(path) orelse return error.NotFound) catch return error.Storage;
    }

    fn list(_: ?*anyopaque, path: []const u8, out: *Fs.Entries) Fs.Failure!void {
        for (directories[1..]) |entry| if (std.mem.eql(u8, parent(entry), path))
            try out.add(entry[std.mem.findScalarLast(u8, entry, '/').? + 1 ..], .directory);
        for (files) |entry| if (std.mem.eql(u8, parent(entry[0]), path))
            try out.add(entry[0][std.mem.findScalarLast(u8, entry[0], '/').? + 1 ..], kind(entry[0]));
    }

    fn parent(path: []const u8) []const u8 {
        const cut = std.mem.findScalarLast(u8, path, '/').?;
        return if (cut == 0) "/" else path[0..cut];
    }

    fn stat(_: ?*anyopaque, path: []const u8) Fs.Failure!Fs.Stat {
        if (!directory(path) and file(path) == null) return error.NotFound;
        const mode: ?u32 = if (std.mem.eql(u8, path, "/sql"))
            0o750
        else if (std.mem.eql(u8, path, "/sql/q.sql")) 0o755 else null;
        const size = if (file(path)) |data| data.len else 0;
        const ms: i64 = 1_700_000_000_000;
        return .{ .kind = kind(path), .size = size, .mode = mode, .mtime = ms * std.time.ns_per_ms };
    }

    fn version(_: ?*anyopaque, out: *std.Io.Writer) Fs.Failure!void {
        out.writeAll("v1") catch return error.Storage;
    }

    fn backend(self: *Tree) Fs.Backend {
        return .{ .context = self, .read = read, .list = list, .stat = stat, .version = version };
    }
};

// Shell and Python commit to a store without a checkpoint, a takeover fences the old owner,
// and a shell wait resumes in the new owner under its journaled operation ID.
fn storedScripts(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    var store = try sdk.stores.memory(init.gpa, init.io);
    defer store.deinit();
    const tools: []const sdk.Runtime.Tool = &.{ sdk.javascript(.{}), sdk.sh(), sdk.python(), sdk.fs(.{}) };
    var old = try sdk.Runtime.create(init.gpa, init.io, .{ .store = &store, .tools = tools });
    defer old.deinit();
    var appended = try old.sh.exec("printf 120 >> n");
    appended.deinit();
    var added = try old.py.exec("v = int(open('n').read())\nopen('n', 'w').write(str(v + 8))", .{});
    added.deinit();
    var order = try old.sh.spawn("printf A >> log; hand build; cat n log", .{ .id = "turn-1" });
    defer order.deinit();
    const wait = (try order.next()) orelse return error.Unexpected;
    const operation = try arena.dupe(u8, wait.pending[0].operation_id);
    const checkpoint = try order.checkpoint();
    defer init.gpa.free(checkpoint);
    // The old owner dies at the pending action without closing.
    var next = try sdk.Runtime.restore(init.gpa, init.io, .{ .store = &store, .tools = tools });
    defer next.deinit();
    var read = try next.js.exec("text(await tools.fs.readFile('n', 'utf8'))", .{});
    defer read.deinit();
    if (read.output.len == 0 or read.output[0] != .text) return error.Unexpected;
    const fenced = if (old.sh.exec("printf 9 >> n")) |result| blk: {
        var late = result;
        late.deinit();
        break :blk false;
    } else |err| err == error.OwnershipLost;
    var resumed = try next.sh.restoreCheckpoint(checkpoint, &.{});
    defer resumed.deinit();
    const again = ((try resumed.next()) orelse return error.Unexpected).pending[0];
    const same = std.mem.eql(u8, again.operation_id, operation);
    try resumed.resolve(.{ .id = again.id, .value = "{\"status\":0,\"stdout\":\"built\\n\"}" });
    if (try resumed.next() != null) return error.Unexpected;
    const Result = struct { exitCode: u8, stdout: []const u8 };
    const parse = std.json.parseFromSliceLeaky;
    const options: std.json.ParseOptions = .{ .ignore_unknown_fields = true };
    const result = try parse(Result, arena, resumed.state().value orelse "", options);
    const stdout = try std.mem.replaceOwned(u8, arena, result.stdout, "\n", "/");
    const line = try arena.print("n:{s}|fenced:{}|operation:{s}|same:{}|result:{d}:{s}", .{
        read.output[0].text, fenced, operation, same, result.exitCode, stdout,
    });
    try std.Io.File.stdout().writeStreamingAll(init.io, line);
}

/// Writable storage that records each change's operation ID. It holds `/b`, then `/d/b`
/// under the directory `/d`, and `/e`, which is all the case writes.
const Ledger = struct {
    const Fs = sdk.Runtime.Filesystem;
    operation: []const u8 = "",
    seen: std.ArrayList(u8) = .empty,
    gpa: std.mem.Allocator,
    paths: [4][]const u8 = undefined,
    count: u32 = 0,

    fn of(ctx: ?*anyopaque) *Ledger {
        return @ptrCast(@alignCast(ctx.?));
    }

    fn note(self: *Ledger, op: []const u8, path: []const u8) Fs.Failure!void {
        const comma = if (self.seen.items.len == 0) "" else ",";
        self.seen.print(self.gpa, "{s}{s} {s} {s}", .{ comma, self.operation, op, path }) catch
            return error.Storage;
    }

    fn find(self: *Ledger, path: []const u8) ?u32 {
        for (self.paths[0..self.count], 0..) |known, i| if (std.mem.eql(u8, known, path)) return @intCast(i);
        return null;
    }

    fn add(self: *Ledger, path: []const u8) Fs.Failure!void {
        if (self.find(path) != null) return;
        if (self.count == self.paths.len) return error.Storage;
        self.paths[self.count] = self.gpa.dupe(u8, path) catch return error.Storage;
        self.count += 1;
    }

    fn operate(ctx: ?*anyopaque, id: []const u8) void {
        of(ctx).operation = id;
    }

    fn read(_: ?*anyopaque, _: []const u8, out: *std.Io.Writer) Fs.Failure!void {
        out.writeAll("2") catch return error.Storage;
    }

    fn list(ctx: ?*anyopaque, path: []const u8, out: *Fs.Entries) Fs.Failure!void {
        const self = of(ctx);
        for (self.paths[0..self.count]) |known| {
            const cut = std.mem.findScalarLast(u8, known, '/').?;
            const parent = if (cut == 0) "/" else known[0..cut];
            if (!std.mem.eql(u8, parent, path)) continue;
            try out.add(known[cut + 1 ..], if (std.mem.eql(u8, known, "/d")) .directory else .file);
        }
    }

    fn stat(ctx: ?*anyopaque, path: []const u8) Fs.Failure!Fs.Stat {
        if (std.mem.eql(u8, path, "/")) return .{ .kind = .directory };
        _ = of(ctx).find(path) orelse return error.NotFound;
        if (std.mem.eql(u8, path, "/d")) return .{ .kind = .directory };
        return .{ .kind = .file, .size = 1 };
    }

    fn write(ctx: ?*anyopaque, path: []const u8, _: []const u8) Fs.Failure!void {
        try of(ctx).note("write", path);
        try of(ctx).add(path);
    }

    fn mkdir(ctx: ?*anyopaque, path: []const u8) Fs.Failure!void {
        try of(ctx).note("mkdir", path);
        try of(ctx).add(path);
    }

    fn remove(_: ?*anyopaque, _: []const u8) Fs.Failure!void {
        return error.Denied;
    }

    fn rename(ctx: ?*anyopaque, from: []const u8, to: []const u8) Fs.Failure!void {
        const self = of(ctx);
        try self.note("rename", from);
        const at = self.find(from) orelse return error.NotFound;
        self.gpa.free(self.paths[at]);
        self.paths[at] = self.gpa.dupe(u8, to) catch return error.Storage;
    }

    fn backend(self: *Ledger) Fs.Backend {
        return .{
            .context = self,
            .read = read,
            .list = list,
            .stat = stat,
            .write = write,
            .mkdir = mkdir,
            .remove = remove,
            .rename = rename,
            .operation = operate,
        };
    }
};

// Each change a writable backend receives carries the operation ID of the guest call that
// makes it, and a host's own call carries none.
fn operationIds(init: std.process.Init) !void {
    var ledger: Ledger = .{ .gpa = init.arena.allocator() };
    var box = try sdk.Runtime.create(init.gpa, init.io, .{
        .tools = &.{ sdk.fs(.{ .backend = ledger.backend() }), sdk.javascript(.{}) },
    });
    defer box.deinit();
    var cell = try box.js.spawn(
        \\await tools.fs.writeFile({ path: 'b', data: '2' })
        \\await tools.fs.mkdir({ path: 'd' })
        \\await tools.fs.rename({ path: 'b', dest: 'd/b' })
    , .{ .id = "turn-1" });
    defer cell.deinit();
    if (try cell.next() != null) return error.Unexpected;
    _ = try box.fs.writeFile(.{ .path = "e", .data = "5" });
    const line = try init.arena.allocator().print("changes:{s}", .{ledger.seen.items});
    try std.Io.File.stdout().writeStreamingAll(init.io, line);
}

/// A read-only mount holding `/a.ts`, whose first stat and first read of it answer `Pending`,
/// as a backend whose answers land later does.
const Lazy = struct {
    const Fs = sdk.Runtime.Filesystem;
    pending: u32 = 1,
    stat_pending: u32 = 1,

    fn read(context: ?*anyopaque, path: []const u8, out: *std.Io.Writer) Fs.Failure!void {
        const self: *Lazy = @ptrCast(@alignCast(context.?));
        if (!std.mem.eql(u8, path, "/a.ts")) return error.NotFound;
        if (self.pending > 0) {
            self.pending -= 1;
            return error.Pending;
        }
        out.writeAll("A") catch return error.Storage;
    }

    fn list(_: ?*anyopaque, path: []const u8, out: *Fs.Entries) Fs.Failure!void {
        if (!std.mem.eql(u8, path, "/")) return error.NotFound;
        try out.add("a.ts", .file);
    }

    fn stat(context: ?*anyopaque, path: []const u8) Fs.Failure!Fs.Stat {
        const self: *Lazy = @ptrCast(@alignCast(context.?));
        if (std.mem.eql(u8, path, "/")) return .{ .kind = .directory };
        if (!std.mem.eql(u8, path, "/a.ts")) return error.NotFound;
        if (self.stat_pending > 0) {
            self.stat_pending -= 1;
            return error.Pending;
        }
        return .{ .kind = .file, .size = 1 };
    }

    // A checkpoint binds the mount's revision.
    fn version(_: ?*anyopaque, out: *std.Io.Writer) Fs.Failure!void {
        out.writeAll("A") catch return error.Storage;
    }

    fn backend(self: *Lazy) Fs.Backend {
        return .{
            .context = self,
            .read = read,
            .write = null,
            .list = list,
            .stat = stat,
            .mkdir = null,
            .remove = null,
            .rename = null,
            .version = version,
        };
    }
};

// A manual cell stops inside a synchronous Node read whose answer lands later, then inside a
// sync action that no handler supplies. Its checkpoint resumes the action's call. Only a
// worker built with `-Dlib=node` runs it.
fn blockedSync(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    var lazy: Lazy = .{};
    const mounts = [_]sdk.Runtime.Filesystem.Mount{.{ .path = "/repo", .backend = lazy.backend() }};
    const tools = [_]sdk.Runtime.Tool{ sdk.javascript(.{}), sdk.fs(.{ .mounts = &mounts }), sdk.tool(.{
        .name = "ledger",
        .sync = true,
        .actions = &.{.{ .name = "total", .run = ledgerTotal }},
    }) };
    var box = try sdk.Runtime.create(init.gpa, init.io, .{ .tools = &tools, .cwd = "/repo" });
    defer box.deinit();
    var cell = try box.js.spawn(
        \\const fs = require('node:fs')
        \\fs.appendFileSync('/work/log', 'w')
        \\const a = fs.readFileSync('a.ts', 'utf8')
        \\const approved = tools.ledger.approve(a)
        \\text(a + approved + tools.ledger.total() + fs.readFileSync('/work/log', 'utf8'))
    , .{ .id = "turn-1" });
    defer cell.deinit();
    var load: std.ArrayList(u8) = .empty;
    for (cell.state().pending, 0..) |call, index| {
        if (index != 0) try load.append(arena, ',');
        try load.appendSlice(arena, if (call.timer_ms == null) call.tool else "timer");
    }
    const wait = ((try cell.next()) orelse return error.Unexpected).pending[0];
    const tool = try arena.dupe(u8, wait.tool);
    const operation = try arena.dupe(u8, wait.operation_id);
    const checkpoint = try cell.checkpoint();
    defer init.gpa.free(checkpoint);
    var next = try sdk.Runtime.create(init.gpa, init.io, .{ .tools = &tools, .cwd = "/repo" });
    defer next.deinit();
    var resumed = try next.js.restoreCheckpoint(checkpoint, &.{});
    defer resumed.deinit();
    const again = ((try resumed.next()) orelse return error.Unexpected).pending[0];
    const same = std.mem.eql(u8, again.operation_id, operation);
    try resumed.resolve(.{ .id = again.id, .value = "true" });
    if (try resumed.next() != null) return error.Unexpected;
    const events = resumed.state().events;
    if (events.len == 0 or events[0] != .output) return error.Unexpected;
    const line = try arena.print("load:{s}|wait:{s}:{s}|same:{}|output:{s}", .{
        load.items, tool, operation, same, events[0].output.text,
    });
    try std.Io.File.stdout().writeStreamingAll(init.io, line);
}

fn ledgerTotal(_: ?*anyopaque, _: std.Io, _: sdk.Invocation) std.Io.Cancelable!sdk.Answer {
    return .{ .value = "42" };
}

// A scoped view narrows a script's variables, grants and memory, and its pipes hold 2 MiB. Its
// guest's nested script meets the same narrowing, and git refuses a URL remote.
fn shellBounds(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    var box = try sdk.Runtime.create(init.gpa, init.io, .{
        .tools = &.{ sdk.javascript(.{}), sdk.fs(.{}), sdk.sh() },
        .files = &.{
            .{ .path = "/work/app/README", .data = "" },
            .{ .path = "/work/etc/hosts", .data = "kept\n" },
        },
        .cwd = "/work/app",
        .env = &.{ .{ .name = "STAGE", .value = "prod" }, .{ .name = "TOKEN", .value = "t0" } },
    });
    defer box.deinit();
    const view = try box.scope(.{
        .limits = .{ .memory_bytes = 16 << 20 },
        .permissions = .{
            .env = &.{"STAGE"},
            .read = &.{ "/work/app", "/work/etc" },
            .write = &.{"/work/app"},
        },
    });
    var env = try view.sh.exec(
        "echo \"$STAGE:${TOKEN-unset}\"; (pwd); ln -s /work/etc/hosts link; echo pwn > link; cat link",
    );
    defer env.deinit();
    var at = try view.sh.exec("yes | head -c 2097152 > at; cat at | tail -c 4194304 | wc -c");
    defer at.deinit();
    const over = if (view.sh.exec("echo >> at; cat at | tail -c 4194304 | wc -c")) |result| blk: {
        var ran = result;
        ran.deinit();
        break :blk "ran";
    } else |err| if (err == error.Limit) "limit" else "other";
    var stream = try view.sh.exec(
        "seq 1 2000000 | tail -c 1048576 | wc -c; seq 1 2000000 | tail -n 2; seq 1 1000000 | tail -n +999999 | wc -l",
    );
    defer stream.deinit();
    const whole = if (view.sh.exec("seq 1 2000000 | tail -c 2097152 | wc -c")) |result| blk: {
        var ran = result;
        ran.deinit();
        break :blk "ran";
    } else |err| if (err == error.Limit) "limit" else "other";
    var nested = try view.js.exec(
        \\const s = await tools.sh.exec('echo "$STAGE:${TOKEN-unset}"; echo pwn > /work/etc/hosts; cd /work/etc && (pwd)')
        \\    const fit = await tools.sh.exec('yes | head -c 1048576 > n; cat n | tail -c 4194304 | wc -c')
        \\    const past = await tools.sh.exec('yes | head -c 2097153 > n; cat n | tail -c 4194304 | wc -c').then(() => 'ran', e => e.message)
        \\    text(s.exitCode + ':' + s.stdout + s.stderr + fit.stdout + past)
    , .{});
    defer nested.deinit();
    const guest = if (nested.output.len > 0 and nested.output[0] == .text) nested.output[0].text else "none";
    var push = try view.sh.exec(
        "export GIT_AUTHOR_NAME=a GIT_AUTHOR_EMAIL=a@b GIT_COMMITTER_NAME=a GIT_COMMITTER_EMAIL=a@b; git init -q -b main r && cd r && echo a > f && git add f && git commit -qm a; git push https://api.example.org/r.git main; echo $?",
    );
    defer push.deinit();
    const flat = std.mem.replaceOwned;
    const line = try arena.print("env:{d}:{s}:{s}|at:{s}|over:{s}|stream:{s}|whole:{s}|nested:{s}|push:{s}{s}", .{
        env.exit_code,
        try flat(u8, arena, env.stdout, "\n", "/"),
        try flat(u8, arena, env.stderr, "\n", "/"),
        try flat(u8, arena, at.stdout, "\n", "/"),
        over,
        try flat(u8, arena, stream.stdout, "\n", "/"),
        whole,
        try flat(u8, arena, guest, "\n", "/"),
        try flat(u8, arena, push.stdout, "\n", "/"),
        try flat(u8, arena, push.stderr, "\n", "/"),
    });
    try std.Io.File.stdout().writeStreamingAll(init.io, line);
}

// A cell's nested scripts share its fuel and count as levels, as `--nested-budget` in
// tests/sdk/parity.ts describes.
fn nestedBudget(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const counter = "i=0; while [ $i -lt 40000 ]; do i=$((i+1)); done";
    var box = try sdk.Runtime.create(init.gpa, init.io, .{
        .limits = .{ .fuel = 10_000_000_000 },
        .tools = &.{ sdk.javascript(.{}), sdk.fs(.{}), sdk.sh(), sdk.python() },
    });
    defer box.deinit();
    var alone: [2][]const u8 = undefined;
    for ([_]u64{ 400_000, 1_000_000 }, &alone) |fuel, *outcome| {
        const view = try box.scope(.{ .limits = .{ .fuel = fuel } });
        outcome.* = if (view.sh.exec(counter)) |result| blk: {
            var ran = result;
            ran.deinit();
            break :blk "ok";
        } else |err| if (err == error.Limit) "limit" else "other";
    }
    const view = try box.scope(.{ .limits = .{ .fuel = 2_000_000 } });
    var nested = try view.js.exec(
        \\const why = e => e.message
        \\const a = await tools.sh.exec('while :; do :; done').catch(why)
        \\const b = await tools.py.exec('while True: pass').catch(why)
        \\const c = await tools.sh.exec('
    ++ counter ++
        \\').then(() => 'ok', why)
        \\const d = await tools.sh.exec('echo $((6 * 7))').then(r => r.stdout.trim(), why)
        \\text([a, b, c, d].join('/'))
    , .{});
    defer nested.deinit();
    var depth = try box.js.exec(
        \\const chain = `import * as cell from 'zembed:cell'
        \\const c = cell.context
        \\if (c.n > 0) {
        \\  const r = await tools.js.exec(c.chain, { context: { ...c, n: c.n - 1 } })
        \\  text(r.status === 'ok' ? r.output[0].text : r.status + ':' + r.limit)
        \\} else text(await tools.sh.exec('echo sh').then(r => r.stdout.trim(), e => e.message))`
        \\const level = async n => {
        \\  const r = await tools.js.exec(chain, { context: { chain, n: n - 1 } })
        \\  return r.status === 'ok' ? r.output[0].text : r.status
        \\}
        \\text([await level(15), await level(16)].join('/'))
    , .{});
    defer depth.deinit();
    const line = try arena.print("alone:{s}/{s}|nested:{s}|depth:{s}", .{
        alone[0], alone[1], nested.output[0].text, depth.output[0].text,
    });
    try std.Io.File.stdout().writeStreamingAll(init.io, line);
}

// An `apply` outcome as every SDK's case prints it: status, paths, then the revision.
fn shown(applied: sdk.Runtime.Files.Applied) Shown {
    return .{ .applied = applied };
}

const Shown = struct {
    applied: sdk.Runtime.Files.Applied,

    pub fn format(self: Shown, w: *std.Io.Writer) std.Io.Writer.Error!void {
        try w.writeAll(@tagName(self.applied.status));
        try w.writeByte(':');
        for (self.applied.paths, 0..) |path, i| {
            if (i != 0) try w.writeByte(',');
            try w.writeAll(path);
        }
        try w.print("@{s}", .{self.applied.version orelse ""});
    }
};

// The lowercase name of an effect's refusal, as every SDK's case reports it.
fn code(result: sdk.live.Error!sdk.live.Reply) []const u8 {
    _ = result catch |failure| return switch (failure) {
        error.Conflict => "conflict",
        error.Fenced => "fenced",
        error.Denied => "denied",
        else => "other",
    };
    return "none";
}

// A live worker with only `execute`, which keeps the one epoch its effect received.
const Plain = struct {
    epoch: u32 = 0,

    fn execute(context: ?*anyopaque, _: std.mem.Allocator, epoch: u32, _: sdk.live.Request) sdk.live.Error!sdk.live.Reply {
        const self: *Plain = @ptrCast(@alignCast(context.?));
        if (self.epoch != 0) return error.Conflict;
        self.epoch = epoch;
        return .{ .bytes = "A", .revision = 1 };
    }
};

// Create a runtime with the locale files ZEMBED_LOCALES names as `tag=path` pairs, or with the
// built-in locales when it reads `builtin`. Without input, snapshot a cell waiting on a call, and
// print `ok`, a line feed and the snapshot. With input, restore it and print `ok` or
// `stale-snapshot:` and the core's refusal. A refused file prints `invalid-locale`.
fn locales(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    var list: std.ArrayList(sdk.Runtime.Locale) = .empty;
    const named = init.environ_map.get("ZEMBED_LOCALES") orelse "";
    const builtin = std.mem.eql(u8, named, "builtin");
    var pairs = std.mem.tokenizeScalar(u8, if (builtin) "" else named, ',');
    while (pairs.next()) |pair| {
        const at = std.mem.indexOfScalar(u8, pair, '=') orelse return error.Unexpected;
        const bytes = try std.Io.Dir.cwd().readFileAlloc(init.io, pair[at + 1 ..], arena, .limited(1 << 20));
        try list.append(arena, .{ .tag = pair[0..at], .bytes = bytes });
    }
    var stdin = std.Io.File.stdin().readerStreaming(init.io, &.{});
    const input = try stdin.interface.allocRemaining(arena, .limited(8 << 20));
    var buffer: [4096]u8 = undefined;
    var stdout = std.Io.File.stdout().writerStreaming(init.io, &buffer);
    const out = &stdout.interface;
    var box = sdk.Runtime.create(init.gpa, init.io, .{
        .tools = &.{sdk.javascript(.{ .locales = if (builtin) sdk.locales.builtin else list.items })},
    }) catch |err| switch (err) {
        error.InvalidLocale => {
            try out.writeAll("invalid-locale");
            return out.flush();
        },
        else => return err,
    };
    defer box.deinit();
    if (input.len == 0) {
        var cell = try box.js.spawn("text(await tools.a(1))", .{});
        defer cell.deinit();
        try out.writeAll("ok\n");
        try cell.snapshot(out);
        return out.flush();
    }
    var cell = box.js.restore(input) catch |err| switch (err) {
        error.StaleSnapshot => {
            try out.print("stale-snapshot:{s}", .{box.localeRefusal()});
            return out.flush();
        },
        else => return err,
    };
    defer cell.deinit();
    try out.writeAll("ok");
    return out.flush();
}
