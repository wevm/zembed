//! Resume a TypeScript cell manually and run JavaScript with a program and a timer.
const std = @import("std");
const sdk = @import("sdk");

pub fn main(init: std.process.Init) !void {
    var sandbox = try sdk.Sandbox.create(init.gpa, init.io, .{
        .programs = &.{sdk.program(.{
            .name = "test",
            .actions = &.{.{ .name = "echo", .run = echo }},
        })},
        .limits = .{ .fuel = 60_000 },
    });
    defer sandbox.deinit();

    // The snapshot carries the promise, not the host's answer.
    var bytes: std.Io.Writer.Allocating = .init(init.gpa);
    defer bytes.deinit();
    {
        var cell = try sandbox.js.spawn(.{
            .all_tools = "[\"lookup\"]",
            .language = .ts,
            .source = "const n: number = await tools[ALL_TOOLS[0]](); text(n)",
        });
        defer cell.deinit();
        try cell.snapshot(&bytes.writer);
    }
    var restored = try sandbox.js.restore(bytes.written());
    defer restored.deinit();
    const call = restored.state().pending[0];
    if (!std.mem.eql(u8, call.tool, "lookup")) return error.Unexpected;
    if (!call.omitted) return error.Unexpected;
    try restored.resolve(.{ .id = call.id, .value = "42" });
    if (restored.state().status != .done) return error.Unexpected;

    // The driver settles both calls and fires the timer before the module returns.
    var session = try sandbox.js.session.create(.{
        .stored = &.{.{ .key = "a", .value = "40" }},
    });
    defer session.deinit();
    var result = try session.exec(.{
        .source =
        \\store('web', typeof TextEncoder !== 'undefined')
        \\store('node', typeof process !== 'undefined')
        \\const { echo } = sandbox.test
        \\const [a, b] = await Promise.all([echo(load('a')), echo(2)])
        \\await new Promise(resolve => setTimeout(resolve, 1))
        \\store('sum', a + b)
        \\text(load('sum'))
        ,
        .limits = .{ .max_checks = 2 },
    });
    defer result.deinit();
    if (result.status != .done) return error.Unexpected;
    if (result.stored.len != 3) return error.Unexpected;
    try checkScope(sandbox, init);
    try events(sandbox);
    try sessions(sandbox, init);
    if (std.mem.eql(u8, result.stored[0].value, "true"))
        try workspace(init, std.mem.eql(u8, result.stored[1].value, "true"));
    var buffer: [1024]u8 = undefined;
    var stdout = std.Io.File.stdout().writerStreaming(init.io, &buffer);
    try stdout.interface.print("lookup: {s}, sum: {s}\n", .{
        restored.state().events[0].output.text,
        result.output[0].text,
    });
    try stdout.interface.flush();
}

fn events(sandbox: sdk.Sandbox) !void {
    const Log = struct {
        bytes: [8]u8 = undefined,
        len: u32 = 0,

        fn first(context: ?*anyopaque, event: sdk.Event) void {
            const log: *@This() = @ptrCast(@alignCast(context.?));
            log.bytes[log.len] = if (event == .call) 'A' else 'a';
            log.len += 1;
        }

        fn second(context: ?*anyopaque, event: sdk.Event) void {
            const log: *@This() = @ptrCast(@alignCast(context.?));
            log.bytes[log.len] = if (event == .call) 'B' else 'b';
            log.len += 1;
        }
    };
    var log: Log = .{};
    var session = try sandbox.js.session.create(.{});
    defer session.deinit();

    // Listen to the call and its output without replacing the echo tool.
    const id = try session.on(.text, &log, Log.first);
    const all = try session.on(.all, &log, Log.second);
    defer session.off(all);
    var pair = try session.exec(.{ .source = "text(await sandbox.test.echo(42))" });
    defer pair.deinit();
    session.off(id);
    session.off(id);
    var next = try session.exec(.{ .source = "text(1)" });
    defer next.deinit();
    if (!std.mem.eql(u8, log.bytes[0..log.len], "Babb")) return error.Unexpected;
}

