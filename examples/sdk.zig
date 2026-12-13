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
        var cell = try runtime.start(.{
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
    var result = try runtime.run(init.io, .{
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
    try checkScope(runtime, init.io);
    if (std.mem.eql(u8, result.stored[1].value, "true"))
        try workspace(init, std.mem.eql(u8, result.stored[2].value, "true"));
    var buffer: [1024]u8 = undefined;
    var stdout = std.Io.File.stdout().writerStreaming(init.io, &buffer);
    try stdout.interface.print("lookup: {s}, sum: {s}\n", .{
        restored.state().events[0].output.text,
        result.output[0].text,
    });
    try stdout.interface.flush();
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
    var result = try runtime.run(init.io, .{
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
    if (runtime.start(.{
        .source = "await tools.echo(1)",
        .host = .{ .tool = tool, .context = &other },
    })) |unexpected| {
        var cell = unexpected;
        defer cell.deinit();
        return error.Unexpected;
    } else |err| if (err != error.CapabilityDenied) return err;

    // An empty host removes the inherited tool. Zero cannot lift the runtime budget.
    var restricted = try runtime.run(io, .{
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
        var cell = try unrestricted.start(.{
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
