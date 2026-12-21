//! Resume a TypeScript cell manually and run JavaScript with a tool and a timer.
const std = @import("std");
const sdk = @import("sdk");

pub fn main(init: std.process.Init) !void {
    var sandbox = try sdk.Sandbox.create(init.gpa, init.io, .{
        .tools = &.{sdk.tool(.{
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
        var cell = try sandbox.js.spawn("const n: number = await tools[ALL_TOOLS[0]](); text(n)", .{
            .all_tools = "[\"lookup\"]",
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
    if (restored.state().status != .ok) return error.Unexpected;

    // The driver settles both calls and fires the timer before the module returns.
    var session = try sandbox.js.session.create(.{
        .stored = &.{.{ .key = "a", .value = "40" }},
    });
    defer session.deinit();
    var result = try session.exec(
        \\import { test } from 'zembed'
        \\store('web', typeof TextEncoder !== 'undefined')
        \\store('node', typeof process !== 'undefined')
        \\const { echo } = test
        \\const [a, b] = await Promise.all([echo(load('a')), echo(2)])
        \\await new Promise(resolve => setTimeout(resolve, 1))
        \\store('sum', a + b)
        \\text(load('sum'))
    , .{ .limits = .{ .max_checks = 2 } });
    defer result.deinit();
    if (result.stored.len != 3) return error.Unexpected;
    try checkScope(sandbox, init);
    try events(sandbox);
    try sessions(sandbox, init);
    try privateFiles(init, std.mem.eql(u8, result.stored[1].value, "true"));
    try network(init);
    try syncTool(init);
    try syncWait(init);
    if (std.mem.eql(u8, result.stored[1].value, "true")) try receipts(init);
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

fn privateFiles(init: std.process.Init, node: bool) !void {
    var box = try sdk.Sandbox.create(init.gpa, init.io, .{});
    defer box.deinit();
    var edited = try box.js.exec(
        \\import { fs } from 'zembed'
        \\await fs.mkdir('notes')
        \\await fs.writeFile('notes/a', new Uint8Array([65, 66]))
        \\const { file } = await fs.readText('notes/a')
        \\await fs.writeFile('other', 'unrelated')
        \\const change = await fs.edit(file, { oldText: 'B', newText: 'C' })
        \\const stale = await fs.writeText(file, 'lost')
        \\text([change.status, stale.status, await fs.readFile('notes/a', 'utf8')])
    , .{});
    defer edited.deinit();
    try std.testing.expectEqualStrings("[\"committed\",\"conflict\",\"AC\"]", edited.output[0].text);
    if (!node) return;

    // Both the child and its caller use the same restricted private directory.
    const view = try box.scope(.{
        .cwd = "/work/notes",
        .permissions = .{ .read = &.{"/work/notes"}, .write = &.{"/work/notes"} },
    });
    var nested = try view.js.exec(
        \\import { js } from 'zembed'
        \\const fs = await import('node:fs')
        \\fs.appendFileSync('a', 'D')
        \\const result = await js.exec(`
        \\  const node = await import('node:fs')
        \\  if (node.existsSync('/work/other')) throw Error('scope')
        \\  node.renameSync('a', 'b')
        \\  text(node.readFileSync('b', 'utf8'))`)
        \\text([result.output[0].text, fs.readdirSync('.')])
    , .{});
    defer nested.deinit();
    try std.testing.expectEqualStrings("[\"ACD\",[\"b\"]]", nested.output[0].text);
    var session = try box.js.session.create(.{});
    defer session.deinit();
    var first = try session.exec(
        \\const node = await import('node:fs')
        \\node.writeFileSync('session', node.readFileSync('notes/b'))
    , .{});
    defer first.deinit();
    var denied = try session.exec("text(node.existsSync('session'))", .{ .tools = &.{"js"} });
    defer denied.deinit();
    try std.testing.expectEqualStrings("false", denied.output[0].text);
    var cell = try box.js.spawn("(await import('node:fs')).appendFileSync('session','E')", .{});
    defer cell.deinit();
    try std.testing.expect(cell.state().status == .ok);
    var buf: [8]u8 = undefined;
    try std.testing.expectEqualStrings("ACDE", try box.fs.readFile(.{
        .path = "session",
        .buffer = &buf,
    }));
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
    var pair = try session.exec("text(await tools.test.echo(42))", .{});
    defer pair.deinit();
    session.off(id);
    session.off(id);
    var next = try session.exec("text(1)", .{});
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
        var diag = sdk.Diagnostics.init(init.gpa);
        defer diag.deinit();
        const first = session.exec(
            \\let n: number = 39
            \\globalThis.next = () => ++n
            \\store('first', next())
            \\throw Error('stop')
        , .{ .diagnostics = &diag });
        try std.testing.expectError(error.Failed, first);
        try std.testing.expectEqualStrings("Error: stop", diag.failure.?.message);

        // Save the outstanding call without running the host tool.
        var turn = try session.spawn("text(await tools.echo(next()))", .{});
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
    if (turn.state().status != .ok or session.current() != null) return error.Unexpected;

    // The automatic driver handles the next wait. Only this turn's writes enter the result.
    var last = try session.exec(
        "store('last', await tools.test.echo(next())); text(load('first'))",
        .{},
    );
    defer last.deinit();
    if (last.stored.len != 1) return error.Unexpected;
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
    var diag = sdk.Diagnostics.init(gpa);
    defer diag.deinit();
    const exhausted = session.exec("next(); for (let i = 0; i < 100000; i++) {}", .{
        .limits = .{ .max_checks = 0 },
        .diagnostics = &diag,
    });
    try std.testing.expectError(error.Limited, exhausted);
    try std.testing.expectEqual(sdk.Limit.fuel, diag.limit.?);
    if (session.spawn("next()", .{})) |_| {
        return error.Unexpected;
    } else |err| if (err != error.SessionUnavailable) return err;

    var restored = try sandbox.js.session.restore(bytes.written());
    defer restored.deinit();
    if (restored.current() != null) return error.Unexpected;
    var turn = try restored.spawn("try { await tools.echo(next()) } catch { text(next()) }", .{
        .limits = .{ .slice = 1 },
    });
    defer turn.deinit();
    if (turn.state().status != .paused) return error.Unexpected;
    for (0..1000) |_| switch (turn.state().status) {
        .paused => try turn.proceed(),
        .waiting => try turn.reject(.{ .id = turn.state().pending[0].id, .message = "denied" }),
        .failed, .limited => return error.Unexpected,
        .ok => break,
    } else return error.Unexpected;
    if (!std.mem.eql(u8, turn.state().events[0].output.text, "44")) return error.Unexpected;
}

// A synchronous tool answers during the guest's step, so the guest reads its value at once.
// Only web and Node images carry the bridge it needs.
fn syncTool(init: std.process.Init) !void {
    var sandbox = try sdk.Sandbox.create(init.gpa, init.io, .{
        .tools = &.{sdk.tool(.{
            .name = "bytes",
            .sync = true,
            .actions = &.{.{ .name = "size", .run = size }},
        })},
    });
    defer sandbox.deinit();
    const source =
        \\let failed
        \\try { tools.bytes.size(1) } catch (error) { failed = error.message }
        \\text(JSON.stringify([tools.bytes.size('abc'), failed]))
    ;
    var probe = try sandbox.js.exec("text(typeof __zembedHost)", .{});
    defer probe.deinit();
    if (!std.mem.eql(u8, probe.output[0].text, "function")) {
        try std.testing.expectError(error.Failed, sandbox.js.exec(source, .{}));
        return;
    }
    var result = try sandbox.js.exec(source, .{});
    defer result.deinit();
    try std.testing.expectEqualStrings("[3,\"Tool failed\"]", result.output[0].text);
}

// A manual cell's synchronous call that no action answers stops the cell inside the call.
// The host answers it as an asynchronous call, and the call returns at the same point.
fn syncWait(init: std.process.Init) !void {
    var sandbox = try sdk.Sandbox.create(init.gpa, init.io, .{
        .tools = &.{sdk.tool(.{
            .name = "ledger",
            .sync = true,
            .actions = &.{.{ .name = "total", .run = total }},
        })},
    });
    defer sandbox.deinit();
    var probe = try sandbox.js.exec("text(typeof __zembedHost)", .{});
    defer probe.deinit();
    if (!std.mem.eql(u8, probe.output[0].text, "function")) return;
    var cell = try sandbox.js.spawn(
        \\const approved = tools.ledger.approve('coffee')
        \\text(approved ? tools.ledger.total() : 0)
    , .{});
    defer cell.deinit();
    const call = cell.state().pending[0];
    try std.testing.expectEqualStrings("ledger.approve", call.tool);

    try cell.resolve(.{ .id = call.id, .value = "true" });
    try std.testing.expectEqualStrings("42", cell.state().events[0].output.text);
}

// Each backend change carries the operation ID of the guest call that makes it. A replay
// sends a change again under the same ID, so a backend that keeps a receipt per ID and path
// applies it once.
fn receipts(init: std.process.Init) !void {
    var ledger: Ledger = .{};
    var sandbox = try sdk.Sandbox.create(init.gpa, init.io, .{
        .tools = &.{ sdk.javascript(.{}), sdk.fs(.{ .backend = ledger.backend() }) },
    });
    defer sandbox.deinit();
    var cell = try sandbox.js.spawn("require('node:fs').writeFileSync('invoice', 'paid')", .{ .id = "turn-7" });
    defer cell.deinit();
    try std.testing.expectEqualStrings("turn-7#1 /invoice\n", ledger.receipts.buffered());
}

/// One file's storage, which applies a change only once per operation ID and path.
const Ledger = struct {
    const Fs = sdk.Sandbox.Filesystem;
    operation: []const u8 = "",
    buffer: [256]u8 = undefined,
    receipts: std.Io.Writer = .fixed(&.{}),
    invoice: [64]u8 = undefined,
    length: ?u32 = null,

    fn of(ctx: ?*anyopaque) *Ledger {
        return @ptrCast(@alignCast(ctx.?));
    }

    fn backend(self: *Ledger) Fs.Backend {
        self.receipts = .fixed(&self.buffer);
        return .{
            .context = self,
            .read = read,
            .list = list,
            .stat = stat,
            .write = write,
            .mkdir = refuse,
            .remove = refuse,
            .rename = move,
            .operation = operate,
        };
    }

    fn operate(ctx: ?*anyopaque, id: []const u8) void {
        of(ctx).operation = id;
    }

    fn write(ctx: ?*anyopaque, path: []const u8, data: []const u8) Fs.Failure!void {
        const self = of(ctx);
        var key: [64]u8 = undefined;
        const line = std.fmt.bufPrint(&key, "{s} {s}\n", .{ self.operation, path }) catch return error.Storage;
        // A repeated change finds its receipt and applies nothing.
        if (std.mem.indexOf(u8, self.receipts.buffered(), line) != null) return;
        if (data.len > self.invoice.len) return error.Storage;
        self.receipts.writeAll(line) catch return error.Storage;
        @memcpy(self.invoice[0..data.len], data);
        self.length = @intCast(data.len);
    }

    fn read(ctx: ?*anyopaque, path: []const u8, out: *std.Io.Writer) Fs.Failure!void {
        if (!std.mem.eql(u8, path, "/invoice")) return error.NotFound;
        const self = of(ctx);
        const length = self.length orelse return error.NotFound;
        out.writeAll(self.invoice[0..length]) catch return error.Storage;
    }

    fn list(_: ?*anyopaque, _: []const u8, _: *Fs.Entries) Fs.Failure!void {}

    fn stat(ctx: ?*anyopaque, path: []const u8) Fs.Failure!Fs.Stat {
        if (std.mem.eql(u8, path, "/")) return .{ .kind = .directory };
        if (!std.mem.eql(u8, path, "/invoice")) return error.NotFound;
        return .{ .kind = .file, .size = of(ctx).length orelse return error.NotFound };
    }

    fn refuse(_: ?*anyopaque, _: []const u8) Fs.Failure!void {
        return error.Denied;
    }

    fn move(_: ?*anyopaque, _: []const u8, _: []const u8) Fs.Failure!void {
        return error.Denied;
    }
};

fn total(_: ?*anyopaque, _: std.Io, _: sdk.Invocation) std.Io.Cancelable!sdk.Answer {
    return .{ .value = "42" };
}

fn size(_: ?*anyopaque, _: std.Io, call: sdk.Invocation) std.Io.Cancelable!sdk.Answer {
    if (!std.mem.eql(u8, call.input, "\"abc\"")) return .{ .message = "Expected abc" };
    return .{ .value = "3" };
}

fn echo(_: ?*anyopaque, _: std.Io, call: sdk.Invocation) std.Io.Cancelable!sdk.Answer {
    return .{ .value = call.input };
}

// Web and Node images read the sandbox's random source. Only Node exposes process.env.
// The workspace contains two files. A scope that reads only the first cannot see the second.
fn workspace(init: std.process.Init, node: bool) !void {
    var sandbox = try sdk.Sandbox.create(init.gpa, init.io, .{
        .random = .{ .number = random, .bytes = fill },
        .env = &.{ .{ .name = "MODE", .value = "demo" }, .{ .name = "EXTRA", .value = "1" } },
        .tools = &.{sdk.javascript(.{})},
    });
    defer sandbox.deinit();
    if (node) {
        _ = try sandbox.fs.writeFile(.{ .path = "public", .data = "hi" });
        _ = try sandbox.fs.writeFile(.{ .path = "public2", .data = "no" });
    }
    const web = "if (Math.random() !== 0.25) throw Error('Missing provider')\n";
    const files =
        \\if (process.env.MODE !== 'demo' || process.env.EXTRA !== '1') throw Error()
        \\const fs = await import('node:fs')
        \\if (fs.readFileSync('/work/public', 'utf8') !== 'hi') throw Error()
        \\if (fs.existsSync('/work/public2')) throw Error()
    ;
    const reader = try sandbox.scope(.{ .permissions = .{
        .read = &.{"/work/public"},
        .write = &.{},
    } });
    var diag = sdk.Diagnostics.init(init.gpa);
    defer diag.deinit();
    var result = reader.js.exec(if (node) web ++ files else web, .{
        .diagnostics = &diag,
    }) catch |err| switch (err) {
        error.Failed => {
            std.debug.print("{s}\n", .{diag.failure.?.message});
            return err;
        },
        else => |e| return e,
    };
    defer result.deinit();
    if (!node) return;
    // A scope keeps only the named variables and cannot add one the owner lacks.
    const narrow = try sandbox.scope(.{ .permissions = .{ .env = &.{"MODE"} } });
    if (narrow.capabilities.env.len != 1) return error.Unexpected;
    var fresh = try narrow.js.exec("text([process.env.MODE, process.env.EXTRA ?? null])", .{});
    defer fresh.deinit();
    try std.testing.expectEqualStrings("[\"demo\",null]", fresh.output[0].text);
    const wider = narrow.scope(.{ .permissions = .{ .env = &.{"EXTRA"} } });
    try std.testing.expectError(error.Denied, wider);
}

// A net-only scope narrows hosts and keeps file roots. It cannot add a host.
fn network(init: std.process.Init) !void {
    var sandbox = try sdk.Sandbox.create(init.gpa, init.io, .{
        .permissions = .{ .net = &.{ "api.example.org", "cdn.example.org" } },
        .tools = &.{sdk.network(.{ .send = offline })},
    });
    defer sandbox.deinit();
    try std.testing.expectEqual(2, sandbox.capabilities.net.len);
    try std.testing.expectEqualStrings("/work", sandbox.capabilities.permissions.?.write[0]);
    const narrow = try sandbox.scope(.{ .permissions = .{ .net = &.{"api.example.org"} } });
    try std.testing.expectEqual(1, narrow.capabilities.net.len);
    try std.testing.expectEqualStrings("/work", narrow.capabilities.permissions.?.write[0]);
    const wider = narrow.scope(.{ .permissions = .{ .net = &.{"cdn.example.org"} } });
    try std.testing.expectError(error.Denied, wider);
    const bad = sdk.Sandbox.create(init.gpa, init.io, .{ .permissions = .{ .net = &.{"Bad"} } });
    try std.testing.expectError(error.Unsupported, bad);
}

fn offline(_: ?*anyopaque, _: std.Io, _: sdk.Sandbox.Network.Hop) std.Io.Cancelable!sdk.Sandbox.Network.Reply {
    return .{ .message = "Offline" };
}

fn random(_: ?*anyopaque) f64 {
    return 0.25;
}

fn fill(_: ?*anyopaque, bytes: []u8) bool {
    @memset(bytes, 17);
    return true;
}

fn checkScope(sandbox: sdk.Sandbox, init: std.process.Init) !void {
    // A turn cannot restore actions the session removed.
    var bare = try sandbox.js.session.create(.{ .host = .{} });
    defer bare.deinit();
    try std.testing.expectError(error.CapabilityDenied, bare.exec("await tools.test.echo(1)", .{
        .host = .{ .actions = true },
    }));

    // An empty host removes the inherited tool. Zero cannot lift the machine budget.
    var session = try sandbox.js.session.create(.{});
    defer session.deinit();
    var scoped = try session.exec(
        "try { await tools.test.echo(1) } catch { text('denied') }",
        .{ .tools = &.{"js"} },
    );
    defer scoped.deinit();
    try std.testing.expectEqualStrings("denied", scoped.output[0].text);
    var diag = sdk.Diagnostics.init(init.gpa);
    defer diag.deinit();
    const restricted = session.exec(
        \\try { await tools.test.echo(1) } catch {
        \\  for (let i = 0; i < 100000; i++) {}
        \\}
    , .{ .host = .{}, .limits = .{ .max_checks = 0 }, .diagnostics = &diag });
    try std.testing.expectError(error.Limited, restricted);
    try std.testing.expectEqual(sdk.Limit.fuel, diag.limit.?);

    // A checkpoint from a larger machine must respect this machine's fuel cap.
    var unrestricted = try sdk.Sandbox.create(init.gpa, init.io, .{
        .tools = &.{sdk.javascript(.{})},
    });
    defer unrestricted.deinit();
    var bytes: std.Io.Writer.Allocating = .init(init.gpa);
    defer bytes.deinit();
    {
        var cell = try unrestricted.js.spawn(
            "await tools.echo(1); for (let i = 0; i < 100000; i++) {}",
            .{},
        );
        defer cell.deinit();
        try cell.snapshot(&bytes.writer);
    }
    var resumed = try sandbox.js.restore(bytes.written());
    defer resumed.deinit();
    try resumed.resolve(.{ .id = resumed.state().pending[0].id });
    if (resumed.state().status != .limited) return error.Unexpected;
    if (resumed.state().limit.? != .fuel) return error.Unexpected;
}