fn sessions(sandbox: sdk.Sandbox, init: std.process.Init) !void {
    var bytes: std.Io.Writer.Allocating = .init(init.gpa);
    defer bytes.deinit();
    {
        // The closure survives the exception, including the increment before the throw.
        var session = try sandbox.js.session.create(.{});
        defer session.deinit();
        var first = try session.exec(.{
            .language = .ts,
            .source =
            \\let n: number = 39
            \\globalThis.next = () => ++n
            \\store('first', next())
            \\throw Error('stop')
            ,
        });
        defer first.deinit();
        if (first.status != .failed) return error.Unexpected;
        if (first.stored.len != 1 or !std.mem.eql(u8, first.stored[0].value, "40"))
            return error.Unexpected;

        // Save the outstanding call without running the host tool.
        var turn = try session.spawn(.{ .source = "text(await tools.echo(next()))" });
        if (turn.state().status != .waiting) return error.Unexpected;
        try session.snapshot(&bytes.writer);
        turn.deinit();
        if (session.current() != null) return error.Unexpected;
        if (session.snapshot(&bytes.writer)) return error.Unexpected else |err| switch (err) {
            error.WriteFailed => {},
        }
    }

    // Settle the original echo call without dispatching it again.
    var session = try sandbox.js.session.restore(bytes.written());
    defer session.deinit();
    var turn = session.current() orelse return error.Unexpected;
    defer turn.deinit();
    if (turn.state().events.len != 0 or turn.state().pending.len != 1) return error.Unexpected;
    const call = turn.state().pending[0];
    if (!std.mem.eql(u8, call.input, "41")) return error.Unexpected;
    try turn.resolve(.{ .id = call.id, .value = call.input });
    if (turn.state().status != .done or session.current() != null) return error.Unexpected;

    // The automatic driver handles the next wait. Only this turn's writes enter the result.
    var last = try session.exec(.{
        .source = "store('last', await sandbox.test.echo(next())); text(load('first'))",
    });
    defer last.deinit();
    if (last.status != .done or last.stored.len != 1) return error.Unexpected;
    if (!std.mem.eql(u8, last.stored[0].value, "42")) return error.Unexpected;
    if (last.output.len != 1 or !std.mem.eql(u8, last.output[0].text, "40"))
        return error.Unexpected;
    try recover(sandbox, &session, init.gpa);
    var buffer: [128]u8 = undefined;
    var stdout = std.Io.File.stdout().writerStreaming(init.io, &buffer);
    try stdout.interface.print("session: {s} to {s}\n", .{
        last.output[0].text, last.stored[0].value,
    });
    try stdout.interface.flush();
}

fn recover(sandbox: sdk.Sandbox, session: *sdk.Session, gpa: std.mem.Allocator) !void {
    // A turn cannot lift the machine cap. Exhaustion requires an explicit restore.
    var bytes: std.Io.Writer.Allocating = .init(gpa);
    defer bytes.deinit();
    try session.snapshot(&bytes.writer);
    var exhausted = try session.exec(.{
        .limits = .{ .max_checks = 0 },
        .source = "next(); for (let i = 0; i < 100000; i++) {}",
    });
    defer exhausted.deinit();
    if (exhausted.status != .failed) return error.Unexpected;
    if (session.spawn(.{ .source = "next()" })) |_| {
        return error.Unexpected;
    } else |err| if (err != error.SessionUnavailable) return err;

    var restored = try sandbox.js.session.restore(bytes.written());
    defer restored.deinit();
    if (restored.current() != null) return error.Unexpected;
    var turn = try restored.spawn(.{
        .limits = .{ .slice = 1 },
        .source = "try { await tools.echo(next()) } catch { text(next()) }",
    });
    defer turn.deinit();
    if (turn.state().status != .paused) return error.Unexpected;
    for (0..1000) |_| switch (turn.state().status) {
        .paused => try turn.proceed(),
        .waiting => try turn.reject(.{ .id = turn.state().pending[0].id, .message = "denied" }),
        .failed => return error.Unexpected,
        .done => break,
    } else return error.Unexpected;
    if (!std.mem.eql(u8, turn.state().events[0].output.text, "44")) return error.Unexpected;
}

fn echo(_: ?*anyopaque, _: std.Io, call: sdk.Invocation) std.Io.Cancelable!sdk.Answer {
    return .{ .value = call.input };
}

