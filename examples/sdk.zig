//! Resume a TypeScript cell manually and run JavaScript with a host tool and a timer.
const std = @import("std");
const sdk = @import("sdk");

pub fn main(init: std.process.Init) !void {
    var runtime = sdk.Runtime.init(init.gpa, .{
        .host = .{ .tool = tool },
        .limits = .{ .max_checks = 5 },
    });
    defer runtime.deinit();

    // The snapshot carries the promise, not the host's answer.
    var bytes: std.Io.Writer.Allocating = .init(init.gpa);
    defer bytes.deinit();
    {
        var cell = try runtime.spawn(.{
            .all_tools = "[\"lookup\"]",
            .language = .ts,
            .source = "const n: number = await tools[ALL_TOOLS[0]](); text(n)",
        });
        defer cell.deinit();
        try cell.snapshot(&bytes.writer);
    }
    var restored = try runtime.restore(bytes.written());
    defer restored.deinit();
    const call = restored.state().pending[0];
    if (!std.mem.eql(u8, call.tool, "lookup")) return error.Unexpected;
    if (!call.omitted) return error.Unexpected;
    try restored.resolve(.{ .id = call.id, .value = "42" });
    if (restored.state().status != .done) return error.Unexpected;

    // The driver settles both calls and fires the timer before the module returns.
    var result = try runtime.exec(init.io, .{
        .source =
        \\store('web', typeof TextEncoder !== 'undefined')
        \\store('node', typeof process !== 'undefined')
        \\const [a, b] = await Promise.all([tools.echo(load('a')), tools.echo(2)])
        \\await new Promise(resolve => setTimeout(resolve, 1))
        \\store('sum', a + b)
        \\text(load('sum'))
        ,
        .stored = &.{.{ .key = "a", .value = "40" }},
        .limits = .{ .max_checks = 2 },
    });
    defer result.deinit();
    if (result.status != .done) return error.Unexpected;
    if (result.stored.len != 3) return error.Unexpected;
    try checkScope(runtime, init.io);
    try sessions(runtime, init.io);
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

fn sessions(runtime: sdk.Runtime, io: std.Io) !void {
    var bytes: std.Io.Writer.Allocating = .init(runtime.allocator);
    defer bytes.deinit();
    {
        // The closure survives the exception, including the increment before the throw.
        var session = try runtime.sessions().open(.{});
        defer session.deinit();
        var first = try session.exec(io, .{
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
    var session = try runtime.sessions().restore(bytes.written());
    defer session.deinit();
    var turn = session.current() orelse return error.Unexpected;
    defer turn.deinit();
    if (turn.state().events.len != 0 or turn.state().pending.len != 1) return error.Unexpected;
    const call = turn.state().pending[0];
    if (!std.mem.eql(u8, call.input, "41")) return error.Unexpected;
    try turn.resolve(.{ .id = call.id, .value = call.input });
    if (turn.state().status != .done or session.current() != null) return error.Unexpected;

    // The automatic driver handles the next wait. Only this turn's writes enter the result.
    var last = try session.exec(io, .{
        .source = "store('last', await tools.echo(next())); text(load('first'))",
    });
    defer last.deinit();
    if (last.status != .done or last.stored.len != 1) return error.Unexpected;
    if (!std.mem.eql(u8, last.stored[0].value, "42")) return error.Unexpected;
    if (last.output.len != 1 or !std.mem.eql(u8, last.output[0].text, "40"))
        return error.Unexpected;
    try recover(runtime, &session, io);
    var buffer: [128]u8 = undefined;
    var stdout = std.Io.File.stdout().writerStreaming(io, &buffer);
    try stdout.interface.print("session: {s} to {s}\n", .{
        last.output[0].text, last.stored[0].value,
    });
    try stdout.interface.flush();
}

fn recover(runtime: sdk.Runtime, session: *sdk.Session, io: std.Io) !void {
    // A turn cannot lift the runtime cap. Exhaustion requires an explicit restore.
    var bytes: std.Io.Writer.Allocating = .init(runtime.allocator);
    defer bytes.deinit();
    try session.snapshot(&bytes.writer);
    var exhausted = try session.exec(io, .{
        .limits = .{ .max_checks = 0 },
        .source = "next(); for (let i = 0; i < 100000; i++) {}",
    });
    defer exhausted.deinit();
    if (exhausted.status != .failed) return error.Unexpected;
    if (session.spawn(.{ .source = "next()" })) |_| {
        return error.Unexpected;
    } else |err| if (err != error.SessionUnavailable) return err;

    var restored = try runtime.sessions().restore(bytes.written());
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

fn tool(_: ?*anyopaque, _: std.Io, call: sdk.Call) std.Io.Cancelable!sdk.Answer {
    if (std.mem.eql(u8, call.tool, "echo")) return .{ .value = call.input };
    return .{ .message = "Unknown tool" };
}

// Web and Node images support synchronous providers. Only Node exposes process.env.
fn workspace(init: std.process.Init, node: bool) !void {
    var runtime = sdk.Runtime.init(init.gpa, .{ .sandbox = .{
        .env = &.{ .{ .name = "MODE", .value = "demo" }, .{ .name = "EXTRA", .value = "1" } },
        .fs = file,
        .read = &.{"/work"},
        .random = random,
    } });
    defer runtime.deinit();
    const web = "if (Math.random() !== 0.25) throw Error('Missing provider')\n";
    const files =
        \\if (process.env.MODE !== 'demo' || process.env.EXTRA !== undefined) throw Error()
        \\const fs = await import('node:fs')
        \\if (fs.readFileSync('/work/public', 'utf8') !== 'hi') throw Error()
        \\if (fs.existsSync('/work/public2')) throw Error()
    ;
    var result = try runtime.exec(init.io, .{
        .sandbox = .{ .env = &.{"MODE"}, .read = &.{"/work/public"} },
        .source = if (node) web ++ files else web,
    });
    defer result.deinit();
    if (result.@"error") |failure| std.debug.print("{s}\n", .{failure.message});
    if (result.status != .done) return error.Unexpected;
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

fn checkScope(runtime: sdk.Runtime, io: std.Io) !void {
    // Even the same callback cannot borrow a different host context.
    var other: u8 = 0;
    if (runtime.spawn(.{
        .source = "await tools.echo(1)",
        .host = .{ .tool = tool, .context = &other },
    })) |unexpected| {
        var cell = unexpected;
        defer cell.deinit();
        return error.Unexpected;
    } else |err| if (err != error.CapabilityDenied) return err;

    // An empty host removes the inherited tool. Zero cannot lift the runtime budget.
    var restricted = try runtime.exec(io, .{
        .host = .{},
        .limits = .{ .max_checks = 0 },
        .source =
        \\try { await tools.echo(1) } catch {
        \\  for (let i = 0; i < 100000; i++) {}
        \\}
        ,
    });
    defer restricted.deinit();
    if (restricted.status != .failed) return error.Unexpected;
    if (!std.mem.eql(u8, restricted.@"error".?.message, "the cell ran past its step budget"))
        return error.Unexpected;

    // A checkpoint from an unlimited runtime must respect this runtime's fuel cap.
    var unrestricted = sdk.Runtime.init(runtime.allocator, .{ .limits = .{ .max_checks = 0 } });
    defer unrestricted.deinit();
    var bytes: std.Io.Writer.Allocating = .init(runtime.allocator);
    defer bytes.deinit();
    {
        var cell = try unrestricted.spawn(.{
            .source = "await tools.echo(1); for (let i = 0; i < 100000; i++) {}",
        });
        defer cell.deinit();
        try cell.snapshot(&bytes.writer);
    }
    var resumed = try runtime.restore(bytes.written());
    defer resumed.deinit();
    try resumed.resolve(.{ .id = resumed.state().pending[0].id });
    if (resumed.state().status != .failed) return error.Unexpected;
    const message = resumed.state().@"error".?.message;
    if (!std.mem.eql(u8, message, "the cell ran past its step budget")) return error.Unexpected;
}