// Web and Node images support synchronous providers. Only Node exposes process.env.
fn workspace(init: std.process.Init, node: bool) !void {
    var sandbox = try sdk.Sandbox.create(init.gpa, init.io, .{
        .programs = &.{sdk.javascript(.{ .sandbox = .{
            .env = &.{ .{ .name = "MODE", .value = "demo" }, .{ .name = "EXTRA", .value = "1" } },
            .fs = file,
            .read = &.{"/work"},
            .random = random,
            .exchange = exchange,
        } })},
    });
    defer sandbox.deinit();
    const web = "if (Math.random() !== 0.25) throw Error('Missing provider')\n" ++
        "if (__zembedHost('exchange', 'read') !== 'ok') throw Error('Missing exchange')\n";
    const files =
        \\if (process.env.MODE !== 'demo' || process.env.EXTRA !== undefined) throw Error()
        \\const fs = await import('node:fs')
        \\if (fs.readFileSync('/work/public', 'utf8') !== 'hi') throw Error()
        \\if (fs.existsSync('/work/public2')) throw Error()
    ;
    var session = try sandbox.js.session.create(.{
        .sandbox = .{ .env = &.{"MODE"}, .read = &.{"/work/public"} },
    });
    defer session.deinit();
    var result = try session.exec(.{ .source = if (node) web ++ files else web });
    defer result.deinit();
    if (result.@"error") |failure| std.debug.print("{s}\n", .{failure.message});
    if (result.status != .done) return error.Unexpected;
}

fn exchange(_: ?*anyopaque, request: []const u8, out: *std.Io.Writer) bool {
    if (!std.mem.eql(u8, request, "read")) return false;
    out.writeAll("\"ok\"") catch return false;
    return true;
}

// The workspace contains two files. The cell can read only the first.
fn file(_: ?*anyopaque, request: std.json.Value, out: *std.Io.Writer) bool {
    const path = request.object.get("path").?.string;
    if (!std.mem.eql(u8, path, "/work/public") and !std.mem.eql(u8, path, "/work/public2"))
        return false;
    out.writeAll("{\"kind\":\"file\",\"data\":\"aGk=\"}") catch return false;
    return true;
}

fn random(_: ?*anyopaque) f64 {
    return 0.25;
}

fn checkScope(sandbox: sdk.Sandbox, init: std.process.Init) !void {
    // A turn cannot restore actions the session removed.
    var bare = try sandbox.js.session.create(.{ .host = .{} });
    defer bare.deinit();
    try std.testing.expectError(error.CapabilityDenied, bare.exec(.{
        .host = .{ .actions = true },
        .source = "await sandbox.test.echo(1)",
    }));

    // An empty host removes the inherited tool. Zero cannot lift the machine budget.
    var session = try sandbox.js.session.create(.{});
    defer session.deinit();
    var scoped = try session.exec(.{
        .programs = &.{"js"},
        .source = "try { await sandbox.test.echo(1) } catch { text('denied') }",
    });
    defer scoped.deinit();
    try std.testing.expectEqualStrings("denied", scoped.output[0].text);
    var restricted = try session.exec(.{
        .host = .{},
        .limits = .{ .max_checks = 0 },
        .source =
        \\try { await sandbox.test.echo(1) } catch {
        \\  for (let i = 0; i < 100000; i++) {}
        \\}
        ,
    });
    defer restricted.deinit();
    if (restricted.status != .failed) return error.Unexpected;
    if (!std.mem.eql(u8, restricted.@"error".?.message, "the cell ran past its step budget"))
        return error.Unexpected;

    // A checkpoint from a larger machine must respect this machine's fuel cap.
    var unrestricted = try sdk.Sandbox.create(init.gpa, init.io, .{
        .programs = &.{sdk.javascript(.{})},
    });
    defer unrestricted.deinit();
    var bytes: std.Io.Writer.Allocating = .init(init.gpa);
    defer bytes.deinit();
    {
        var cell = try unrestricted.js.spawn(.{
            .source = "await tools.echo(1); for (let i = 0; i < 100000; i++) {}",
        });
        defer cell.deinit();
        try cell.snapshot(&bytes.writer);
    }
    var resumed = try sandbox.js.restore(bytes.written());
    defer resumed.deinit();
    try resumed.resolve(.{ .id = resumed.state().pending[0].id });
    if (resumed.state().status != .failed) return error.Unexpected;
    const message = resumed.state().@"error".?.message;
    if (!std.mem.eql(u8, message, "the cell ran past its step budget")) return error.Unexpected;
}
